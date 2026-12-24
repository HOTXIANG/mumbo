package policy

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestParseIPCIDRStrictValidation(t *testing.T) {
	valid := []struct {
		input string
		want  string
	}{
		{"192.0.2.1", "192.0.2.1/32"},
		{"192.0.2.45/24", "192.0.2.0/24"},
		{"2001:db8::1", "2001:db8::1/128"},
		{"2001:db8:abcd::1234/64", "2001:db8:abcd::/64"},
		{"::ffff:192.0.2.1", "192.0.2.1/32"},
		{"::ffff:192.0.2.1/128", "192.0.2.1/32"},
		{"::ffff:192.0.2.0/120", "192.0.2.0/24"},
		{" 10.20.30.40/16 ", "10.20.0.0/16"},
	}
	for _, tc := range valid {
		p, err := ParseIPCIDR(tc.input)
		if err != nil {
			t.Errorf("ParseIPCIDR(%q) unexpected error: %v", tc.input, err)
			continue
		}
		if p.String() != tc.want {
			t.Errorf("ParseIPCIDR(%q) = %q, want %q", tc.input, p.String(), tc.want)
		}
	}

	invalid := []string{
		"",
		"   ",
		"not-an-ip",
		"1.2.3.4/33",
		"1.2.3.4/-1",
		"999.0.0.1/32",
		"01.02.03.04/32",
		"2001:db8::/129",
		"2001:db8::/-1",
		"2001:db8::1%eth0",
		"2001:db8::1%eth0/64",
		"fe80::1%en0",
		"2001:db8:::1/128",
		"2001:db8::g/64",
		"fe80::1::2",
		"[2001:db8::1]/128",
		"2001:db8::1/abc",
		"192.0.2.0/24/32",
		"0.0.0.0/0",
		"::/0",
		"192.0.2.1/0",
		"2001:db8::1/0",
		"::ffff:0:0/96",
		"::ffff:192.0.2.1/80",
	}
	for _, raw := range invalid {
		p, err := ParseIPCIDR(raw)
		if err == nil {
			t.Errorf("ParseIPCIDR(%q) succeeded with %q, want ErrInvalidInput", raw, p.String())
			continue
		}
		if !errors.Is(err, ErrInvalidInput) {
			t.Errorf("ParseIPCIDR(%q) error = %v, want ErrInvalidInput", raw, err)
		}
	}
}

func TestParseClientAddrNoZeroFallback(t *testing.T) {
	for _, bad := range []string{"", "   ", "bad", "2001:db8::1%eth0", "fe80::1%lo0", "2001:db8:::1"} {
		addr, ok := ParseClientAddr(bad)
		if ok || addr.IsValid() {
			t.Errorf("ParseClientAddr(%q) = (%v, %v), want invalid", bad, addr, ok)
		}
	}

	addr, ok := ParseClientAddr("::ffff:203.0.113.9")
	if !ok || addr.String() != "203.0.113.9" {
		t.Fatalf("expected unmapped IPv4 203.0.113.9, got (%v, %v)", addr, ok)
	}
}

func TestMaskIPCIDR(t *testing.T) {
	cases := []struct {
		input string
		want  string
	}{
		{"", ""},
		{"192.0.2.45/32", "192.0.*.*/32"},
		{"203.0.113.0/24", "203.0.*.*/24"},
		{"2001:db8:85a3::1/128", "2001:db8::*/128"},
		{"2001:db8::/48", "2001:db8::*/48"},
		{"invalid", "***"},
	}
	for _, tc := range cases {
		got := MaskIPCIDR(tc.input)
		if got != tc.want {
			t.Errorf("MaskIPCIDR(%q) = %q, want %q", tc.input, got, tc.want)
		}
		if tc.input != "" && tc.input != "invalid" && strings.Contains(got, tc.input) {
			t.Errorf("MaskIPCIDR(%q) leaked full value: %q", tc.input, got)
		}
	}
}

