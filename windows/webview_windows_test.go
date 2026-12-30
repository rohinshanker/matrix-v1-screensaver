package main

import (
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
	"unsafe"

	"github.com/wailsapp/go-webview2/pkg/edge"
	"github.com/wailsapp/go-webview2/webviewloader"
	"golang.org/x/sys/windows"
)

func testWebCache(t *testing.T) string {
	t.Helper()
	// WebView2 may retain profile locks briefly after its controller closes.
	cache, err := os.MkdirTemp("", "matrix-webview-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		deadline := time.Now().Add(10 * time.Second)
		for {
			err := os.RemoveAll(cache)
			if err == nil {
				return
			}
			if time.Now().After(deadline) {
				t.Errorf("remove WebView2 profile %s after controller shutdown: %v", cache, err)
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	})
	return cache
}

// Exercise the real settings document and production save/cancel bridge. One
// private WebView2 controller serves all sweeps and reloads; no OS input is sent.
func TestWebView2Settings(t *testing.T) {
	if os.Getenv("MATRIX_WINDOWS_SMOKE") != "1" {
		t.Skip("requires a Windows desktop with the WebView2 Runtime")
	}
	// Fail without opening the production error dialog when the runtime is absent.
	version, err := webviewloader.GetAvailableCoreWebView2BrowserVersionString("")
	if err != nil || version == "" {
		t.Fatalf("WebView2 Runtime required: version=%q error=%v", version, err)
	}
	t.Setenv("AppData", t.TempDir())
	t.Setenv("LocalAppData", testWebCache(t))
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != windows.Errno(1) {
		t.Fatal(err)
	}
	defer windows.CoUninitialize()

	class, _ := windows.UTF16PtrFromString("STATIC")
	hwnd, _, err := hostCreateWindow.Call(0, uintptr(unsafe.Pointer(class)), 0, hostWSPopup,
		0, 0, 590, 660, 0, 0, 0, 0)
	if hwnd == 0 {
		t.Fatal(err)
	}
	defer hostDestroyWindow.Call(hwnd)
	closes := 0
	view, err := newView(hwnd, Configure, defaultSettings(), "#00ff00", func() { closes++ })
	if err != nil {
		t.Fatal(err)
	}
	defer view.close()
	view.resize()
	// Keep the native window hidden and do not focus it on navigation.
	view.web.NavigationCompletedCallback = nil

	var report struct {
		Kind   string `json:"kind"`
		Detail string `json:"detail"`
		Phase  int    `json:"phase"`
	}
	var failure, progress, bridgeMessage string
	done := false
	phase := 0
	bridgeCalls := 0
	productionBridge := view.web.MessageCallback
	view.web.MessageCallback = func(message string, sender *edge.ICoreWebView2, args *edge.ICoreWebView2WebMessageReceivedEventArgs) {
		if payload, ok := strings.CutPrefix(message, "matrix-test:"); ok {
			if err := json.Unmarshal([]byte(payload), &report); err != nil {
				failure = "invalid test report: " + err.Error()
				return
			}
			if report.Phase != phase {
				failure = fmt.Sprintf("stale report from phase %d during %d", report.Phase, phase)
				return
			}
			switch report.Kind {
			case "error":
				failure = report.Detail
			case "progress":
				progress = report.Detail
			case "done":
				done = true
			default:
				failure = "unknown test report kind: " + report.Kind
			}
			return
		}
		bridgeCalls++
		bridgeMessage = message
		productionBridge(message, sender, args)
	}
	timer, _, err := hostSetTimer.Call(hwnd, 1, 50, 0)
	if timer == 0 {
		t.Fatal(err)
	}
	defer hostKillTimer.Call(hwnd, timer)

	want := Settings{Size: 37, Glow: 75, Speed: 175, Mirror: false, SameColour: true,
		Scripts: []string{"hebrew"}, Colours: []string{"violet"}}
	for phase = 0; phase < 3; phase++ {
		done, failure, progress, bridgeMessage = false, "", "waiting for settings document", ""
		bridgeCalls, closes = 0, 0
		initial := defaultSettings()
		if phase > 0 {
			initial, err = loadSettings()
			if err != nil || !reflect.DeepEqual(initial, want) {
				t.Fatalf("phase %d reload: got %+v, want %+v, error %v", phase, initial, want, err)
			}
			html, err := document(Configure, initial, "#00ff00")
			if err != nil {
				t.Fatal(err)
			}
			// A marker prevents a queued Eval from running on the previous page.
			html = strings.Replace(html, "</head>", fmt.Sprintf("<script>window.__matrixTestPhase=%d;</script></head>", phase), 1)
			view.web.NavigateToString(html)
		}
		data, err := json.Marshal(struct {
			Phase   int      `json:"phase"`
			Initial Settings `json:"initial"`
			Want    Settings `json:"want"`
		}{phase, initial, want})
		if err != nil {
			t.Fatal(err)
		}
		script := "(" + webViewSettingsSuite + ")(" + string(data) + ")"
		deadline := time.Now().Add(60 * time.Second)
		for failure == "" && !(done && closes == 1 && bridgeCalls == 1) && time.Now().Before(deadline) {
			var message hostMessage
			result, _, err := hostGetMessage.Call(uintptr(unsafe.Pointer(&message)), 0, 0, 0)
			if int32(result) <= 0 {
				t.Fatalf("phase %d message loop ended at %s: %v", phase, progress, err)
			}
			if message.Window == hwnd && message.Message == hostWMTimer && message.WParam == timer {
				view.web.Eval(script)
			}
			hostTranslateMessage.Call(uintptr(unsafe.Pointer(&message)))
			hostDispatchMessage.Call(uintptr(unsafe.Pointer(&message)))
			if closes > 1 || bridgeCalls > 1 {
				failure = "duplicate close or production bridge message"
			}
		}
		if failure != "" || !done || closes != 1 || bridgeCalls != 1 {
			t.Fatalf("phase %d at %s: failure=%q done=%v closes=%d bridge calls=%d last message=%q",
				phase, progress, failure, done, closes, bridgeCalls, bridgeMessage)
		}
		if phase == 0 {
			if !strings.HasPrefix(bridgeMessage, "save:") {
				t.Fatalf("expected real save bridge, got %q", bridgeMessage)
			}
		} else if bridgeMessage != "cancel" {
			t.Fatalf("expected real cancel bridge in phase %d, got %q", phase, bridgeMessage)
		}
		got, err := loadSettings()
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("phase %d persistence: got %+v, want %+v, error %v", phase, got, want, err)
		}
		t.Logf("phase %d passed: %s", phase, progress)
	}
}

