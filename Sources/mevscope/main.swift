import AppKit

var parsed: Options
do {
    parsed = try Options.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("mevscope: \(error)\n\n\(Options.usage)\n".utf8))
    exit(2)
}

// Settings folder (moved over from the pre-rename name), then per-game profiles.
Options.migrateOldSupportDirectory()
Profiles.ensureExample()
do {
    try parsed.applyProfiles()
    try parsed.validate()
} catch {
    FileHandle.standardError.write(Data("mevscope: \(error)\n".utf8))
    exit(2)
}
if let profile = parsed.appliedProfile { log("profile: \(profile)") }
let options = parsed

// Top-level code runs on the main thread, but the compiler doesn't treat it as main-actor isolated.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)   // a real app: Dock icon, Cmd+Tab, its own fullscreen Space
    if let icon = AppIcon.image { app.applicationIconImage = icon }

    // Minimal menu so Cmd+Q / Cmd+W work when mevscope itself is focused.
    let mainMenu = NSMenu()
    let appItem = NSMenuItem()
    mainMenu.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        .keyEquivalentModifierMask = [.control, .command]
    appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit mevscope", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    app.mainMenu = mainMenu

    let controller = Controller(options: options)
    Task { @MainActor in
        await controller.start()
    }
    withExtendedLifetime(controller) {
        app.run()
    }
}
