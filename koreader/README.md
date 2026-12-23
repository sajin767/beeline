# BeeLine Reader for KOReader

A per-line greyscale reading gradient for KOReader — BeeLine-style line tracking
for a black-and-white e-ink screen.

Built for a jailbroken Kindle, but nothing in it is Kindle-specific: it works on
any device KOReader runs on.

## Install

### On a Kindle

1. Connect the Kindle over USB so it mounts as a drive.
2. Copy the `beeline.koplugin` folder into the KOReader plugins directory:
   ```
   <Kindle drive>/koreader/plugins/beeline.koplugin/
   ```
   That is `/mnt/us/koreader/plugins/` when you are working on the device itself.
   The folder name **must** end in `.koplugin`.
3. Eject safely, then fully quit and reopen KOReader — plugins are only scanned
   at startup.
4. Open a book → **Typeset** tab (the `Aa` icon) → **BeeLine reading gradient**
   → **Enable**.

### On a desktop build (macOS / Linux)

Identical, just against the app's own `koreader/plugins/` directory:

```
cp -R beeline.koplugin /path/to/KOReader.app/Contents/koreader/plugins/
```

Quit and relaunch KOReader afterwards. Note that on macOS the app bundle is
code-signed, so adding files to it breaks the signature — that only matters if
you re-verify it, and it still runs.


Optionally bind it to a gesture: *Settings → Taps and gestures → Gesture manager*
→ pick a gesture → **BeeLine reading gradient**. That is usually faster than
digging through the menu.

## How it looks

Every line of text carries a left-to-right gradient, and the gradient cycles over
three lines so consecutive lines read as visually distinct and the eye gets a
rhythm that carries it from the end of one line to the start of the next.

**On e-ink** the gradient is a grey fade: each line starts crisp black and fades
by an amount that changes every line.

**On a colour screen** (phone, tablet) it uses a real colour palette, the same one
the desktop extension uses:

| Page | Line 1 | Line 2 | Line 3 |
|---|---|---|---|
| Light | black → red | red → blue | blue → black |
| Dark | teal → amber | amber → lavender | lavender → teal |

Settings:

| Setting | What it does |
|---|---|
| **Colour** | `Automatic` uses colour on a colour screen and a grey fade on e-ink. `Colour` / `Greyscale` force it either way. |
| **Strength** | In colour, how much of the palette colour is laid down. In greyscale, how far the far end of a line fades — `Strong` is close to the readability limit on e-ink. |
| **Gradient smoothness** | `Fine` / `Normal` / `Coarse` — the width of each slice, in pixels, so it behaves the same at any font size or margin. Even `Fine` costs about a millisecond a page. |
| **Line shading** | `Cycle three shades` gives the classic BeeLine rhythm. `Same fade on every line` is calmer, for when the cycling is distracting. |

## How it works

The plugin does **not** restyle text, which is what makes it format-independent.
It hooks `ReaderView:paintTo()` and works on the pixels of the page that was just
rendered — so EPUB, FB2, TXT, HTML, PDF, DjVu, CHM and anything else KOReader can
render all take the same code path.

The whole gradient problem reduces to: for each text line, find the vertical extent
of the line and the horizontal extent of its ink, then paint that span as a run of
vertical slices.

The horizontal extent matters more than it looks. An earlier version painted every
line across the whole text column, on the reasoning that the ragged right margin is
blank so it cannot show. That only holds on pure white paper: on a sepia or tinted
page the blend lightens the empty margin too, so what you see is a tinted bar the
full width of each line rather than colour on the words. Finding where each line
actually ends keeps the gradient on the text.

The slice *width* is configured in pixels rather than as a count of slices. A count
cannot work: the same six slices spread over a different number of pixels on every
screen, font size and margin setting, which is what made neighbouring words come out
as flat blocks of different colour instead of a ramp.

### Greyscale

`BlitBuffer:lightenRect(x, y, w, h, by)` blends white over a rectangle at opacity
`by`. On white paper that is a no-op for the background and a fade for the glyphs:
black text `0` becomes `255*by`, white paper `255` stays `255`. KOReader's own
source describes it as making "black text dimmer", and it is C-accelerated via
`BB_blend_rect`. On a dark page the same is done with `darkenRect`.

### Colour

For colour we need the same "affects the ink, not the paper" property, with a hue.
That operation is a **screen** blend:

```
screen(src, dst) = 255 - (255-src)(255-dst)/255
```

`screen(src, white) == white` (paper untouched) and `screen(src, black) == src`
(ink takes the colour exactly). KOReader has no screen-blend rect, but screen is
exactly `invert(multiply(invert(src)))`, and `invertRect` and `multiplyRectRGB`
are both C-accelerated — so each strip costs three cheap rect ops instead of one.

On a **dark page** the analogous operation is a plain `multiplyRectRGB`: the pale
ink takes the colour while dark paper barely moves. `screen` would wash light text
out toward white, which is why the two cases differ.

Because the two modes only differ in which primitive they call, the line detection
is shared — colour costs nothing extra to find the lines.

Line positions come from the pixels themselves — a row "ink" profile — which is
what keeps it engine-independent. Guards stop it from mangling picture pages:

