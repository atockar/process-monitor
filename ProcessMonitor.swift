import SwiftUI
import AppKit
import Combine

// MARK: - Configuration

let devToolNames: Set<String> = [
    "node", "npm", "npx", "vitest", "jest", "esbuild",
    "tsc", "typescript", "python", "python3", "ruby", "cargo", "go"
]

let systemCriticalProcesses: Set<String> = [
    "kernel_task", "WindowServer", "loginwindow", "Finder",
    "Dock", "SystemUIServer", "launchd"
]

// MARK: - Data Model

struct ProcessInfo: Identifiable {
    let id: Int32          // PID
    let ppid: Int32        // Parent PID
    let cpuPercent: Double
    let memPercent: Double
    let residentMB: Double // RSS in MB
    let name: String       // Short command name
    let fullCommand: String
    var parentName: String? // Resolved later
    var isOrphan: Bool = false

    var isSystemCritical: Bool {
        systemCriticalProcesses.contains(name)
    }

    var displayName: String {
        if let lastComponent = name.split(separator: "/").last {
            return String(lastComponent)
        }
        return name
    }
}

struct SystemStats {
    let totalMemoryGB: Double
    let usedMemoryGB: Double
    let memoryPercent: Double
    let totalCPUPercent: Double
    let processes: [ProcessInfo]
    let orphanCount: Int
}

// MARK: - Process Monitor Engine

class ProcessMonitorEngine: ObservableObject {
    @Published var stats: SystemStats?

    private var timer: Timer?
    private let totalMemoryBytes: UInt64

    init() {
        var memSize: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &memSize, &size, nil, 0)
        totalMemoryBytes = memSize
    }

    func startPolling(interval: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private func getSystemMemoryUsage() -> (usedGB: Double, totalGB: Double, percent: Double) {
        let totalGB = Double(totalMemoryBytes) / 1_073_741_824

        // Use vm_stat for accurate memory usage
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/vm_stat")
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return (0, totalGB, 0) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return (0, totalGB, 0) }

        var pages: [String: Double] = [:]
        for line in output.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: ":")
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".", with: "")
            if let num = Double(val) { pages[key] = num }
        }

        // Page size on Apple Silicon is 16384
        let pageSize: Double = 16384
        let active = (pages["Pages active"] ?? 0) * pageSize
        let wired = (pages["Pages wired down"] ?? 0) * pageSize
        let compressed = (pages["Pages occupied by compressor"] ?? 0) * pageSize
        let usedBytes = active + wired + compressed
        let usedGB = usedBytes / 1_073_741_824
        let percent = (usedGB / totalGB) * 100

        return (usedGB, totalGB, percent)
    }

    func refresh() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let processes = self.parseProcesses()
            let mem = self.getSystemMemoryUsage()
            let totalCPU = processes.reduce(0) { $0 + $1.cpuPercent }
            let orphanCount = processes.filter { $0.isOrphan }.count

            let stats = SystemStats(
                totalMemoryGB: mem.totalGB,
                usedMemoryGB: mem.usedGB,
                memoryPercent: mem.percent,
                totalCPUPercent: totalCPU,
                processes: processes,
                orphanCount: orphanCount
            )

            DispatchQueue.main.async {
                self.stats = stats
            }
        }
    }

    private func parseProcesses() -> [ProcessInfo] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-eo", "pid,ppid,%cpu,%mem,rss,comm", "-m"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return [] }

        let lines = output.components(separatedBy: "\n").dropFirst()
        var processes: [ProcessInfo] = []
        var pidToName: [Int32: String] = [:]

        for line in lines {
            let cols = line.trimmingCharacters(in: .whitespaces)
                .components(separatedBy: .whitespaces)
                .filter { !$0.isEmpty }
            guard cols.count >= 6 else { continue }

            guard let pid = Int32(cols[0]),
                  let ppid = Int32(cols[1]),
                  let cpu = Double(cols[2]),
                  let mem = Double(cols[3]),
                  let rssKB = Double(cols[4]) else { continue }

            let comm = cols[5...].joined(separator: " ")
            let name = URL(fileURLWithPath: comm).lastPathComponent

            let proc = ProcessInfo(
                id: pid, ppid: ppid,
                cpuPercent: cpu, memPercent: mem,
                residentMB: rssKB / 1024,
                name: name, fullCommand: comm
            )
            processes.append(proc)
            pidToName[pid] = name
        }

        processes = processes.map { proc in
            var p = proc
            p.parentName = pidToName[proc.ppid] ?? (proc.ppid == 1 ? "launchd" : "unknown")
            let baseName = proc.displayName.lowercased().split(separator: " ").first.map(String.init) ?? proc.displayName.lowercased()
            p.isOrphan = proc.ppid == 1 && devToolNames.contains(baseName)
            return p
        }

        return processes
    }
}

