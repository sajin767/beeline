--[[--
BeeLine Reader for KOReader — a per-line greyscale reading gradient.

How it works, and why it works on every format
----------------------------------------------
Rather than trying to restyle the text (which would need the reader engine to
expose per-line styling, and would be different for every format), this plugin
hooks ReaderView:paintTo() and works on the pixels of the page that was just
drawn. EPUB, FB2, TXT, HTML, PDF, DjVu, CHM and anything else KOReader can
render all end up in the same blitbuffer, so one code path covers them all.

Two properties of BlitBuffer make the effect cheap and clean:

  * BlitBuffer:lightenRect(x, y, w, h, by) blends white over a rectangle at
    opacity `by`. On a white page that leaves the paper exactly as it was and
    only fades the glyphs: black text (0) becomes 255*by, white paper (255)
    stays 255. KOReader's own source notes it "effectively makes black text
    dimmer", and it is C-accelerated through BB_blend_rect. On a dark/inverted
    page the same trick is done with darkenRect, so the effect never washes the
    page out.

  * The gradient only has to be vertical-line-shaped, not per-character: a line
    of text is faded by painting it in a series of vertical strips of slowly
    increasing opacity. Anything to the right of where the line actually ends is
    blank paper, which lightenRect does not touch, so there is no need to find
    the horizontal extent of each line — only its top and bottom.

So the whole job reduces to finding the vertical extent of each text line and
painting ~8-12 strips over it.

Line detection is done from the pixels themselves (a row "ink" profile), which
keeps it engine-independent. A few guards stop it from mangling picture pages:
bands have to be a plausible line height, the median band height is used to
reject outliers, and a page with too few plausible bands is left alone.

@module koplugin.beeline
--]]

local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

-- Needed to build colour values. Already loaded by the reader, but stay
-- tolerant so a missing/renamed module degrades to greyscale instead of
-- breaking the plugin.
local has_blitbuffer, BB = pcall(require, "ffi/blitbuffer")
if not has_blitbuffer then BB = nil end

local SETTING_ENABLED  = "beeline_enabled"
local SETTING_STRENGTH = "beeline_strength"
local SETTING_DETAIL   = "beeline_detail"
local SETTING_CYCLE    = "beeline_cycle"
local SETTING_COLOUR   = "beeline_colour"
local SETTING_DEBUG    = "beeline_debug"

-- "auto" uses colour whenever the framebuffer can show it, which is the case on
-- phones and tablets and not on a greyscale e-ink panel.
local COLOUR_MODES = { "auto", "colour", "grey" }
local DEFAULT_COLOUR = "auto"

-- Peak opacity blended over the *end* of a line. Black text becomes 255*peak,
-- so 0.58 is a light-mid grey and 0.30 is a gentle fade. Deliberately capped
-- well below 1: past roughly 0.6 the far end of a long line stops being
-- comfortably readable on e-ink.
local STRENGTHS = { subtle = 0.30, normal = 0.45, strong = 0.58 }
local STRENGTH_ORDER = { "subtle", "normal", "strong" }
local DEFAULT_STRENGTH = "normal"
local DEFAULT_CYCLE = 3

-- The gradient is painted as vertical slices, and the slice *width* is what
-- decides whether it reads as a smooth ramp or as visible banding. A count of
-- slices per line cannot do that: the same count spreads over a different number
-- of pixels on every screen and every margin setting. A width in pixels can, so
-- that is what is configured.
--
-- For reference, a full black-to-red ramp across ~500px at 8px per slice steps
-- by about 4 levels of 255 -- below the point where the eye picks out an edge.
-- 14px (about 9 levels) is the coarsest worth offering.
local DETAIL_PX = { fine = 4, normal = 8, coarse = 14 }
local DEFAULT_DETAIL = "normal"
local MIN_SLICES = 6
local MAX_SLICES = 400

-- In colour the palette already fixes the hues, so Strength controls how much of
-- the palette colour is laid down rather than how far a line fades: 1.0 is the
-- full colour, 0 the untouched page.
local COLOUR_STRENGTHS = { subtle = 0.55, normal = 0.80, strong = 1.0 }