- bands must be at least 4px tall;
- the **median** band height is used to reject outliers, so an illustration that
  reads as one tall band is dropped without needing to know the DPI or font size;
- a page with fewer than 3 plausible bands is left completely alone.

Detected line positions are cached per page, so repaints that do not change the
page (opening a menu, a highlight, a dialog) only pay for the blending, not the
detection. The cache is invalidated whenever KOReader re-lays out the page
(`ReaderView:resetLayout`) — font size, margins, line spacing, rotation.

### Night mode

KOReader's night mode does not change the page pixels. It sets a flag on the
blitbuffer and the display inverts when the buffer is blitted out. Two things
follow, and both have to be handled.

**Reading pixels has to ignore that flag.** `BlitBuffer:getPixel()` *applies* it,
so with night mode on it returns the displayed colour — a white page reads as
black. The blend ops do not apply it: `lightenRect`, `darkenRect`, `invertRect`
and `multiplyRectRGB` all work on the raw stored pixels. Mix that up and detection
and painting end up looking at opposite pages: the plugin decides the page is
dark, takes the dark-page path, and colours the **paper** instead of the ink. That
is what produces hard-edged tinted bars down each line with the text left white on
top of them. The flag is therefore cleared for the whole pass, so detection and
painting see the same pixels.

**The C fast path is gated on that flag.** Those same ops only use C while the
inverse flag is clear (`BlitBuffer:canUseCbb`); with it set they fall back to a
per-pixel Lua loop, which would be seconds per page turn.

The flag is restored the moment the pass finishes, and the restore is guaranteed
even if a blend fails halfway.

One consequence for colour: night mode inverts the finished page, so a colour
gradient displays as its complement — a red-to-blue ramp shows as cyan-to-yellow.
Still a readable gradient, just not the palette above.

## Limitations

- **E-ink ghosting.** A gradient is a lot of new grey levels, so the first paint
  of a page can ghost. A full refresh (or setting `Gradient smoothness` to
  `Coarse`) clears it up.
- **The ramp is linear, not per-character.** The desktop extension interpolates
  every character; here a line is painted in slices, so the colour changes in
  small discrete steps. At the default 8px they are about 4 levels of 255, which
  is below where an edge becomes visible; `Fine` halves that again.
- **Scanned PDFs with no text layer** render as one big image. The band guards
  will usually reject the page, and the plugin does nothing rather than damage it.
  Worth knowing if a page seems to be ignored.
- **Comics and picture books** are left alone by design — there are no text lines
  to find, and recolouring artwork would be destructive.
- **Cost.** Detection samples a grid over the page (roughly 60k pixel reads) and
  the blending is C. On a Kindle this is a few tens of milliseconds per page
  turn, plus the e-ink refresh you were already paying for. Colour costs three
  rect ops per strip instead of one, which is still negligible next to the
  detection.
- The plugin draws on top of rendered pixels, so it is purely visual: it does not
  affect text selection, dictionary lookups, search or highlighting.

## Files

```
beeline.koplugin/
├── _meta.lua   # name + description shown in KOReader
└── main.lua    # hook, line detection, gradient painting, menu
test_logic.lua  # offline tests for detection + painting (LuaJIT, no device needed)
```

## Tests

The detection and painting logic is covered by an offline test that runs against a
mock KOReader and a synthetic framebuffer — no Kindle required:

```
koreader$ luajit test_logic.lua
```

It checks that a synthetic 10-line page yields the right
positions with a monotonic left-to-right ramp and a 3-line shading cycle; that a
dark page switches to `darkenRect`; that a photographic page and a solid image
block are left alone; that nothing is painted while disabled; that KOReader's
night-mode inverse flag is preserved *and* that a night-mode page (a light buffer
with the flag set) still takes the light-page path — the mock's `getPixel()`
applies the inverse exactly as the real one does, which is what makes that
testable; and that a repaint of the same page reuses the cached line positions.

It also covers colour: that `Automatic` picks the palette on an RGB framebuffer
and the grey fade on a greyscale one, that each slice really is the three-op
`invert → multiply → invert` screen blend, that light-mode line 1 ramps from black
toward red and dark-mode line 1 starts on the teal end of the palette, and that
the `Colour` / `Greyscale` overrides win either way.

And the two properties that made the gradient look wrong rather than merely
coarse: that the slices tile a line with no gaps and step by no more than 8 levels
of 255, so the ramp reads as continuous; and that the gradient stops where the
text stops rather than running on to the page margin.

There is a second harness that runs the plugin against the *real* blitbuffer from a
KOReader build, which plain LuaJIT cannot do:

```
koreader$ DYLD_FALLBACK_LIBRARY_PATH="$PWD/libs" ./luajit /path/to/koreader/probe_blitbuffer.lua
```

Use `LD_LIBRARY_PATH` instead of `DYLD_FALLBACK_LIBRARY_PATH` on Linux, or set
`KOREADER_HOME`. It prints what each primitive does to paper and ink, then what
the plugin produces along one text line — including a ragged page, where the ink
samples should stop at the end of the text and the paper sample should match an
untouched page. That is how the screen blend was confirmed to leave
`rgb(255,255,255)` paper alone while turning black ink into the palette colour, and
how the rendered output was dumped to images and looked at.

