import Foundation

enum Filter: String, CaseIterable {
    case linear, nearest, fsr, nis, pixel, metalfx
}

enum ScaleMode: String, CaseIterable {
    case auto, fit, fill, stretch, integer
}

struct MevscopeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[mevscope] \(message)\n".utf8))
}

/// How finished frames reach the screen.
enum PresentMode: String, CaseIterable {
    case metal      // CAMetalLayer drawables
    case surface    // own IOSurfaces as CALayer contents (default: not held back in Low Power Mode)
}

struct Options {
    var gameWidth: Int?      // nil: half of the output screen's native pixels (clean 2x upscale)
    var gameHeight: Int?
    var gameFullscreen = true
    var refresh: Double?     // nil: the output screen's refresh rate (or --fps)
    var fps: Double?         // frame-rate limit: virtual display refresh + evenly paced output
    var outWidth: Int?
    var outHeight: Int?
    var filter: Filter = .linear
    var sharpness = 2        // gamescope scale: 0 sharpest … 20 softest (FSR / NIS)
    var scaler: ScaleMode = .auto
    var screenIndex: Int?
    var attach: String?
    var verbose = false
    var windowed = false
    var hud = false
    var disableLowPower = false  // turn macOS Low Power Mode off while running (asks for the password)
    var present: PresentMode = .surface
    var vsync = true          // false: present without waiting for the screen refresh (may tear)
    var gestures = true      // false: don't read the trackpad (no system-gesture hand-off)
    var noPlugins = false
    var pluginDirectory: URL = Options.supportDirectory.appendingPathComponent("plugins", isDirectory: true)
    var profileName: String?   // --profile: use this profile regardless of the game's name
    var noProfile = false
    var command: [String] = []

    /// Settings that came from the command line (profiles never override these).
    private(set) var explicit = Set<String>()
    /// Name of the profile that was applied, for the log/HUD.
    var appliedProfile: String?

    static let supportDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/mevscope", isDirectory: true)

