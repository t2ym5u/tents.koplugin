local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local Blitbuffer     = require("ffi/blitbuffer")
local Device         = require("device")
local Font           = require("ui/font")
local Geom           = require("ui/geometry")
local GestureRange   = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local RenderText     = require("ui/rendertext")
local UIManager      = require("ui/uimanager")

local gwb      = lrequire("common/grid_widget_base")
local drawLine = gwb.drawLine

local TentsBoard = lrequire("board")

local C_BG    = Blitbuffer.COLOR_WHITE
local C_FG    = Blitbuffer.COLOR_BLACK
local C_GRID  = Blitbuffer.COLOR_GRAY_9
local C_TREE  = Blitbuffer.COLOR_GRAY_7
local C_GRASS = Blitbuffer.COLOR_GRAY_D
local C_WRONG = Blitbuffer.COLOR_GRAY_2
local C_CLUE  = Blitbuffer.COLOR_BLACK

-- Binary-search the largest font size whose rendered bounding box for `sample`
-- fits within (max_w, max_h). A fixed size-to-cell ratio isn't safe here:
-- the font's actual pixel metrics (and any device-side font scaling) can
-- make glyphs taller than assumed, overflowing the reserved clue band and
-- bleeding into whatever is painted below the board widget.
-- Measure with an unbounded width: sizeUtf8Text truncates at its width
-- argument, so passing max_w would make m.x <= max_w always true. Ink
-- height is y_top (above baseline) + y_bottom (below baseline).
local function bsearchFont(font_name, lo, hi, max_w, max_h, sample)
    local best = lo
    while lo <= hi do
        local mid  = math.floor((lo + hi) / 2)
        local face = Font:getFace(font_name, mid)
        local m    = RenderText:sizeUtf8Text(0, math.huge, face, sample, true, false)
        if m.x <= max_w and (m.y_top + m.y_bottom) <= max_h then
            best = mid
            lo   = mid + 1
        else
            hi   = mid - 1
        end
    end
    return best
end

-- ---------------------------------------------------------------------------
-- TentsBoardWidget
-- ---------------------------------------------------------------------------

local TentsBoardWidget = InputContainer:extend{
    board      = nil,
    max_width  = 0,
    max_height = 0,
    cellTapCallback  = nil,
    cellHoldCallback = nil,
}

