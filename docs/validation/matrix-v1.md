# Matrix v1: build, check, measure and install

Run everything from the project root on macOS 12 or newer with the Xcode
command-line tools, Node.js 20 or newer and Python 3.9 or newer. The native
checks need a logged-in session with a display.

## Commands

- `make build` assembles `build/Matrix v1.saver` for arm64 and x86_64 from
  `src/`, `page/`, `Info.plist` and `thumbnail.tiff`, signs it locally without
  a signing identity and runs `make verify`. Rebuild after any change.
- `make verify` checks the property list, both architectures and the signature.
- `make test` rebuilds, then runs the page tests, the sampler tests and the
  offscreen host. It takes about a minute. `make test ARCH=x86_64` runs the
  Intel slice through Rosetta; the host logs which slice it is checking.
- `node --test --experimental-test-coverage tests/matrix.test.js` checks page
  coverage: keep functions at 100% and lines at or above 99.76%.
- `MATRIX_EVIDENCE=/an/existing/folder make test` also saves the canvas, a
  preview at the default and at the smallest glyph size, one composited
  snapshot per display and the options sheet in light and dark appearance.
  Look at them after changing the page or the sheet. The `characters-<id>.png`
  images show each actual renderer atlas at 34 pt for glyph inspection.
- `make thumbnail` redraws `thumbnail.tiff` from the built saver. Rebuild
  afterwards to include it.
- `make measure LOOK="8 100 100"` measures CPU and memory for a glyph size,
  glow and speed. It uses the bundle as built and does not rebuild it, and
  runs the same slice as `make test`; the JSON line names it.
- `build/check "$PWD/build/Matrix v1.saver" render <png> <size> <glow> <width>
  <height> <ticks>` saves one frame of seeded rain, the same in every build, and
  prints the page's time per tick and its renderer. With WebGL2 that time is
  the submission only; the GPU's work is not in it. Render two builds and diff
  the images per channel to compare them; wrap the run in the shared lock like
  the other checks. `make test` compares the two renderers itself (see
  "Renderer").
- `make install` copies the built saver to `~/Library/Screen Savers`.

## What the offscreen host establishes

`tests/CheckSaver.m` loads the built bundle into windows placed off screen, in
real WebKit:

- stored settings are snapped, clamped and filtered, and reach the page;
- nine selectable character sets, their canonical ordering and invalid-value
  fallback, with each single-set showing drawing only its selected alphabet;
- the colour rule, both as a pure function and with four copies on three
  displays, and a copy that starts on no display, reaches one and leaves it;
- the same-colour option: every copy agrees, each showing picks again, and
  the option can be switched while the saver shows;
- starting, repeat starts, resizing, a lost renderer, the session unlock, the
  input-age release and a fresh restart, for full-size and preview copies;
- a preview with the grid of its full screen, down to the smallest glyphs;
- every page draws with WebGL2 and its copy logs `renderer=webgl2`; the rain
  goes on after its GPU context is lost and restored; a context that stays
  lost, a restore whose shaders fail, and a page with WebGL2 hidden each end in
  2D rain of the right colour that keeps falling, logged as `renderer=2d`;
- seeded frames from the two renderers agree within recorded bounds, full-size
  at 8 and 34 pt and as an 8-point preview (see "Renderer");
- the options sheet's 31 controls, including nine character tick-boxes in three
  rows, both last-ticked rules, layout, Cancel, OK and Defaults, presented with
  `beginSheet:completionHandler:` as the system host does and as a plain window;
- ten frames a second for 12 s in windows WebKit considers hidden, and
  composited snapshots that keep changing.

It cannot establish the lock screen, the sheet inside System Settings, or the
colours on the real displays. See "By hand", and the log under "Colours across
displays" for what the real host did.

## Renderer

The page draws with WebGL2 when the web view offers it: each cell is one
instanced quad of its atlas tile, packed into four bytes a tick, and the
colour, white tips, glare and glow are shader passes. Otherwise it draws on a
fresh canvas with the 2D renderer, one image per lit cell, which costs several
times the CPU at small glyph sizes. The page swaps in the 2D renderer when:

- WebGL2 is missing or its shaders fail at start;
- a resize ends with a GL error or an incomplete layer framebuffer, checked
  once per resize and never per frame;
- a lost context's restore cannot rebuild the programs;
- a lost context stays away for two seconds' worth of ticks at the speed
  setting (20 at the default). Ticks are counted, not timers, because WebKit
  throttles timers in the saver's window. A context back in time keeps WebGL2.

