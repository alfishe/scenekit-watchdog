import AppKit
import ServiceManagement

// ─── Constants ────────────────────────────────────────────────────────────────

private let kTargetProcessName = "SceneKitQLThumbnailExtension"
private let kTargetProcessPath = "/System/Library/Frameworks/SceneKit.framework/PlugIns/SceneKitQLThumbnailExtension.appex/Contents/MacOS/SceneKitQLThumbnailExtension"
private let kMemoryThresholdBytes: UInt64 = 1_073_741_824  // 1 GB
private let kPollingIntervalSeconds: TimeInterval = 2.0
private let kLaunchAgentLabel = "com.watchdog.scenekit"

// ─── ProcessInfo Model ───────────────────────────────────────────────────────

struct WatchedProcess {
    let pid: pid_t
    let memoryBytes: UInt64
    let name: String
}

// ─── Process Monitor ─────────────────────────────────────────────────────────

final class ProcessMonitor {
    
    /// Total number of kills performed since launch
    private(set) var totalKills: Int = 0
    
    /// Last kill timestamp
    private(set) var lastKillDate: Date? = nil
    
    /// Find all instances of the target process and return memory info
    func findTargetProcesses() -> [WatchedProcess] {
        var results: [WatchedProcess] = []
        
        let bufferSize = proc_listallpids(nil, 0)
        guard bufferSize > 0 else { return results }
        
        var pids = [pid_t](repeating: 0, count: Int(bufferSize))
        let actualSize = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count))
        guard actualSize > 0 else { return results }
        
        let pidCount = Int(actualSize)
        
        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }
            
            // Get process path
            var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard pathLength > 0 else { continue }
            
            let path = String(cString: pathBuffer)
            guard path == kTargetProcessPath else { continue }
            
            // Get memory info via rusage_info
            var rusage = rusage_info_v2()
            let result = withUnsafeMutablePointer(to: &rusage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, rusagePtr)
                }
            }
            
            var memBytes: UInt64 = 0
            if result == 0 {
                memBytes = rusage.ri_phys_footprint
            } else {
                // Fallback: try proc_taskinfo
                var taskInfo = proc_taskinfo()
                let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.size)
                let ret = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskInfoSize)
                if ret == taskInfoSize {
                    memBytes = taskInfo.pti_resident_size
                }
            }
            
            results.append(WatchedProcess(pid: pid, memoryBytes: memBytes, name: kTargetProcessName))
        }
        
        return results
    }
    
    /// Kill a process by PID. Returns true on success.
    @discardableResult
    func killProcess(_ pid: pid_t) -> Bool {
        let result = kill(pid, SIGKILL)
        if result == 0 {
            totalKills += 1
            lastKillDate = Date()
            return true
        }
        return false
    }
}

// ─── Launch Agent Manager ────────────────────────────────────────────────────

final class LaunchAgentManager {
    
    private var launchAgentURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/LaunchAgents/\(kLaunchAgentLabel).plist")
    }
    
    /// The path to the currently running executable.
    /// If running from a .app bundle, returns the executable inside the bundle.
    private var executablePath: String {
        let rawPath = ProcessInfo.processInfo.arguments[0]
        // Resolve symlinks to get the canonical path
        return (rawPath as NSString).resolvingSymlinksInPath
    }
    
    /// The .app bundle path if running from one, nil otherwise
    private var appBundlePath: String? {
        let path = executablePath
        // Pattern: /path/to/App.app/Contents/MacOS/Binary
        if let range = path.range(of: ".app/Contents/MacOS/") {
            return String(path[path.startIndex..<range.upperBound])
                .replacingOccurrences(of: "/Contents/MacOS/", with: "")
        }
        return nil
    }
    
    /// Check if the launch agent is currently installed
    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }
    
    /// Install the launch agent plist and load it
    func install() -> Bool {
        // If running from .app bundle, use `open` to launch; otherwise use direct executable
        let programArgs: [String]
        if let bundlePath = appBundlePath {
            programArgs = ["/usr/bin/open", "-a", bundlePath]
        } else {
            programArgs = [executablePath]
        }
        
        let plist: [String: Any] = [
            "Label": kLaunchAgentLabel,
            "ProgramArguments": programArgs,
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],  // Restart only on crash, not on clean quit
            "StandardOutPath": "/tmp/scenekit-watchdog.log",
            "StandardErrorPath": "/tmp/scenekit-watchdog.err"
        ]
        
        // Ensure LaunchAgents directory exists
        let dir = launchAgentURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        
        // Write plist
        let data: Data
        do {
            data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        } catch {
            NSLog("[SceneKitWatchdog] Failed to serialize plist: %@", error.localizedDescription)
            return false
        }
        
        do {
            try data.write(to: launchAgentURL)
        } catch {
            NSLog("[SceneKitWatchdog] Failed to write plist: %@", error.localizedDescription)
            return false
        }
        
        // Load via launchctl
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["load", launchAgentURL.path]
        try? task.run()
        task.waitUntilExit()
        
        NSLog("[SceneKitWatchdog] Launch agent installed: %@", launchAgentURL.path)
        return true
    }
    
    /// Unload and remove the launch agent
    func uninstall() -> Bool {
        // Unload via launchctl (ignore errors if not loaded)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["unload", launchAgentURL.path]
        try? task.run()
        task.waitUntilExit()
        
        // Remove plist file
        do {
            try FileManager.default.removeItem(at: launchAgentURL)
        } catch {
            NSLog("[SceneKitWatchdog] Failed to remove plist: %@", error.localizedDescription)
            return false
        }
        
        NSLog("[SceneKitWatchdog] Launch agent uninstalled")
        return true
    }
}