// MARK: - Process List View

struct ProcessListView: View {
    @ObservedObject var engine: ProcessMonitorEngine
    @State private var sortBy: SortField = .memory
    @State private var showAll = false
    @State private var showOrphansOnly = false

    enum SortField {
        case name, memory, cpu
    }

    var sortedProcesses: [ProcessInfo] {
        guard let stats = engine.stats else { return [] }
        let filtered = showOrphansOnly ? stats.processes.filter { $0.isOrphan } : stats.processes
        let sorted: [ProcessInfo]
        switch sortBy {
        case .name: sorted = filtered.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
        case .memory: sorted = filtered.sorted { $0.residentMB > $1.residentMB }
        case .cpu: sorted = filtered.sorted { $0.cpuPercent > $1.cpuPercent }
        }
        return showOrphansOnly || showAll ? sorted : Array(sorted.prefix(30))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            processTable
            Divider()
            footerView
        }
        .frame(width: 480, height: 520)
    }

    private var headerView: some View {
        VStack(spacing: 6) {
            if let stats = engine.stats {
                HStack {
                    Text(String(format: "Memory: %.1f / %.1f GB (%.0f%%)",
                                stats.usedMemoryGB, stats.totalMemoryGB, stats.memoryPercent))
                        .font(.system(.body, design: .monospaced))
                    Spacer()
                    Text(String(format: "CPU: %.0f%%", stats.totalCPUPercent))
                        .font(.system(.body, design: .monospaced))
                }

                HStack {
                    if stats.orphanCount > 0 {
                        Button("Kill \(stats.orphanCount) orphan\(stats.orphanCount == 1 ? "" : "s")") {
                            killOrphans(stats.processes.filter { $0.isOrphan })
                        }
                        .foregroundColor(.orange)

                        Button(showOrphansOnly ? "Show all" : "Filter orphans") {
                            showOrphansOnly.toggle()
                        }
                        .foregroundColor(.orange)
                    } else if showOrphansOnly {
                        // Auto-reset filter when no orphans remain
                        Color.clear.onAppear { showOrphansOnly = false }
                    }
                    Spacer()
                    Button("Refresh") { engine.refresh() }
                }
            } else {
                Text("Loading...").foregroundColor(.secondary)
            }
        }
        .padding(10)
    }

    private var processTable: some View {
        VStack(spacing: 0) {
            // Column headers
            HStack(spacing: 0) {
                Button(action: { sortBy = .name }) {
                    Text("Process").fontWeight(sortBy == .name ? .bold : .regular)
                }
                .buttonStyle(.plain)
                .frame(width: 200, alignment: .leading)

                Text("PID")
                    .foregroundColor(.secondary)
                    .frame(width: 55, alignment: .trailing)

                Button(action: { sortBy = .memory }) {
                    Text("Mem").fontWeight(sortBy == .memory ? .bold : .regular)
                }
                .buttonStyle(.plain)
                .frame(width: 70, alignment: .trailing)

                Button(action: { sortBy = .cpu }) {
                    Text("CPU").fontWeight(sortBy == .cpu ? .bold : .regular)
                }
                .buttonStyle(.plain)
                .frame(width: 55, alignment: .trailing)

                Spacer().frame(width: 40)
            }
            .font(.system(.caption, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Process rows
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(sortedProcesses) { proc in
                        ProcessRow(process: proc, onKill: { killProcess(proc) })
                        Divider()
                    }
                }
            }
        }
    }

    private var footerView: some View {
        HStack {
            if let stats = engine.stats {
                let total = stats.processes.count
                Text(showAll ? "Showing all \(total)" : "Top 30 of \(total)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(showAll ? "Show top 30" : "Show all") {
                showAll.toggle()
            }
            .font(.caption)
        }
        .padding(10)
    }

    private func killProcess(_ process: ProcessInfo) {
        if process.isSystemCritical {
            showSystemProcessAlert(process)
        } else {
            performKill(pid: process.id, forceful: false)
        }
    }

    private func killOrphans(_ orphans: [ProcessInfo]) {
        let names = orphans.map { "\($0.displayName) (PID \($0.id))" }.joined(separator: "\n")
        let alert = NSAlert()
        alert.messageText = "Kill \(orphans.count) orphaned processes?"
        alert.informativeText = names
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Kill All")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            for orphan in orphans {
                performKill(pid: orphan.id, forceful: false)
            }
        }
    }

    private func showSystemProcessAlert(_ process: ProcessInfo) {
        let alert = NSAlert()
        alert.messageText = "Kill \(process.displayName)?"
        alert.informativeText = "This is a system process and may crash your Mac."
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Kill")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            performKill(pid: process.id, forceful: false)
        }
    }

    private func performKill(pid: Int32, forceful: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak engine] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/kill")
            task.arguments = forceful ? ["-9", String(pid)] : [String(pid)]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
            task.waitUntilExit()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                engine?.refresh()
            }
        }
    }
}

