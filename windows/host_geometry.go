package main

// hostRect uses physical screen pixels, including negative monitor coordinates.
type hostRect struct {
	Left, Top, Right, Bottom int32
}

func (r hostRect) width() int32  { return r.Right - r.Left }
func (r hostRect) height() int32 { return r.Bottom - r.Top }

func hostScale(logical int32, dpi uint32) int32 {
	if dpi == 0 {
		dpi = 96
	}
	return int32((int64(logical)*int64(dpi) + 48) / 96)
}

// hostCenteredRect keeps the complete decorated window within the work area.
func hostCenteredRect(work hostRect, width, height int32) hostRect {
	if width > work.width() {
		width = work.width()
	}
	if height > work.height() {
		height = work.height()
	}
	x := work.Left + (work.width()-width)/2
	y := work.Top + (work.height()-height)/2
	return hostRect{x, y, x + width, y + height}
}

// LASTINPUTINFO.dwTime wraps every 49 days; inequality handles that wrap.
func hostInputChanged(initial, current uint32) bool { return initial != current }
