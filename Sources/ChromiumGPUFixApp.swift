import AppKit
import CoreGraphics
import Foundation
import SwiftUI

struct GPUProcessInfo: Identifiable, Hashable {
    let pid: Int32
    let ppid: Int32
    let appName: String
    let bundleIdentifier: String?
    let cpuPercent: Double
    let startTime: Date?
    let commandLine: String

    var id: Int32 { pid }

    func isSuspect(after displayChangeDate: Date?) -> Bool {
        guard let changeDate = displayChangeDate, let start = startTime else {
            return false
        }
        return start < changeDate
    }
}

@MainActor
final class GPUProcessMonitor: ObservableObject {
    @Published var processes: [GPUProcessInfo] = []
    @Published var lastDisplayChangeDate: Date?
    @Published var displaySummary: String = ""
    @Published var statusMessage: String = "就绪"
    @Published var isScanning: Bool = false

    /// Records recent reset timestamps per parent PID to warn before hitting Chromium's software-fallback threshold.
    private var resetHistoryByParent: [Int32: [Date]] = [:]
    private var iconCache: [Int32: NSImage] = [:]
    private var screenObserver: NSObjectProtocol?
    private var displayReconfigRegistered = false

    static weak var shared: GPUProcessMonitor?

    init() {
        Self.shared = self
        updateDisplaySummary()
        startObservingDisplayChanges()
        refresh()
    }

