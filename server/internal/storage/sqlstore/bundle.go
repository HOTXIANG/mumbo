package sqlstore

import (
	"context"
	"database/sql"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/retention"
)

// Bundle groups a database connection handle with typed Mumbo persistence adapters.
type Bundle struct {
	db      *sql.DB
	dialect Dialect
}

// NewBundle wraps an initialized *sql.DB and its Dialect.
func NewBundle(db *sql.DB, dialect Dialect) *Bundle {
	return &Bundle{db: db, dialect: dialect}
}

// DB returns the underlying *sql.DB handle.
func (b *Bundle) DB() *sql.DB {
	return b.db
}

// Dialect returns the active SQL dialect.
func (b *Bundle) Dialect() Dialect {
	return b.dialect
}

// Ping verifies database connectivity for readiness probes.
func (b *Bundle) Ping(ctx context.Context) error {
	return b.db.PingContext(ctx)
}

// Close closes the underlying database pool.
func (b *Bundle) Close() error {
	if b == nil || b.db == nil {
		return nil
	}
	return b.db.Close()
}

// ChannelPersistence returns a SQL-backed channel.Persistence adapter.
func (b *Bundle) ChannelPersistence() *ChannelPersistence {
	return NewChannelPersistence(b.db, b.dialect)
}

// MediaNodePersistence returns a SQL-backed nodes.Persistence adapter.
func (b *Bundle) MediaNodePersistence() *MediaNodePersistence {
	return NewMediaNodePersistence(b.db, b.dialect)
}

// PolicyStore returns a SQL-backed policy.Store adapter.
func (b *Bundle) PolicyStore(now ...func() time.Time) *PolicyStore {
	var clk func() time.Time
	if len(now) > 0 {
		clk = now[0]
	}
	return NewPolicyStore(b.db, b.dialect, clk)
}

// AuditStore returns a SQL-backed audit.Store adapter.
func (b *Bundle) AuditStore(now ...func() time.Time) *AuditStore {
	var clk func() time.Time
	if len(now) > 0 {
		clk = now[0]
	}
	return NewAuditStore(b.db, b.dialect, clk)
}

// AdminSessionStore returns a SQL-backed adminauth.SessionStore adapter.
func (b *Bundle) AdminSessionStore(now ...func() time.Time) *AdminSessionStore {
	var clk func() time.Time
	if len(now) > 0 {
		clk = now[0]
	}
	return NewAdminSessionStore(b.db, b.dialect, clk)
}

// ACLStore returns a SQL-backed acl.Store adapter.
func (b *Bundle) ACLStore(now ...func() time.Time) *ACLStore {
	var clk func() time.Time
	if len(now) > 0 {
		clk = now[0]
	}
	return NewACLStore(b.db, b.dialect, clk)
}

// MessageStore returns a SQL-backed message.MessageStore adapter.
func (b *Bundle) MessageStore(now ...func() time.Time) *MessageStore {
	var clk func() time.Time
	if len(now) > 0 {
		clk = now[0]
	}
	return NewMessageStore(b.db, b.dialect, clk)
}

// RetentionStore returns a SQL-backed retention.Store adapter.
func (b *Bundle) RetentionStore(opts ...retention.StoreOptions) *RetentionStore {
	return NewRetentionStore(b.db, b.dialect, opts...)
}