// ─── Formatting Helpers ──────────────────────────────────────────────────────

func formatBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    return formatter.string(fromByteCount: Int64(bytes))
}

func formatDate(_ date: Date?) -> String {
    guard let date = date else { return "Never" }
    let formatter = DateFormatter()
    formatter.dateStyle = .none
    formatter.timeStyle = .medium
    return formatter.string(from: date)
}

// ─── Status Bar App ──────────────────────────────────────────────────────────

final class StatusBarController: NSObject {
    
    private var statusItem: NSStatusItem!
    private let monitor = ProcessMonitor()
    private let launchAgent = LaunchAgentManager()
    private var timer: Timer?
    private var lastStatus: String = "Idle"
    
    // Menu items we'll update dynamically
    private var statusMenuItem: NSMenuItem!
    private var processInfoMenuItem: NSMenuItem!
    private var memoryMenuItem: NSMenuItem!
    private var killCountMenuItem: NSMenuItem!
    private var lastKillMenuItem: NSMenuItem!
    private var separatorBeforeKill: NSMenuItem!
    private var killNowMenuItem: NSMenuItem!
    private var launchAtLoginMenuItem: NSMenuItem!
    
    func start() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem.button {
            button.image = createMenuBarIcon()
            button.image?.isTemplate = true
            button.toolTip = "SceneKit Watchdog"
        }
        