func TestStoreIPv4IPv6MatchingExpiryAndAllowlist(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store := NewMemoryStore(WithClock(func() time.Time { return now }))

	exp := now.Add(10 * time.Minute)
	v4Ban, err := store.CreateBan(ctx, CreateBanInput{
		IPCIDR:    "198.51.100.42/24",
		Reason:    "ipv4 flood",
		ExpiresAt: &exp,
	})
	if err != nil {
		t.Fatalf("CreateBan ipv4: %v", err)
	}
	if v4Ban.IPCIDR != "198.51.100.0/24" || v4Ban.Version != 1 {
		t.Fatalf("unexpected v4 ban: %+v", v4Ban)
	}

	if _, err := store.CreateBan(ctx, CreateBanInput{
		IPCIDR: "2001:db8:abcd::1/64",
		Reason: "ipv6 flood",
	}); err != nil {
		t.Fatalf("CreateBan ipv6: %v", err)
	}

	if _, err := store.CreateBan(ctx, CreateBanInput{
		Identity: "Mallory",
		Reason:   "abuse",
	}); err != nil {
		t.Fatalf("CreateBan identity: %v", err)
	}

	// IPv4 CIDR match (including IPv4-mapped IPv6 client IP).
	for _, rawIP := range []string{"198.51.100.7", "::ffff:198.51.100.99"} {
		ip, _ := ParseClientAddr(rawIP)
		dec, err := store.CheckAccess(ctx, "bob", ip)
		if err != nil || dec.Allowed || dec.Code != DenyCodeBanned {
			t.Fatalf("expected IPv4 ban for %s, got (%+v, %v)", rawIP, dec, err)
		}
	}

	// IPv6 CIDR match.
	ip6Blocked, _ := ParseClientAddr("2001:db8:abcd::9999")
	if dec, err := store.CheckAccess(ctx, "bob", ip6Blocked); err != nil || dec.Allowed || dec.Code != DenyCodeBanned {
		t.Fatalf("expected IPv6 ban, got (%+v, %v)", dec, err)
	}
	ip6Allowed, _ := ParseClientAddr("2001:db8:ffff::1")
	if dec, err := store.CheckAccess(ctx, "bob", ip6Allowed); err != nil || !dec.Allowed {
		t.Fatalf("expected unrelated IPv6 allowed, got (%+v, %v)", dec, err)
	}

	// Invalid zero client addr never falsely matches IP bans.
	if dec, err := store.CheckAccess(ctx, "bob", netip.Addr{}); err != nil || !dec.Allowed {
		t.Fatalf("expected invalid client addr not to match IP bans, got (%+v, %v)", dec, err)
	}

	// Case-insensitive identity ban.
	if dec, err := store.CheckAccess(ctx, "mallory", ip6Allowed); err != nil || dec.Allowed || dec.Code != DenyCodeBanned {
		t.Fatalf("expected identity ban for mallory, got (%+v, %v)", dec, err)
	}

	// Advance clock past IPv4 ban expiry.
	now = now.Add(15 * time.Minute)
	ip4, _ := ParseClientAddr("198.51.100.7")
	if dec, err := store.CheckAccess(ctx, "bob", ip4); err != nil || !dec.Allowed {
		t.Fatalf("expected expired IPv4 ban to allow bob, got (%+v, %v)", dec, err)
	}

	// Active list omits expired bans by default.
	active, err := store.ListBans(ctx, false)
	if err != nil || len(active) != 2 {
		t.Fatalf("expected 2 active bans, got %d (err=%v)", len(active), err)
	}
	all, err := store.ListBans(ctx, true)
	if err != nil || len(all) != 3 {
		t.Fatalf("expected 3 total bans including expired, got %d (err=%v)", len(all), err)
	}

	// Allowlist enforcement mode + ban precedence over allowlist.
	if _, err := store.SetAllowlistMode(ctx, SetAllowlistModeInput{Mode: AllowlistModeEnforce}); err != nil {
		t.Fatalf("SetAllowlistMode: %v", err)
	}
	if dec, err := store.CheckAccess(ctx, "bob", ip6Allowed); err != nil || dec.Allowed || dec.Code != DenyCodeNotAllowlisted {
		t.Fatalf("expected not_allowlisted for bob, got (%+v, %v)", dec, err)
	}
	if _, created, _, err := store.UpsertAllowlistEntry(ctx, UpsertAllowlistInput{Identity: "Alice", Note: "ops"}); err != nil || !created {
		t.Fatalf("UpsertAllowlistEntry Alice: created=%v err=%v", created, err)
	}
	if dec, err := store.CheckAccess(ctx, "alice", ip6Allowed); err != nil || !dec.Allowed {
		t.Fatalf("expected allowlisted alice allowed, got (%+v, %v)", dec, err)
	}
	// Even if mallory is allowlisted, active ban wins.
	if _, _, _, err := store.UpsertAllowlistEntry(ctx, UpsertAllowlistInput{Identity: "mallory"}); err != nil {
		t.Fatalf("UpsertAllowlistEntry mallory: %v", err)
	}
	if dec, err := store.CheckAccess(ctx, "mallory", ip6Allowed); err != nil || dec.Allowed || dec.Code != DenyCodeBanned {
		t.Fatalf("expected active ban to override allowlist, got (%+v, %v)", dec, err)
	}
}

