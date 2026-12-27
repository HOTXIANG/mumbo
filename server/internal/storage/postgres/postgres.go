// Package postgres opens and initializes a CGO_ENABLED=0 pure-Go PostgreSQL
// connection pool (github.com/jackc/pgx/v5/stdlib) with schema migrations.
package postgres

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib"

	"github.com/mumbo-org/mumbo/server/internal/storage/migrate"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

// Open opens a pure-Go PostgreSQL database pool using pgx/v5 stdlib, verifies
// connectivity, executes idempotent schema migrations, and returns a Bundle.
// Returned errors never echo the raw DSN.
func Open(ctx context.Context, dsn string) (*sqlstore.Bundle, error) {
	cleaned := strings.TrimSpace(dsn)
	if cleaned == "" {
		return nil, errors.New("postgres dsn must not be empty")
	}

	db, err := sql.Open("pgx", cleaned)
	if err != nil {
		return nil, fmt.Errorf("open postgres database (%s): %w", sqlstore.RedactDSN(cleaned), err)
	}

	db.SetMaxOpenConns(25)
	db.SetMaxIdleConns(5)
	db.SetConnMaxLifetime(30 * time.Minute)

	if err := db.PingContext(ctx); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("ping postgres database (%s): %w", sqlstore.RedactDSN(cleaned), err)
	}

	if err := migrate.Up(ctx, db, sqlstore.DialectPostgres); err != nil {
		_ = db.Close()
		return nil, err
	}

	return sqlstore.NewBundle(db, sqlstore.DialectPostgres), nil
}