    deinit {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if displayReconfigRegistered {
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, nil)
        }
    }

    var suspectProcesses: [GPUProcessInfo] {
        processes.filter { $0.isSuspect(after: lastDisplayChangeDate) }
    }

    var hasSuspects: Bool {
        !suspectProcesses.isEmpty
    }

    func icon(for process: GPUProcessInfo) -> NSImage {
        if let cached = iconCache[process.ppid] {
            return cached
        }
        if let app = NSRunningApplication(processIdentifier: process.ppid), let icon = app.icon {
            iconCache[process.ppid] = icon
            return icon
        }
        return NSWorkspace.shared.icon(forFile: "/Applications")
    }

    func recentResetCount(for ppid: Int32) -> Int {
        let cutoff = Date().addingTimeInterval(-60)
        return (resetHistoryByParent[ppid] ?? []).filter { $0 > cutoff }.count
    }

    func startObservingDisplayChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDisplayChanged(reason: "屏幕参数变更")
            }
        }

        let err = CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, nil)
        if err == .success {
            displayReconfigRegistered = true
        }
    }

    func handleDisplayChanged(reason: String) {
        let now = Date()
        // Debounce rapid bursts of display reconfiguration callbacks within 1.5s
        if let prev = lastDisplayChangeDate, now.timeIntervalSince(prev) < 1.5 {
            updateDisplaySummary()
            return
        }
        lastDisplayChangeDate = now
        updateDisplaySummary()
        statusMessage = "检测到\(reason)，点击下方按钮可一键重置 GPU"

        // Let WindowServer and apps settle briefly, then refresh process list
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.refresh()
        }
    }

    func updateDisplaySummary() {
        let screens = NSScreen.screens
        guard let main = NSScreen.main ?? screens.first else {
            displaySummary = "未检测到显示器"
            return
        }
        let width = Int(main.frame.width)
        let height = Int(main.frame.height)
        let scale = main.backingScaleFactor
        let scaleText = scale > 1.0 ? String(format: "%.0fx HiDPI", scale) : "1x"

        var refreshText = ""
        if let screenNumber = main.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
           let mode = CGDisplayCopyDisplayMode(screenNumber) {
            let hz = mode.refreshRate
            if hz > 0 {
                refreshText = String(format: " @ %.0fHz", hz)
            }
        }

        let countSuffix = screens.count > 1 ? "（共 \(screens.count) 块屏）" : ""
        displaySummary = "\(width)×\(height)\(refreshText) · \(scaleText)\(countSuffix)"
    }

    func refresh() {
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let found = Self.scanGPUProcesses()
            await MainActor.run {
                self.processes = found
                self.isScanning = false
                if self.hasSuspects {
                    self.statusMessage = "发现 \(self.suspectProcesses.count) 个在分辨率变化前启动的 GPU 进程"
                } else if found.isEmpty {
                    self.statusMessage = "未发现运行中的 Chromium/Electron GPU 进程"
                } else if self.lastDisplayChangeDate != nil {
                    self.statusMessage = "全部 \(found.count) 个 GPU 进程均已处于最新显示状态"
                } else {
                    self.statusMessage = "已检测到 \(found.count) 个 Chromium/Electron GPU 进程"
                }
            }
        }
    }

    func resetProcess(_ proc: GPUProcessInfo) {
        let result = kill(proc.pid, SIGTERM)
        if result == 0 {
            recordReset(for: proc.ppid)
            statusMessage = "已向 \(proc.appName) GPU (PID \(proc.pid)) 发送 SIGTERM，等待自动重建…"
            schedulePostResetRefresh()
        } else {
            let errText = String(cString: strerror(errno))
            statusMessage = "重置 \(proc.appName) 失败：\(errText)"
        }
    }

    func resetAllSuspectsOrAll() {
        let targets = hasSuspects ? suspectProcesses : processes
        guard !targets.isEmpty else {
            statusMessage = "没有可重置的 GPU 进程"
            return
        }

        var succeeded = 0
        var failed = 0
        for proc in targets {
            if kill(proc.pid, SIGTERM) == 0 {
                recordReset(for: proc.ppid)
                succeeded += 1
            } else {
                failed += 1
            }
        }

        if failed == 0 {
            statusMessage = "已向 \(succeeded) 个 GPU 进程发送 SIGTERM，正在等待自动重建…"
        } else {
            statusMessage = "已重置 \(succeeded) 个，失败 \(failed) 个（可能已退出或无权限）"
        }
        schedulePostResetRefresh()
    }

    func markCurrentStateHealthy() {
        lastDisplayChangeDate = nil
        statusMessage = "已清除分辨率变更标记"
    }

    private func recordReset(for ppid: Int32) {
        let now = Date()
        let cutoff = now.addingTimeInterval(-60)
        var list = (resetHistoryByParent[ppid] ?? []).filter { $0 > cutoff }
        list.append(now)
        resetHistoryByParent[ppid] = list
    }

    private func schedulePostResetRefresh() {
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.refresh()
        }
    }

    nonisolated private static func scanGPUProcesses() -> [GPUProcessInfo] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axww", "-o", "pid=,ppid=,pcpu=,lstart=,command="]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["LC_TIME"] = "C"
        task.environment = env

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        do {
            try task.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else {
            return []
        }

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"

        var results: [GPUProcessInfo] = []

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("--type=gpu-process") else { continue }

            // Format: PID PPID %CPU Day Mon DD HH:MM:SS YYYY COMMAND...
            let parts = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 9,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]),
                  let cpu = Double(parts[2]) else {
                continue
            }

            let dateString = parts[3...7].joined(separator: " ")
            let startTime = dateFormatter.date(from: dateString)
            let command = String(parts[8])

            let (appName, bundleId) = resolveAppIdentity(ppid: ppid, command: command)

            results.append(
                GPUProcessInfo(
                    pid: pid,
                    ppid: ppid,
                    appName: appName,
                    bundleIdentifier: bundleId,
                    cpuPercent: cpu,
                    startTime: startTime,
                    commandLine: command
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.appName != rhs.appName {
                return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
            }
            return lhs.pid < rhs.pid
        }
    }

    nonisolated private static func resolveAppIdentity(ppid: Int32, command: String) -> (String, String?) {
        if let app = NSRunningApplication(processIdentifier: ppid) {
            let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent
            if let name, !name.isEmpty {
                return (name, app.bundleIdentifier)
            }
        }

        // Fallback: extract top-level *.app name from command path
        let components = command.split(separator: "/")
        for comp in components {
            if comp.hasSuffix(".app") {
                let name = String(comp.dropLast(4))
                if !name.contains("Helper") {
                    return (name, nil)
                }
            }
        }

        return ("Chromium 应用 (PPID \(ppid))", nil)
    }
}

