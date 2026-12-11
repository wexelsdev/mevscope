// swift-tools-version:5.9
import PackageDescription
import Foundation

// Luau (scripting for overlay plugins) is vendored into Sources/Luau by scripts/fetch-luau.sh.
// Every component folder it copied (Common, Ast, Compiler, VM, and whatever else that Luau
// version needs) is picked up here: <component>/include → header path, <component>/src → sources.
let fm = FileManager.default
let luauRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Sources/Luau")
let luauComponents = ((try? fm.contentsOfDirectory(atPath: luauRoot.path)) ?? [])
    .filter { $0 != "include" && $0 != "shim" && !$0.hasPrefix(".") }
    .filter { var dir: ObjCBool = false; return fm.fileExists(atPath: luauRoot.appendingPathComponent($0).path, isDirectory: &dir) && dir.boolValue }
    .sorted()
func luauHas(_ path: String) -> Bool { fm.fileExists(atPath: luauRoot.appendingPathComponent(path).path) }
let luauSources = ["shim"] + luauComponents.map { "\($0)/src" }.filter(luauHas)
var luauSettings: [CXXSetting] = luauComponents.map { "\($0)/include" }.filter(luauHas).map { .headerSearchPath($0) }
if luauHas("VM/src") { luauSettings.append(.headerSearchPath("VM/src")) }
luauSettings.append(.define("LUA_USE_LONGJMP", to: "1"))
// Upstream Luau code; its warnings aren't ours to fix.
luauSettings.append(.unsafeFlags(["-Wno-shorten-64-to-32", "-Wno-conversion"]))
let luauExclude = ["LICENSE.txt", "VERSION"].filter(luauHas)

let package = Package(
    name: "mevscope",
    platforms: [.macOS(.v14)],
    targets: [
        // Objective-C declarations for Apple's private CGVirtualDisplay API (lives in CoreGraphics).
        .target(
            name: "CVirtualDisplay",
            path: "Sources/CVirtualDisplay",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        // Luau VM + compiler (C++), exposed to Swift only through the small C API in include/.
        .target(
            name: "Luau",
            path: "Sources/Luau",
            exclude: luauExclude,
            sources: luauSources,
            publicHeadersPath: "include",
            cxxSettings: luauSettings,
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreText"),
            ]
        ),
        .executableTarget(
            name: "mevscope",
            dependencies: ["CVirtualDisplay", "Luau"],
            path: "Sources/mevscope",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("MetalFX"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
