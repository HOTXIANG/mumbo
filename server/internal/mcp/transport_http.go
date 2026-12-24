package mcp

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
)

const (
	maxHTTPBodyBytes = 1 << 20 // 1 MiB
	sessionHeader    = "Mcp-Session-Id"
)

// HTTPHandler returns an HTTP handler implementing the MCP Streamable HTTP
// transport (POST for JSON-RPC messages, DELETE for session close).
// If authToken is non-empty, callers must present `Authorization: Bearer <authToken>`.
func (s *Server) HTTPHandler(authToken string) http.Handler {
	expectedToken := strings.TrimSpace(authToken)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !isAllowedOrigin(r.Header.Get("Origin")) {
			writeHTTPError(w, http.StatusForbidden, "forbidden_origin", "Origin header is not allowed")
			return
		}

		if expectedToken != "" && !checkBearerToken(r.Header.Get("Authorization"), expectedToken) {
			writeHTTPError(w, http.StatusUnauthorized, "unauthorized", "missing or invalid bearer token")
			return
		}

		switch r.Method {
		case http.MethodDelete:
			w.WriteHeader(http.StatusNoContent)
			return

		case http.MethodPost:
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

			sessionID := strings.TrimSpace(r.Header.Get(sessionHeader))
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