private func displayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    // Only trigger after reconfiguration completes (not on beginConfigurationFlag)
    guard !flags.contains(.beginConfigurationFlag) else { return }
    let interesting: CGDisplayChangeSummaryFlags = [
        .setModeFlag,
        .addFlag,
        .removeFlag,
        .enabledFlag,
        .disabledFlag,
        .mirrorFlag,
        .unMirrorFlag,
        .desktopShapeChangedFlag,
    ]
    guard !flags.intersection(interesting).isEmpty else { return }

    DispatchQueue.main.async {
        GPUProcessMonitor.shared?.handleDisplayChanged(reason: "显示器模式/分辨率切换")
    }
}

struct MenuBarContentView: View {
    @ObservedObject var monitor: GPUProcessMonitor

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            Divider()
            actionBar
            Divider()
            processListSection
            Divider()
            footerSection
        }
        .padding(12)
        .frame(width: 390)
        .onAppear {
            monitor.updateDisplaySummary()
            monitor.refresh()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Chromium GPU 恢复助手", systemImage: monitor.hasSuspects ? "exclamationmark.triangle.fill" : "display")
                    .font(.headline)
                    .foregroundStyle(monitor.hasSuspects ? .orange : .primary)
                Spacer()
                Button {
                    monitor.updateDisplaySummary()
                    monitor.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("立即刷新 GPU 进程列表")
            }

            Text("当前显示：\(monitor.displaySummary)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let changeDate = monitor.lastDisplayChangeDate {
                HStack(spacing: 6) {
                    Text("最近分辨率变化：\(Self.timeFormatter.string(from: changeDate))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("清除标记") {
                        monitor.markCurrentStateHealthy()
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
            }
        }
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                monitor.resetAllSuspectsOrAll()
            } label: {
                HStack {
                    Image(systemName: "bolt.fill")
                    if monitor.hasSuspects {
                        Text("一键修复全部疑似卡住的 GPU（\(monitor.suspectProcesses.count) 个）")
                    } else {
                        Text("一键重置全部 Chromium/Electron GPU（\(monitor.processes.count) 个）")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(monitor.hasSuspects ? .orange : .accentColor)
            .disabled(monitor.processes.isEmpty)

            Text(monitor.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var processListSection: some View {
        Group {
            if monitor.processes.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("未检测到运行中的 Chromium / Electron GPU 进程")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                let rowHeight: CGFloat = 54
                let contentHeight = min(CGFloat(monitor.processes.count) * rowHeight + 8, 340)
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(monitor.processes) { proc in
                            processRow(proc)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: max(contentHeight, 64))
            }
        }
    }

    private func processRow(_ proc: GPUProcessInfo) -> some View {
        let isSuspect = proc.isSuspect(after: monitor.lastDisplayChangeDate)
        let recentCount = monitor.recentResetCount(for: proc.ppid)

        return HStack(spacing: 8) {
            Image(nsImage: monitor.icon(for: proc))
                .resizable()
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(proc.appName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)

                    if isSuspect {
                        Text("疑似卡住")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    } else if monitor.lastDisplayChangeDate != nil {
                        Text("已重建")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.16))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text("GPU \(proc.pid) · 父 \(proc.ppid)")
                    if let start = proc.startTime {
                        Text("启动 \(Self.timeFormatter.string(from: start))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                if recentCount >= 2 {
                    Text("1 分钟内已重置 \(recentCount) 次，避免频繁触发软件渲染降级")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            Button("重置") {
                monitor.resetProcess(proc)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("仅向该 GPU 子进程发送 SIGTERM，不会关闭应用和标签页")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSuspect ? Color.orange.opacity(0.08) : Color.primary.opacity(0.04))
        )
    }

    private var footerSection: some View {
        HStack {
            Text("仅发送 SIGTERM 给 GPU 子进程，标签页保持打开")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
    }
}

@main
struct ChromiumGPUFixApp: App {
    @StateObject private var monitor = GPUProcessMonitor()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(monitor: monitor)
        } label: {
            Image(systemName: monitor.hasSuspects ? "display.trianglebadge.exclamationmark" : "display")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}
