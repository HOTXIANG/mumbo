package mcp

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
)

const (
	maxHTTPBodyBytes  = 1 << 20 // 1 MiB
	maxClosedSessions = 4096
	sessionHeader     = "Mcp-Session-Id"
)

type closedSessionTracker struct {
	mu      sync.Mutex
	maxSize int
	ring    [][sha256.Size]byte
	next    int
	set     map[[sha256.Size]byte]struct{}
}

func newClosedSessionTracker(maxSize int) *closedSessionTracker {
	if maxSize <= 0 {
		maxSize = maxClosedSessions
	}
	return &closedSessionTracker{
		maxSize: maxSize,
		set:     make(map[[sha256.Size]byte]struct{}),
	}
}

func (t *closedSessionTracker) close(id string) {
	if id == "" {
		return
	}
	key := sha256.Sum256([]byte(id))

	t.mu.Lock()
	defer t.mu.Unlock()
	if _, exists := t.set[key]; exists {
		return
	}
	if len(t.ring) < t.maxSize {
		t.ring = append(t.ring, key)
		t.set[key] = struct{}{}
		return
	}
	delete(t.set, t.ring[t.next])
	t.ring[t.next] = key
	t.next = (t.next + 1) % t.maxSize
	t.set[key] = struct{}{}
}

func (t *closedSessionTracker) isClosed(id string) bool {
	if id == "" {
		return false
	}
	key := sha256.Sum256([]byte(id))

	t.mu.Lock()
	defer t.mu.Unlock()
	_, closed := t.set[key]
	return closed
}

// HTTPHandler returns an HTTP handler implementing the MCP Streamable HTTP
// transport (POST for JSON-RPC messages, DELETE for session close).
// If authToken is non-empty, callers must present `Authorization: Bearer <authToken>`.
func (s *Server) HTTPHandler(authToken string) http.Handler {
	expectedToken := strings.TrimSpace(authToken)
	closedSessions := newClosedSessionTracker(maxClosedSessions)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !isAllowedOrigin(r.Header.Get("Origin")) {
			writeHTTPError(w, http.StatusForbidden, "forbidden_origin", "Origin header is not allowed")
			return
		}

		if expectedToken == "" && !isDirectLoopbackRequest(r) {
			writeHTTPError(w, http.StatusUnauthorized, "unauthorized", "MUMBO_MCP_AUTH_TOKEN must be configured to use MCP from another host")
			return
		}
		if expectedToken != "" && !checkBearerToken(r.Header.Get("Authorization"), expectedToken) {
			writeHTTPError(w, http.StatusUnauthorized, "unauthorized", "missing or invalid bearer token")
			return
		}

		switch r.Method {
		case http.MethodDelete:
			if sessionID := strings.TrimSpace(r.Header.Get(sessionHeader)); sessionID != "" {
				closedSessions.close(sessionID)
			}
			w.WriteHeader(http.StatusNoContent)
			return

		case http.MethodPost:
			sessionID := strings.TrimSpace(r.Header.Get(sessionHeader))
			if sessionID != "" && closedSessions.isClosed(sessionID) {
				writeHTTPError(w, http.StatusNotFound, "session_closed", "MCP session has been closed")
				return
			}

			body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxHTTPBodyBytes))
			if err != nil {
				writeHTTPError(w, http.StatusBadRequest, "invalid_body", "failed to read MCP request body")
				return
			}

			resp, hasResponse, err := s.HandleRaw(r.Context(), body)
			if err != nil {
				writeHTTPError(w, http.StatusInternalServerError, "internal_error", err.Error())
				return
			}

			if sessionID == "" {
				sessionID = newSessionID()
			}
			w.Header().Set(sessionHeader, sessionID)

			if !hasResponse {
				w.WriteHeader(http.StatusAccepted)
				return
			}

			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(resp)

		default:
			w.Header().Set("Allow", "POST, DELETE")
			writeHTTPError(w, http.StatusMethodNotAllowed, "method_not_allowed", "only POST and DELETE are supported")
		}
	})
}

func isAllowedOrigin(origin string) bool {
	origin = strings.TrimSpace(origin)
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	return host == "localhost" || host == "127.0.0.1" || host == "::1"
}

// isDirectLoopbackRequest reports whether r came straight from this machine.
// Requests relayed by a local reverse proxy also arrive from a loopback peer,
// so forwarding headers and non-loopback Host values are rejected.
func isDirectLoopbackRequest(r *http.Request) bool {
	for _, name := range []string{"Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Real-Ip", "Via"} {
		if len(r.Header.Values(name)) > 0 {
			return false
		}
	}
	peer, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil || !isLoopbackHost(peer) {
		return false
	}
	host := r.Host
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	return isLoopbackHost(strings.Trim(host, "[]"))
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func checkBearerToken(header, expected string) bool {
	header = strings.TrimSpace(header)
	if len(header) < 7 || !strings.EqualFold(header[:7], "bearer ") {
		return false
	}
	got := strings.TrimSpace(header[7:])
	return subtle.ConstantTimeCompare([]byte(got), []byte(expected)) == 1
}

func newSessionID() string {
	var buf [12]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "mumbo-mcp-session"
	}
	return hex.EncodeToString(buf[:])
}

func writeHTTPError(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]string{
			"code":    code,
			"message": message,
		},
	})
}
