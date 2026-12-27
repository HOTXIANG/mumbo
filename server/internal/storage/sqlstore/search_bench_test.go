package sqlstore_test

import (
	"context"
	"fmt"
	"path/filepath"
	"sort"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/message"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlite"
	"github.com/mumbo-org/mumbo/server/internal/storage/sqlstore"
)

func seedSearchBenchmarkDB(b *testing.B, count int) (*sqlstore.Bundle, time.Time) {
	b.Helper()
	ctx := context.Background()
	dbPath := filepath.Join(b.TempDir(), "bench-search.db")
	bundle, err := sqlite.Open(ctx, dbPath)
	if err != nil {
		b.Fatalf("sqlite.Open: %v", err)
	}

	tx, err := bundle.DB().BeginTx(ctx, nil)
	if err != nil {
		_ = bundle.Close()
		b.Fatalf("BeginTx: %v", err)
	}

	stmt, err := tx.PrepareContext(ctx, `
		INSERT INTO messages (
			seq, id, client_msg_id, scope, channel_id, sender_identity, sender_display_name,
			recipient_identity, body, format, reply_to_id, tree_root_id, attachment_ids_json,
			mention_identities_json, mention_all, created_at, deleted_at
		) VALUES (?, ?, ?, 'channel', 'bench-ch', ?, ?, '', ?, 'plain', '', '', ?, '', 0, ?, ?)
	`)
	if err != nil {
		_ = tx.Rollback()
		_ = bundle.Close()
		b.Fatalf("PrepareContext: %v", err)
	}

	base := time.Date(2026, 11, 27, 0, 0, 0, 0, time.UTC)
	senders := []string{"alice", "bob", "charlie", "dave", "eve"}
	bodies := []string{
		"Daily standup update: API latency looks good and deployment finished.",
		"今天讨论了语音房间的降噪方案，测试结果符合预期。",
		"Release checklist 100% done; check config_key_v2 and path C:\\mumbo\\logs.",
		"Mixed 中文 and English status note for channel history search benchmark.",
		"Audio jitter buffer tuned down to 40ms with stable packet loss metrics.",
	}

	for i := 1; i <= count; i++ {
		sender := senders[i%len(senders)]
		body := bodies[i%len(bodies)]
		if i == 10 {
			body = "ancient rare_needle_oldest_100k 早期归档记录"
		}
		if i == count-50 {
			body = "recent rare_needle_recent_100k 最新搜索目标"
		}
		atts := ""
		if i%20 == 0 {
			atts = fmt.Sprintf(`["att_%032x"]`, i)
		}
		var deleted any
		if i%50 == 0 {
			deleted = base.Add(time.Duration(i) * time.Second).Format(time.RFC3339Nano)
		}
		ts := base.Add(time.Duration(i) * time.Second).Format(time.RFC3339Nano)
		if _, err := stmt.ExecContext(
			ctx,
			i,
			fmt.Sprintf("msg-%012d-%08x", i, i),
			fmt.Sprintf("00000000-0000-4000-8000-%012d", i),
			sender,
			sender,
			body,
			atts,
			ts,
			deleted,
		); err != nil {
			_ = stmt.Close()
			_ = tx.Rollback()
			_ = bundle.Close()
			b.Fatalf("insert row %d: %v", i, err)
		}
	}
	if err := stmt.Close(); err != nil {
		_ = tx.Rollback()
		_ = bundle.Close()
		b.Fatalf("stmt.Close: %v", err)
	}
	if err := tx.Commit(); err != nil {
		_ = bundle.Close()
		b.Fatalf("tx.Commit: %v", err)
	}

	// Set NotBefore to cover the full seeded window (30d retention simulation).
	notBefore := base.Add(-24 * time.Hour)
	return bundle, notBefore
}

func percentileDuration(samples []time.Duration, p float64) time.Duration {
	if len(samples) == 0 {
		return 0
	}
	cp := make([]time.Duration, len(samples))
	copy(cp, samples)
	sort.Slice(cp, func(i, j int) bool { return cp[i] < cp[j] })
	idx := int(float64(len(cp)-1) * p)
	if idx < 0 {
		idx = 0
	}
	if idx >= len(cp) {
		idx = len(cp) - 1
	}
	return cp[idx]
}

func BenchmarkSearchChannelMessages_SQLite100k(b *testing.B) {
	const totalMessages = 100_000
	bundle, notBefore := seedSearchBenchmarkDB(b, totalMessages)
	defer func() { _ = bundle.Close() }()
	store := bundle.MessageStore(nil)

	cases := []struct {
		name string
		opts message.SearchOptions
	}{
		{
			name: "English_Common",
			opts: message.SearchOptions{Query: "deployment", Limit: 50, NotBefore: notBefore},
		},
		{
			name: "Chinese_Common",
			opts: message.SearchOptions{Query: "降噪方案", Limit: 50, NotBefore: notBefore},
		},
		{
			name: "Mixed_WithHasImage",
			opts: message.SearchOptions{Query: "中文 and English", Has: "image", Limit: 50, NotBefore: notBefore},
		},
		{
			name: "Literal_Wildcards",
			opts: message.SearchOptions{Query: `100%`, From: "alice", Limit: 50, NotBefore: notBefore},
		},
		{
			name: "WorstCase_ZeroMatch_FullScan",
			opts: message.SearchOptions{Query: "nonexistent_term_xyz_12345", Limit: 50, NotBefore: notBefore},
		},
	}

	for _, tc := range cases {
		b.Run(tc.name, func(b *testing.B) {
			// Warm up once before timing.
			if _, err := store.SearchChannelMessages("bench-ch", tc.opts); err != nil {
				b.Fatalf("warmup search failed: %v", err)
			}
			samples := make([]time.Duration, 0, max(b.N, 1))
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				start := time.Now()
				if _, err := store.SearchChannelMessages("bench-ch", tc.opts); err != nil {
					b.Fatalf("SearchChannelMessages failed: %v", err)
				}
				samples = append(samples, time.Since(start))
			}
			b.StopTimer()
			p50 := percentileDuration(samples, 0.50)
			p95 := percentileDuration(samples, 0.95)
			p99 := percentileDuration(samples, 0.99)
			b.ReportMetric(float64(p50.Microseconds())/1000.0, "p50_ms")
			b.ReportMetric(float64(p95.Microseconds())/1000.0, "p95_ms")
			b.ReportMetric(float64(p99.Microseconds())/1000.0, "p99_ms")
		})
	}
}
