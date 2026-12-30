package observability

import (
	"context"
	"fmt"
	"log/slog"
	"runtime/debug"
	"strings"
)

// MaxPanicStackBytes caps stack traces attached to redacted panic logs.
const MaxPanicStackBytes = 4096

var allowedPanicComponents = map[string]struct{}{
	"http":                {},
	"temp_reaper":         {},
	"message_sweeper":     {},
	"attachment_cleaner":  {},
	"whip_reaper":         {},
	"presence_reconciler": {},
	"health_probe":        {},
	"http_server":         {},
	"other":               {},
}

// PanicRecorder records bounded-cardinality panic counts.
// Implemented by *Metrics without requiring callers to hold a concrete pointer.
type PanicRecorder interface {
	RecordPanic(component string)
}

// NormalizePanicComponent maps an arbitrary component name into the fixed allowlist.
func NormalizePanicComponent(component string) string {
	c := strings.TrimSpace(strings.ToLower(component))
	if _, ok := allowedPanicComponents[c]; ok {
		return c
	}
	return "other"
}

// CapPanicStack truncates a stack trace to at most MaxPanicStackBytes bytes.
func CapPanicStack(stack []byte) string {
	const suffix = "\n...[truncated]"
	if len(stack) <= MaxPanicStackBytes {
		return string(stack)
	}
	limit := MaxPanicStackBytes - len(suffix)
	if limit < 0 {
		limit = 0
	}
	return string(stack[:limit]) + suffix
}

// LogRecoveredPanic records the bounded panic counter and emits a strictly redacted
// structured error log containing only safe metadata (never the raw panic value).
func LogRecoveredPanic(logger *slog.Logger, recorder PanicRecorder, component string, rec any, extraAttrs ...slog.Attr) {
	if rec == nil {
		return
	}
	comp := NormalizePanicComponent(component)
	if recorder != nil {
		recorder.RecordPanic(comp)
	}
	if logger == nil {
		return
	}
	attrs := make([]slog.Attr, 0, len(extraAttrs)+3)
	attrs = append(attrs,
		slog.String("component", comp),
		slog.String("panic_type", fmt.Sprintf("%T", rec)),
	)
	attrs = append(attrs, extraAttrs...)
	attrs = append(attrs, slog.String("stack", CapPanicStack(debug.Stack())))
	logger.LogAttrs(context.Background(), slog.LevelError, "panic recovered", attrs...)
}

// RecoverPanic executes fn and recovers any panic, recording the bounded panic
// counter and logging redacted metadata without crashing the caller.
func RecoverPanic(logger *slog.Logger, recorder PanicRecorder, component string, fn func()) (recovered bool) {
	if fn == nil {
		return false
	}
	defer func() {
		if rec := recover(); rec != nil {
			recovered = true
			LogRecoveredPanic(logger, recorder, component, rec)
		}
	}()
	fn()
	return false
}
