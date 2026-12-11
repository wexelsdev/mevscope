-- Example mevscope overlay plugin: a crosshair in the middle of the screen
-- plus a small clock. Copy to ~/Library/Application Support/mevscope/plugins/
-- It is reloaded automatically when you save it.

local COLOR = 0x00FF88E0
local GAP, LEN, THICK = 4, 9, 2

function on_frame(ctx)
    local cx, cy = ctx.width / 2, ctx.height / 2

    -- hide while the mouse is outside the game picture
    if ctx.stats.cursor_inside == 0 then return end

    draw.line(cx - GAP - LEN, cy, cx - GAP, cy, COLOR, THICK)
    draw.line(cx + GAP, cy, cx + GAP + LEN, cy, COLOR, THICK)
    draw.line(cx, cy - GAP - LEN, cx, cy - GAP, COLOR, THICK)
    draw.line(cx, cy + GAP, cx, cy + GAP + LEN, COLOR, THICK)

    local clock = os.date("%H:%M")
    local w, h = draw.measure(clock, 12)
    draw.rect(16, 16, w + 12, h + 8, 0x00000099)
    draw.text(22, 20, clock, 12, 0xFFFFFFFF)
end
