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

## On each Windows architecture

Use a Windows desktop with the WebView2 Evergreen Runtime. From the source
tree in PowerShell, run the native test executable matching the machine.
For ARM64, replace `x64` below with `arm64`.

```powershell
$env:MATRIX_WINDOWS_SMOKE = "1"
.\build\windows\x64\windows.test.exe -test.v -test.timeout=60s
Remove-Item Env:MATRIX_WINDOWS_SMOKE
```

The smoke test creates a hidden window, loads the settings and rain through
WebView2, and saves a changed value in a temporary profile. The test needs
no installation. It does not cover the Windows screen saver control panel.

Before release, extract the matching ZIP and check the following on both
architectures. Keep Windows sign-in and power settings unchanged.

1. Right-click `Matrix v1.scr`, choose **Configure** and change the sliders,
   scripts, colours and toggles. Confirm the live preview changes. Check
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
