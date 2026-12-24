package mcp

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// ServeStdio reads newline-delimited JSON-RPC 2.0 messages from r and writes
// JSON responses to w. Notifications produce no output.
func (s *Server) ServeStdio(ctx context.Context, r io.Reader, w io.Writer) error {
	reader := bufio.NewReader(r)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}

		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) > 0 {
				resp, hasResponse, handleErr := s.HandleRaw(ctx, trimmed)
				if handleErr != nil {
					return handleErr
				}
				if hasResponse {
					if _, writeErr := w.Write(append(resp, '\n')); writeErr != nil {
						return writeErr
					}
				}
			}
		}

		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

// ProxyStdioToHTTP bridges newline-delimited JSON-RPC messages from r to a
// remote Streamable HTTP MCP endpoint and writes JSON responses to w.
func ProxyStdioToHTTP(ctx context.Context, targetURL, authToken string, client *http.Client, r io.Reader, w io.Writer) error {
	targetURL = strings.TrimSpace(targetURL)
	if targetURL == "" {
		return errors.New("target URL is required")
	}
	if client == nil {
		client = http.DefaultClient
	}

	reader := bufio.NewReader(r)
	var sessionID string
	token := strings.TrimSpace(authToken)

	for {
		if err := ctx.Err(); err != nil {
			return err
		}

		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			trimmed := bytes.TrimSpace(line)
			if len(trimmed) > 0 {
				req, reqErr := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(trimmed))
				if reqErr != nil {
					return reqErr
				}
				req.Header.Set("Content-Type", "application/json")
				req.Header.Set("Accept", "application/json")
				if token != "" {
					req.Header.Set("Authorization", "Bearer "+token)
				}
				if sessionID != "" {
					req.Header.Set(sessionHeader, sessionID)
				}

				httpResp, doErr := client.Do(req)
				if doErr != nil {
					return fmt.Errorf("forward MCP request to %s: %w", targetURL, doErr)
				}
				if sid := strings.TrimSpace(httpResp.Header.Get(sessionHeader)); sid != "" {
					sessionID = sid
				}
				body, readErr := io.ReadAll(io.LimitReader(httpResp.Body, maxHTTPBodyBytes))
				_ = httpResp.Body.Close()
				if readErr != nil {
					return readErr
				}

				if httpResp.StatusCode == http.StatusAccepted || httpResp.StatusCode == http.StatusNoContent {
					// Notification accepted with no response payload.
				} else if httpResp.StatusCode >= 200 && httpResp.StatusCode < 300 {
					trimmedBody := bytes.TrimSpace(body)
					if len(trimmedBody) > 0 {
						if _, writeErr := w.Write(append(trimmedBody, '\n')); writeErr != nil {
							return writeErr
						}
					}
				} else {
					return fmt.Errorf("remote MCP server returned HTTP %d: %s", httpResp.StatusCode, strings.TrimSpace(string(body)))
				}
			}
		}

		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}
