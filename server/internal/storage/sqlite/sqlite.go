// Package sqlite opens and initializes a CGO_ENABLED=0 pure-Go SQLite database
// (modernc.org/sqlite) with WAL mode, foreign keys enabled, and schema migrations.
package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	_ "modernc.org/sqlite"

	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

// Open opens a pure-Go SQLite database at dsn, configures WAL mode and foreign
// key enforcement, executes idempotent schema migrations, and returns a Bundle.
func Open(ctx context.Context, dsn string) (*sqlstore.Bundle, error) {
	cleaned := strings.TrimSpace(dsn)
	if cleaned == "" {
		return nil, errors.New("sqlite dsn must not be empty")
	}

	if err := ensureParentDir(cleaned); err != nil {
		return nil, err
	}

	db, err := sql.Open("sqlite", cleaned)
	if err != nil {
		return nil, fmt.Errorf("open sqlite database: %w", err)
	}

	// SQLite allows one concurrent writer; keeping a single pooled connection
	// prevents SQLITE_BUSY contention under concurrent goroutines while WAL
	// ensures durability and crash safety.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("ping sqlite database: %w", err)
	}

	pragmas := []string{
		"PRAGMA journal_mode = WAL;",
		"PRAGMA foreign_keys = ON;",
		"PRAGMA busy_timeout = 5000;",
		"PRAGMA synchronous = NORMAL;",
	}
	for _, pragma := range pragmas {
		if _, err := db.ExecContext(ctx, pragma); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("configure sqlite (%s): %w", pragma, err)
		}
	}

	if err := migrate.Up(ctx, db, sqlstore.DialectSQLite); err != nil {
		_ = db.Close()
		return nil, err
	}

	return sqlstore.NewBundle(db, sqlstore.DialectSQLite), nil
}

func ensureParentDir(dsn string) error {
	if dsn == ":memory:" || strings.HasPrefix(dsn, "file:") {
		return nil
	}
	dir := filepath.Dir(dsn)
	if dir == "" || dir == "." {
		return nil
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create sqlite data directory: %w", err)
	}
	return nil
}
