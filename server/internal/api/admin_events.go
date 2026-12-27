package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/events"
)

const defaultSSEHeartbeat = 15 * time.Second

func (s *Server) handleAdminEventsStream(w http.ResponseWriter, r *http.Request) {
	var afterID uint64
	if rawLastID := strings.TrimSpace(r.Header.Get("Last-Event-ID")); rawLastID != "" {
		parsed, err := strconv.ParseUint(rawLastID, 10, 64)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_last_event_id", "Last-Event-ID must be a non-negative integer")
			return
		}
		afterID = parsed
	}

	types := parseSSETypeFilters(r.URL.Query()["types"])
	heartbeatInterval := s.sseHeartbeat
	if heartbeatInterval <= 0 {
		heartbeatInterval = defaultSSEHeartbeat
	}

	// Clear per-response write deadline so SSE connections survive past the
	// server's default 15s WriteTimeout.
	rc := http.NewResponseController(w)
	if err := rc.SetWriteDeadline(time.Time{}); err != nil && !errors.Is(err, http.ErrNotSupported) {
		s.logger.Warn("failed to clear SSE write deadline", "error", err)
	}

	headers := w.Header()
	headers.Set("Content-Type", "text/event-stream; charset=utf-8")
	headers.Set("Cache-Control", "no-store, no-transform")
	headers.Set("Connection", "keep-alive")
	headers.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	replayed, gap, sub := s.eventLog.SubscribeWithReplay(afterID, events.DefaultSubscriberBuffer, types)
	defer sub.Close()

	if gap {
		if err := writeSSELagEvent(w, map[string]any{
			"reason":   "replay_gap",
			"after_id": afterID,
		}); err != nil {
			return
		}
	}
	for _, ev := range replayed {
		if err := writeSSEEvent(w, ev); err != nil {
			return
		}
	}
	if _, err := io.WriteString(w, ": connected\n\n"); err != nil {
		return
	}
	if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
		return
	}

	ticker := time.NewTicker(heartbeatInterval)
	defer ticker.Stop()

	ctx := r.Context()
	for {
		select {
		case <-ctx.Done():
			return
		case ev, ok := <-sub.Events:
			if !ok {
				return
			}
			if dropped := sub.TakeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if err := writeSSEEvent(w, ev); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		case <-ticker.C:
			if dropped := sub.TakeDropped(); dropped > 0 {
				if err := writeSSELagEvent(w, map[string]any{
					"reason":  "slow_consumer",
					"dropped": dropped,
				}); err != nil {
					return
				}
			}
			if _, err := io.WriteString(w, ": heartbeat\n\n"); err != nil {
				return
			}
			if err := flushSSE(rc); err != nil && !errors.Is(err, http.ErrNotSupported) {
				return
			}
		}
	}
}

func parseSSETypeFilters(rawValues []string) []string {
	var out []string
	for _, raw := range rawValues {
		for _, part := range strings.Split(raw, ",") {
			name := strings.TrimSpace(part)
			if name != "" {
				out = append(out, name)
			}
		}
	}
	return out
}

func writeSSEEvent(w io.Writer, ev events.Event) error {
	payload, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	evType := sanitizeSSEField(ev.Type)
	if evType == "" {
		evType = "message"
	}
	_, err = fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", ev.ID, evType, payload)
	return err
}

func writeSSELagEvent(w io.Writer, payload map[string]any) error {
	encoded, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(w, "event: lag\ndata: %s\n\n", encoded)
	return err
}

func sanitizeSSEField(s string) string {
	s = strings.ReplaceAll(s, "\r", "")
	s = strings.ReplaceAll(s, "\n", "")
	return strings.TrimSpace(s)
}

func flushSSE(rc *http.ResponseController) error {
	return rc.Flush()
}
