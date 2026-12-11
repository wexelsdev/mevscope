import Foundation

/// macOS Low Power Mode lowers CPU/GPU clocks, and a capture + upscale pipeline then often can't
/// keep up with 60 fps. Switching it off needs root (pmset), so `--disable-low-power` asks for the
/// administrator password once: the same privileged script turns Low Power Mode off and starts a
/// small watcher that turns it back on when mevscope exits (even if mevscope crashes).
enum PowerMode {
    static var isLow: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// One pmset setting that is "low" right now: (source flag, key, original value).
    private struct LowSetting { let flag: String; let key: String; let value: String }

    /// Reads `pmset -g custom` (no root needed) and returns every power source whose setting is
    /// low power. Newer Macs use `powermode` (0 auto, 1 low, 2 high), older ones `lowpowermode`.
    private static func lowSettings() -> [LowSetting] {
        guard let out = run("/usr/bin/pmset", ["-g", "custom"]) else { return [] }
        var result: [LowSetting] = []
        var flag: String?
        var values: [String: String] = [:]

        func flush() {
            guard let flag else { return }
            if let v = values["powermode"] {
                if v == "1" { result.append(LowSetting(flag: flag, key: "powermode", value: v)) }
            } else if let v = values["lowpowermode"], v == "1" {
                result.append(LowSetting(flag: flag, key: "lowpowermode", value: v))
            }
        }

        for raw in out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix(":") {
                flush()
                values = [:]
                switch line {
                case "Battery Power:": flag = "-b"
                case "AC Power:":      flag = "-c"
                default:               flag = nil   // UPS etc.
                }
                continue
            }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 2 { values[String(parts[0])] = String(parts[1]) }
        }
        flush()
        return result
    }

    /// Turns Low Power Mode off until this process exits. Shows the macOS password prompt.
    /// Returns false if nothing needed changing, the user cancelled, or pmset failed.
    static func disableWhileRunning() async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: disableBlocking())
            }
        }
    }

    private static func disableBlocking() -> Bool {
        let low = lowSettings()
        guard !low.isEmpty else {
            log("low power: Low Power Mode is on, but pmset shows no low-power setting to change")
            return false
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let off = low.map { "/usr/bin/pmset \($0.flag) \($0.key) 0" }.joined(separator: "; ")
        let restore = low.map { "/usr/bin/pmset \($0.flag) \($0.key) \($0.value)" }.joined(separator: "; ")
        // No quotes inside, so it can sit in an AppleScript string as is.
        let shell = "\(off); (while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 2; done; \(restore)) </dev/null >/dev/null 2>&1 &"
        let script = "do shell script \"\(shell)\" with administrator privileges " +
                     "with prompt \"mevscope wants to turn off Low Power Mode while the game runs. It is turned back on when mevscope quits.\""
        guard run("/usr/bin/osascript", ["-e", script]) != nil else {
            log("low power: not changed (password prompt cancelled or pmset failed)")
            return false
        }
        log("low power: turned off for this session (\(low.map { "\($0.flag) \($0.key)" }.joined(separator: ", "))); it comes back when mevscope exits")
        return true
    }

    /// Runs a tool and returns its stdout, or nil if it failed.
    private static func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
