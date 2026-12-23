-- Probe: run the plugin against a REAL KOReader blitbuffer and print what each
-- blend actually does to paper and ink. This is the harness that caught the
-- "coloured bars instead of coloured words" problem, and it is the only way to
-- check the colour path without a colour device.
--
-- It needs a KOReader build (for ffi/blitbuffer.lua and libblitbuffer), not plain
-- LuaJIT. Run it from the KOReader root, or point KOREADER_HOME at one:
--
--   cd /path/to/koreader
--   DYLD_FALLBACK_LIBRARY_PATH="$PWD/libs" ./luajit /path/to/probe_blitbuffer.lua
--
-- On Linux use LD_LIBRARY_PATH instead of DYLD_FALLBACK_LIBRARY_PATH.

local KR = os.getenv("KOREADER_HOME") or "."
package.path = KR .. "/?.lua;" .. package.path
package.cpath = KR .. "/libs/?.so;" .. KR .. "/libs/?.dylib;" .. package.cpath

local ok_setup, err = pcall(require, "setupkoenv")
if not ok_setup then
    print("could not load KOReader's setupkoenv from '" .. KR .. "': " .. tostring(err))
    print("run this from the KOReader root, or set KOREADER_HOME")
    os.exit(1)
end

local BB = require("ffi/blitbuffer")
print("blitbuffer loaded, C blitter =", tostring(BB.has_cblitbuffer))

local here = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN = here .. "/beeline.koplugin/main.lua"

-- ------------------------------------------------------------------ KOReader stubs
package.loaded["gettext"] = function(s) return s end
package.loaded["logger"] = { warn = function(...) print("   [logger.warn]", ...) end }
package.loaded["dispatcher"] = { registerAction = function() end }
package.loaded["ui/uimanager"] = { setDirty = function() end }
package.loaded["ui/widget/container/widgetcontainer"] = {
    extend = function(self, t) t = t or {}; return setmetatable(t, { __index = self }) end,
}
local ReaderView = { paintTo = function() end, resetLayout = function() end }
package.loaded["apps/reader/modules/readerview"] = ReaderView

G_reader_settings = {
    values = { beeline_enabled = true, beeline_detail = "normal" },
    isTrue = function(self, k) return self.values[k] == true end,
    readSetting = function(self, k, d) local v = self.values[k]; if v == nil then return d end; return v end,
    saveSetting = function(self, k, v) self.values[k] = v end,
}

local BeeLine = dofile(PLUGIN)
local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } }, { __index = BeeLine })
plugin:init()

-- ------------------------------------------------------------------------ page
local W, H = 620, 460
local WIDTHS = { 74, 60, 88, 52, 96, 66, 80, 58, 90, 62, 70, 84 }