// Assertions are independent of the page's read/restore/update helpers: exercise
// actual controls and compare both their DOM state and the embedded renderer.
const webViewSettingsSuite = `async function(test) {
  if ((window.__matrixTestPhase || 0) !== test.phase || window.__matrixTestStarted) return;
  if (!document.getElementById('rain')?.contentWindow?.matrixGrid?.rows) return;
  window.__matrixTestStarted = true;
  const report = (kind, detail) => window.chrome.webview.postMessage('matrix-test:' + JSON.stringify({kind, detail, phase:test.phase}));
  const check = (ok, detail) => { if (!ok) throw new Error(detail); };
  const get = id => document.getElementById(id);
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
  const scripts = ['latin','digits','katakana','cyrillic','greek','kanji','hangul','devanagari','hebrew'];
  const colours = ['green','amber','ice','crimson','violet','pink'];
  const hex = {green:'#00ff00', amber:'#ffb000', ice:'#59c8ff', crimson:'#ff3030', violet:'#b06cff', pink:'#ff4fa3'};
  const defaults = {size:8, glow:100, speed:100, mirror:true, sameColour:false, scripts, colours:['green']};
  let label = 'initial settings';
  const same = (actual, expected, where) => {
    for (const [key, value] of Object.entries(expected))
      check(JSON.stringify(actual[key]) === JSON.stringify(value), where + ' ' + key + ': got ' + JSON.stringify(actual[key]) + ', want ' + JSON.stringify(value));
  };
  const dom = () => {
    const value = {};
    for (const id of ['size','glow','speed']) value[id] = get(id).valueAsNumber;
    for (const id of ['mirror','sameColour']) value[id] = get(id).checked;
    for (const id of ['scripts','colours']) value[id] = Array.from(get(id).querySelectorAll('input:checked'), e => e.value);
    return value;
  };
  const verify = async expected => {
    same(dom(), expected, label + ' controls');
    for (const id of ['size','glow','speed']) {
      const text = expected[id] + (id === 'size' ? ' pt' : '%');
      check(get(id+'Value').value === text, label + ' output ' + id);
      check(get(id).getAttribute('aria-valuetext') === text, label + ' aria ' + id);
    }
    const deadline = performance.now() + 8000;
    // update() replaces srcdoc after a debounce. Require a matching, drawable
    // new document, rather than accepting the previous preview during reload.
    while (true) {
      const frame = get('rain').contentWindow;
      const settings = frame?.matrixSettings;
      const matches = settings && Object.entries(expected).every(([k,v]) => JSON.stringify(settings[k]) === JSON.stringify(v));
      if (matches && frame.matrixGrid?.rows > 0 && frame.matrixGrid.cols > 0 &&
          ['2d','webgl2'].includes(frame.matrixRenderer)) {
        check(settings.colour === hex[expected.colours[0]], label + ' preview colour: ' + settings.colour);
        return frame;
      }
      check(performance.now() < deadline, label + ' preview timeout; got ' + JSON.stringify(settings));
      await pause(40);
    }
  };
  const apply = expected => {
    for (const id of ['size','glow','speed']) {
      get(id).value = expected[id];
      get(id).dispatchEvent(new Event('input', {bubbles:true}));
    }
    for (const id of ['mirror','sameColour']) if (get(id).checked !== expected[id]) get(id).click();
    for (const group of ['scripts','colours']) {
      const boxes = Array.from(get(group).querySelectorAll('input'));
      // Enable desired choices first so the keep-one guard does not interfere.
      for (const box of boxes) if (!box.checked && expected[group].includes(box.value)) box.click();
      for (const box of boxes) if (box.checked && !expected[group].includes(box.value)) box.click();
    }
  };
  const step = async (name, expected) => {
    label = name; report('progress', label); apply(expected); return verify(expected);
  };
  try {
    check(JSON.stringify(Array.from(get('scripts').querySelectorAll('input'), e=>e.value)) === JSON.stringify(scripts), 'nine script choices');
    check(JSON.stringify(Array.from(get('colours').querySelectorAll('input'), e=>e.value)) === JSON.stringify(colours), 'six colour choices');
    await verify(test.initial);
    if (test.phase > 0) {
      // A real reload has populated every control and preview from saved data.
      await step('unsaved edits before ' + (test.phase === 1 ? 'Cancel' : 'Escape'), defaults);
      report('done', 'reload and unsaved changes verified');
      if (test.phase === 1) get('cancel').click();
      else document.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true}));
      return;
    }
    for (const [id, values] of [['size',[8,37,56]], ['glow',[0,75,150]], ['speed',[25,175,300]]]) {
      for (const value of values) await step(id + '=' + value, {...defaults, [id]:value});
    }
    for (const id of ['mirror','sameColour']) {
      for (const value of [false,true]) await step(id + '=' + value, {...defaults, [id]:value});
    }
    for (let i=0; i<scripts.length; i++) {
      const expected = {...test.want, scripts:[scripts[i]], colours:[colours[i % colours.length]]};
      await step('single script ' + scripts[i] + ', colour ' + expected.colours[0], expected);
      for (const group of ['scripts','colours']) {
        get(group).querySelector('input:checked').click();
        check(get('status').textContent === (group === 'scripts' ? 'Keep one character set.' : 'Keep one colour.'), label + ' keep-one status ' + group);
        await verify(expected);
      }
    }
    label = 'Defaults'; report('progress', label);
    get('defaults').click(); await verify(defaults);
    const frame = await step('saved selection and live movement', test.want);
    const snapshot = () => { frame.matrixRedraw(); return frame.document.getElementById('matrix').toDataURL(); };
    const before = snapshot();
    let moved = false;
    const deadline = performance.now() + 8000;
    while (performance.now() < deadline) {
      await pause(100);
      if (snapshot() !== before) { moved = true; break; }
    }
    check(moved, 'live preview pixels did not change within 8 seconds');
    report('done', 'controls, keep-one, Defaults and live movement verified');
    get('ok').click();
  } catch (error) { report('error', label + ': ' + (error.stack || error.message)); }
}`
