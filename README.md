<p align="center">
  <img src="assets/logo.svg" width="160" alt="mevscope logo">
</p>

<h1 align="center">mevscope</h1>

<p align="center"><b>English</b> · <a href="README.ru.md">Русский</a></p>

**Mac Entertainment Virtual Scope** — a [gamescope](https://github.com/ValveSoftware/gamescope)-style game upscaler for macOS, without a virtual machine. The game renders at a low resolution on an invisible virtual display, and mevscope shows it on your screen upscaled with FSR, NIS, MetalFX or other filters. It also has a frame-rate limiter, per-game profiles and an overlay with Luau plugins.

> The project used to be called macscope. The settings folder `~/Library/Application Support/macscope` is moved over automatically on first launch, and plugins that use the `macscope` table keep working.

## How it works

1. An invisible virtual display at the game's resolution is created with the private `CGVirtualDisplay` API.
2. The game's windows are moved onto it with the Accessibility API and made fullscreen there.
3. ScreenCaptureKit captures that display straight into GPU textures.
4. The mevscope window on your real screen upscales the picture. Rendering runs on its own thread, once per new game frame.
5. The mouse stays free. When the cursor moves onto the picture, the real cursor is moved to the matching point on the virtual display, so the game gets genuine mouse events. Pushing against the edge of the picture brings it back out. Over the game, mevscope draws the cursor itself, without capture latency.
6. The keyboard goes to the game, because the game stays the active app.
7. An overlay drawn by Luau plugins sits on top, including the built-in HUD.

## Download

Grab `mevscope-<version>-macos-universal.zip` from [Releases](https://github.com/wexelsdev/mevscope/releases) (Apple Silicon and Intel, macOS 14+). The binary is not notarized, so remove the quarantine flag once after unpacking:

```sh
unzip mevscope-*-macos-universal.zip
xattr -d com.apple.quarantine mevscope/mevscope
sudo cp mevscope/mevscope /usr/local/bin/
mevscope --version
```

## Building

Requires macOS 14+ and Xcode or the Command Line Tools.

```sh
git clone https://github.com/wexelsdev/mevscope.git
cd mevscope
swift build -c release
cp .build/release/mevscope /usr/local/bin/   # optional
```

The Luau (`Sources/Luau`) and NVIDIA Image Scaling (`third_party/nis`) sources are vendored in the repository. To update them:

```sh
sh scripts/fetch-luau.sh            # latest Luau release; LUAU_TAG=0.749 pins a version
sh scripts/fetch-nis.sh             # NIS sources
python3 scripts/gen-nis.py          # regenerate Sources/mevscope/NISShader.swift
```

## Permissions

Granted to the app you start mevscope from (Terminal, iTerm, Steam):

- **Screen Recording** — required.
- **Accessibility** — for moving windows, the mouse, gestures, hotkeys and switching Spaces.

Restart that app after granting them.

## Examples

Without `-w/-h` the game resolution is half of the screen's native resolution: 1470×956 on a 16" MacBook Pro, a clean 2x upscale with no black bars. The game is put into macOS fullscreen on the virtual display, without a menu bar or title bar; `--no-game-fullscreen` turns that off.

```sh
# simplest
mevscope -- /Applications/Roblox.app

# HUD and FSR 1, slightly sharper than default
mevscope --hud -F fsr --sharpness 1 -- /Applications/Roblox.app

# NVIDIA Image Scaling at an even 60 FPS
mevscope -F nis --fps 60 -- /Applications/Roblox.app

# game at 1280x720, MetalFX upscale
mevscope -w 1280 -h 720 -F metalfx -- /Applications/SomeGame.app

# pixel art: integer scaling
mevscope -w 640 -h 360 -F pixel -S integer -- /Applications/Celeste.app

# CrossOver / Wine run their own processes, so attach by name
mevscope -w 1600 -h 900 --attach "Hollow Knight"
```

Steam launch options (use the full path to the binary; Steam itself needs the permissions):

```
/usr/local/bin/mevscope -F fsr -- %command%
```

All options: `mevscope --help`.

## Filters

| `-F` | What it is |
|---|---|
| `linear` | bilinear, the default |
| `nearest` | no smoothing |
| `fsr` | AMD FidelityFX Super Resolution 1: EASU (edge-adaptive upscale) + RCAS (sharpening) |
| `nis` | NVIDIA Image Scaling: 6-tap scaler with directional filters and adaptive sharpening. Up to 2x; anything beyond is finished linearly |
| `pixel` | for pixel art: crisp square texels, smoothed only at the edges |
| `metalfx` | Apple MetalFX Spatial |

`--sharpness 0–20` sets the sharpening of `fsr` and `nis`, as in gamescope: 0 is the strongest, the default is 2. Scaling mode: `-S auto|fit|fill|stretch|integer`.

## Frame-rate limit

`--fps 60` (same as `--framerate-limit 60`):

- the virtual display runs at 60 Hz, so games using vsync cap themselves at 60;
- capture takes at most 60 frames per second;
- mevscope shows frames no closer together than 1/60 s, at an even pace.

Any value works, e.g. `--fps 40` on a 120 Hz screen gives an even 40. Use `-r` to set the virtual display's refresh rate separately.

## Per-game profiles

Per-game settings live in `~/Library/Application Support/mevscope/profiles.json5`. An example file is created on first launch.

```json5
{
  default: { hud: false },                                   // every game
  Roblox:  { filter: "nis", sharpness: 2, fps: 60, hud: true },
  "com.example.SomeGame": { width: 1280, height: 720, filter: "pixel", scaler: "integer" },
}
```

- A profile applies when its name matches the `.app` name, the bundle id, the executable's name or the `--attach` value (case-insensitive).
- `default` is applied first, then the game's profile.
- **Command-line options always win over profiles.**
- `--profile <name>` picks a profile by hand; `--no-profile` ignores profiles.
- Keys: `width`, `height`, `refresh`, `fps`, `output_width`, `output_height`, `filter`, `sharpness`, `scaler`, `screen`, `windowed`, `game_fullscreen`, `hud`, `plugins`, `no_plugins`, `gestures`, `disable_low_power`, `vsync`, `present`.

The applied profile is shown in the log (`profile: …`) and in the HUD.

## Window, focus and gestures

By default the mevscope window opens in macOS fullscreen, in its own Space, and the screen switches to it. With `--windowed` it's a normal window you can move and resize. The green window button toggles fullscreen too.

- **Discord and other apps** work as usual: Cmd+Tab, swipes, clicks outside the window.
- **Back to the game**: click the picture (the click goes straight to the game), or Cmd+Tab to mevscope or to the game.
- **System trackpad gestures** (Spaces, Mission Control, App Exposé) work over the game while the mevscope window is fullscreen and on screen. As soon as 3 or more fingers touch the trackpad, the cursor is moved to the real screen, before the system recognizes the swipe. When the fingers lift, the cursor goes back into the game at the same spot. One- and two-finger input (clicks, scrolling, pinch) goes to the game. `--no-gestures` turns the trackpad reading off.
- **Low Power Mode** lowers CPU and GPU clocks, and the game plus capture and upscaling often can't hold 60 fps with it. The HUD shows a `Power  Low Power Mode` row while it is on. `--disable-low-power` turns it off for the session: macOS asks for the administrator password once, and Low Power Mode comes back when mevscope quits, even after a crash.
  - Without turning it off: macOS gives a background app's window (mevscope is in the background, the game is active) a new frame only every other refresh in Low Power Mode, so the output gets stuck at 30 fps. That's why mevscope shows frames through plain Core Animation layer contents (`--present surface`, the default). `--present metal` switches back to Metal drawables. The HUD `Screen` row shows how many frames really reached the screen.
- **Closing the mevscope window** (or Ctrl+Opt+Cmd+Q, Ctrl+C in the terminal, or Quit in the Dock) closes the game too. It is asked to quit first and force-quit after 3 seconds. Games attached with `--attach` are left running.

### Hotkeys

| Keys | Action |
|---|---|
| Ctrl+Opt+Cmd+H | show / hide the HUD |
| Ctrl+Opt+Cmd+Q | quit (and close the game) |
| Ctrl+C in the terminal | quit (and close the game) |

## Overlay and plugins (Luau)

The overlay is drawn by [Luau](https://luau.org) plugins (Roblox's Lua dialect). Plugins live in
`~/Library/Application Support/mevscope/plugins/*.luau`; `--plugins <dir>` sets another folder. They load at start and reload when the file is saved. Each plugin runs in its own Luau VM on a separate thread, about 30 times a second.

A plugin that errors, or takes longer than 16 ms for 5 frames in a row, is switched off until its file changes, and the reason is logged. The first 10 frames get more time, because the first text measurement loads fonts.

The built-in **HUD** is a plugin on the same API: FPS, frame time with a graph, drops, frames shown by mevscope, GPU time, resolutions, filter, FPS limit and profile. Turn it on with `--hud` or Ctrl+Opt+Cmd+H. To change it, put your own `hud.luau` in the plugins folder: it replaces the built-in one. The built-in HUD's source is in `Sources/mevscope/HUDPlugin.swift`.

Example plugin: [`examples/plugins/crosshair.luau`](examples/plugins/crosshair.luau).

### API

Coordinates are in points, with the origin at the top-left of the window. Colors are `0xRRGGBBAA` numbers.

```lua
function on_frame(ctx)
    -- ctx.width, ctx.height  window size in points
    -- ctx.time               seconds
    -- ctx.stats              statistics, see below
end

draw.rect(x, y, w, h, color)
draw.outline(x, y, w, h, color, thickness = 1)
draw.line(x1, y1, x2, y2, color, thickness = 1)
draw.text(x, y, text, size = 13, color = 0xFFFFFFFF, align = 0) --> width
                                         -- align: 0 left, 1 center, 2 right (x is then the center / right edge)
draw.measure(text, size = 13)            --> width, height
draw.polyline({x1, y1, x2, y2, ...}, color, thickness = 1)
draw.graph(x, y, w, h, values, min, max, color, thickness = 1)
mevscope.log(...)                        -- to mevscope's log, prefixed with the plugin name
```

Shapes are drawn before text, so text is always on top. The font is monospaced (Menlo Bold).

### ctx.stats

| Field | Meaning |
|---|---|
| `game_fps`, `frame_time_ms`, `frame_time_max_ms` | the game's frames, from capture timestamps |
| `frame_times` | intervals between frames (ms) that arrived since the previous call, for graphs |
| `dropped` | how many of them were clearly longer than usual (over 1.5× the median) |
| `target_fps` | estimated target frame rate of the game |
| `shown_fps` | frames per second mevscope puts on screen |
| `gpu_ms`, `gpu_max_ms` | GPU time used by mevscope (last 0.5 s) |
| `skipped` | frames mevscope skipped because the GPU was busy |
| `game_width`, `game_height`, `refresh` | the virtual display |
| `output_width`, `output_height` | output size in pixels |
| `filter`, `scaler`, `sharpness`, `title`, `profile` | settings, game name, applied profile |
| `fps_limit` | the `--fps` value (0 when there is no limit) |
| `cursor_inside` | 1 while the cursor is in the game |

## Limitations

- Latency: about one extra frame, from capturing and re-presenting.
- Windowed or borderless mode in the game works best.
- `CGVirtualDisplay` and MultitouchSupport are private APIs: not allowed on the App Store, and a macOS update can break them. If MultitouchSupport breaks, a warning is logged and everything else keeps working.
- MetalFX Temporal isn't possible from outside the game, since it needs motion vectors. Only spatial upscalers are available, as in gamescope.

## Roadmap

- [x] FSR 1 (EASU + RCAS), NIS, `pixel`, `--sharpness`
- [x] Luau overlay plugins, HUD
- [x] Frame-rate limit (`--fps`)
- [x] Per-game profiles (`profiles.json5`)
- [ ] GUI launcher

## Releases (for maintainers)

CI (`.github/workflows/ci.yml`) builds every push and pull request. To publish a release, push a version tag:

```sh
git tag v0.1.0
git push origin v0.1.0
```

`.github/workflows/release.yml` then builds a universal binary, stamps the version into it, zips it with the READMEs, licence and example plugins, and creates a GitHub Release with generated notes and a SHA-256 checksum. Tags with a dash (`v0.2.0-beta.1`) become pre-releases.

Optional Developer ID signing and notarization turn on when these repository secrets exist: `MACOS_CERT_P12` (base64 of the .p12), `MACOS_CERT_PASSWORD`, `MACOS_SIGN_IDENTITY` (e.g. `Developer ID Application: Name (TEAMID)`), `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`. Without them the binary is ad-hoc signed.

## Licence

mevscope is released under the [MIT licence](LICENSE).

### Third-party components

- Luau — MIT, © Roblox Corporation (`Sources/Luau/LICENSE.txt`).
- NVIDIA Image Scaling — MIT, © 2022 NVIDIA CORPORATION & AFFILIATES (notice in `third_party/nis/*.h` and `Sources/mevscope/NISShader.swift`).
- FSR 1 algorithm — MIT, © Advanced Micro Devices.