    /// Before the rename the folder was …/macscope; move it once so plugins and profiles carry over.
    static func migrateOldSupportDirectory() {
        let fm = FileManager.default
        let old = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/macscope")
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: supportDirectory.path) else { return }
        do {
            try fm.moveItem(at: old, to: supportDirectory)
            log("moved settings from \(old.path) to \(supportDirectory.path)")
        } catch {
            log("could not move \(old.path): \(error.localizedDescription)")
        }
    }

    static let usage = """
    usage: mevscope [options] -- <command or .app> [args...]
           mevscope [options] --attach <name>

    mevscope — Mac Entertainment Virtual Scope: runs a game on a virtual display and shows it
    upscaled, gamescope-style.

    Game (virtual display):
      -w, --nested-width  <px>     default: half of the screen's native width (2x upscale)
      -h, --nested-height <px>     default: half of the screen's native height
      -r, --nested-refresh <hz>    default: the screen's refresh rate (or --fps)
          --fps <n>                frame-rate limit: the game's display runs at n Hz and
                                   frames are shown at an even pace (alias: --framerate-limit)
          --no-game-fullscreen     don't put the game window into macOS fullscreen
                                   on the virtual display (menu bar/title bar stay visible)

    Output:
      -W, --output-width  <px>     render size on the real screen (default: native)
      -H, --output-height <px>
      -F, --filter  linear|nearest|fsr|nis|pixel|metalfx   default linear
                    fsr   = AMD FSR 1 (EASU upscale + RCAS sharpening)
                    nis   = NVIDIA Image Scaling
                    pixel = sharp bilinear for pixel art (crisp texels, smooth edges)
          --sharpness <0-20>       FSR/NIS sharpening, 0 = max, default 2 (alias: --fsr-sharpness)
      -S, --scaler  auto|fit|fill|stretch|integer   default auto (= fit)
          --screen <index>         real screen to draw on (default: main)
          --windowed               a normal resizable window (default: macOS fullscreen, own Space)
          --disable-low-power      turn macOS Low Power Mode off while mevscope runs (asks for the
                                   administrator password; it is turned back on when mevscope quits)
          --present surface|metal  how frames reach the screen (default surface; metal drawables
                                   are held to 30 fps by Low Power Mode)
          --version                print the version
          --no-vsync               show frames without waiting for the screen refresh (lower latency,
                                   may tear)
          --no-gestures            don't read the trackpad: system swipes over the game then act on
                                   the hidden virtual display

    Overlay:
          --hud                    show the performance HUD at start (toggle: Ctrl+Opt+Cmd+H)
          --plugins <dir>          Luau overlay plugins folder
                                   (default: ~/Library/Application Support/mevscope/plugins)
          --no-plugins             don't load plugins from the folder (the built-in HUD still works)

    Profiles (~/Library/Application Support/mevscope/profiles.json5):
          --profile <name>         use this profile instead of matching by the game's name
          --no-profile             ignore profiles
                                   Command-line options always win over profile settings.

    Target:
          --attach <name>          also grab windows of a running app whose name
                                   or bundle id contains <name> (useful for Wine/CrossOver)
      -v, --verbose                print stats and gesture/plugin details
          --help

    The mouse stays free: over the mevscope window it drives the game, outside it works as usual.

    Hotkeys (need Accessibility permission):
      Ctrl+Opt+Cmd+H   show / hide the HUD
      Ctrl+Opt+Cmd+Q   quit
    """

    // MARK: settings shared by the command line and profiles

    /// Setting keys (also the keys used in profiles.json5).
    static let settingKeys = ["width", "height", "refresh", "fps", "output_width", "output_height",
                              "filter", "sharpness", "scaler", "screen", "windowed", "game_fullscreen",
                              "hud", "plugins", "no_plugins", "gestures", "disable_low_power", "vsync", "present"]

    /// Sets one setting from a command-line string or a profile value (string, number or bool).
    mutating func set(_ key: String, _ value: Any, from source: String) throws {
        // A JSON true/false is an NSNumber too (and 0/1 bridge to Bool), so check the real CF type.
        let isBoolean = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        let number = isBoolean ? nil : value as? NSNumber

        func int(min: Int = 1) throws -> Int {
            if let n = number, n.doubleValue == n.doubleValue.rounded(), n.intValue >= min {
                return n.intValue
            }
            if let s = value as? String, let n = Int(s), n >= min { return n }
            throw MevscopeError("\(source): \(key) must be a whole number ≥ \(min), got \(value)")
        }
        func double(_ range: ClosedRange<Double>) throws -> Double {
            if let n = number, range.contains(n.doubleValue) { return n.doubleValue }
            if let s = value as? String, let n = Double(s), range.contains(n) { return n }
            throw MevscopeError("\(source): \(key) must be a number in \(range.lowerBound)…\(range.upperBound), got \(value)")
        }
        func bool() throws -> Bool {
            if isBoolean, let b = value as? NSNumber { return b.boolValue }
            if let s = value as? String, let b = ["true": true, "yes": true, "1": true,
                                                  "false": false, "no": false, "0": false][s.lowercased()] { return b }
            throw MevscopeError("\(source): \(key) must be true or false, got \(value)")
        }
        func string() throws -> String {
            if let s = value as? String { return s }
            throw MevscopeError("\(source): \(key) must be a string, got \(value)")
        }

        switch key {
        case "width": gameWidth = try int()
        case "height": gameHeight = try int()
        case "refresh": refresh = try double(1...500)
        case "fps": fps = try double(1...500)
        case "output_width": outWidth = try int()
        case "output_height": outHeight = try int()
        case "filter":
            let v = try string()
            guard let f = Filter(rawValue: v.lowercased()) else {
                throw MevscopeError("\(source): unknown filter \(v); use \(Filter.allCases.map(\.rawValue).joined(separator: "|"))")
            }
            filter = f
        case "sharpness":
            let n = try int(min: 0)
            guard n <= 20 else { throw MevscopeError("\(source): sharpness must be 0-20, got \(n)") }
            sharpness = n
        case "scaler":
            let v = try string()
            guard let s = ScaleMode(rawValue: v.lowercased()) else {
                throw MevscopeError("\(source): unknown scaler \(v); use \(ScaleMode.allCases.map(\.rawValue).joined(separator: "|"))")
            }
            scaler = s
        case "screen": screenIndex = try int(min: 0)
        case "windowed": windowed = try bool()
        case "game_fullscreen": gameFullscreen = try bool()
        case "hud": hud = try bool()
        case "plugins":
            pluginDirectory = URL(fileURLWithPath: (try string() as NSString).expandingTildeInPath, isDirectory: true)
        case "no_plugins": noPlugins = try bool()
        case "gestures": gestures = try bool()
        case "vsync": vsync = try bool()
        case "present":
            let v = try string()
            guard let m = PresentMode(rawValue: v.lowercased()) else {
                throw MevscopeError("\(source): unknown present mode \(v); use metal|surface")
            }
            present = m
        case "disable_low_power": disableLowPower = try bool()
        default:
            throw MevscopeError("\(source): unknown setting \"\(key)\" (known: \(Options.settingKeys.joined(separator: ", ")))")
        }
    }

    static func parse(_ args: [String]) throws -> Options {
        var o = Options()
        var i = 0

        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else { throw MevscopeError("missing value for \(flag)") }
            return args[i]
        }
        func setting(_ key: String, _ v: Any) throws {
            try o.set(key, v, from: "command line")
            o.explicit.insert(key)
        }

        while i < args.count {
            let a = args[i]
            switch a {
            case "--":
                o.command = Array(args[(i + 1)...])
                i = args.count
                continue
            case "-w", "--nested-width": try setting("width", try value(a))
            case "-h", "--nested-height": try setting("height", try value(a))
            case "-r", "--nested-refresh": try setting("refresh", try value(a))
            case "--fps", "--framerate-limit": try setting("fps", try value(a))
            case "-W", "--output-width": try setting("output_width", try value(a))
            case "-H", "--output-height": try setting("output_height", try value(a))
            case "-F", "--filter": try setting("filter", try value(a))
            case "--sharpness", "--fsr-sharpness": try setting("sharpness", try value(a))
            case "-S", "--scaler": try setting("scaler", try value(a))
            case "--screen": try setting("screen", try value(a))
            case "--windowed": try setting("windowed", true)
            case "--hud": try setting("hud", true)
            case "--no-plugins": try setting("no_plugins", true)
            case "--no-gestures": try setting("gestures", false)
            case "--no-vsync": try setting("vsync", false)
            case "--present": try setting("present", try value(a))
            case "--disable-low-power": try setting("disable_low_power", true)
            case "--plugins": try setting("plugins", try value(a))
            case "--no-game-fullscreen": try setting("game_fullscreen", false)
            case "--profile": o.profileName = try value(a)
            case "--no-profile": o.noProfile = true
            case "--attach": o.attach = try value(a)
            case "-v", "--verbose": o.verbose = true
            case "--help":
                print(usage)
                exit(0)
            case "--version":
                print("mevscope \(mevscopeVersion)")
                exit(0)
            default:
                throw MevscopeError("unknown option \(a)")
            }
            i += 1
        }

        if o.command.isEmpty && (o.attach ?? "").isEmpty {
            throw MevscopeError("nothing to run: pass a command after -- or use --attach")
        }
        return o
    }

    /// Checks that only make sense once profiles have been applied.
    func validate() throws {
        if (gameWidth == nil) != (gameHeight == nil) {
            throw MevscopeError("width and height (-w/-h) must be given together")
        }
        if (outWidth == nil) != (outHeight == nil) {
            throw MevscopeError("output width and height (-W/-H) must be given together")
        }
    }

    // MARK: profiles

    /// Applies "default" and then the game's own profile, skipping settings given on the command line.
    mutating func applyProfiles() throws {
        guard !noProfile else { return }
        let profiles = try Profiles.load()
        guard !profiles.isEmpty else { return }

        var chosen: String?
        if let forced = profileName {
            guard let key = profiles.keys.first(where: { $0.lowercased() == forced.lowercased() }) else {
                throw MevscopeError("no profile named \"\(forced)\" in \(Profiles.file.path)")
            }
            chosen = key
        } else {
            let names = Set(targetNames().map { $0.lowercased() })
            chosen = profiles.keys.first { $0.lowercased() != "default" && names.contains($0.lowercased()) }
        }

        var applied: [String] = []
        for name in [profiles.keys.first { $0.lowercased() == "default" }, chosen].compactMap({ $0 }) {
            guard let settings = profiles[name] else { continue }
            for (key, value) in settings.sorted(by: { $0.key < $1.key }) where !explicit.contains(key) {
                try set(key, value, from: "profile \"\(name)\"")
            }
            applied.append(name)
        }
        if !applied.isEmpty { appliedProfile = applied.joined(separator: " + ") }
    }

    /// Names a profile can match: the .app's name and bundle id, the executable's name, --attach.
    func targetNames() -> [String] {
        var names: [String] = []
        if let first = command.first {
            var path = (first as NSString).expandingTildeInPath
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            let url = URL(fileURLWithPath: path)
            names.append(url.deletingPathExtension().lastPathComponent)
            if path.hasSuffix(".app"), let bundle = Bundle(url: url) {
                if let id = bundle.bundleIdentifier { names.append(id) }
                for key in ["CFBundleDisplayName", "CFBundleName"] {
                    if let n = bundle.object(forInfoDictionaryKey: key) as? String { names.append(n) }
                }
            }
            // A binary inside an app bundle (e.g. Steam's %command%): also try the bundle's name.
            if let range = path.range(of: ".app/") {
                let appPath = String(path[..<range.lowerBound]) + ".app"
                let appURL = URL(fileURLWithPath: appPath)
                names.append(appURL.deletingPathExtension().lastPathComponent)
                if let id = Bundle(url: appURL)?.bundleIdentifier { names.append(id) }
            }
        }
        if let attach { names.append(attach) }
        return names
    }
}