`window.matrixRenderer` names the renderer in use, and a tick returns the new
name once after a later change, for the view to log. When the 2D renderer
cannot be set up either, because a canvas refuses its 2D context, the name is
`none`, nothing is drawn and the page does not throw: each tick tries the
set-up again, once, and the first that succeeds draws and names `2d`. This
path runs only in the page tests, with a fake canvas that refuses contexts;
the host has no way to make WebKit refuse one. The WebGL canvas keeps no
drawing buffer, which saves about 40 MB a copy; `window.matrixRedraw()` draws
the current frame again, without a tick, for a check to read in the same
evaluation.

The Renderers group draws 20 ticks of the same seeded rain, glow 100, with
each renderer and compares them pixel by pixel; a pixel's difference is its
largest channel difference. Measured on an M1-generation Apple silicon Mac, with the bounds it asserts:

| Look | Canvas | Over 2 levels (bound) | Over 32 levels (bound) | Largest |
| --- | --- | --- | --- | --- |
| Full-size, 8 pt | 3024 × 1964 | 0.73% (1.5%) | 0.008% (0.05%) | 50 |
| Full-size, 34 pt | 3024 × 1964 | 0.91% (1.5%) | 0% (0.05%) | 15 |
| Preview, 8 pt | 640 × 360 | 2.07% (3.5%) | 0.24% (0.5%) | 94 |

Every pixel over 32 levels lies beside a white tip: in the glare around
full-white tips at full size, where the WebGL2 halo is slightly tighter, and
on the tips themselves in the preview, brighter or dimmer by turns. Side by
side at their real sizes the frames look the same. Each break in the table
below put at least 7.5% of pixels over 2 levels and 0.9% over 32, at every
look.

## Test rules

- Never post a distributed notification. A posted `com.apple.screensaver.*` or
  unlock name reaches every saver on the Mac. The host calls the view's handler
  directly instead.
- Run one WebKit host at a time. Two at once slow each other and can fail a
  page load or a frame rate. When several sessions share the Mac, wrap each
  `make test`, `make measure` and `build/check` run in the shared lock:
  `lockf -t 1800 /tmp/matrix-v1-heavy.lock <command>`.
- The test subclass replaces four things the view reads from its
  surroundings: the age of the last input, the settings store (kept in memory),
  the display key and visibility. The real saver's settings are never read or
  written, and a run leaves nothing in `~/Library/Preferences`.
- Do not evaluate JavaScript during the cadence run. A query can wake a
  suspended page and hide a freeze.
- A WebGL canvas reads back only in the task that drew it. Read it in the same
  evaluation as `matrixRedraw()`, which draws the current frame again without
  a tick. Read pixels with `readPixels`: copying the canvas into a 2D canvas
  kept about 30 MB a copy alive and added 260 MB to `make measure`.
- Savers share one host process, so Objective-C class names must be unique to
  this bundle.
