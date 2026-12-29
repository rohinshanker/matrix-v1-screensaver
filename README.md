# Matrix v1

A macOS screen saver of digital rain. Characters stay in their cells and falling
drops light them, each with a white tip and a fading trail. The rain mixes Latin
letters, digits and symbols with half-width katakana, Cyrillic, Greek, kanji,
Hangul, Devanagari and Hebrew.

The look follows Jahobr's
[Digital rain animation](https://commons.wikimedia.org/wiki/File:Digital_rain_animation_medium_letters_shine.gif)
generator (Wikimedia Commons, CC0).

## Preview

[Try the rain in a browser](https://rohinshanker.github.io/matrix-v1-screensaver/).
The page is a preview of the look with the same options; the saver itself is
the download below.

## Download

For macOS 12 or newer:

- [Matrix v1 for Apple silicon](https://github.com/rohinshanker/matrix-v1-screensaver/releases/latest/download/Matrix-v1-apple-silicon.zip)
  (M1 and later)
- [Matrix v1 for Intel](https://github.com/rohinshanker/matrix-v1-screensaver/releases/latest/download/Matrix-v1-intel.zip)

Unzip, double-click `Matrix v1.saver` and let System Settings install it. The
builds are signed ad hoc and not notarised by Apple, so macOS may refuse to
load a downloaded copy. If it does, either allow it under System Settings,
Privacy & Security, "Open Anyway", or clear the download flag yourself:

```zsh
xattr -dr com.apple.quarantine ~/Library/Screen\ Savers/Matrix\ v1.saver
```

## Options

Screen Saver settings, then Options:

| Option | Range | Default |
| --- | --- | --- |
| Glyph size | 8 to 56 pt | 8 pt |
| Glow | 0 to 150% | 100% |
| Speed | 25 to 300% | 100% (ten rows a second) |
| Characters | any of the nine character sets | all nine |
| Colours | any of green, amber, ice blue, crimson, violet | green |
| Same colour on each screen | on or off | off |
| Mirror characters | on or off | on |

Each display picks one of the ticked colours at random when the saver starts.
Displays take different colours while there are enough ticked colours to go
round; with fewer, the colours are shared as evenly as possible. With "Same
colour on each screen" ticked, every display shows one colour instead, picked
at random each time the saver comes up.

## Build, test, install

Needs macOS 12 or newer with the Xcode command-line tools, Node.js 20 or newer
and Python 3.9 or newer.

```zsh
make test      # build, then run the page, sampler and offscreen saver checks
make install   # copy the built saver to ~/Library/Screen Savers
make dist      # build and check the two release zips in build/dist
```

[docs/validation/matrix-v1.md](docs/validation/matrix-v1.md) covers what the
checks establish, how to measure CPU and memory, and what to confirm by hand.
macOS runs several copies of a saver at once; eight at the defaults measured
about 0.2 CPU cores and 1.4 GB on an M1-generation Apple silicon Mac, in the test host.

## Layout

- `page/` is the animation: a page the saver loads from its bundle and draws
  with WebGL2, or on a 2D canvas where WebGL2 is missing.
- `src/` is the native view that hosts the page, and the options sheet.
- `preview/` is the browser preview published with GitHub Pages.
- `tests/` holds the page tests, the offscreen host that loads the built saver,
  and the CPU and memory sampler.