/// ~/Library/Application Support/mevscope/profiles.json5
enum Profiles {
    static var file: URL { Options.supportDirectory.appendingPathComponent("profiles.json5") }

    static let example = """
    // mevscope game profiles.
    //
    // A profile applies when its name matches the game: the .app's name ("Roblox"), its bundle id
    // ("com.roblox.RobloxPlayer"), the executable's name, or the --attach name (any case).
    // "default" applies to every game first. Command-line options always win over profiles.
    //
    // Settings: width, height, refresh, fps, output_width, output_height, filter, sharpness,
    //           scaler, screen, windowed, game_fullscreen, hud, plugins, no_plugins, gestures,
    //           disable_low_power, vsync, present
    //
    // The format is JSON5: comments, unquoted keys and trailing commas are fine.
    {
      // default: { hud: false },
      // Roblox: { filter: "fsr", sharpness: 1, fps: 60, hud: true },
    }

    """

    /// Creates the example file on first run.
    static func ensureExample() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) else { return }
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? example.write(to: file, atomically: true, encoding: .utf8)
    }

    static func load() throws -> [String: [String: Any]] {
        guard let data = FileManager.default.contents(atPath: file.path) else { return [:] }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
        } catch {
            throw MevscopeError("can't read \(file.path): \(error.localizedDescription)")
        }
        guard let root = object as? [String: Any] else {
            throw MevscopeError("\(file.path): expected { profile: { setting: value, … }, … }")
        }
        var out: [String: [String: Any]] = [:]
        for (name, value) in root {
            guard let settings = value as? [String: Any] else {
                throw MevscopeError("\(file.path): profile \"\(name)\" must be an object { … }")
            }
            out[name] = settings
        }
        return out
    }
}