- A behaviour check is accepted once a build with that behaviour broken fails
  it. Breaks to repeat after touching the code they cover:

  | Break | Check that must fail |
  | --- | --- |
  | Count every colour as unused, or skip the same-display rule | Colour choice |
  | Report no display for a copy whose window is on one | Surroundings |
  | Return early from every repeat start | Preview |
  | Drop the display check in `-animateOneFrame`, or skip it when the copy leaves its display | Displays, or Copies on no display |
  | Let a copy on no display hold a colour back | Copies on no display, in about one run in a thousand not |
  | Compare displays so that two copies on none differ | Full-size |
  | Keep a stopped copy's colour, or count copies with no colour | Displays, or the lifecycle's unlock cleanup |
  | Do not list copies at init | Displays |
  | Ignore the same-colour option, pick the shared colour on every start, never pick it again, or keep an old pick when the option is switched on | Same colour |
  | Skip reading, showing or storing the same-colour option | Settings or Options sheet |
  | Ignore character selection when reading, passing or drawing settings | Settings, Characters or Options sheet |
  | Ignore speed, colour or the preview flag when starting the page | Look settings, Full-size or Preview |
  | Let the last colour or character set be cleared; save on Cancel or on Defaults; skip a stored value or the announcement on OK; leave the sheet up | Options sheet |
  | Stop on another session's unlock, or ignore this session's | Full-size |
  | Skip the reload after a lost renderer | Full-size |
  | Release on a single input, release previews, or keep input from before a repeat start | Full-size or Preview |
  | Evaluate nothing in `-animateOneFrame` | Full-size: "Rain froze" |
  | Ignore visibility; ignore the one-second grace; suppress without another visible copy; suppress previews | Hidden copies: pure visibility rule (each break checked separately) |
  | Never resume a suppressed copy; delay resumption | Hidden copies: fallback must resume immediately (each break checked separately) |
  | Count a visible preview as covering its display; give a hidden copy its page back on a repeat start | Hidden copies |
  | Keep the grace running while the cover is lifted, so a flickering report rebuilds the page | Hidden copies |
  | Let a hold pass when a copy has no page at the start, stops, or keeps drawing when it should yield | `make measure` (the hold fails) |
  | Draw with the 2D fallback where WebGL2 works | Every page check: "The page must draw with WebGL2" |
  | Log a fixed renderer name, or none, at page start | Full-size: "Expected the log line … renderer=…" |
  | Keep the GPU renderer when WebGL2 is unavailable | Full-size: "The page did not fall back to the 2D canvas" |
  | Skip rebuilding after a restored GPU context | Full-size, after the restore: "Expected a correctly scaled canvas raining in green" |
  | Rebuild a restored context without falling back when it fails | Full-size: "A failed GPU restore kept the canvas black" |
  | Wait for a lost context forever | Full-size: "A GPU context that stayed lost kept the canvas black" |
  | Return nothing from the tick after a swap, or ignore it in the view | Full-size: "Expected the log line … renderer=2d" |
  | Swap the atlas-index bytes, read the wrong brightness byte in a pass, ignore mirror in the GPU atlas, change a GPU glow gain, or drop the tips pass | Renderers, at each of its three looks (each break checked separately) |
  | Any single change to the rain rules or settings parsing, to the 2D renderer's glow weights or compositing order, or to the bytes, draw order, blending and glow gains the GPU renderer hands WebGL in `page/matrix.js` | `tests/matrix.test.js`; the shader sources only run in the Renderers group |
  | Skip the GL error or framebuffer check at resize, excuse no lost context, miscount the lost ticks, or react to a replaced canvas's events | `tests/matrix.test.js` |
  | After a 2D set-up fails: keep the old name, rethrow, or skip the retry; skip naming the renderer on success; accept a refused context; take the visible canvas's context at construction | `tests/matrix.test.js` (each break checked separately; page tests only) |

## Colours across displays

The contract, in `+matrixColourFrom:forDisplay:taken:`: a display keeps the
colour of a copy already drawing on it while that colour is still ticked.
Otherwise the copy draws at random from the ticked colours that the fewest
other displays use. A running copy keeps its page, and so its colour, through
repeat starts unless its settings or display change.

With `SameColour` on, that rule is skipped. Every copy takes its colour from
one random pick held by the process, so copies agree in whatever order they
start. The pick is drawn again when a copy starts while no copy is showing a
shared colour, which gives each showing of the saver its own.

All copies live in one host process, so the rule needs only an in-memory list
of the copies. A copy's display is the `NSScreenNumber` of its window's
screen. macOS can start a copy before its window is on a display: that copy
holds no colour back, since nothing shows it, and picks again when it
reaches, changes or leaves a display.

On macOS 26 the real host ran five to eight copies on a three-display
Mac (its log of 2026-12-28): three or four on one display and one or
two on each of the others, every one already on its display when it
started. Copies on one display share its colour instead of using colours up;
in that log the three displays always differed with three colours ticked. To
see what the real host did after an activation:

```zsh
/usr/bin/log show --info --last 10m \
  --predicate 'subsystem == "local.matrix-v1.screensaver"'
```

Each started copy logs
`start display=<key> colour=<name> shared=<0|1> preview=<0|1> visible=<0|1>`. Copies with
the same display key must show the same colour, and different keys different
colours while enough colours are ticked; with `shared=1` every copy must show
the same one. `display=(null)` means the
copy was on no display when it started; a second line follows once it is.

Each page start, including the reload after a lost renderer, logs
`renderer=<webgl2|2d|none>` once the page has loaded: `webgl2` is the GPU
renderer, `2d` the fallback, and `none` a page that cannot draw (yet) or did
not start. A page whose renderer changes later logs the new name on its next
tick: `renderer=2d` after a GPU failure, or `renderer=none` and then
`renderer=2d` once a 2D set-up that failed succeeds. In a real showing every
copy should log `renderer=webgl2` and nothing after it; `2d` means the host
withheld WebGL2 or the GPU failed, and the saver then costs what the 2D
renderer did; `none` with no later `2d` means a black copy.