local function make_page(type_id, dark, ragged)
    local bb = BB.new(W, H, type_id)
    bb:paintRectRGB32(0, 0, W, H, BB.colorFromString(dark and "#121212" or "#FFFFFF"))
    local ink = BB.colorFromString(dark and "#E8E8E8" or "#101010")
    local y = 30
    for line = 1, 9 do
        local limit = ragged and (170 + ((line * 97) % (W - 240))) or (W - 30)
        local x = 30
        local wi = line
        while x < limit do
            local w = WIDTHS[(wi % #WIDTHS) + 1]
            if x + w > limit then w = limit - x end
            if w > 12 then
                for gy = y, y + 11 do
                    for gx = x, x + w - 1 do
                        if (gx - x) % 7 ~= 6 then bb:paintRectRGB32(gx, gy, 1, 1, ink) end
                    end
                end
            end
            x = x + w + 14
            wi = wi + 1
        end
        y = y + 46
    end
    return bb
end

local function read(bb, x, y)
    local px = bb:getPixel(x, y)
    if bb:isRGB() then return string.format("rgb(%3d,%3d,%3d)", px.r, px.g, px.b) end
    return string.format("grey(%3d)", px.a)
end

-- The raw stored pixel. getPixel() applies the inverse flag, getPixelP() does not
-- -- and neither do the blend ops, which is the point.
local function read_raw(bb, x, y)
    local px, py = bb:getPhysicalCoordinates(x, y)
    local c = bb:getPixelP(px, py)[0]
    if bb:isRGB() then return string.format("rgb(%3d,%3d,%3d)", c.r, c.g, c.b) end
    return string.format("grey(%3d)", c.a)
end

local view = { visible_area = { w = W, h = H }, dimen = { w = W, h = H },
               state = { page = 1, offset = { x = 0, y = 0 } }, view_mode = "page" }

-- --------------------------------------------------------------------- 1. blends
print("\n=== what each primitive does to paper and ink ===")
for _, spec in ipairs({ { "BB8 (e-ink)", BB.TYPE_BB8 }, { "BBRGB32 (phone/macOS)", BB.TYPE_BBRGB32 } }) do
    local name, type_id = spec[1], spec[2]
    local base = make_page(type_id, false, false)
    -- sample ink from a drawn column (strokes are every 7th pixel from x=30)
    local function ink(y) return read(base, 37, y) end
    print(string.format("%s\n   untouched        paper=%s ink=%s", name, read(base, 600, 30), ink(35)))

    local g = make_page(type_id, false, false)
    g:lightenRect(30, 30, 300, 12, 0.45)
    print(string.format("   lightenRect .45  paper=%s ink=%s", read(g, 200, 30), read(g, 44, 35)))

    local c = make_page(type_id, false, false)
    local src = BB.colorFromString(string.format("%02X%02X%02X", 255 - 200, 255 - 40, 255 - 40))
    c:invertRect(30, 30, 300, 12)
    c:multiplyRectRGB(30, 30, 300, 12, src)
    c:invertRect(30, 30, 300, 12)
    print(string.format("   screen(rgb 200,40,40) paper=%s ink=%s", read(c, 200, 30), read(c, 44, 35)))
end

-- ------------------------------------------------------- 2. the plugin end to end
print("\n=== plugin output along one line (y=35) ===")
local cases = {
    { "light / grey",   BB.TYPE_BB8,     false, "grey",   "normal" },
    { "light / colour", BB.TYPE_BBRGB32, false, "colour", "normal" },
    { "light / colour, ragged page", BB.TYPE_BBRGB32, false, "colour", "normal", true },
    { "dark  / colour", BB.TYPE_BBRGB32, true,  "colour", "normal" },
    -- Night mode: the buffer still holds a light page, but the display inverts it.
    { "NIGHT light / colour", BB.TYPE_BBRGB32, false, "colour", "normal", false, true },
    { "NIGHT light / grey",   BB.TYPE_BB8,     false, "grey",   "normal", false, true },
}
for _, c in ipairs(cases) do
    local name, type_id, dark, mode, detail, ragged, night = c[1], c[2], c[3], c[4], c[5], c[6], c[7]
    G_reader_settings.values.beeline_colour = mode
    G_reader_settings.values.beeline_detail = detail
    local bb = make_page(type_id, dark, ragged)
    if night then bb:setInverse(1) end
    view.state.page = view.state.page + 13 -- bust the line-position cache
    local t0 = os.clock()
    ReaderView.paintTo(view, bb, 0, 0)
    local ms = (os.clock() - t0) * 1000

    local samples = {}
    for _, x in ipairs({ 40, 120, 200, 280, 360, 440 }) do
        samples[#samples + 1] = read_raw(bb, x - (x % 7), 35)
    end
    print(string.format("   %-24s %5.1f ms  paper=%s  ink: %s%s",
        name, ms, read_raw(bb, 600, 35), table.concat(samples, " "),
        night and ("   [flag restored: " .. tostring(bb:getInverse()) .. "]") or ""))
end

print("\n(If the light/colour ink samples ramp and the paper sample matches the\n" ..
      " untouched page, the gradient is on the words and not the paper.)")