        buildMenu()
        startPolling()
    }
    
    // MARK: - Menu Construction
    
    private func buildMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        
        // ── Title ──
        let titleItem = NSMenuItem(title: "SceneKit Watchdog", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        titleItem.attributedTitle = NSAttributedString(
            string: "🐕 SceneKit Watchdog",
            attributes: [
                .font: NSFont.boldSystemFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor
            ]
        )
        menu.addItem(titleItem)
        menu.addItem(NSMenuItem.separator())
        
        // ── Process Status ──
        statusMenuItem = NSMenuItem(title: "Status: Monitoring", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        
        processInfoMenuItem = NSMenuItem(title: "Process: Not found", action: nil, keyEquivalent: "")
        processInfoMenuItem.isEnabled = false
        menu.addItem(processInfoMenuItem)
        
        memoryMenuItem = NSMenuItem(title: "Memory: —", action: nil, keyEquivalent: "")
        memoryMenuItem.isEnabled = false
        menu.addItem(memoryMenuItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // ── Kill Stats ──
        let statsHeader = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statsHeader.isEnabled = false
        statsHeader.attributedTitle = NSAttributedString(
            string: "Session Statistics",
            attributes: [
                .font: NSFont.boldSystemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        menu.addItem(statsHeader)
        
        killCountMenuItem = NSMenuItem(title: "Times Killed: 0", action: nil, keyEquivalent: "")
        killCountMenuItem.isEnabled = false
        menu.addItem(killCountMenuItem)
        
        lastKillMenuItem = NSMenuItem(title: "Last Kill: Never", action: nil, keyEquivalent: "")
        lastKillMenuItem.isEnabled = false
        menu.addItem(lastKillMenuItem)
        
        // ── Kill Now (conditional) ──
        separatorBeforeKill = NSMenuItem.separator()
        menu.addItem(separatorBeforeKill)
        
        killNowMenuItem = NSMenuItem(title: "⚡ Kill Now", action: #selector(killNowClicked), keyEquivalent: "k")
        killNowMenuItem.target = self
        killNowMenuItem.isHidden = true
        menu.addItem(killNowMenuItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // ── Settings ──
        let thresholdItem = NSMenuItem(title: "Threshold: \(formatBytes(kMemoryThresholdBytes))", action: nil, keyEquivalent: "")
        thresholdItem.isEnabled = false
        menu.addItem(thresholdItem)
        
        let intervalItem = NSMenuItem(title: "Poll Interval: \(Int(kPollingIntervalSeconds))s", action: nil, keyEquivalent: "")
        intervalItem.isEnabled = false
        menu.addItem(intervalItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // ── Launch at Login ──
        launchAtLoginMenuItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginMenuItem.target = self
        launchAtLoginMenuItem.state = launchAgent.isInstalled ? .on : .off
        menu.addItem(launchAtLoginMenuItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // ── Quit ──
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitClicked), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        statusItem.menu = menu
    }
    
    // MARK: - Polling
    
    private func startPolling() {
        pollProcesses()
        
        timer = Timer.scheduledTimer(withTimeInterval: kPollingIntervalSeconds, repeats: true) { [weak self] _ in
            self?.pollProcesses()
        }
        RunLoop.current.add(timer!, forMode: .common)
    }
    
    private func pollProcesses() {
        let processes = monitor.findTargetProcesses()
        
        if processes.isEmpty {
            lastStatus = "Not Running"
            updateMenuItems(processes: processes, totalMemory: 0)
            updateIcon(state: .inactive)
        } else {
            let totalMemory = processes.reduce(0 as UInt64) { $0 + $1.memoryBytes }
            
            // Check if any process exceeds the threshold
            var killed = false
            for proc in processes {
                if proc.memoryBytes > kMemoryThresholdBytes {
                    NSLog("[SceneKitWatchdog] Killing PID %d — memory %@ exceeds threshold %@",
                          proc.pid, formatBytes(proc.memoryBytes), formatBytes(kMemoryThresholdBytes))
                    monitor.killProcess(proc.pid)
                    killed = true
                }
            }
            
            if killed {
                lastStatus = "Killed (exceeded \(formatBytes(kMemoryThresholdBytes)))"
                updateIcon(state: .killed)
                
                // Re-scan after kill
                let updatedProcesses = monitor.findTargetProcesses()
                let updatedMemory = updatedProcesses.reduce(0 as UInt64) { $0 + $1.memoryBytes }
                updateMenuItems(processes: updatedProcesses, totalMemory: updatedMemory)
            } else {
                lastStatus = "Running (within limits)"
                updateMenuItems(processes: processes, totalMemory: totalMemory)
                
                let maxMem = processes.max(by: { $0.memoryBytes < $1.memoryBytes })?.memoryBytes ?? 0
                if maxMem > (kMemoryThresholdBytes * 3 / 4) {
                    updateIcon(state: .warning)
                } else {
                    updateIcon(state: .active)
                }
            }
        }
    }
    
    // MARK: - UI Updates
    
    private enum IconState {
        case inactive   // Process not found
        case active     // Process running, memory OK
        case warning    // Process running, memory >75%
        case killed     // Just killed
    }
    
    private func updateIcon(state: IconState) {
        guard let button = statusItem.button else { return }
        
        switch state {
        case .inactive:
            button.image = createMenuBarIcon()
            button.image?.isTemplate = true
            button.contentTintColor = nil
            
        case .active:
            button.image = createMenuBarIcon()
            button.image?.isTemplate = false
            button.contentTintColor = .systemGreen
            
        case .warning:
            button.image = createMenuBarIcon()
            button.image?.isTemplate = false
            button.contentTintColor = .systemOrange
            
        case .killed:
            button.image = createMenuBarIcon()
            button.image?.isTemplate = false
            button.contentTintColor = .systemRed
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self = self else { return }
                self.statusItem.button?.image = self.createMenuBarIcon()
                self.statusItem.button?.image?.isTemplate = true
                self.statusItem.button?.contentTintColor = nil
            }
        }
    }
    
    private func updateMenuItems(processes: [WatchedProcess], totalMemory: UInt64) {
        // Status line with emoji indicator
        if processes.isEmpty {
            statusMenuItem.title = "● Process: Not Running"
        } else {
            let maxMem = processes.max(by: { $0.memoryBytes < $1.memoryBytes })?.memoryBytes ?? 0
            if maxMem > (kMemoryThresholdBytes * 3 / 4) {
                statusMenuItem.title = "● Process: Active ⚠️ High Memory"
            } else {
                statusMenuItem.title = "● Process: Active ✓"
            }
        }
        
        if processes.isEmpty {
            processInfoMenuItem.title = "   PID: —"
            memoryMenuItem.title = "   Memory: —"
            killNowMenuItem.isHidden = true
            separatorBeforeKill.isHidden = true
        } else {
            let pids = processes.map { String($0.pid) }.joined(separator: ", ")
            let count = processes.count
            if count == 1 {
                processInfoMenuItem.title = "   PID: \(pids)"
            } else {
                processInfoMenuItem.title = "   PIDs: \(pids) (\(count) instances)"
            }
            memoryMenuItem.title = "   Memory: \(formatBytes(totalMemory)) / \(formatBytes(kMemoryThresholdBytes))"
            killNowMenuItem.isHidden = false
            separatorBeforeKill.isHidden = false
        }
        
        killCountMenuItem.title = "Times Killed: \(monitor.totalKills)"
        lastKillMenuItem.title = "Last Kill: \(formatDate(monitor.lastKillDate))"
    }
    
    // MARK: - Menu Bar Icon
    
    private func createMenuBarIcon() -> NSImage {
        if let sfImage = NSImage(systemSymbolName: "shield.lefthalf.filled",
                                 accessibilityDescription: "SceneKit Watchdog") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            if let configured = sfImage.withSymbolConfiguration(config) {
                return configured
            }
            return sfImage
        }
        return createFallbackShieldIcon()
    }
    
    private func createFallbackShieldIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let color = NSColor.labelColor
            color.setStroke()
            color.setFill()
            
            let shield = NSBezierPath()
            let cx = rect.midX
            let top: CGFloat = 16.0
            let bot: CGFloat = 2.0
            let mid: CGFloat = 6.0
            let w: CGFloat = 7.0
            
            shield.move(to: NSPoint(x: cx, y: top))
            shield.line(to: NSPoint(x: cx - w, y: top - 3))
            shield.line(to: NSPoint(x: cx - w, y: mid))
            shield.curve(to: NSPoint(x: cx, y: bot),
                         controlPoint1: NSPoint(x: cx - w, y: mid - 2),
                         controlPoint2: NSPoint(x: cx - 2, y: bot))
            shield.curve(to: NSPoint(x: cx + w, y: mid),
                         controlPoint1: NSPoint(x: cx + 2, y: bot),
                         controlPoint2: NSPoint(x: cx + w, y: mid - 2))
            shield.line(to: NSPoint(x: cx + w, y: top - 3))
            shield.close()
            
            shield.lineWidth = 1.5
            shield.stroke()
            
            let dotRadius: CGFloat = 2.0
            let dotCenter = NSPoint(x: cx, y: (top + bot) / 2 + 1)
            let dotRect = NSRect(x: dotCenter.x - dotRadius,
                                 y: dotCenter.y - dotRadius,
                                 width: dotRadius * 2,
                                 height: dotRadius * 2)
            NSBezierPath(ovalIn: dotRect).fill()
            
            return true
        }
        image.isTemplate = true
        return image
    }
    
    // MARK: - Actions
    
    @objc private func killNowClicked() {
        let processes = monitor.findTargetProcesses()
        for proc in processes {
            NSLog("[SceneKitWatchdog] Manual kill: PID %d (%@)", proc.pid, formatBytes(proc.memoryBytes))
            monitor.killProcess(proc.pid)
        }
        updateIcon(state: .killed)
        let updated = monitor.findTargetProcesses()
        let mem = updated.reduce(0 as UInt64) { $0 + $1.memoryBytes }
        updateMenuItems(processes: updated, totalMemory: mem)
    }
    
    @objc private func toggleLaunchAtLogin() {
        if launchAgent.isInstalled {
            if launchAgent.uninstall() {
                launchAtLoginMenuItem.state = .off
            }
        } else {
            if launchAgent.install() {
                launchAtLoginMenuItem.state = .on
            }
        }
    }
    
    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }
}

// MARK: - NSMenuDelegate

extension StatusBarController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        pollProcesses()
        // Refresh launch-at-login state
        launchAtLoginMenuItem.state = launchAgent.isInstalled ? .on : .off
    }
}

// ─── App Delegate ────────────────────────────────────────────────────────────

final class AppDelegate: NSObject, NSApplicationDelegate {
    
    let controller = StatusBarController()
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
    }
}

// ─── Entry Point ─────────────────────────────────────────────────────────────

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // No dock icon

let delegate = AppDelegate()
app.delegate = delegate

app.run()