## Hidden copies

A fresh start creates a page immediately. A full-size animating copy releases
its web view once it has been covered for one second of system uptime: hidden,
for all of that second, while another full-size animating copy on its display
reported visible. The second starts again whenever the cover lifts, so a
report that flickers leaves the page alone. A copy without its page stays
black and animating, retains its colour and display membership, and continues
checking input, settings and display changes; a repeat start with nothing
changed leaves it as it is. The next frame recreates its page immediately when
it becomes visible or no other full-size copy reports visible. Previews and
copies on no display always draw, and a visible preview does not stand in for
its display. When visibility is unavailable (all copies report hidden), every
copy draws as before.

The overridable `matrixIsVisible` reads `NSWindowOcclusionStateVisible`.
The probe supplies visibility explicitly, defaulting to hidden. `Hidden copies`
checks the pure rule and real WebKit transitions, unchanged colours, a short
hidden blip, fallback, swaps, previews, isolated displays, restart and settings.
A retained removed page's tick counter must stop advancing.

Transitions log `drawing=<0|1> visible=<0|1> display=<key>`. About one second
after starting, each copy logs its window's raw `occlusionState`,
`isOnActiveSpace`, `isVisible`, level and number. These distinguish the window
properties the host actually reports from the visibility hook used by tests.

`make measure VISIBLE=one` models one visible copy per display and five hidden
copies. Plain `make measure` keeps all eight drawing, with none reporting
visible. The JSON names the mode as `visible` (`none` or `one`); a suppressed
copy reports zero frames per second. Both modes sample after the same settling
period and use the same eight sizes and displays. The hold fails, and so
measures nothing, unless every copy starts with a page showing rain and ends
as its mode expects: a page that has ticked for each copy that should draw
(all eight, or three) and no page for the five that yield. It does not check
that the ticks kept coming; read that from the JSON, where each drawing copy
should show the speed setting's frames a second.

For one real showing on three displays, read the lifecycle log above. Group
start and window diagnostic lines by copy pointer and display key. Look for
one or more visible copies per display, followed after the grace by
`drawing=0 visible=0` only for hidden copies on that display. Visible copies
must keep drawing; switching visibility must produce `drawing=1` at the next
frame with the same colour. If every copy reports hidden, expect no suppression
and the former workload. Check the three displays still fill with moving rain;
the offscreen host cannot establish the real host's visibility reporting.

## Settings

Settings live in `ScreenSaverDefaults` under the module name
`local.matrix-v1.screensaver`. In the sandboxed host that is
`~/Library/Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library/Preferences/ByHost/local.matrix-v1.screensaver.<id>.plist`;
read it with `plutil -p`. Every start reads the settings again. A save is
announced only inside the process that showed the sheet; copies elsewhere pick
the change up at their next start. In the real host's log of 2026-12-28 the
display copies restarted in the newly ticked colours within a second of a save.

Defaults are 8 pt glyphs (limits 8 to 56), 100% glow, 100% speed,
green, mirrored characters, separate display colours and all nine character
sets: Latin A–Z; digits and symbols; katakana; Cyrillic; Greek; kanji; Hangul;
Devanagari; Hebrew. Existing stored sizes are preserved. Character selections
use the `Characters` array of ids; missing or unusable selections enable all nine.

## CPU and memory

`make measure` starts a fresh host with eight copies, the most the real host
was seen to run with three displays, in windows of 1512 × 982 (four) and 1920 × 1080
(four) at 2×, lets them settle for 6 s, then reads CPU time over
20 s and the group memory footprint for the host and its own WebKit services.
Close other heavy work first. CPU time includes the WebKit GPU process but
says nothing about GPU power. Each command the sampler runs has 10 s, the host
holds its copies long enough for the slowest one, and a host that hangs is
killed after 71 s.

To compare two builds, alternate them and give both the same check host:
`python3 -B tests/measure.py arm64 <check host> <saver bundle> <glyph size>
<glow> <speed> [none|one]`, each run under the shared lock. Discard and repeat
a run whose drawing copies fall short of the speed setting's frames a second
when the others at that look hold it: something else had the CPU.