-- Colour palettes, matching the Chrome extension so both look the same.
-- `light` is for a page of dark ink on pale paper, `dark` for light ink on a
-- dark background.
local COLOUR_SEQUENCES = {
    light = {
        { {   0,   0,   0 }, { 255,   0,   0 } }, -- black -> red
        { { 255,   0,   0 }, {   0,   0, 255 } }, -- red   -> blue
        { {   0,   0, 255 }, {   0,   0,   0 } }, -- blue  -> black
    },
    dark = {
        { { 111, 211, 199 }, { 240, 197, 126 } }, -- teal     -> amber
        { { 240, 197, 126 }, { 194, 180, 242 } }, -- amber    -> lavender
        { { 194, 180, 242 }, { 111, 211, 199 } }, -- lavender -> teal
    },
}

-- Every line starts unfaded so the left edge is always crisp, and the amount it
-- fades cycles over `cycle` lines, which is what makes consecutive lines read as
-- distinct and gives the eye a rhythm to follow.
local CYCLE_FACTORS = { 1.0, 0.6, 0.3 }

-- Detection tuning
local ROW_STEP = 2           -- profile every Nth row
local MAX_COL_SAMPLES = 90   -- never sample more than this many columns per row
local MIN_INK_FRACTION = 0.02
local DARK_PIXEL = 128       -- below this a pixel counts as ink
local MIN_BAND_H = 4
local MIN_BANDS = 3
local BAND_PAD = 2           -- rows of slack added above/below a detected line

local _grey_reader_warned = false
local _render_error_logged = false

local function logger()
    return require("logger")
end

-- Diagnostics. One line per paint, only while the setting is on, so a report can
-- be read back out of crash.log instead of guessed at from the screen.
local _diag_count = 0
local DIAG_LIMIT = 150

-- Unconditional, one-shot traces. These are deliberately NOT behind the debug
-- setting: they fire a handful of times per run and answer "is this plugin
-- loaded at all?", which the per-paint diagnostics cannot, because those only
-- run once the hook is in place.
local function trace(msg)
    pcall(function() logger().warn("beeline: " .. msg) end)
end

trace("module loaded (r3)")

local function diagnose(...)
    -- Unconditional: a diagnostic that depends on a setting the user cannot find
    -- is worse than useless. Capped hard so it can never bloat the log.
    if _diag_count >= DIAG_LIMIT then return end
    _diag_count = _diag_count + 1

    local args = { ... }
    local n = 0
    for _ in pairs(args) do n = n + 1 end
    for i = 1, n do args[i] = tostring(args[i]) end

    pcall(function() logger().warn("beeline:", table.concat(args, " ")) end)
end

-- Pixel helpers --------------------------------------------------------------

local function bb_size(bb)
    local w = (bb.getWidth and bb:getWidth()) or bb.w
    local h = (bb.getHeight and bb:getHeight()) or bb.h
    return w, h
end

-- Build a 0-255 grey reader for this framebuffer, once per paint.
--
-- getColor8() exists on every KOReader colour type (Color8, Color8A, Color4*,
-- ColorRGB16/24/32), so it is the portable accessor. On the 8bpp greyscale
-- buffer a Kindle uses the value is simply the pixel's own `a` field, which
-- saves a method call per pixel.
--
-- Probing here rather than per pixel is the whole point: a closure plus a pcall
-- for each of the tens of thousands of reads below would cost more than the scan
-- itself.
local function make_grey_reader(bb)
    local ok, is_rgb = pcall(function() return bb:isRGB() end)
    if ok and not is_rgb then
        local grey_ok = pcall(function() return bb:getPixel(0, 0).a end)
        if grey_ok then
            return function(target, x, y) return target:getPixel(x, y).a end
        end
    end

    local portable_ok = pcall(function() return bb:getPixel(0, 0):getColor8().a end)
    if portable_ok then
        return function(target, x, y) return target:getPixel(x, y):getColor8().a end
    end

    return nil
end

-- Analysis -------------------------------------------------------------------

