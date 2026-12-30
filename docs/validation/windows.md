# Windows screen saver checks

## Build

From the project root, use Go 1.23 or newer, Python 3.9 or newer and
Node.js 20 or newer. The first build downloads the modules pinned in
`go.mod` and `go.sum`. Cross-compiling requires no Windows SDK.

```sh
node --test tests/matrix.test.js tests/preview.test.js
go test -count=1 -cover ./windows
python3 -B windows/build.py
python3 -B tests/test_windows_dist.py
```

The builder runs host-independent tests, vets both Windows targets, compiles
their test executables and packages the GUI programs. It reopens both ZIPs
and checks the contents, PE architecture, GUI subsystem and embedded assets.
The distribution test rejects malformed, mislabelled and incomplete images.
The build prints SHA-256 checksums. Only the ZIPs are distribution artifacts.

| Output in `build/windows/` | Target |
| --- | --- |
| `Matrix-v1-windows-x64.zip` | 64-bit Intel and AMD PCs |
| `Matrix-v1-windows-arm64.zip` | Windows on Arm |

With Playwright CLI available, run `node tests/windows-ui.mjs`. The test loads
the generated pages in headless Chromium, substitutes the WebView2 message
receiver and exercises the settings and both animation modes. Screenshots,
the accessibility tree and the generated pages go to `build/windows/ui/`.
This checks browser behaviour independently of the Windows host.

## Automated Windows checks

[Windows screen saver](../../.github/workflows/windows.yml) runs for relevant
pushes and pull requests, or manually from Actions. A single Linux job tests
the renderer and builds both archives. Three Windows jobs run in parallel
on native x64, native ARM64 and x64 under Windows 11 Arm emulation. Each
checks the OS, test process and packaged PE architecture, verifies the
artifact hashes and uses the installed Microsoft WebView2 runtime.

The native WebView2 suite exercises all sliders and switches, nine character
sets, five colours, selection guards, Defaults, OK, Cancel and Escape. It
checks preview movement, saves to a temporary profile and reloads from disk.
The packaged tests run the extracted screen saver, reject invalid arguments,
check duplicate configuration launches and look for moving crimson pixels
after saving a non-default colour. They verify preview resizing and teardown,
full-screen geometry, keyboard and mouse dismissal and clean exits.
Pixels come from the saver window itself. On hosted Arm runners where
Windows keeps WWAHost in front, the tests require Windows to record session
input and the saver to exit. They do not assert foreground focus there.

The disposable runners also invoke the Windows **Install** verb. The check
requires an animated Control Panel preview of the same executable. It closes
the dialog without applying a permanent selection and waits for the preview
process to exit before restoring the previous user settings. These checks do not wait for the system idle timeout.

To verify a release download, put the ZIPs and `SHA256SUMS.txt` from the
same release together and run `shasum -a 256 -c SHA256SUMS.txt`. On Windows
compare `Get-FileHash .\Matrix-v1-windows-x64.zip` with the corresponding
line. The checksums detect differences from the published files. They are
not a code signature.

## Local Windows checks

On a spare Windows desktop with WebView2, run the test executable matching
the package. For example, from the repository root in PowerShell on x64:

```powershell
$env:MATRIX_WINDOWS_SMOKE = "1"
$env:MATRIX_WINDOWS_HOST = "X64"
$env:MATRIX_WINDOWS_TARGET = "x64"
$env:MATRIX_WINDOWS_ZIP = "build/windows/Matrix-v1-windows-x64.zip"
.\build\windows\x64\windows.test.exe '-test.v' '-test.timeout=360s'
```

These settings apply to the current PowerShell session. On Windows 11 Arm,
set the host to `ARM64`. Use `arm64` for the target, ZIP and test directory
to run natively, or keep `x64` for emulation. Leave the desktop idle while
the test sends a function key and a mouse movement. Installation is restricted
to the hosted workflow.

## Additional device checks

Extract the matching ZIP to check the following on physical displays.
Keep Windows sign-in and power settings unchanged.

1. Right-click `Matrix v1.scr`, choose **Configure** and change the sliders,
   scripts, colours and toggles. Select each of the nine character sets
   alone and try each of the five colours. Inspect the moving preview for
   missing glyphs, replacement boxes and incorrect colours. Check
   Cancel, Escape, Defaults and OK, then reopen to verify persistence. Opening
   Configure twice should bring forward the existing window.
2. Choose **Install** and select Matrix v1. Confirm the miniature preview
   animates without taking focus and stops when the selection changes.
3. Start **Preview**. Check that all screens turn black before the rain starts.
   Check every monitor, including a secondary display to
   the left and displays with different scaling. Check distinct colours, then
   enable **Same colour on each screen** and verify one shared colour.
4. Verify keyboard and mouse input dismiss all windows, including during
   startup. Repeat after idle activation, display changes and sleep. Check
   Task Manager for leftover saver processes after preview and dismissal.
5. Select the previous screen saver and apply before removing the test copy.

Preferences live in `%APPDATA%\Matrix v1\settings.json`. The WebView2 user
data folder is `%LOCALAPPDATA%\Matrix v1\WebView2`. A missing runtime should
produce guidance in Configure and exit quietly in the other modes.