Reference figures for eight copies on the arm64 slice of an M1-generation Apple silicon Mac,
2026-12-28, while it ran other work (load average 6 to 8 at each
start). "2D" is version 1.0, which drew every copy on a 2D canvas. "WebGL2" is
version 1.1 with every copy drawing, and "one visible" is 1.1 with one visible
copy on each display and five yielding (`VISIBLE=one`). The builds alternated,
three runs each; GPU busy is the IO registry's "Device Utilization %" for the
whole Mac during the run. Treat differences under a tenth of a core as noise.

| Glyph size, glow, speed | Build | CPU cores | Memory | GPU busy | Processes |
| --- | --- | --- | --- | --- | --- |
| 8 pt, 100%, 100% (default) | 2D | 2.30 to 2.41 | 1.48 to 1.51 GB | 58 to 68% | 11 |
| | WebGL2 | 0.21 to 0.25 | 1.44 to 1.45 GB | 16 to 18% | 11 |
| | one visible | 0.08 to 0.13 | 0.63 GB | 7 to 9% | 6 |
| 34 pt, 100%, 100% | 2D | 0.51 to 0.52 | 1.50 GB | 34 to 39% | 11 |
| | WebGL2 | 0.20 to 0.24 | 1.52 to 1.53 GB | 15% | 11 |
| | one visible | 0.09 to 0.14 | 0.66 to 0.67 GB | 8 to 9% | 6 |

The 2D figures at 8 pt are six runs: three through the check host of that
build and three through the 1.1 check host, which agreed. One 34 pt 2D run was
discarded and repeated: the load average reached 26 and its copies drew 7.7
frames a second.

Single runs at other looks, every copy drawing:

| Glyph size, glow, speed | 2D: CPU cores, memory | WebGL2: CPU cores, memory | Frames a second |
| --- | --- | --- | --- |
| 34 pt, 0%, 100% | 0.29, 1.36 GB | 0.16, 1.37 GB | 10 |
| 20 pt, 100%, 100% | 0.68, 1.45 GB | 0.21, 1.47 GB | 10 |
| 12 pt, 100%, 100% | 1.32, 1.46 GB | 0.21, 1.45 GB | 10 |
| 34 pt, 100%, 300% | 1.49, 1.50 GB | 0.50, 1.55 GB | 30 |
| 8 pt, 150%, 300% | 3.40, 1.49 GB | 0.61, 1.44 GB | 2D 9 to 14 of 30; WebGL2 30 |

With WebGL2 the CPU cost is about 0.2 cores at 100% speed whatever the glyph
size, and it follows the speed. The 2D renderer redraws one image per lit
glyph, so its cost follows the number of glyphs times the speed, and at the
smallest glyphs and top speed it misses two frames in three.

WebGL2 does not lower memory: each copy still has its own WebContent process
and canvas buffers, and the totals stay within 4% of the 2D build's. Memory
falls only when hidden copies give up their pages, by about 160 MB a copy.
Whether the real host's hidden copies report themselves hidden has not been
established (see "Hidden copies"); if they all report the same, the WebGL2
rows apply.

CPU time leaves out WindowServer and the work done on the GPU itself. The
offscreen host is not the real saver host, and builder and measurement ran
under one account, so these are local reproductions. When a frame is still
being drawn the next one is skipped, which bounds the worst case at about one
core per copy. A preview draws the grid of its full screen; its cost while
Screen Saver settings are open has not been measured. For comparison, the
GitHub Matrix saver's own `make memory` reported 374 MB for two copies on the
same day.

## Install, update and remove

- Close System Settings before replacing an installed copy; `make install`
  refuses a replacement while it is open. The whole bundle is replaced, which
  keeps the signature valid. A first install replaces nothing and can go
  ahead; reopen Screen Saver settings to see the new saver.
- A running host keeps the code it loaded. After replacing an installed build,
  restart each stale `legacyScreenSaver` host while no saver is on screen:
  `pgrep -x legacyScreenSaver` lists them, `lsof -p <pid>` shows the bundle a
  host has loaded, and `kill <pid>` ends it. macOS starts a new host when one
  is next needed. Other savers share that host.
- To remove the saver, close System Settings and delete
  `~/Library/Screen Savers/Matrix v1.saver`.

## By hand

These need the real host:

- In Screen Saver settings, select Matrix v1 and open Options. The sheet
  opens, Cancel and OK close it, and the preview takes the new look after OK.
- Start the saver on every display. Rain fills each display, the colours
  differ when enough are ticked, and input dismisses it at once.
- Tick "Same colour on each screen" and start it again. Every display shows
  one colour, and not always the same one from one showing to the next.
- After a few activations, read the log as above.