function TentsBoardWidget:init()
    local board = self.board
    local n     = board.n

    -- Reserve space for clue numbers along edges
    -- cell_size is based on available space minus clue column/row
    local avail_w = self.max_width
    local avail_h = self.max_height
    -- clue area = 1 extra row/col of cells
    local cell = math.floor(math.min(avail_w / (n + 1), avail_h / (n + 1)))
    cell = math.max(cell, 10)
    self.cell  = cell
    self.clue_w = cell
    self.w     = cell * (n + 1)
    self.h     = cell * (n + 1)
    self.dimen = Geom:new{ w = self.w, h = self.h }

    -- Clue digits sit in a cw x cell (or cell x cw) band; measure against the
    -- widest clue that can ever appear (a full row/column of tents = n) so
    -- two-digit clues on larger grids are sized correctly too.
    local pad         = math.max(1, math.floor(cell / 10))
    local num_sample  = string.rep("8", #tostring(n))
    local num_hi      = math.max(10, cell)
    local num_size    = math.max(7, bsearchFont("cfont", 7, num_hi, cell - 4*pad, math.floor(cell * 0.55), num_sample))
    self.num_face     = Font:getFace("cfont", num_size)

    self.paint_rect = nil

    self.ges_events = {
        CellTap  = { GestureRange:new{ ges = "tap",          range = function() return self.paint_rect end } },
        CellHold = { GestureRange:new{ ges = "hold_release", range = function() return self.paint_rect end } },
    }
end

local function centeredText(bb, text, face, cx, cy, color)
    local m = RenderText:sizeUtf8Text(0, math.huge, face, text, true, false)
    local tx = cx - math.floor(m.x / 2)
    local ty = cy + math.floor((m.y_top - m.y_bottom) / 2)
    RenderText:renderUtf8Text(bb, tx, ty, face, text, true, false, color or Blitbuffer.COLOR_BLACK)
end

-- Tree: round dark crown on a black trunk, drawn on a white cell.
local function drawTree(bb, x, y, s)
    local cx     = x + math.floor(s / 2)
    local trunk_w = math.max(2, math.floor(s * 0.14))
    local trunk_top = y + math.floor(s * 0.55)
    local trunk_bot = y + math.floor(s * 0.88)
    bb:paintRect(cx - math.floor(trunk_w / 2), trunk_top, trunk_w, trunk_bot - trunk_top, C_FG)
    local r  = math.floor(s * 0.32)
    local cy = y + math.floor(s * 0.40)
    bb:paintCircle(cx, cy, r, C_FG)
    bb:paintCircle(cx, cy, math.max(1, r - math.max(1, math.floor(s / 25))), C_TREE)
end

-- Tent: black triangle with a white door slit, on a white cell.
local function drawTent(bb, x, y, s, color)
    local cx  = x + math.floor(s / 2)
    local top = y + math.floor(s * 0.18)
    local bot = y + math.floor(s * 0.82)
    local half = math.floor(s * 0.36)
    local h   = bot - top
    for i = 0, h - 1 do
        local hw = math.floor(half * (i + 1) / h)
        bb:paintRect(cx - hw, top + i, 2 * hw + 1, 1, color)
    end
    -- door: a narrow inverted wedge in the lower half
    local dh = math.floor(h * 0.45)
    local dhalf = math.floor(half * 0.30)
    for i = 0, dh - 1 do
        local hw = math.floor(dhalf * (i + 1) / dh)
        bb:paintRect(cx - hw, bot - dh + i, 2 * hw + 1, 1, C_BG)
    end
end

function TentsBoardWidget:_cellOrigin(r, c)
    -- Grid starts at the widget's own origin; the clue band is reserved
    -- to the right/bottom (see paintTo), not top/left.
    local x = self.paint_rect.x + (c - 1) * self.cell
    local y = self.paint_rect.y + (r - 1) * self.cell
    return x, y
end

function TentsBoardWidget:onCellTap(_, ges)
    if not self.paint_rect then return end
    local lx = ges.pos.x - self.paint_rect.x
    local ly = ges.pos.y - self.paint_rect.y
    if lx < 0 or ly < 0 then return end
    local c = math.floor(lx / self.cell) + 1
    local r = math.floor(ly / self.cell) + 1
    local n = self.board.n
    if r >= 1 and r <= n and c >= 1 and c <= n then
        if self.cellTapCallback then self.cellTapCallback(r, c) end
    end
    return true
end

function TentsBoardWidget:onCellHold(_, ges)
    if not self.paint_rect then return end
    local lx = ges.pos.x - self.paint_rect.x
    local ly = ges.pos.y - self.paint_rect.y
    if lx < 0 or ly < 0 then return end
    local c = math.floor(lx / self.cell) + 1
    local r = math.floor(ly / self.cell) + 1
    local n = self.board.n
    if r >= 1 and r <= n and c >= 1 and c <= n then
        if self.cellHoldCallback then self.cellHoldCallback(r, c) end
    end
    return true
end

-- `parent` is the screen: UIManager repaints top-level widgets only, so
-- marking the board itself dirty would refresh the old pixels.
function TentsBoardWidget:refresh(parent)
    UIManager:setDirty(parent or self, function()
        return "ui", self.paint_rect or self.dimen
    end)
end

function TentsBoardWidget:paintTo(bb, x, y)
    self.paint_rect = Geom:new{ x = x, y = y, w = self.w, h = self.h }
    local board = self.board
    local n     = board.n
    local cell  = self.cell
    local cw    = self.clue_w
    -- Display setting: thick grid lines (game_display.lua, loaded by the screen).
    local thin  = require("game_display").lineWidth(1)

    bb:paintRect(x, y, self.w, self.h, C_BG)

    -- Grid cells
    for r = 1, n do
        for c = 1, n do
            local cx, cy = self:_cellOrigin(r, c)
            local mark  = board.marks[r][c]
            local is_tree  = board.trees[r][c]
            local is_wrong = board.wrong_cells and board.wrong_cells[r][c]

            -- Trees and tents are drawn as shapes on white; only grass and
            -- wrong cells get a background tint.
            local bg = C_BG
            if is_wrong and not is_tree then bg = C_WRONG
            elseif mark == TentsBoard.MARK_GRASS then bg = C_GRASS
            end

            local pad = math.max(1, math.floor(cell * 0.05))
            bb:paintRect(cx + pad, cy + pad, cell - 2*pad, cell - 2*pad, bg)

            -- Symbol
            if is_tree then
                drawTree(bb, cx, cy, cell)
            elseif mark == TentsBoard.MARK_TENT then
                drawTent(bb, cx, cy, cell, is_wrong and C_BG or C_FG)
            elseif mark == TentsBoard.MARK_GRASS then
                local dr = math.max(1, math.floor(cell / 14))
                bb:paintCircle(cx + math.floor(cell / 2), cy + math.floor(cell / 2), dr, C_FG)
            end
        end
    end

    -- Grid lines
    local gx = x
    local gy = y
    local gw = cell * n
    local gh = cell * n
    for i = 0, n do
        drawLine(bb, gx + i*cell, gy,      thin, gh, C_GRID)
        drawLine(bb, gx,          gy + i*cell, gw, thin, C_GRID)
    end
    -- Border
    local bw = math.max(2, thin)
    drawLine(bb, gx,          gy,          gw, bw, C_FG)
    drawLine(bb, gx,          gy + gh - bw, gw, bw, C_FG)
    drawLine(bb, gx,          gy,          bw, gh, C_FG)
    drawLine(bb, gx + gw - bw, gy,         bw, gh, C_FG)

    -- Row clues (right side)
    for r = 1, n do
        local cy = y + (r - 1) * cell + math.floor(cell / 2)
        local cx = x + gw + math.floor(cw / 2)
        centeredText(bb, tostring(board.row_clues[r] or 0),
            self.num_face, cx, cy, C_CLUE)
    end

    -- Column clues (bottom)
    for c = 1, n do
        local cx = x + (c - 1) * cell + math.floor(cell / 2)
        local cy = y + gh + math.floor(cw / 2)
        centeredText(bb, tostring(board.col_clues[c] or 0),
            self.num_face, cx, cy, C_CLUE)
    end
end

return TentsBoardWidget
