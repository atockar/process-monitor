# ProcessMonitor Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Build a single-file SwiftUI menu bar app that monitors system memory/CPU, displays processes, detects orphans, and enables one-click killing.

**Architecture:** Single `ProcessMonitor.swift` file compiled from CLI. Uses `NSStatusItem` for menu bar presence, a floating `NSPanel` for the process list, and `Process` to shell out to `ps` for data. An `ObservableObject` polls at two speeds (10s idle, 3s when panel open) and publishes updates to SwiftUI views.

**Tech Stack:** Swift, SwiftUI, AppKit (NSStatusItem, NSPanel), Foundation (Process, Timer)

**Design doc:** `docs/plans/2026-03-30-process-monitor-design.md`

---

### Task 1: Minimal Menu Bar App

Get a colored circle in the menu bar with no Dock icon and a quit option. This is the skeleton everything else builds on.

**Files:**
- Create: `ProcessMonitor.swift`

**Step 1: Write the skeleton app**

Write `ProcessMonitor.swift` with:

```swift
import SwiftUI
import AppKit

// MARK: - Configuration

let devToolNames: Set<String> = [
    "node", "npm", "npx", "vitest", "jest", "esbuild",
    "tsc", "typescript", "python", "python3", "ruby", "cargo", "go"
]

let systemCriticalProcesses: Set<String> = [
    "kernel_task", "WindowServer", "loginwindow", "Finder",
    "Dock", "SystemUIServer", "launchd"
]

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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide from Dock
        NSApplication.shared.setActivationPolicy(.accessory)

        // Create menu bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")
            image?.isTemplate = false
            button.image = image
            button.contentTintColor = .systemGreen
        }

        // Right-click menu
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quit Process Monitor", action: #selector(quit), keyEquivalent: "q"))
        statusItem?.menu = menu
    }

    @objc func quit() {
        NSApplication.shared.terminate(nil)
    }
}
```

**Step 2: Compile and run**

Run:
```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor && ./ProcessMonitor
```

Expected: A green circle appears in the menu bar. Right-clicking it shows "Quit Process Monitor". No Dock icon visible.

**Step 3: Commit**

```bash
git add ProcessMonitor.swift
git commit -m "feat: minimal menu bar app with green status icon and quit menu"
```

---

### Task 2: Process Data Model and Parsing

Build the data layer that shells out to `ps`, parses output, and produces structured process data.

**Files:**
- Modify: `ProcessMonitor.swift`

**Step 1: Add the data model and parser**

Add above the App Entry Point section:

```swift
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
        // Strip path: /Applications/Slack.app/Contents/MacOS/Slack → Slack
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
        refresh() // Immediate first fetch
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let processes = self.parseProcesses()
            let totalMemGB = Double(self.totalMemoryBytes) / 1_073_741_824
            let usedMemGB = processes.reduce(0) { $0 + $1.residentMB } / 1024
            let memPercent = (usedMemGB / totalMemGB) * 100
            let totalCPU = processes.reduce(0) { $0 + $1.cpuPercent }
            let orphanCount = processes.filter { $0.isOrphan }.count

            let stats = SystemStats(
                totalMemoryGB: totalMemGB,
                usedMemoryGB: usedMemGB,
                memoryPercent: memPercent,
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
            task.waitUntilExit()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return [] }

        let lines = output.components(separatedBy: "\n").dropFirst() // Skip header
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

        // Resolve parent names and orphan status
        processes = processes.map { proc in
            var p = proc
            p.parentName = pidToName[proc.ppid] ?? (proc.ppid == 1 ? "launchd" : "unknown")
            p.isOrphan = proc.ppid == 1 && devToolNames.contains(proc.displayName.lowercased())
            return p
        }

        return processes
    }
}
```

**Step 2: Wire up polling in AppDelegate**

Update `AppDelegate` to create a `ProcessMonitorEngine` and start polling:

```swift
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    let engine = ProcessMonitorEngine()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")
            image?.isTemplate = false
            button.image = image
            button.contentTintColor = .systemGreen
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quit Process Monitor", action: #selector(quit), keyEquivalent: "q"))
        statusItem?.menu = menu

        // Start background polling
        engine.startPolling(interval: 10)
    }

    @objc func quit() {
        NSApplication.shared.terminate(nil)
    }
}
```

**Step 3: Compile and verify**

Run:
```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor && ./ProcessMonitor
```

Expected: Same green dot in menu bar. No visible change yet, but process parsing runs in background without crashes.

**Step 4: Commit**

```bash
git add ProcessMonitor.swift
git commit -m "feat: add process data model, ps parsing, and polling engine"
```

---

### Task 3: Dynamic Menu Bar Icon Color

Make the menu bar icon change color based on memory pressure.

**Files:**
- Modify: `ProcessMonitor.swift`

**Step 1: Add color update logic**

Add a method to `AppDelegate` and an observation of the engine's stats:

```swift
// In AppDelegate, add a Combine import at the top of the file:
import Combine

// Add a cancellable set to AppDelegate:
private var cancellables = Set<AnyCancellable>()

// In applicationDidFinishLaunching, after engine.startPolling(interval: 10), add:
engine.$stats
    .compactMap { $0 }
    .receive(on: DispatchQueue.main)
    .sink { [weak self] stats in
        self?.updateIconColor(memoryPercent: stats.memoryPercent)
    }
    .store(in: &cancellables)
```

Add the color method to `AppDelegate`:

```swift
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
        let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")
        image?.isTemplate = false
        button.image = image
        button.contentTintColor = color
    }
}
```

**Step 2: Compile and verify**

Run:
```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor && ./ProcessMonitor
```

Expected: The menu bar dot now reflects actual memory usage color (likely green or yellow on a normal system).

**Step 3: Commit**

```bash
git add ProcessMonitor.swift
git commit -m "feat: dynamic menu bar icon color based on memory pressure"
```

---

### Task 4: Floating Panel with Process List

Replace the right-click menu with a click-to-toggle floating panel showing the process list.

**Files:**
- Modify: `ProcessMonitor.swift`

**Step 1: Create the panel and process list view**

Add the SwiftUI views:

```swift
// MARK: - Process List View

struct ProcessListView: View {
    @ObservedObject var engine: ProcessMonitorEngine
    @State private var sortBy: SortField = .memory
    @State private var showAll = false

    enum SortField {
        case name, memory, cpu
    }

    var sortedProcesses: [ProcessInfo] {
        guard let stats = engine.stats else { return [] }
        let sorted: [ProcessInfo]
        switch sortBy {
        case .name: sorted = stats.processes.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
        case .memory: sorted = stats.processes.sorted { $0.residentMB > $1.residentMB }
        case .cpu: sorted = stats.processes.sorted { $0.cpuPercent > $1.cpuPercent }
        }
        return showAll ? sorted : Array(sorted.prefix(30))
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
                        Button("Kill \(stats.orphanCount) orphans") {
                            killOrphans(stats.processes.filter { $0.isOrphan })
                        }
                        .foregroundColor(.orange)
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
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/kill")
        task.arguments = forceful ? ["-9", String(pid)] : [String(pid)]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak engine] in
            engine?.refresh()
        }
    }
}

// MARK: - Process Row

struct ProcessRow: View {
    let process: ProcessInfo
    let onKill: () -> Void
    @State private var pendingKill = false
    @State private var killTimer: Timer?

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
                Image(systemName: pendingKill ? "xmark.circle.fill" : "xmark.circle")
                    .foregroundColor(pendingKill ? .red : .secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 40)
            .help(pendingKill ? "Force Kill" : "Kill")
        }
        .font(.system(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func handleKill() {
        if pendingKill {
            // Force kill
            killTimer?.invalidate()
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/kill")
            task.arguments = ["-9", String(process.id)]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try? task.run()
            pendingKill = false
        } else {
            onKill()
            pendingKill = true
            // After 3 seconds, check if still alive — if row still exists, it means process survived
            killTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in
                // Button stays red for force kill; resets if process disappears on next refresh
            }
        }
    }
}
```

**Step 2: Replace the right-click menu with panel toggle**

Rework `AppDelegate` to toggle a panel on click instead of showing a menu:

```swift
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
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")
            image?.isTemplate = false
            button.image = image
            button.contentTintColor = .systemGreen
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
        let event = NSApp.currentEvent!

        // Right-click: show quit menu
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(NSMenuItem(title: "Quit Process Monitor", action: #selector(quit), keyEquivalent: "q"))
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil // Reset so left-click works again
            return
        }

        // Left-click: toggle panel
        if isPanelVisible {
            panel?.orderOut(nil)
            isPanelVisible = false
            engine.startPolling(interval: 10) // Slow polling
        } else {
            showPanel()
            engine.startPolling(interval: 3) // Fast polling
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
            let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Process Monitor")
            image?.isTemplate = false
            button.image = image
            button.contentTintColor = color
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
```

**Step 3: Compile and verify**

Run:
```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor && ./ProcessMonitor
```

Expected: Left-click opens a floating panel with system stats header, sortable process list, parent names, orphan badges, and kill buttons. Right-click shows quit menu. Panel close returns to slow polling.

**Step 4: Commit**

```bash
git add ProcessMonitor.swift
git commit -m "feat: floating panel with process list, kill buttons, orphan detection, and two-speed polling"
```

---

### Task 5: Polish and Final Testing

Test all interactions end-to-end and fix any issues.

**Step 1: Test the full flow**

Run:
```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor && ./ProcessMonitor
```

Verify each feature:
1. Menu bar icon appears with correct color (green/yellow/red based on actual memory)
2. Left-click opens panel, shows process list sorted by memory
3. Column headers are clickable and re-sort
4. Parent process names show in grey beneath each process
5. Any orphaned dev tool processes show orange "orphan" badge
6. Kill button sends SIGTERM, turns red for force kill after 3s
7. System-critical processes trigger confirmation dialog
8. "Kill N orphans" button appears when orphans exist
9. "Show all" toggle works
10. Right-click shows "Quit Process Monitor"
11. Closing panel returns to 10s polling (verify icon still updates)
12. Refresh button works

**Step 2: Fix any issues found**

Address compilation errors or UI issues. Common things to watch for:
- `Process` name collision with Foundation.Process vs our ProcessInfo
- Panel positioning edge cases
- Column alignment issues

**Step 3: Final commit**

```bash
git add ProcessMonitor.swift
git commit -m "fix: polish and bug fixes from end-to-end testing"
```

---

## Summary

| Task | What it delivers |
|------|-----------------|
| 1 | Menu bar icon, no Dock, quit menu |
| 2 | Process data model, ps parsing, polling engine |
| 3 | Dynamic icon color from memory pressure |
| 4 | Floating panel with full process list, kill, orphan detection, two-speed polling |
| 5 | End-to-end testing and polish |
