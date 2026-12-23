-- Offline test of the BeeLine plugin's detection + painting logic, using a mock
-- KOReader environment and a synthetic framebuffer.
--   luajit test_logic.lua        (from inside koreader/)

local here = (arg and arg[0] or ""):match("^(.*)[/\\][^/\\]*$") or "."
local PLUGIN = here .. "/beeline.koplugin/main.lua"

-- ---------------------------------------------------------------- mock KOReader
local calls = { lighten = {}, darken = {} }

local function stub(name, value) package.loaded[name] = value end

stub("gettext", function(s) return s end)
stub("logger", { warn = function(...) print("   [logger.warn] " .. table.concat({...}, " ")) end, err = function() end, dbg = function() end })
stub("dispatcher", { registerAction = function() end })
stub("ui/uimanager", { setDirty = function() end })
stub("ui/widget/container/widgetcontainer", {
    extend = function(self, t) t = t or {}; return setmetatable(t, { __index = self }) end,
})

-- Stand-in for ffi/blitbuffer. Only colorFromString matters here: it must behave
-- like the real one, returning something the buffer can blend with, and we keep
-- the hex so the tests can assert which colour each strip used.
local BB_COLOR_CONSTRUCTED = 0
stub("ffi/blitbuffer", {
    colorFromString = function(hex)
        if type(hex) ~= "string" or #hex ~= 6 then return nil end
        BB_COLOR_CONSTRUCTED = BB_COLOR_CONSTRUCTED + 1
        local r = tonumber(hex:sub(1, 2), 16)
        local g = tonumber(hex:sub(3, 4), 16)
        local b = tonumber(hex:sub(5, 6), 16)
        if not (r and g and b) then return nil end
        return { r = r, g = g, b = b, hex = hex }
    end,
})

local ReaderView = {
    paintTo = function(self) self.painted = (self.painted or 0) + 1 end,
    resetLayout = function(self) end,
}
stub("apps/reader/modules/readerview", ReaderView)

G_reader_settings = {
    values = { beeline_enabled = true },
    isTrue = function(self, k) return self.values[k] == true end,
    readSetting = function(self, k, d) local v = self.values[k]; if v == nil then return d end; return v end,
    saveSetting = function(self, k, v) self.values[k] = v end,
}

-- ------------------------------------------------------------------ fake buffer
local W, H = 600, 800

-- Every rect op in call order, so the tests can check the exact sequence a strip
-- produces (the screen blend is three ops, for instance).
local ops = {}

