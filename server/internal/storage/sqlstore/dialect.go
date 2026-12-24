// Package sqlstore provides dialect-aware SQL persistence adapters for Mumbo
// control-plane stores supporting both pure-Go SQLite and PostgreSQL.
package sqlstore

import (
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Dialect identifies the SQL backend dialect.
type Dialect string

const (
	// DialectSQLite targets pure-Go SQLite (modernc.org/sqlite).
	DialectSQLite Dialect = "sqlite"
	// DialectPostgres targets pure-Go PostgreSQL (pgx/v5 stdlib).
	DialectPostgres Dialect = "postgres"
)

// Valid reports whether d is a supported SQL dialect.
func (d Dialect) Valid() bool {
	return d == DialectSQLite || d == DialectPostgres
}

// Rebind converts '?' placeholders into '$1', '$2', ... for PostgreSQL while
// leaving SQLite queries unchanged.
func (d Dialect) Rebind(query string) string {
	if d != DialectPostgres {
		return query
	}
	var b strings.Builder
	b.Grow(len(query) + 16)
	argIdx := 1
	inSingleQuote := false
	for i := 0; i < len(query); i++ {
		ch := query[i]
		if ch == '\'' {
			inSingleQuote = !inSingleQuote
			b.WriteByte(ch)
			continue
		}
		if ch == '?' && !inSingleQuote {
			b.WriteByte('$')
			b.WriteString(strconv.Itoa(argIdx))
			argIdx++
			continue
		}
		b.WriteByte(ch)
	}
	return b.String()
}

var kvSecretPattern = regexp.MustCompile(`(?i)\b(password|pass|pwd|secret|token)\s*=\s*(?:'[^']*'|\S+)`)

// RedactDSN strips credentials from URL-style or key=value DSN strings so
// secrets are never emitted to logs or error messages.
func RedactDSN(dsn string) string {
	trimmed := strings.TrimSpace(dsn)
	if trimmed == "" {
		return ""
	}
	if strings.Contains(trimmed, "://") {
		u, err := url.Parse(trimmed)
		if err != nil || u.Scheme == "" {
			return "<redacted-dsn>"
		}
		if u.User != nil {
			u.User = url.UserPassword("REDACTED", "REDACTED")
		}
		q := u.Query()
		for k := range q {
			lower := strings.ToLower(k)
			if strings.Contains(lower, "pass") || strings.Contains(lower, "secret") || strings.Contains(lower, "token") {
				q.Set(k, "REDACTED")
			}
		}
		u.RawQuery = q.Encode()
		return u.String()
	}
	return kvSecretPattern.ReplaceAllString(trimmed, "$1=REDACTED")
}

func formatTime(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}

func parseTime(raw string) (time.Time, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return time.Time{}, nil
	}
	if t, err := time.Parse(time.RFC3339Nano, trimmed); err == nil {
		return t.UTC(), nil
	}
	if t, err := time.Parse(time.RFC3339, trimmed); err == nil {
		return t.UTC(), nil
	}
	return time.Time{}, fmt.Errorf("parse timestamp %q: unsupported format", trimmed)
}
