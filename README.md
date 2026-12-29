# Matrix v1

A macOS screen saver of digital rain. Characters stay in their cells and falling
drops light them, each with a white tip and a fading trail. The rain mixes Latin
letters, digits and symbols with half-width katakana, Cyrillic, Greek, kanji,
Hangul, Devanagari and Hebrew.

The look follows Jahobr's
[Digital rain animation](https://commons.wikimedia.org/wiki/File:Digital_rain_animation_medium_letters_shine.gif)
generator (Wikimedia Commons, CC0).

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
```

[docs/validation/matrix-v1.md](docs/validation/matrix-v1.md) covers what the
checks establish, how to measure CPU and memory, and what to confirm by hand.

## Layout

- `page/` is the animation: a canvas page the saver loads from its bundle.
- `src/` is the native view that hosts the page, and the options sheet.
- `tests/` holds the page tests, the offscreen host that loads the built saver,
  and the CPU and memory sampler.
