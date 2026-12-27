package mcp

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestHTTPHandlerWithoutTokenOnlyServesThisMachine(t *testing.T) {
	const ping = `{"jsonrpc":"2.0","id":1,"method":"ping"}`
	cases := []struct {
		name, remote, host, header, token, bearer string
		want                                      int
	}{
		{"local", "127.0.0.1:5000", "localhost:8080", "", "", "", 200},
		{"local ipv6", "[::1]:5000", "[::1]:8080", "", "", "", 200},
		{"remote", "203.0.113.9:5000", "localhost:8080", "", "", "", 401},
		{"local proxy", "127.0.0.1:5000", "127.0.0.1:8080", "X-Forwarded-For", "", "", 401},
		{"public host name", "127.0.0.1:5000", "mumbo.example.com", "", "", "", 401},
		{"remote with token", "203.0.113.9:5000", "mumbo.example.com", "", "s3cret", "s3cret", 200},
		{"local with wrong token", "127.0.0.1:5000", "localhost", "", "s3cret", "bad", 401},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			h := NewServer("test", "1", "").HTTPHandler(c.token)
			req := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(ping))
			req.RemoteAddr, req.Host = c.remote, c.host
			if c.header != "" {
				req.Header.Set(c.header, "203.0.113.9")
			}
			if c.bearer != "" {
				req.Header.Set("Authorization", "Bearer "+c.bearer)
			}
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != c.want {
				t.Fatalf("want %d, got %d (%s)", c.want, rec.Code, rec.Body.String())
			}
		})
	}
}