local function new_bb(pixels, opts)
    opts = opts or {}
    local bb = { w = W, h = H, inverse = 0, rgb = opts.rgb or false }
    function bb:getWidth() return W end
    function bb:getHeight() return H end
    function bb:isRGB() return self.rgb end
    function bb:getInverse() return self.inverse end
    function bb:setInverse(v) self.inverse = v end
    function bb:getPixel(x, y)
        x, y = math.floor(x), math.floor(y)
        local v = 255
        if not (x < 0 or y < 0 or x >= W or y >= H) then v = pixels[y][x] end
        -- Faithful to BlitBuffer:getPixel(), which applies the inverse flag (it
        -- returns the *displayed* colour). The blend ops do not, which is the
        -- whole reason detection and painting have to agree on the flag.
        if self.inverse == 1 then v = 255 - v end
        -- A real pixel is a colour struct: Color8 exposes `.a`, and every type
        -- (including the RGB ones a phone uses) exposes `getColor8()`.
        return {
            a = v,
            getColor8 = function() return { a = v } end,
        }
    end
    function bb:lightenRect(x, y, w, h, by)
        calls.lighten[#calls.lighten + 1] = { x = x, y = y, w = w, h = h, by = by }
        ops[#ops + 1] = { op = "lighten", x = x, y = y, by = by }
    end
    function bb:darkenRect(x, y, w, h, by)
        calls.darken[#calls.darken + 1] = { x = x, y = y, w = w, h = h, by = by }
        ops[#ops + 1] = { op = "darken", x = x, y = y, by = by }
    end
    function bb:invertRect(x, y, w, h)
        ops[#ops + 1] = { op = "invert", x = x, y = y }
    end
    function bb:multiplyRectRGB(x, y, w, h, color)
        ops[#ops + 1] = { op = "multiply", x = x, y = y, hex = color and color.hex }
    end
    return bb
end

local function blank(bg)
    local p = {}
    for y = 0, H - 1 do
        p[y] = {}
        for x = 0, W - 1 do p[y][x] = bg end
    end
    return p
end

-- a page of `count` text lines (thin strokes) starting at y = 60
local function text_page(count, ink)
    local p = blank(255)
    for i = 0, count - 1 do
        local top = 60 + i * 70
        for y = top, top + 17 do
            for x = 60, 540, (ink or 3) do p[y][x] = 0 end
        end
    end
    return p
end

-- -------------------------------------------------------------------- test setup
local BeeLine = dofile(PLUGIN)
assert(BeeLine, "plugin did not return a table")

local ui = { menu = { registerToMainMenu = function() end } }
local plugin = setmetatable({ ui = ui }, { __index = BeeLine })
plugin:init()

assert(ReaderView._beeline_installed, "hook was not installed")
assert(ReaderView.paintTo ~= nil)

local view = {
    visible_area = { w = W, h = H },
    dimen = { w = W, h = H },
    state = { page = 1, offset = { x = 0, y = 0 } },
    view_mode = "page",
}

local function run(pixels, v)
    calls.lighten, calls.darken, ops = {}, {}, {}
    local bb = new_bb(pixels)
    ReaderView.paintTo(v or view, bb, 0, 0)
    return bb
end

local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
        print(string.format("PASS  %s%s", name, detail and ("   " .. detail) or ""))
    else
        failed = failed + 1
        print(string.format("*** FAIL ***  %s%s", name, detail and ("   " .. detail) or ""))
    end
end

-- ---------------------------------------------------------------- 1. text page
local bb = run(text_page(10))
check("text page: gradient painted", #calls.lighten > 0, string.format("%d lightenRect calls", #calls.lighten))
check("text page: darkenRect not used on a light page", #calls.darken == 0)

-- group calls by band (y) and check the ramp is monotonic inside each band
local by_band, order = {}, {}
for _, c in ipairs(calls.lighten) do
    if not by_band[c.y] then by_band[c.y] = {}; order[#order + 1] = c.y end
    local band = by_band[c.y]
    band[#band + 1] = c
end
check("text page: 10 lines detected", #order == 10, string.format("%d bands", #order))

table.sort(order)
local monotonic, max_steps = true, 0
for _, y in ipairs(order) do
    local band = by_band[y]
    for i = 2, #band do
        if band[i].by < band[i - 1].by then monotonic = false end
    end
    if #band > max_steps then max_steps = #band end
end
check("gradient increases left to right on every line", monotonic)
check("grey: the fade is sliced finely enough to look continuous",
    max_steps >= 40, string.format("%d slices on the widest line", max_steps))

local tiled = true
for _, y in ipairs(order) do
    local band = by_band[y]
    for i = 2, #band do
        if band[i].x ~= band[i - 1].x + band[i - 1].w then tiled = false end
    end
end
check("slices tile the line with no gaps", tiled)

-- cycles: consecutive lines should fade by different amounts
local peaks = {}
for _, y in ipairs(order) do
    local band = by_band[y]
    peaks[#peaks + 1] = band[#band].by
end
check("line peak fades cycle (3 shades)", peaks[1] > peaks[2] and peaks[2] > peaks[3],
    string.format("%.3f / %.3f / %.3f", peaks[1], peaks[2], peaks[3]))

-- the bands must actually sit on the text lines
local first_y = order[1]
check("first band lands on the first text line", first_y >= 60 - 3 and first_y <= 62, "y=" .. first_y)

-- ------------------------------------------------------- 2. inverted / dark page
local dark = blank(0)
for i = 0, 9 do
    local top = 60 + i * 70
    for y = top, top + 17 do
        for x = 60, 540, 3 do dark[y][x] = 255 end
    end
end
calls.lighten, calls.darken = {}, {}
local bb2 = new_bb(dark)
ReaderView.paintTo(view, bb2, 0, 0)
check("dark page: darkenRect used instead of lightenRect", #calls.darken > 0 and #calls.lighten == 0,
    string.format("lighten=%d darken=%d", #calls.lighten, #calls.darken))

-- ------------------------------------------------------------ 3. picture page
local picture = blank(200)
for y = 20, H - 20 do
    for x = 20, W - 20 do picture[y][x] = (y * 7 + x * 3) % 256 end
end
calls.lighten, calls.darken = {}, {}
ReaderView.paintTo(view, new_bb(picture), 0, 0)
check("photo/graphic page: left alone", #calls.lighten + #calls.darken == 0,
    string.format("%d calls", #calls.lighten + #calls.darken))

-- --------------------------------------------------------- 4. one huge dark slab
local slab = blank(255)
for y = 100, 700 do
    for x = 40, 560 do slab[y][x] = 0 end
end
calls.lighten, calls.darken = {}, {}
ReaderView.paintTo(view, new_bb(slab), 0, 0)
check("solid image block: not treated as text", #calls.lighten == 0, string.format("%d calls", #calls.lighten))

-- ---------------------------------------------------------- 5. disabled => no-op
G_reader_settings.values.beeline_enabled = false
calls.lighten, calls.darken = {}, {}
ReaderView.paintTo(view, new_bb(text_page(10)), 0, 0)
check("disabled: nothing painted", #calls.lighten + #calls.darken == 0)
G_reader_settings.values.beeline_enabled = true

-- ------------------------------------------------- 6. night mode: buffer vs display
-- KOReader's night mode sets the buffer's inverse flag, but the buffer still
-- holds black ink on white paper. BlitBuffer:getPixel() applies that flag while
-- the blend ops do not, so detection must not be fooled into calling the page
-- dark -- that made the plugin colour the *paper*, giving hard-edged tinted bars
-- down each line with the text left white on top.
local nb = new_bb(text_page(10))
nb.inverse = 1
calls.lighten, calls.darken, ops = {}, {}, {}
ReaderView.paintTo(view, nb, 0, 0)
check("night mode: the light page is still treated as a light page",
    #calls.lighten > 0 and #calls.darken == 0,
    string.format("lighten=%d darken=%d", #calls.lighten, #calls.darken))
check("night mode: inverse flag restored", nb.inverse == 1, "inverse=" .. tostring(nb.inverse))

-- ...while a page that is genuinely dark still takes the dark-page path.
local nd = new_bb(dark)
calls.lighten, calls.darken, ops = {}, {}, {}
ReaderView.paintTo(view, nd, 0, 0)
check("a genuinely dark page still uses the dark-page blend",
    #calls.darken > 0 and #calls.lighten == 0,
    string.format("lighten=%d darken=%d", #calls.lighten, #calls.darken))

-- ------------------------------------------------------ 7. cache avoids rescan
calls.lighten, calls.darken = {}, {}
local cb = new_bb(text_page(10))
ReaderView.paintTo(view, cb, 0, 0)
local first = #calls.lighten
calls.lighten, calls.darken = {}, {}
ReaderView.paintTo(view, cb, 0, 0)
check("same page repaints without re-detecting", #calls.lighten == first, string.format("%d then %d strips", first, #calls.lighten))

-- ------------------------------------------------------------- 8. menu wiring
local items = {}
plugin:addToMainMenu(items)
local root = items.beeline

check("menu: registered under Typeset", root ~= nil and root.sorting_hint == "typeset")
check("menu: has a label and sub-items",
    root and type(root.text) == "string" and type(root.sub_item_table) == "table",
    string.format("%d sub-items", root and root.sub_item_table and #root.sub_item_table or 0))

local function find_sub(list, text)
    for _, it in ipairs(list) do if it.text == text then return it end end
end

local enable = find_sub(root.sub_item_table, "Enable")
check("menu: Enable item present", enable ~= nil and type(enable.callback) == "function")

G_reader_settings.values.beeline_enabled = false
enable.callback()
check("menu: Enable switches it on", G_reader_settings.values.beeline_enabled == true)
enable.callback()
check("menu: Enable switches it off", G_reader_settings.values.beeline_enabled == false)

local strength = find_sub(root.sub_item_table, "Strength")
local smoothness = find_sub(root.sub_item_table, "Gradient smoothness")
local shading = find_sub(root.sub_item_table, "Line shading")
check("menu: Strength / Smoothness / Shading submenus present",
    strength and smoothness and shading
    and #strength.sub_item_table == 3 and #smoothness.sub_item_table == 3 and #shading.sub_item_table == 2)

local malformed = 0
local function scan(list)
    for _, it in ipairs(list) do
        if type(it.text) ~= "string"
            or (it.callback ~= nil and type(it.callback) ~= "function")
            or (it.checked_func ~= nil and type(it.checked_func) ~= "function") then
            malformed = malformed + 1
        end
        if it.sub_item_table then scan(it.sub_item_table) end
    end
end
scan(root.sub_item_table)
check("menu: every item is well formed", malformed == 0, malformed .. " malformed")

strength.sub_item_table[3].callback()
check("menu: Strength saves", G_reader_settings.values.beeline_strength == "strong",
    tostring(G_reader_settings.values.beeline_strength))
smoothness.sub_item_table[1].callback() -- Fine
check("menu: Smoothness saves", G_reader_settings.values.beeline_detail == "fine",
    tostring(G_reader_settings.values.beeline_detail))
shading.sub_item_table[1].callback()
check("menu: Line shading saves", G_reader_settings.values.beeline_cycle == 1,
    tostring(G_reader_settings.values.beeline_cycle))
check("menu: checked_func follows the saved value", smoothness.sub_item_table[1].checked_func() == true)

-- the saved smoothness must actually reach the painter
G_reader_settings.values.beeline_enabled = true -- the toggle tests above left it off
local function widest_band(page)
    calls.lighten, calls.darken, ops = {}, {}, {}
    local v = { visible_area = { w = W, h = H }, dimen = { w = W, h = H },
                state = { page = page, offset = { x = 0, y = 0 } }, view_mode = "page" }
    ReaderView.paintTo(v, new_bb(text_page(10)), 0, 0)
    local per, widest = {}, 0
    for _, c in ipairs(calls.lighten) do
        per[c.y] = (per[c.y] or 0) + 1
        if per[c.y] > widest then widest = per[c.y] end
    end
    return widest
end
G_reader_settings.values.beeline_detail = "fine"
local fine_slices = widest_band(99)
G_reader_settings.values.beeline_detail = "coarse"
local coarse_slices = widest_band(100)
check("menu: smoothness setting reaches the painter",
    fine_slices > coarse_slices * 2,
    string.format("fine=%d slices, coarse=%d slices", fine_slices, coarse_slices))

-- --------------------------------------------------------- 9. dispatcher action
G_reader_settings.values.beeline_enabled = false
plugin:onBeeLineToggle()
check("dispatcher: toggle turns it on", G_reader_settings.values.beeline_enabled == true)
plugin:onBeeLineToggle()
check("dispatcher: toggle turns it off", G_reader_settings.values.beeline_enabled == false)

-- ------------------------------------------------- 10. colour on a colour screen
-- Reset what the menu tests above changed, so the counts below are predictable.
G_reader_settings.values.beeline_enabled = true
G_reader_settings.values.beeline_strength = "normal"
G_reader_settings.values.beeline_detail = nil
G_reader_settings.values.beeline_cycle = nil
G_reader_settings.values.beeline_colour = "auto"

local function count_ops()
    local n = { invert = 0, multiply = 0, lighten = 0, darken = 0 }
    for _, o in ipairs(ops) do n[o.op] = (n[o.op] or 0) + 1 end
    return n
end

local function unhex(hex)
    return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16)
end

local function view_on(page)
    return { visible_area = { w = W, h = H }, dimen = { w = W, h = H },
             state = { page = page, offset = { x = 0, y = 0 } }, view_mode = "page" }
end

ops = {}
ReaderView.paintTo(view_on(201), new_bb(text_page(10), { rgb = true }), 0, 0)
local n = count_ops()
check("colour: 'auto' on a colour screen paints in colour",
    n.lighten == 0 and n.darken == 0 and n.multiply > 0 and n.invert == 2 * n.multiply,
    string.format("lighten=%d multiply=%d invert=%d", n.lighten, n.multiply, n.invert))

local triples = true
for i = 1, #ops, 3 do
    if not (ops[i] and ops[i].op == "invert"
        and ops[i + 1] and ops[i + 1].op == "multiply"
        and ops[i + 2] and ops[i + 2].op == "invert") then
        triples = false
        break
    end
end
check("colour: every strip is invert -> multiply -> invert (an exact screen blend)", triples)

-- The screen blend stores the *inverse* of the wanted colour, so un-invert to
-- read back what the text will actually become. Group by band (y) rather than
-- relying on a fixed slice count.
local first_y
for _, o in ipairs(ops) do
    if o.op == "multiply" and not first_y then first_y = o.y end
end
local line1 = {}
for _, o in ipairs(ops) do
    if o.op == "multiply" and o.y == first_y then line1[#line1 + 1] = o end
end
local fr, fg = unhex(line1[1].hex)
local lr, lg = unhex(line1[#line1].hex)
check("colour: light-mode line 1 ramps from black toward red",
    (255 - fr) < 20 and (255 - lr) > 150 and (255 - fg) < 5 and (255 - lg) < 5,
    string.format("target R %d -> %d, G %d, over %d slices", 255 - fr, 255 - lr, 255 - fg, #line1))

-- The thing that actually made it look wrong: with a fixed number of slices per
-- line the colour jumped by tens of levels between neighbouring words, which
-- reads as hard-edged vertical bands rather than a gradient on the letters.
local jump = 0
for i = 2, #line1 do
    local a = 255 - unhex(line1[i - 1].hex)
    local b = 255 - unhex(line1[i].hex)
    if math.abs(b - a) > jump then jump = math.abs(b - a) end
end
check("colour: the ramp steps finely enough to look continuous",
    #line1 >= 40 and jump <= 8,
    string.format("%d slices across the line, biggest step %d levels of 255", #line1, jump))

ops = {}
ReaderView.paintTo(view_on(202), new_bb(dark, { rgb = true }), 0, 0)
n = count_ops()
check("colour: a dark page tints with multiply only",
    n.invert == 0 and n.multiply > 0 and n.lighten == 0 and n.darken == 0,
    string.format("multiply=%d invert=%d", n.multiply, n.invert))

local dr, dg, db = unhex(ops[1].hex)  -- multiply takes the colour directly
check("colour: dark-mode line 1 starts on the teal end of the palette",
    dg > dr and db > dr, "first strip #" .. tostring(ops[1].hex))

G_reader_settings.values.beeline_colour = "grey"
ops = {}
ReaderView.paintTo(view_on(203), new_bb(text_page(10), { rgb = true }), 0, 0)
n = count_ops()
check("colour: 'Greyscale' forces the grey fade on a colour screen",
    n.lighten > 0 and n.multiply == 0,
    string.format("lighten=%d multiply=%d", n.lighten, n.multiply))

G_reader_settings.values.beeline_colour = "colour"
ops = {}
ReaderView.paintTo(view_on(204), new_bb(text_page(10), { rgb = false }), 0, 0)
n = count_ops()
check("colour: 'Colour' forces the palette on a greyscale screen",
    n.multiply > 0 and n.lighten == 0,
    string.format("multiply=%d lighten=%d", n.multiply, n.lighten))
G_reader_settings.values.beeline_colour = "auto"

-- A page whose lines stop well short of the right margin. The gradient has to
-- stop with the text; running it across the full text column lays a tinted bar
-- down the empty part of every line, which is what "the lines are gradiented"
-- looked like.
local function ragged_page()
    local p = blank(255)
    for i = 0, 9 do
        local top = 60 + i * 70
        for y = top, top + 17 do
            for x = 60, 250, 3 do p[y][x] = 0 end
        end
    end
    return p
end

ops = {}
ReaderView.paintTo(view_on(205), new_bb(ragged_page(), { rgb = true }), 0, 0)
local furthest = 0
for _, o in ipairs(ops) do
    if o.x and o.x > furthest then furthest = o.x end
end
check("gradient stops with the text, not at the page margin",
    furthest > 0 and furthest < 300,
    string.format("last slice starts at x=%d (text ends at 250, page is %d wide)", furthest, W))

local colour_item = find_sub(root.sub_item_table, "Colour")
check("menu: Colour submenu present with three choices",
    colour_item ~= nil and colour_item.sub_item_table and #colour_item.sub_item_table == 3)
if colour_item then
    colour_item.sub_item_table[3].callback() -- Greyscale
    check("menu: Colour choice saves", G_reader_settings.values.beeline_colour == "grey",
        tostring(G_reader_settings.values.beeline_colour))
    G_reader_settings.values.beeline_colour = "auto"
end

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