-- Coarse modal-value estimate of the paper colour, so we know whether to fade
-- with white (normal page) or black (inverted / night page).
local function estimate_background(grey, bb, x0, y0, x1, y1)
    local counts, total = {}, 0
    local steps = 20
    for i = 0, steps do
        local x = x0 + math.floor((x1 - x0) * i / steps)
        for j = 0, steps do
            local y = y0 + math.floor((y1 - y0) * j / steps)
            local v = grey(bb, x, y)
            if v then
                local bin = math.floor(v / 16) + 1
                counts[bin] = (counts[bin] or 0) + 1
                total = total + 1
            end
        end
    end
    if total == 0 then return nil end

    local best_bin, best = 1, -1
    for bin, count in pairs(counts) do
        if count > best then best, best_bin = count, bin end
    end
    return (best_bin - 1) * 16 + 8
end

-- Returns { bands = { {y0, y1}, ... }, dark_page = bool } or nil when the region
-- does not look like a page of text. The bounds, the grey reader and the paper
-- colour are all worked out by the caller, which needs them anyway.
local function analyse(bb, grey, x0, y0, x1, y1, background)
    local col_step = math.max(1, math.floor((x1 - x0) / MAX_COL_SAMPLES))
    local samples_per_row = math.floor((x1 - x0) / col_step) + 1
    local ink_needed = math.max(2, math.floor(samples_per_row * MIN_INK_FRACTION))

    local dark_page = background < DARK_PIXEL

    local bands, current = {}, nil
    for y = y0, y1, ROW_STEP do
        local ink = 0
        for x = x0, x1, col_step do
            local v = grey(bb, x, y)
            -- On dark paper the strokes are lighter than the paper, so "ink" is
            -- anything brighter than mid grey rather than anything darker.
            if (dark_page and v > DARK_PIXEL) or (not dark_page and v < DARK_PIXEL) then
                ink = ink + 1
                if ink >= ink_needed then break end
            end
        end
        if ink >= ink_needed then
            if current then
                current[2] = y
            else
                current = { y, y }
                bands[#bands + 1] = current
            end
        else
            current = nil
        end
    end

    if #bands < MIN_BANDS then return nil end

    -- Use the median band height to reject things that are not text lines. A
    -- line's height scales with font size and screen DPI, so an absolute limit
    -- would be wrong; a relative one adapts.
    local heights = {}
    for _, band in ipairs(bands) do
        local h = band[2] - band[1] + ROW_STEP
        if h >= MIN_BAND_H then heights[#heights + 1] = h end
    end
    if #heights < MIN_BANDS then return nil end

    table.sort(heights)
    local median = heights[math.floor(#heights / 2) + 1]
    local max_h = math.max(MIN_BAND_H * 4, median * 2.5)

    local kept = {}
    for _, band in ipairs(bands) do
        local h = band[2] - band[1] + ROW_STEP
        if h >= MIN_BAND_H and h <= max_h then
            kept[#kept + 1] = band
        end
    end
    if #kept < MIN_BANDS then return nil end

    -- Where does each line actually start and end? Painting the gradient across
    -- the whole text column would instead lay a tinted bar down the entire width
    -- of every line, including the empty ragged right margin, which reads as
    -- coloured bars rather than coloured words.
    --
    -- This needs its own sweep: the row profiling above bails out as soon as it
    -- has seen enough ink on a row, so it can never know the right-hand edge. It
    -- only runs over rows already known to be text, so it stays cheap.
    for _, band in ipairs(kept) do
        local first, last = nil, nil
        for y = band[1], band[2], ROW_STEP do
            for x = x0, x1, col_step do
                local v = grey(bb, x, y)
                local is_ink = dark_page and v > DARK_PIXEL or (not dark_page and v < DARK_PIXEL)
                if is_ink then
                    if not first or x < first then first = x end
                    if not last or x > last then last = x end
                end
            end
        end
        if first then
            -- The edge is only known to within one sample, so leave a little
            -- slack: erring wide costs nothing, erring narrow clips a glyph.
            band.x0 = math.max(x0, first - col_step - 2)
            band.x1 = math.min(x1, last + col_step + 2)
        end
    end

    return { bands = kept, dark_page = dark_page }
end

-- Painting -------------------------------------------------------------------

local function mix_rgb(a, b, t)
    return {
        math.floor(a[1] + (b[1] - a[1]) * t + 0.5),
        math.floor(a[2] + (b[2] - a[2]) * t + 0.5),
        math.floor(a[3] + (b[3] - a[3]) * t + 0.5),
    }
end

-- f = 0 keeps `rgb`, f = 1 is black
local function toward_black(rgb, f)
    return {
        math.floor(rgb[1] * f + 0.5),
        math.floor(rgb[2] * f + 0.5),
        math.floor(rgb[3] * f + 0.5),
    }
end

-- f = 0 keeps `rgb`, f = 1 is white
local function toward_white(rgb, f)
    return {
        math.floor(rgb[1] + (255 - rgb[1]) * f + 0.5),
        math.floor(rgb[2] + (255 - rgb[2]) * f + 0.5),
        math.floor(rgb[3] + (255 - rgb[3]) * f + 0.5),
    }
end

local function rgb_to_color(rgb)
    if not BB then return nil end
    return BB.colorFromString(string.format("%02X%02X%02X", rgb[1], rgb[2], rgb[3]))
end

-- Screen blend: dst -> 255 - (255-src)*(255-dst)/255.
--
-- This is the colour analogue of lightenRect: dark ink takes the colour while
-- pale paper is left exactly as it was, since screen(src, white) == white. That
-- is what a normal page needs, and KOReader has no screen rect of its own -- but
-- screen is exactly invert(multiply(invert(src))), and invert and multiply are
-- both C-accelerated, so it costs three cheap rect ops.
local function screen_rect(bb, x, y, w, h, rgb)
    local src = rgb_to_color({ 255 - rgb[1], 255 - rgb[2], 255 - rgb[3] })
    if not src then return end

    local flipped = false
    local ok = pcall(function()
        bb:invertRect(x, y, w, h)
        flipped = true
        bb:multiplyRectRGB(x, y, w, h, src)
        bb:invertRect(x, y, w, h)
        flipped = false
    end)
    if not ok and flipped then
        -- Put the strip back rather than leaving it half inverted.
        pcall(bb.invertRect, bb, x, y, w, h)
    end
end

-- Multiply: dst -> src*dst/255. The colour analogue of darkenRect, and the right
-- one for a dark page: pale ink takes the colour while dark paper barely moves.
local function multiply_rect(bb, x, y, w, h, rgb)
    local src = rgb_to_color(rgb)
    if not src then return end
    pcall(bb.multiplyRectRGB, bb, x, y, w, h, src)
end

-- Walk a line's slices left to right, calling fn(x, width, t) for each, where t
-- runs 0..1 across the line. Slices are positioned by fraction rather than by
-- accumulating a fixed width, so they always tile the line exactly.
local function each_slice(band, detail_px, fn)
    local x0 = band.x0 or 0
    local width = (band.x1 or x0) - x0 + 1
    if width < 2 then return end

    local slices = math.floor(width / detail_px + 0.5)
    if slices < MIN_SLICES then slices = math.min(MIN_SLICES, width) end
    if slices > MAX_SLICES then slices = MAX_SLICES end

    for step = 0, slices - 1 do
        local sx = x0 + math.floor(step * width / slices)
        local ex = x0 + math.floor((step + 1) * width / slices)
        if ex > sx then
            fn(sx, ex - sx, (step + 0.5) / slices)
        end
    end
end

local function paint_colour(bb, result, detail_px, strength, cycle)
    local intensity = COLOUR_STRENGTHS[strength] or COLOUR_STRENGTHS[DEFAULT_STRENGTH]
    local sequences = result.dark_page and COLOUR_SEQUENCES.dark or COLOUR_SEQUENCES.light

    for index, band in ipairs(result.bands) do
        local y = math.max(0, band[1] - BAND_PAD)
        local h = (band[2] - band[1]) + ROW_STEP + BAND_PAD * 2
        local sequence = sequences[cycle == 1 and 1 or ((index - 1) % #sequences) + 1]

        each_slice(band, detail_px, function(x, w, t)
            local rgb = mix_rgb(sequence[1], sequence[2], t)
            if result.dark_page then
                multiply_rect(bb, x, y, w, h, toward_white(rgb, 1 - intensity))
            else
                screen_rect(bb, x, y, w, h, toward_black(rgb, intensity))
            end
        end)
    end
end

local function paint_grey(bb, result, detail_px, strength, cycle)
    local peak_max = STRENGTHS[strength] or STRENGTHS[DEFAULT_STRENGTH]
    local blend = result.dark_page and bb.darkenRect or bb.lightenRect
    if not blend then return end

    for index, band in ipairs(result.bands) do
        local y = math.max(0, band[1] - BAND_PAD)
        local h = (band[2] - band[1]) + ROW_STEP + BAND_PAD * 2
        local factor = CYCLE_FACTORS[((index - 1) % cycle) + 1] or 1.0
        local peak = peak_max * factor

        each_slice(band, detail_px, function(x, w, t)
            local by = peak * t
            if by > 0.005 then blend(bb, x, y, w, h, by) end
        end)
    end
end

local function paint_strips(bb, result, detail_px, strength, cycle, colour, stored_is_dark)
    -- Detection answers "what does the reader see?". Remember that, then tell the
    -- painter what the raw buffer actually holds.
    -- Which way round the blends go is decided by what the raw buffer holds.
    -- `directions` was resolved from the measured paper colour; when it says the
    -- stored page is light we must fade with white even if the reader is looking
    -- at a night-mode screen.
    if stored_is_dark ~= nil then
        result = { bands = result.bands, dark_page = stored_is_dark }
    end
    if colour then
        paint_colour(bb, result, detail_px, strength, cycle)
    else
        paint_grey(bb, result, detail_px, strength, cycle)
    end
end

local function paint(bb, result, detail_px, strength, cycle, colour, stored_is_dark)
    local ok, err = pcall(paint_strips, bb, result, detail_px, strength, cycle, colour, stored_is_dark)
    if not ok then
        pcall(function() logger().warn("beeline: could not paint gradient:", err) end)
    end
end

-- Hook -----------------------------------------------------------------------

-- Cached so that repaints which do not change the page (opening a menu, a
-- highlight, a dialog) do not pay for detection again -- only for the blending,
-- which is C and cheap. The cache lives at module scope because the hook is
-- installed on the class, once, rather than per document.
local cache = { key = nil, background = nil, result = nil }

local function clear_cache()
    cache.key, cache.background, cache.result = nil, nil, nil
end

-- Colour is only possible when the framebuffer can hold it, which is true on
-- phones and tablets (RGB) and false on a greyscale e-ink panel. The setting
-- overrides that either way.
local function colour_enabled(bb)
    if not BB then return false end

    local mode = G_reader_settings:readSetting(SETTING_COLOUR, DEFAULT_COLOUR)
    if mode == "grey" then return false end
    if mode == "colour" then return true end

    local ok, is_rgb = pcall(function() return bb:isRGB() end)
    return ok and is_rgb == true
end

local render_buffer

-- The blend that writes the *stored* pixels depends on what those pixels look
-- like, not on what the display will show. That is measured, not assumed, and
-- remembered per page so later repaints skip the check.
local stored_dark = nil

local function flag_up(bb)
    if not bb.getInverse then return false end
    local ok, value = pcall(bb.getInverse, bb)
    return ok and value ~= nil and value ~= 0
end

local function set_flag(bb, value)
    if bb.setInverse then pcall(bb.setInverse, bb, value) end
end

-- Everything that reads or writes page pixels goes through here.
--
-- KOReader's night mode does not change the page pixels. It sets an "inverse"
-- flag on the blitbuffer, and the display inverts when the buffer is blitted out.
-- Two things follow, and both have to be handled.
--
--  * BlitBuffer:getPixel() applies that flag -- it returns the *displayed*
--    colour -- while every blend op works on the raw stored pixels and ignores
--    it. With the flag up the buffer still holds black ink on white paper, but
--    getPixel() reports the inverse, so a white page reads as dark. The plugin
--    would then take the dark-page path and colour the paper instead of the ink.
--
--  * On the final framebuffer KOReader does not merely set the flag: it also
--    inverts the stored pixels. Clearing the flag there to read the page then
--    yields inverted data, and clearing it to write colours produces inverted
--    colours. In night mode the gradient is simply swallowed by the inversion,
--    which is why it did nothing on the Kindle.
--
-- So the flag is worked out once, lowered for the pass so detection and painting
-- see identical pixels, and put straight back. "Flag up" is treated as
-- everything-inverted, which render_buffer corrects for.
local function render_page(view, bb, x, y)
    -- The hook fires for every paint; log that it fired *before* the enable check
    -- so the log can tell "plugin is not running" apart from "plugin is off".
    diagnose("paint", tostring(bb.getWidth and bb:getWidth()), "x",
             tostring(bb.getHeight and bb:getHeight()),
             "at", math.floor(x), math.floor(y),
             "mode=", tostring(view.view_mode or "?"),
             "paging=", tostring(view.ui and view.ui.paging or "?"))

    if not G_reader_settings:isTrue(SETTING_ENABLED) then
        diagnose("  (disabled -- enable it to see what it would draw)")
        return
    end

    local inverted = flag_up(bb)
    if inverted then set_flag(bb, 0) end

    local ok, err = pcall(render_buffer, view, bb, x, y, inverted)

    if inverted then set_flag(bb, 1) end

    if not ok and not _render_error_logged then
        _render_error_logged = true
        pcall(function() logger().warn("beeline: could not paint:", err) end)
    end
end

-- The flag is down while this runs, so everything here sees the raw buffer. In
-- night mode that raw buffer is inverted (dark paper, light ink), which is
-- exactly what the dark-page path already handles: the blending acts on the
-- stored pixels and the display inverts the result back.
render_buffer = function(view, bb, x, y, inverted)
    local area = view.visible_area
    if not area or not area.w or area.w <= 0 or not area.h or area.h <= 0 then
        area = view.dimen
    end
    if not area or not area.w or area.w <= 0 or not area.h or area.h <= 0 then return end

    local grey = make_grey_reader(bb)
    if not grey then
        if not _grey_reader_warned then
            _grey_reader_warned = true
            pcall(function()
                logger().warn("beeline: cannot read pixels on this framebuffer, doing nothing")
            end)
        end
        return
    end

    local bw, bh = bb_size(bb)
    local offset = view.state and view.state.offset
    local x0 = math.max(0, math.floor(x + (offset and offset.x or 0)))
    local y0 = math.max(0, math.floor(y + (offset and offset.y or 0)))
    local x1 = math.min(bw - 1, x0 + area.w - 1)
    local y1 = math.min(bh - 1, y0 + area.h - 1)
    if x1 - x0 < 16 or y1 - y0 < 16 then return end

    -- The paper colour is re-read on every paint. It is only ~440 samples, and
    -- it both decides whether to fade with white or with black and tells us when
    -- cached line positions no longer describe what is on screen.
    local background = estimate_background(grey, bb, x0, y0, x1, y1)
    if not background then
        diagnose("skip: could not read paper colour")
        return
    end

    -- The paper colour read here is the truth about which blend writes the right
    -- pixels, whatever the inverse flag turns out to mean for the blit afterwards.
    local this_stored_dark = background < DARK_PIXEL
    stored_dark = this_stored_dark


    -- In the continuous scroll modes the page number does not track what is on
    -- screen, so cached bands would go stale as the reader scrolls; measure every
    -- time there instead.
    local scrolling = view.view_mode == "scroll" or view.page_scroll
    local page = (view.state and view.state.page) or 0
    local key = string.format("%s|%d|%d|%d|%d", tostring(page), x0, y0, x1, y1)

    local result
    if not scrolling and cache.key == key and cache.background
        and math.abs(cache.background - background) <= 16 then
        result = cache.result
    else
        result = analyse(bb, grey, x0, y0, x1, y1, background)
        if not scrolling then
            cache.key, cache.background, cache.result = key, background, result
        end
    end
    if not result then
        diagnose("skip: no text lines found  paper=", background, " inverted=", tostring(inverted))
        return
    end

    local strength = G_reader_settings:readSetting(SETTING_STRENGTH, DEFAULT_STRENGTH)
    local detail = G_reader_settings:readSetting(SETTING_DETAIL, DEFAULT_DETAIL)
    local detail_px = DETAIL_PX[detail] or DETAIL_PX[DEFAULT_DETAIL]
    local cycle = tonumber(G_reader_settings:readSetting(SETTING_CYCLE, DEFAULT_CYCLE)) or DEFAULT_CYCLE

    local colour_on = colour_enabled(bb)
    diagnose("draw paper=", background, " inverted=", tostring(inverted),
             " stored_dark=", tostring(stored_dark),
             " bands=", #result.bands,
             " dark_page=", tostring(result.dark_page),
             " blend=", stored_dark and "darken" or "lighten",
             " colour=", tostring(colour_on),
             " detail=", detail_px,
             " rect=", x0, y0, x1, y1)

    paint(bb, result, detail_px, strength, cycle, colour_on, stored_dark)
end

local function install_hook()
    local ok, ReaderView = pcall(require, "apps/reader/modules/readerview")
    if not ok or type(ReaderView) ~= "table" then
        trace("could not load readerview: " .. tostring(ReaderView))
        return
    end
    if ReaderView._beeline_installed then
        trace("hook already installed")
        return
    end
    ReaderView._beeline_installed = true
    trace("hook installed on ReaderView.paintTo")

    local orig_paintTo = ReaderView.paintTo
    if type(orig_paintTo) == "function" then
        function ReaderView:paintTo(bb, x, y)
            orig_paintTo(self, bb, x, y)
            -- render_page handles its own errors so it can restore the inverse
            -- flag first; this pcall is just belt and braces so a rendering
            -- problem can never take the reader down with it.
            pcall(render_page, self, bb, x, y)
        end
    end

    -- Called by the reader whenever the layout changes (font size, margins,
    -- line spacing, rotation), which is exactly when cached line positions
    -- become wrong.
    local orig_resetLayout = ReaderView.resetLayout
    if type(orig_resetLayout) == "function" then
        function ReaderView:resetLayout(...)
            clear_cache()
            return orig_resetLayout(self, ...)
        end
    end
end

-- Plugin ---------------------------------------------------------------------

local BeeLine = WidgetContainer:extend{
    name = "beeline",
    is_doc_only = true,
}

function BeeLine:init()
    trace("init() called -- a document was opened")
    pcall(function()
        local raw = G_reader_settings:readSetting(SETTING_ENABLED)
        trace("setting " .. SETTING_ENABLED .. " = " .. tostring(raw) .. " (" .. type(raw) .. ")")
        trace("settings path = " .. tostring(G_reader_settings.path or G_reader_settings.file or "?"))
        local n = 0; for _ in pairs(G_reader_settings.data or {}) do n = n + 1 end
        trace("settings keys = " .. n)
    end)
    install_hook()
    clear_cache()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function BeeLine:onReaderReady()
    clear_cache()
end

function BeeLine:onCloseDocument()
    clear_cache()
end

function BeeLine:onDispatcherRegisterActions()
    Dispatcher:registerAction("beeline_toggle", {
        category = "none",
        event = "BeeLineToggle",
        title = _("BeeLine reading gradient"),
        section = "reader",
        separator = true,
    })
end

function BeeLine:onBeeLineToggle()
    self:setEnabled(not G_reader_settings:isTrue(SETTING_ENABLED))
end

function BeeLine:setEnabled(enabled)
    G_reader_settings:saveSetting(SETTING_ENABLED, enabled and true or false)
    clear_cache()
    UIManager:setDirty("all", "full")
end

function BeeLine:addToMainMenu(menu_items)
    trace("addToMainMenu called -- menu item registered")
    menu_items.beeline = {
        text = _("BeeLine reading gradient"),
        sorting_hint = "typeset",
        checked_func = function()
            return G_reader_settings:isTrue(SETTING_ENABLED)
        end,
        sub_item_table = {
            {
                text = _("Enable"),
                checked_func = function()
                    return G_reader_settings:isTrue(SETTING_ENABLED)
                end,
                callback = function()
                    self:setEnabled(not G_reader_settings:isTrue(SETTING_ENABLED))
                end,
            },
            {
                text = _("Colour"),
                sub_item_table = (function()
                    local labels = {
                        auto   = _("Automatic"),
                        colour = _("Colour"),
                        grey   = _("Greyscale"),
                    }
                    local hints = {
                        auto   = _("Colour on a colour screen, a grey fade otherwise."),
                        colour = _("Always use the colour palette."),
                        grey   = _("Always use the grey fade."),
                    }
                    local items = {}
                    for _i, value in ipairs(COLOUR_MODES) do
                        items[#items + 1] = {
                            text = labels[value],
                            help_text = hints[value],
                            checked_func = function()
                                return G_reader_settings:readSetting(SETTING_COLOUR, DEFAULT_COLOUR) == value
                            end,
                            callback = function()
                                G_reader_settings:saveSetting(SETTING_COLOUR, value)
                                clear_cache()
                                UIManager:setDirty("all", "full")
                            end,
                        }
                    end
                    return items
                end)(),
                separator = true,
            },
            {
                text = _("Strength"),
                help_text = _("On a colour screen this is how much of the palette colour is laid down; in greyscale it is how far a line fades."),
                sub_item_table = (function()
                    local items = {}
                    local labels = {
                        subtle = _("Subtle"),
                        normal = _("Normal"),
                        strong = _("Strong"),
                    }
                    for _i, value in ipairs(STRENGTH_ORDER) do
                        items[#items + 1] = {
                            text = labels[value],
                            checked_func = function()
                                return G_reader_settings:readSetting(SETTING_STRENGTH, DEFAULT_STRENGTH) == value
                            end,
                            callback = function()
                                G_reader_settings:saveSetting(SETTING_STRENGTH, value)
                                clear_cache()
                                UIManager:setDirty("all", "full")
                            end,
                        }
                    end
                    return items
                end)(),
            },
            {
                text = _("Gradient smoothness"),
                help_text = _("How finely the gradient is stepped. Finer is smoother; even Fine costs very little."),
                sub_item_table = (function()
                    local labels = {
                        fine   = _("Fine"),
                        normal = _("Normal"),
                        coarse = _("Coarse"),
                    }
                    local items = {}
                    for _i, value in ipairs({ "fine", "normal", "coarse" }) do
                        items[#items + 1] = {
                            text = labels[value],
                            checked_func = function()
                                return G_reader_settings:readSetting(SETTING_DETAIL, DEFAULT_DETAIL) == value
                            end,
                            callback = function()
                                G_reader_settings:saveSetting(SETTING_DETAIL, value)
                                clear_cache()
                                UIManager:setDirty("all", "full")
                            end,
                        }
                    end
                    return items
                end)(),
            },
            {
                text = _("Write diagnostics to crash.log"),
                help_text = _("Logs one line per page paint. Turn this on, open a book, then send crash.log."),
                checked_func = function()
                    return G_reader_settings:isTrue(SETTING_DEBUG)
                end,
                callback = function()
                    local on = not G_reader_settings:isTrue(SETTING_DEBUG)
                    G_reader_settings:saveSetting(SETTING_DEBUG, on)
                    _diag_count = 0
                    clear_cache()
                    UIManager:setDirty("all", "full")
                end,
                separator = true,
            },
            {
                text = _("Line shading"),
                sub_item_table = {
                    {
                        text = _("Same fade on every line"),
                        checked_func = function()
                            return tonumber(G_reader_settings:readSetting(SETTING_CYCLE, DEFAULT_CYCLE)) == 1
                        end,
                        callback = function()
                            G_reader_settings:saveSetting(SETTING_CYCLE, 1)
                            clear_cache()
                            UIManager:setDirty("all", "full")
                        end,
                    },
                    {
                        text = _("Cycle three shades"),
                        checked_func = function()
                            return tonumber(G_reader_settings:readSetting(SETTING_CYCLE, DEFAULT_CYCLE)) == 3
                        end,
                        callback = function()
                            G_reader_settings:saveSetting(SETTING_CYCLE, 3)
                            clear_cache()
                            UIManager:setDirty("all", "full")
                        end,
                    },
                },
            },
        },
    }
end

return BeeLine
