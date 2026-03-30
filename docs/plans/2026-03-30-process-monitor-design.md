# Process Monitor — Menu Bar App Design

## Problem

When the Mac is under memory/CPU pressure, the system is too slow to comfortably open Activity Monitor or a terminal. A lightweight, always-visible menu bar app lets you identify and kill problem processes instantly.

## Overview

A single-file SwiftUI menu bar app (`ProcessMonitor.swift`) that shows a color-coded system pressure indicator and provides a one-click process kill interface. CLI-compiled, no Xcode required.

## Menu Bar Icon

- SF Symbol `circle.fill` in the menu bar, colored by memory pressure:
  - **Green:** < 70% memory usage
  - **Yellow:** 70–85%
  - **Red:** > 85%
- No Dock icon (`NSApplication.setActivationPolicy(.accessory)`)
- Right-click context menu with "Quit Process Monitor"

## Polling Strategy

Two-speed polling to minimise resource usage:

- **Panel closed:** every 10 seconds (icon color updates only)
- **Panel open:** every 3 seconds (full process list refresh)

## Data Collection

- Run `ps aux -m -o pid,ppid,%cpu,%mem,rss,comm` and parse output
- Total physical RAM from `sysctl hw.memsize`
- Overall CPU from summing per-process CPU %
- All parsing on a background thread

## Process List Panel

Floating panel (~400x500px, resizable), anchored below the menu bar icon.

### Header
- System summary: "Memory: 14.2 / 16.0 GB (89%)" and "CPU: 73%"
- Manual "Refresh" button
- "Kill N orphans" button (when orphaned processes detected)

### Process Table

Columns:
- **Process name** (truncated, tooltip for full path)
- **PID** (small, greyed)
- **Memory** (MB/GB, default sort descending)
- **CPU %**
- **Kill button** (X icon, right side)

Additional row details:
- Small grey label showing parent process name
- Orange "orphan" badge for detected orphaned processes

Clicking column headers re-sorts. Top 30 processes shown by default, "Show all" toggle at bottom.

## Kill Mechanics

1. Tap X → sends `SIGTERM` (`kill <pid>`)
2. If process alive after 3 seconds → button becomes red "Force Kill" → sends `SIGKILL` (`kill -9 <pid>`)
3. Process list refreshes immediately after kill

### System-Critical Process Protection

Confirmation dialog required for: `kernel_task`, `WindowServer`, `loginwindow`, `Finder`, `Dock`, `SystemUIServer`, `launchd`.

## Orphan Detection

A process is flagged as an orphan if:
- Parent PID is `1` (launchd)
- Process name matches known dev tool list

### Known Dev Tool Names

`node`, `npm`, `npx`, `vitest`, `jest`, `esbuild`, `tsc`, `typescript`, `python`, `python3`, `ruby`, `cargo`, `go`

Configurable — stored as an array at the top of the file.

### Bulk Kill

"Kill N orphans" button in header kills all flagged orphans with a confirmation dialog listing them.

## Parent Process Display

- Each process row shows "parent: <name>" in small grey text
- Parent name resolved by looking up PPID in the process list

## File Structure

Single file: `ProcessMonitor.swift` (~600-900 lines)

### Key Components

- `ProcessMonitorApp` — entry point, sets up `NSStatusItem`
- `StatusBarController` — icon color, click handling, panel display
- `ProcessListView` — main SwiftUI panel view
- `ProcessData` — model for parsed process data
- `ProcessMonitor` — polling engine, runs `ps`, parses, publishes via `@Published`

### Build & Run

```bash
swiftc -framework Cocoa -framework SwiftUI ProcessMonitor.swift -o ProcessMonitor
./ProcessMonitor
```

## Reference

Inspired by Simon Willison's approach: https://simonwillison.net/2026/Mar/27/vibe-coding-swiftui/