func TestStoreOptimisticLockingAndRestartDurability(t *testing.T) {
	ctx := context.Background()
	policyPath := filepath.Join(t.TempDir(), "nested", "policy.json")
	now := time.Date(2026, 12, 24, 15, 0, 0, 0, time.UTC)

	store, err := NewFileStore(policyPath, WithClock(func() time.Time { return now }))
	if err != nil {
		t.Fatalf("NewFileStore: %v", err)
	}

	exp := now.Add(time.Hour)
	created, err := store.CreateBan(ctx, CreateBanInput{
		Identity:  "eve",
		IPCIDR:    "2001:db8::1/128",
		Reason:    "initial",
		ExpiresAt: &exp,
		CreatedBy: "admin",
	})
	if err != nil {
		t.Fatalf("CreateBan: %v", err)
	}

	// Update with valid version succeeds and bumps version.
	newReason := "updated"
	updated, err := store.UpdateBan(ctx, created.ID, UpdateBanInput{
		Reason:          &newReason,
		ClearExpiresAt:  true,
		ExpectedVersion: created.Version,
	})
	if err != nil {
		t.Fatalf("UpdateBan: %v", err)
	}
	if updated.Version != 2 || updated.ExpiresAt != nil || updated.Reason != "updated" {
		t.Fatalf("unexpected updated ban: %+v", updated)
	}

	// Stale PATCH returns ErrConflict.
	if _, err := store.UpdateBan(ctx, created.ID, UpdateBanInput{
		Reason:          &newReason,
		ExpectedVersion: 1,
	}); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on stale PATCH, got %v", err)
	}

	// Stale DELETE returns ErrConflict.
	if _, err := store.DeleteBan(ctx, created.ID, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on stale DELETE, got %v", err)
	}

	// Set allowlist mode and entry.
	state, err := store.SetAllowlistMode(ctx, SetAllowlistModeInput{Mode: AllowlistModeEnforce, ExpectedVersion: 1})
	if err != nil {
		t.Fatalf("SetAllowlistMode: %v", err)
	}
	if _, err := store.SetAllowlistMode(ctx, SetAllowlistModeInput{Mode: AllowlistModeOff, ExpectedVersion: 1}); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on stale allowlist mode update, got %v", err)
	}
	entry, wasCreated, _, err := store.UpsertAllowlistEntry(ctx, UpsertAllowlistInput{Identity: "alice", Note: "vip"})
	if err != nil || !wasCreated || entry.Version != 1 {
		t.Fatalf("UpsertAllowlistEntry: entry=%+v created=%v err=%v", entry, wasCreated, err)
	}
	if _, err := store.DeleteAllowlistEntry(ctx, "alice", 99); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on stale allowlist delete, got %v", err)
	}

	// Reload from disk simulates process restart.
	reloaded, err := NewFileStore(policyPath, WithClock(func() time.Time { return now }))
	if err != nil {
		t.Fatalf("NewFileStore reload: %v", err)
	}
	gotBan, err := reloaded.GetBan(ctx, created.ID)
	if err != nil {
		t.Fatalf("GetBan after reload: %v", err)
	}
	if gotBan.Reason != "updated" || gotBan.Version != 2 || gotBan.ExpiresAt != nil || gotBan.IPCIDR != "2001:db8::1/128" {
		t.Fatalf("unexpected reloaded ban: %+v", gotBan)
	}
	gotAllowlist, err := reloaded.GetAllowlist(ctx)
	if err != nil {
		t.Fatalf("GetAllowlist after reload: %v", err)
	}
	if gotAllowlist.Mode != state.Mode || len(gotAllowlist.Entries) != 1 || gotAllowlist.Entries[0].Identity != "alice" {
		t.Fatalf("unexpected reloaded allowlist: %+v", gotAllowlist)
	}

	// Ensure no leftover temp files exist next to policy.json.
	dirEntries, err := os.ReadDir(filepath.Dir(policyPath))
	if err != nil {
		t.Fatalf("ReadDir: %v", err)
	}
	if len(dirEntries) != 1 || dirEntries[0].Name() != "policy.json" {
		t.Fatalf("unexpected leftover files in policy dir: %v", dirEntries)
	}

	// Corrupt persisted IPv6 must fail fast on load rather than silently zeroing.
	badPath := filepath.Join(t.TempDir(), "bad-policy.json")
	badJSON := `{"schema_version":1,"bans":[{"id":"b1","ip_cidr":"2001:db8::/129","version":1}],"allowlist":{"mode":"off","version":1,"entries":[]}}`
	if err := os.WriteFile(badPath, []byte(badJSON), 0o600); err != nil {
		t.Fatalf("write bad policy: %v", err)
	}
	if _, err := NewFileStore(badPath); err == nil {
		t.Fatal("expected NewFileStore to reject malformed persisted IPv6 CIDR")
	}

	// Unsupported schema version and duplicate IDs/identities must fail fast on load.
	badSchemaPath := filepath.Join(t.TempDir(), "bad-schema.json")
	badSchemaJSON := `{"schema_version":99,"bans":[],"allowlist":{"mode":"off","version":1,"entries":[]}}`
	if err := os.WriteFile(badSchemaPath, []byte(badSchemaJSON), 0o600); err != nil {
		t.Fatalf("write bad schema: %v", err)
	}
	if _, err := NewFileStore(badSchemaPath); err == nil {
		t.Fatal("expected NewFileStore to reject unsupported schema_version")
	}

	dupBanPath := filepath.Join(t.TempDir(), "dup-ban.json")
	dupBanJSON := `{"schema_version":1,"bans":[{"id":"b1","identity":"a","version":1},{"id":"b1","identity":"b","version":1}],"allowlist":{"mode":"off","version":1,"entries":[]}}`
	if err := os.WriteFile(dupBanPath, []byte(dupBanJSON), 0o600); err != nil {
		t.Fatalf("write dup ban: %v", err)
	}
	if _, err := NewFileStore(dupBanPath); err == nil {
		t.Fatal("expected NewFileStore to reject duplicate persisted ban ID")
	}
}