// MARK: - Kill State (class-based for correct Timer mutation)

class KillState: ObservableObject {
    @Published var pendingKill = false
    private var escalationTimer: Timer?

    func startEscalation() {
        escalationTimer?.invalidate()
        escalationTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.pendingKill = true
        }
    }

    func cancelEscalation() {
        escalationTimer?.invalidate()
        escalationTimer = nil
        pendingKill = false
    }
}

// MARK: - Process Row

struct ProcessRow: View {
    let process: ProcessInfo
    let onKill: () -> Void
    @StateObject private var killState = KillState()

    var body: some View {
        HStack(spacing: 0) {
            // Name + parent + orphan badge
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(process.displayName)
                        .lineLimit(1)
                        .help(process.fullCommand)
                    if process.isOrphan {
                        Text("orphan")
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2))
                            .foregroundColor(.orange)
                            .cornerRadius(3)
                    }
                }
                if let parent = process.parentName {
                    Text("parent: \(parent)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 200, alignment: .leading)

            Text(String(process.id))
                .foregroundColor(.secondary)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 55, alignment: .trailing)

            Text(process.residentMB >= 1024
                 ? String(format: "%.1f GB", process.residentMB / 1024)
                 : String(format: "%.0f MB", process.residentMB))
                .font(.system(.caption, design: .monospaced))
                .frame(width: 70, alignment: .trailing)

            Text(String(format: "%.1f%%", process.cpuPercent))
                .font(.system(.caption, design: .monospaced))
                .frame(width: 55, alignment: .trailing)

            // Kill button
            Button(action: handleKill) {
                Image(systemName: killState.pendingKill ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundColor(killState.pendingKill ? .red : .secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 40)
            .help(killState.pendingKill ? "Force Kill" : "Kill")
        }
        .font(.system(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func handleKill() {
        if killState.pendingKill {
            // Force kill (SIGKILL)
            killState.cancelEscalation()
            let pid = process.id
            DispatchQueue.global(qos: .userInitiated).async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/kill")
                task.arguments = ["-9", String(pid)]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                try? task.run()
                task.waitUntilExit()
            }
        } else {
            onKill()
            killState.startEscalation()
        }
    }
}

// MARK: - App Entry Point

@main
struct ProcessMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    let engine = ProcessMonitorEngine()
    private var cancellables = Set<AnyCancellable>()
    private var panel: NSPanel?
    private var isPanelVisible = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemGreen])
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")?
                .withSymbolConfiguration(config)
            button.image = image
            button.action = #selector(togglePanel)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        engine.startPolling(interval: 10)

        engine.$stats
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] stats in
                self?.updateIconColor(memoryPercent: stats.memoryPercent)
            }
            .store(in: &cancellables)
    }

    @objc func togglePanel(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }

        // Right-click: show quit menu
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(NSMenuItem(title: "Quit Process Monitor", action: #selector(quit), keyEquivalent: "q"))
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
            return
        }

        // Left-click: toggle panel
        if isPanelVisible {
            panel?.orderOut(nil)
            isPanelVisible = false
            engine.startPolling(interval: 10)
        } else {
            showPanel()
            engine.startPolling(interval: 3)
        }
    }

    private func showPanel() {
        if panel == nil {
            let contentView = ProcessListView(engine: engine)
            let hostingView = NSHostingView(rootView: contentView)

            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 520),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.contentView = hostingView
            p.isFloatingPanel = true
            p.level = .floating
            p.title = "Process Monitor"
            p.delegate = self
            panel = p
        }

        // Position below the status bar icon
        if let button = statusItem?.button, let buttonWindow = button.window {
            let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let x = buttonRect.midX - 240
            let y = buttonRect.minY - 520
            panel?.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel?.makeKeyAndOrderFront(nil)
        isPanelVisible = true
    }

    func updateIconColor(memoryPercent: Double) {
        let color: NSColor
        if memoryPercent >= 85 {
            color = .systemRed
        } else if memoryPercent >= 70 {
            color = .systemYellow
        } else {
            color = .systemGreen
        }
        if let button = statusItem?.button {
            let config = NSImage.SymbolConfiguration(paletteColors: [color])
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")?
                .withSymbolConfiguration(config)
            button.image = image
        }
    }

    @objc func quit() {
        NSApplication.shared.terminate(nil)
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        isPanelVisible = false
        engine.startPolling(interval: 10)
    }
}
