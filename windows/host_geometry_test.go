package main

import "testing"

func TestHostScale(t *testing.T) {
	for _, tc := range []struct {
		logical int32
		dpi     uint32
		want    int32
	}{
		{590, 96, 590}, {660, 144, 990}, {590, 192, 1180}, {590, 0, 590}, {1, 120, 1}, {3, 120, 4},
	} {
		if got := hostScale(tc.logical, tc.dpi); got != tc.want {
			t.Errorf("scale(%d,%d)=%d, want %d", tc.logical, tc.dpi, got, tc.want)
		}
	}
}

func TestHostCenteredRect(t *testing.T) {
	for _, tc := range []struct {
		name string
		work hostRect
		w, h int32
		want hostRect
	}{
		{"ordinary", hostRect{0, 0, 1920, 1040}, 600, 700, hostRect{660, 170, 1260, 870}},
		{"negative monitor", hostRect{-1920, -100, 0, 980}, 600, 700, hostRect{-1260, 90, -660, 790}},
		{"small work area", hostRect{10, 20, 410, 320}, 600, 700, hostRect{10, 20, 410, 320}},
		{"wide only", hostRect{0, 0, 400, 1000}, 600, 700, hostRect{0, 150, 400, 850}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := hostCenteredRect(tc.work, tc.w, tc.h); got != tc.want {
				t.Errorf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestHostInputChanged(t *testing.T) {
	for _, tc := range []struct {
		before, after uint32
		want          bool
	}{{100, 100, false}, {100, 101, true}, {0xffffffff, 1, true}, {0, 0, false}} {
		if got := hostInputChanged(tc.before, tc.after); got != tc.want {
			t.Errorf("input(%d,%d)=%v", tc.before, tc.after, got)
		}
	}
}
