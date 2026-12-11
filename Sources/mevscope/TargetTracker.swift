import AppKit
import Darwin

/// Launches the game and keeps track of every process that belongs to it
/// (the launched process, its descendants, and --attach matches).
@MainActor
final class TargetTracker {
    private let attachQuery: String?
    private var process: Process?
    private var rootPid: pid_t?
    private var known = Set<pid_t>()
    private(set) var everHadTarget = false
    // Apps like Roblox relaunch themselves via LaunchServices (new pid, not a child),
    // so a launched .app is also tracked by bundle id and bundle location.
    private var bundleID: String?
    private var bundlePath: String?

    init(attach: String?) {
        let q = attach?.trimmingCharacters(in: .whitespaces).lowercased()
        attachQuery = (q?.isEmpty ?? true) ? nil : q
    }

    func launch(_ command: [String]) async throws {
        guard let first = command.first else { return }
        var path = (first as NSString).expandingTildeInPath
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false

        if path.hasSuffix(".app"), FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            bundleID = Bundle(url: url)?.bundleIdentifier
            bundlePath = url.standardizedFileURL.path
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = Array(command.dropFirst())
            config.activates = true
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            rootPid = app.processIdentifier
            log("launched \(app.localizedName ?? path) (pid \(app.processIdentifier))")
        } else {
            let p = Process()
            if first.contains("/") {
                p.executableURL = url
                p.arguments = Array(command.dropFirst())
            } else {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                p.arguments = command
            }
            try p.run()
            process = p
            rootPid = p.processIdentifier
            log("launched \(first) (pid \(p.processIdentifier))")
        }
        if let rootPid { known.insert(rootPid) }
    }

    /// All live processes that belong to the target right now.
    func currentPids() -> Set<pid_t> {
        var result = Set<pid_t>()
        var frontier = Array(known)
        if let rootPid { frontier.append(rootPid) }
        var seen = Set<pid_t>()

        while let pid = frontier.popLast() {
            guard seen.insert(pid).inserted else { continue }
            if isAlive(pid) { result.insert(pid) }
            frontier.append(contentsOf: children(of: pid))
        }

        if bundleID != nil || bundlePath != nil {
            let me = getpid()
            for app in NSWorkspace.shared.runningApplications where app.processIdentifier != me && !app.isTerminated {
                let sameID = bundleID != nil && app.bundleIdentifier == bundleID
                let appPath = app.bundleURL?.standardizedFileURL.path
                let samePath = bundlePath != nil && appPath != nil && appPath!.hasPrefix(bundlePath!)
                if sameID || samePath {
                    result.insert(app.processIdentifier)
                }
            }
        }

        if let q = attachQuery {
            let me = getpid()
            for app in NSWorkspace.shared.runningApplications where app.processIdentifier != me {
                let names = [app.localizedName, app.bundleIdentifier, app.executableURL?.lastPathComponent]
                if names.contains(where: { $0?.lowercased().contains(q) == true }) {
                    result.insert(app.processIdentifier)
                }
            }
            if let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String: Any]] {
                for info in infos {
                    guard let owner = (info[kCGWindowOwnerName as String] as? String)?.lowercased(),
                          owner.contains(q),
                          let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                          pid != me else { continue }
                    result.insert(pid)
                }
            }
        }

        known = result
        if !result.isEmpty { everHadTarget = true }
        return result
    }

    /// True if mevscope started the game itself (not just --attach).
    var launchedGame: Bool { rootPid != nil }

    /// Ask every game process to quit; force-kill whatever is still alive after `grace` seconds.
    func terminateAll(grace: Double = 3) async {
        let pids = currentPids().subtracting([getpid()])
        guard !pids.isEmpty else { return }
        sendTerminate(to: pids)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if pids.allSatisfy({ !isAlive($0) }) { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        for pid in pids where isAlive(pid) {
            if let app = NSRunningApplication(processIdentifier: pid) {
                app.forceTerminate()
            } else {
                kill(pid, SIGKILL)
            }
            log("force-killed pid \(pid)")
        }
    }

    /// Synchronous version for app termination (no waiting).
    func terminateAllNow() {
        sendTerminate(to: currentPids().subtracting([getpid()]))
    }

    private func sendTerminate(to pids: Set<pid_t>) {
        for pid in pids {
            if let app = NSRunningApplication(processIdentifier: pid), app.terminate() {
                continue
            }
            kill(pid, SIGTERM)
        }
    }

    func owns(pid: pid_t) -> Bool {
        known.contains(pid)
    }

    func activate(pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    func activateAny() {
        for pid in known {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                app.activate()
                return
            }
        }
    }

    // MARK: process helpers

    private func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func children(of pid: pid_t) -> [pid_t] {
        let type = UInt32(PROC_PPID_ONLY)
        let bytes = proc_listpids(type, UInt32(pid), nil, 0)
        guard bytes > 0 else { return [] }
        var buffer = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 32)
        let filled = buffer.withUnsafeMutableBytes {
            proc_listpids(type, UInt32(pid), $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        return buffer.prefix(Int(filled) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }
}
