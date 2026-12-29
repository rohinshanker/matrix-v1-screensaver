# Matrix v1 screen saver

A screen saver for macOS and Windows inspired by Jahobr's [digital rain animation](https://commons.wikimedia.org/wiki/File:Digital_rain_animation_medium_letters_shine.gif)

the [github page](https://rohinshanker.github.io/matrix-v1-screensaver/) has a live preview with available customizations. 

## download links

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

## Windows test builds

The Windows port builds one `Matrix v1.scr` for 64-bit Intel and AMD PCs
(x64) and another for Windows on Arm (ARM64). Both use the same animation as
the Mac saver. They require the [WebView2 Evergreen Runtime](https://developer.microsoft.com/microsoft-edge/webview2/).

Run `python3 windows/build.py` from the repository root with Python 3.9+ and
Go 1.23+ to create both ZIPs in `build/windows/`. Extract the matching ZIP
to a permanent folder. Right-click the unsigned `.scr` and choose **Configure**,
**Test** or **Install**. See the [Windows checks](docs/validation/windows.md)
before distributing a build.

## Options

On macOS, open Screen Saver settings and choose **Options**. On Windows,
choose **Settings** in Screen Saver Settings.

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

## macOS build, test and install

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
about 0.2 CPU cores and 1.4 GB on an M1-generation Apple silicon Mac, in the
test host.

## Layout

- `page/` is the animation: a page the saver loads from its bundle and draws
  with WebGL2, or on a 2D canvas where WebGL2 is missing.
- `src/` contains the macOS host and options sheet.
- `windows/` contains the Windows host, settings dialog and packaging script.
- `preview/` is the browser preview published with GitHub Pages.
- `tests/` holds the page tests, the offscreen host that loads the built saver,
  and the CPU and memory sampler.
