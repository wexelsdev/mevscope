// The built-in HUD, written against the same plugin API as user plugins.
// To customize it, save this as ~/Library/Application Support/mevscope/plugins/hud.luau
// (a file with that name replaces the built-in one, and is reloaded when you edit it).
let builtinHUDSource = #"""
--!strict
-- mevscope HUD: a Metal-HUD-style panel in the top-right corner.

local HISTORY = 120          -- frame times kept for the graph
local history: {number} = {}
local drops = 0
local smoothFps = 0
local rows: {{any}} = {}
local rowsAt = -1

local BG     = 0x000000B4
local LINE   = 0xFFFFFF22
local TEXT   = 0xFFFFFFFF
local DIM    = 0xA8A8A8FF
local GOOD   = 0x4CD964FF
local WARN   = 0xFFCC00FF
local BAD    = 0xFF453AFF
local GRAPH  = 0x64D2FFFF

local SIZE = 12
local LINE_H = 16
local PAD = 10
local WIDTH = 270
local GRAPH_H = 56

local function fmt(n: number?, digits: number): string
    if n == nil then return "-" end
    return string.format("%." .. digits .. "f", n)
end

local function fpsColor(fps: number, target: number): number
    if target <= 0 then return TEXT end
    if fps >= target * 0.95 then return GOOD end
    if fps >= target * 0.7 then return WARN end
    return BAD
end

function on_frame(ctx)
    local s = ctx.stats

    for _, ms in ipairs(s.frame_times or {}) do
        table.insert(history, ms)
        if #history > HISTORY then table.remove(history, 1) end
    end
    drops += (s.dropped or 0)

    local fps = s.game_fps or 0
    smoothFps = if smoothFps == 0 then fps else smoothFps * 0.8 + fps * 0.2
    local target = s.target_fps or 60
    local targetMs = 1000 / math.max(target, 1)

    -- Numbers are refreshed 4 times a second (like Metal HUD): readable, and far less text to
    -- re-render than every frame. The graph still updates every frame.
    if ctx.time - rowsAt >= 0.25 or #rows == 0 then
        rowsAt = ctx.time
        rows = {
            { "FPS",      fmt(smoothFps, 1) .. (if (s.fps_limit or 0) > 0 then "  limit " .. fmt(s.fps_limit, 0) else ""),
                          fpsColor(smoothFps, target) },
            { "Frame",    fmt(s.frame_time_ms, 2) .. " ms   max " .. fmt(s.frame_time_max_ms, 1), TEXT },
            { "Shown",    fmt(s.shown_fps, 1) .. " fps", TEXT },
            { "Screen",   fmt(s.screen_fps or 0, 1) .. " fps   wait " .. fmt(s.drawable_wait_ms or 0, 1) .. " ms", TEXT },
            { "GPU",      fmt(s.gpu_ms, 2) .. " ms   max " .. fmt(s.gpu_max_ms, 2), TEXT },
            { "Drops",    tostring(drops), if drops > 0 then WARN else TEXT },
            { "Game",     string.format("%dx%d @ %d Hz", s.game_width or 0, s.game_height or 0, s.refresh or 0), DIM },
            { "Output",   string.format("%dx%d", s.output_width or 0, s.output_height or 0), DIM },
            { "Filter",   (s.filter or "?") .. (if s.filter == "fsr" or s.filter == "nis" then "  sharp " .. tostring(s.sharpness) else ""), DIM },
        }

        if s.profile and s.profile ~= "" then
            table.insert(rows, { "Profile", s.profile, DIM })
        end
        if (s.low_power or 0) > 0 then
            table.insert(rows, { "Power", "Low Power Mode", WARN })
        end
    end

    local h = PAD * 2 + 18 + #rows * LINE_H + 8 + GRAPH_H
    local x = ctx.width - WIDTH - 16
    local y = 16

    draw.rect(x, y, WIDTH, h, BG)
    draw.outline(x, y, WIDTH, h, LINE, 1)

    local cy = y + PAD
    draw.text(x + PAD, cy, s.title or "game", SIZE + 1, TEXT)
    draw.text(x + WIDTH - PAD, cy + 1, "mevscope", SIZE - 1, DIM, 2)
    cy += 18

    for _, r in ipairs(rows) do
        draw.text(x + PAD, cy, r[1], SIZE, DIM)
        draw.text(x + PAD + 64, cy, r[2], SIZE, r[3])
        cy += LINE_H
    end

    -- frame-time graph: 0 … 3x target, with guide lines at 1x and 2x the target frame time
    cy += 8
    local gx, gw = x + PAD, WIDTH - PAD * 2
    local top = targetMs * 3
    draw.rect(gx, cy, gw, GRAPH_H, 0xFFFFFF10)
    for _, k in ipairs({ 1, 2 }) do
        local ly = cy + GRAPH_H - GRAPH_H * (targetMs * k / top)
        draw.line(gx, ly, gx + gw, ly, LINE, 1)
    end
    draw.text(gx + gw - 2, cy + GRAPH_H - GRAPH_H * (targetMs / top) - 13, fmt(targetMs, 1) .. " ms", SIZE - 3, DIM, 2)
    if #history >= 2 then
        draw.graph(gx, cy, gw, GRAPH_H, history, 0, top, GRAPH, 1.5)
    end
end
"""#
