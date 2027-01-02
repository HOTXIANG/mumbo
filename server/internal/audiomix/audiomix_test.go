package audiomix

import (
	"context"
	"errors"
	"fmt"
	"math"
	"sync"
	"testing"
	"time"
)

type testClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *testClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *testClock) advance(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func newTestManager(opts Options) (*Manager, *testClock) {
	clk := &testClock{t: time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)}
	opts.Now = clk.now
	if opts.HeartbeatTTL == 0 {
		opts.HeartbeatTTL = 15 * time.Second
	}
	return NewManager(opts), clk
}

func TestHeartbeatTTLAndNodeCoverage(t *testing.T) {
	m, clk := newTestManager(Options{})
	if m.HealthyForNode("default") || m.HealthyWorkerCount() != 0 {
		t.Fatal("empty registry must be unhealthy")
	}
	if _, err := m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"eu", "default", "eu"}}); err != nil {
		t.Fatalf("Heartbeat: %v", err)
	}
	w, ok := m.HealthyWorker("a")
	if !ok || len(w.NodeIDs) != 2 || w.NodeIDs[0] != "default" || w.NodeIDs[1] != "eu" {
		t.Fatalf("worker = %+v ok=%v", w, ok)
	}
	if !m.HealthyForNode("default") || !m.HealthyForNode("eu") || m.HealthyForNode("us") {
		t.Fatal("node coverage mismatch")
	}
	clk.advance(15 * time.Second)
	if !m.HealthyForNode("default") {
		t.Fatal("exactly TTL must still be healthy")
	}
	clk.advance(time.Nanosecond)
	if m.HealthyForNode("default") || m.HealthyWorkerCount() != 0 {
		t.Fatal("expired heartbeat must be unhealthy")
	}
	if _, ok := m.HealthyWorker("a"); ok {
		t.Fatal("expired worker must not be healthy")
	}
	if _, err := m.Heartbeat(Worker{WorkerID: " "}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("blank worker err = %v", err)
	}
}

func TestHeartbeatBumpsGenerationOnlyOnTopologyChange(t *testing.T) {
	m, clk := newTestManager(Options{})
	g0 := m.Generation()
	_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default"}})
	g1 := m.Generation()
	if g1 == g0 {
		t.Fatal("new worker must bump generation")
	}
	_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default"}})
	if m.Generation() != g1 {
		t.Fatal("steady heartbeat must not bump generation")
	}
	_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default", "eu"}})
	g2 := m.Generation()
	if g2 == g1 {
		t.Fatal("node change must bump generation")
	}
	clk.advance(time.Minute)
	_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default", "eu"}})
	if m.Generation() == g2 {
		t.Fatal("revived worker must bump generation")
	}
}

func TestWorkerCapacityAndPruning(t *testing.T) {
	m, clk := newTestManager(Options{MaxWorkers: 2})
	_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default"}})
	_, _ = m.Heartbeat(Worker{WorkerID: "b", NodeIDs: []string{"default"}})
	if _, err := m.Heartbeat(Worker{WorkerID: "c", NodeIDs: []string{"default"}}); !errors.Is(err, ErrTooManyWorkers) {
		t.Fatalf("err = %v, want ErrTooManyWorkers", err)
	}
	clk.advance(15 * time.Second * workerRetentionMultiple * 2)
	if _, err := m.Heartbeat(Worker{WorkerID: "c", NodeIDs: []string{"default"}}); err != nil {
		t.Fatalf("long-dead workers must be pruned: %v", err)
	}
}

func TestOwnerForRoomIsDeterministicAndExclusive(t *testing.T) {
	m, _ := newTestManager(Options{})
	if m.OwnerForRoom("default", "mumbo-x") != "" {
		t.Fatal("no workers => no owner")
	}
	for _, id := range []string{"a", "b", "c"} {
		_, _ = m.Heartbeat(Worker{WorkerID: id, NodeIDs: []string{"default"}})
	}
	_, _ = m.Heartbeat(Worker{WorkerID: "eu-only", NodeIDs: []string{"eu"}})
	counts := map[string]int{}
	for i := 0; i < 300; i++ {
		room := fmt.Sprintf("mumbo-room-%d", i)
		owner := m.OwnerForRoom("default", room)
		if owner == "" || owner == "eu-only" {
			t.Fatalf("owner(%s) = %q", room, owner)
		}
		if again := m.OwnerForRoom("default", room); again != owner {
			t.Fatal("ownership must be deterministic")
		}
		counts[owner]++
	}
	if len(counts) != 3 {
		t.Fatalf("rendezvous hashing should spread rooms across workers: %v", counts)
	}
	if m.OwnerForRoom("eu", "mumbo-room-1") != "eu-only" {
		t.Fatal("eu rooms must be owned by eu worker")
	}
}

func TestPreferenceUpdateResetAckMonotonic(t *testing.T) {
	m, _ := newTestManager(Options{})
	p := m.Get("room", "alice")
	if p.Revision != 0 || p.Speakers == nil || p.EffectiveRequestedMode() != ModeMixed {
		t.Fatalf("defaults = %+v", p)
	}
	direct := ModeDirect
	p, err := m.Update("room", "alice", &direct, map[string]SpeakerPreference{"bob": {Volume: 2, Split: true}})
	if err != nil || p.Revision != 1 || p.Mode != ModeDirect || !p.Speakers["bob"].Split {
		t.Fatalf("Update = %+v err=%v", p, err)
	}
	// Returned snapshot is a copy.
	p.Speakers["bob"] = SpeakerPreference{}
	if m.Get("room", "alice").Speakers["bob"].Volume != 2 {
		t.Fatal("Get must return isolated copies")
	}
	if p, _ = m.Update("room", "alice", nil, nil); p.Revision != 2 || p.Mode != ModeDirect || len(p.Speakers) != 1 {
		t.Fatalf("no-op update must keep state but bump revision: %+v", p)
	}
	if _, err := m.Ack("room", "alice", 3); !errors.Is(err, ErrRevisionAhead) {
		t.Fatalf("ack ahead err = %v", err)
	}
	if p, _ = m.Ack("room", "alice", 2); p.AppliedRevision != 2 {
		t.Fatalf("ack = %+v", p)
	}
	if p, _ = m.Ack("room", "alice", 1); p.AppliedRevision != 2 {
		t.Fatalf("stale ack must be ignored: %+v", p)
	}
	if SyncState(ReasonDefault, p) != SyncApplied {
		t.Fatal("applied state expected")
	}
	p, _ = m.Reset("room", "alice")
	if p.Revision != 3 || p.Mode != "" || len(p.Speakers) != 0 || p.AppliedRevision != 2 || SyncState(ReasonDefault, p) != SyncPending {
		t.Fatalf("Reset = %+v", p)
	}
	if SyncState(ReasonE2EE, p) != SyncUnavailable || SyncState(ReasonMixerUnavailable, p) != SyncUnavailable {
		t.Fatal("forced direct must be unavailable")
	}
	if SyncState(ReasonClientOverride, p) != SyncApplied {
		t.Fatal("client override must converge immediately to applied even when applied_revision < revision")
	}
	if _, err := m.Ack("room", "nobody", 1); !errors.Is(err, ErrRevisionAhead) {
		t.Fatalf("ack unknown ahead err = %v", err)
	}
	if p, err := m.Ack("room", "nobody", 0); err != nil || p.Revision != 0 {
		t.Fatalf("ack unknown zero = %+v err=%v", p, err)
	}
}

func TestSyncState(t *testing.T) {
	cases := []struct {
		name   string
		reason string
		pref   Preference
		want   string
	}{
		{
			name:   "client_override_unacked_converges_immediately",
			reason: ReasonClientOverride,
			pref:   Preference{Mode: ModeDirect, Revision: 5, AppliedRevision: 0},
			want:   SyncApplied,
		},
		{
			name:   "client_override_partially_acked_converges_immediately",
			reason: ReasonClientOverride,
			pref:   Preference{Mode: ModeDirect, Revision: 5, AppliedRevision: 2},
			want:   SyncApplied,
		},
		{
			name:   "client_override_fully_acked",
			reason: ReasonClientOverride,
			pref:   Preference{Mode: ModeDirect, Revision: 5, AppliedRevision: 5},
			want:   SyncApplied,
		},
		{
			name:   "default_mixed_pending_when_applied_behind",
			reason: ReasonDefault,
			pref:   Preference{Mode: ModeMixed, Revision: 3, AppliedRevision: 2},
			want:   SyncPending,
		},
		{
			name:   "default_mixed_applied_when_zero",
			reason: ReasonDefault,
			pref:   Preference{Revision: 0, AppliedRevision: 0},
			want:   SyncApplied,
		},
		{
			name:   "default_mixed_applied_when_caught_up",
			reason: ReasonDefault,
			pref:   Preference{Mode: ModeMixed, Revision: 3, AppliedRevision: 3},
			want:   SyncApplied,
		},
		{
			name:   "e2ee_unavailable_even_when_caught_up",
			reason: ReasonE2EE,
			pref:   Preference{Revision: 2, AppliedRevision: 2},
			want:   SyncUnavailable,
		},
		{
			name:   "e2ee_unavailable_when_behind",
			reason: ReasonE2EE,
			pref:   Preference{Revision: 2, AppliedRevision: 0},
			want:   SyncUnavailable,
		},
		{
			name:   "mixer_unavailable_even_when_caught_up",
			reason: ReasonMixerUnavailable,
			pref:   Preference{Revision: 2, AppliedRevision: 2},
			want:   SyncUnavailable,
		},
		{
			name:   "mixer_unavailable_when_behind",
			reason: ReasonMixerUnavailable,
			pref:   Preference{Revision: 2, AppliedRevision: 0},
			want:   SyncUnavailable,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := SyncState(tc.reason, tc.pref); got != tc.want {
				t.Fatalf("SyncState(%q, rev=%d, applied=%d) = %q, want %q", tc.reason, tc.pref.Revision, tc.pref.AppliedRevision, got, tc.want)
			}
		})
	}
}

func TestSetPreferredModeOnlyBumpsOnChange(t *testing.T) {
	m, _ := newTestManager(Options{})
	if _, changed, err := m.SetPreferredMode("room", "alice", ModeMixed); err != nil || changed {
		t.Fatalf("default mixed must be a no-op: changed=%v err=%v", changed, err)
	}
	if len(m.ListRoom("room")) != 0 {
		t.Fatal("no record should be created for default mode")
	}
	p, changed, _ := m.SetPreferredMode("room", "alice", ModeDirect)
	if !changed || p.Revision != 1 {
		t.Fatalf("direct = %+v changed=%v", p, changed)
	}
	if _, changed, _ = m.SetPreferredMode("room", "alice", ModeDirect); changed {
		t.Fatal("same mode must not bump")
	}
	if p, changed, _ = m.SetPreferredMode("room", "alice", ModeMixed); !changed || p.Revision != 2 {
		t.Fatalf("back to mixed = %+v", p)
	}
	if _, _, err := m.SetPreferredMode("room", "alice", "stereo"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("invalid mode err = %v", err)
	}
}

func TestValidation(t *testing.T) {
	for _, v := range []float64{-0.0001, 3.0001, math.NaN(), math.Inf(1), math.Inf(-1)} {
		if err := (SpeakerPreference{Volume: v}).Validate(); !errors.Is(err, ErrInvalidInput) {
			t.Fatalf("volume %v accepted", v)
		}
	}
	for _, v := range []float64{0, 1, 3} {
		if err := (SpeakerPreference{Volume: v}).Validate(); err != nil {
			t.Fatalf("volume %v rejected: %v", v, err)
		}
	}
	long := make([]byte, MaxIdentityBytes+1)
	for i := range long {
		long[i] = 'a'
	}
	for _, id := range []string{"", " a", "a ", "a\x00b", string(long), "mumbo-mixer", "MUMBO-MIXER", "\xff"} {
		if err := ValidateSpeakerIdentity(id); !errors.Is(err, ErrInvalidInput) {
			t.Fatalf("speaker %q accepted", id)
		}
	}
	big := map[string]SpeakerPreference{}
	for i := 0; i <= MaxSpeakers; i++ {
		big[fmt.Sprintf("s%d", i)] = SpeakerPreference{Volume: 1}
	}
	if err := ValidateSpeakers(big); !errors.Is(err, ErrInvalidInput) {
		t.Fatal("oversized map accepted")
	}
	m, _ := newTestManager(Options{})
	bad := "bad"
	if _, err := m.Update("room", "alice", &bad, nil); !errors.Is(err, ErrInvalidInput) {
		t.Fatal("invalid mode accepted")
	}
	if _, err := m.Update("", "alice", nil, nil); !errors.Is(err, ErrInvalidInput) {
		t.Fatal("empty room accepted")
	}
	if m.Get("room", "alice").Revision != 0 {
		t.Fatal("rejected updates must not create records")
	}
}

func TestStoreFull(t *testing.T) {
	m, _ := newTestManager(Options{MaxPreferences: 1})
	if _, err := m.Update("room", "alice", nil, nil); err != nil {
		t.Fatalf("first: %v", err)
	}
	if _, err := m.Update("room", "bob", nil, nil); !errors.Is(err, ErrStoreFull) {
		t.Fatalf("err = %v, want ErrStoreFull", err)
	}
	if p, err := m.Reset("room", "bob"); err != nil || p.Revision != 0 || len(m.ListRoom("room")) != 1 {
		t.Fatalf("reset of unknown listener must be an allocation-free no-op: %+v err=%v", p, err)
	}
	if _, err := m.Update("room", "alice", nil, nil); err != nil {
		t.Fatalf("existing record must still update: %v", err)
	}
	m.DeleteRoom("room")
	if _, err := m.Update("room", "bob", nil, nil); err != nil {
		t.Fatalf("after DeleteRoom: %v", err)
	}
}

func TestWaitWakesOnChangeTimeoutAndCancel(t *testing.T) {
	m, _ := newTestManager(Options{})
	g := m.Generation()
	if got := m.Wait(context.Background(), g-1, time.Hour); got != g {
		t.Fatalf("stale since must return immediately: %d", got)
	}
	if got := m.Wait(context.Background(), g, 10*time.Millisecond); got != g {
		t.Fatalf("timeout must return same generation: %d", got)
	}
	done := make(chan uint64, 1)
	go func() { done <- m.Wait(context.Background(), g, 10*time.Second) }()
	time.Sleep(20 * time.Millisecond)
	if _, err := m.Update("room", "alice", nil, nil); err != nil {
		t.Fatalf("Update: %v", err)
	}
	select {
	case got := <-done:
		if got <= g {
			t.Fatalf("woken generation = %d", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Wait not woken")
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { done <- m.Wait(ctx, m.Generation(), 10*time.Second) }()
	time.Sleep(20 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Wait not cancelled")
	}
}

func TestConcurrentUpdatesAndAcksAreRaceFreeAndMonotonic(t *testing.T) {
	m, _ := newTestManager(Options{})
	const n = 64
	var wg sync.WaitGroup
	var maxAck uint64
	var mu sync.Mutex
	for i := 0; i < n; i++ {
		wg.Add(3)
		go func(i int) {
			defer wg.Done()
			_, _ = m.Update("room", "alice", nil, map[string]SpeakerPreference{"bob": {Volume: float64(i%4) * 0.5}})
		}(i)
		go func() {
			defer wg.Done()
			rev := m.Get("room", "alice").Revision
			p, err := m.Ack("room", "alice", rev)
			if err != nil {
				t.Errorf("Ack: %v", err)
				return
			}
			mu.Lock()
			if p.AppliedRevision < maxAck {
				mu.Unlock()
				return
			}
			maxAck = p.AppliedRevision
			mu.Unlock()
		}()
		go func() {
			defer wg.Done()
			_ = m.ListRoom("room")
			_ = m.OwnerForRoom("default", "room")
			_, _ = m.Heartbeat(Worker{WorkerID: "a", NodeIDs: []string{"default"}})
		}()
	}
	wg.Wait()
	p := m.Get("room", "alice")
	if p.Revision != n || p.AppliedRevision > p.Revision {
		t.Fatalf("final = rev %d applied %d", p.Revision, p.AppliedRevision)
	}
}

func TestNilManagerIsSafe(t *testing.T) {
	var m *Manager
	if m.HealthyForNode("default") || m.HealthyWorkerCount() != 0 || m.OwnerForRoom("default", "r") != "" || m.Generation() != 0 {
		t.Fatal("nil manager must be inert")
	}
	m.Bump()
	m.DeleteRoom("r")
	if p := m.Get("r", "a"); p.Revision != 0 {
		t.Fatal("nil Get must return defaults")
	}
}

func TestStoreFullEvictsLeastRecentlyUpdatedIdleRecord(t *testing.T) {
	m, clk := newTestManager(Options{MaxPreferences: 2, EvictAfter: time.Minute})
	oldPref, _ := m.Update("room", "old", nil, nil)
	clk.advance(30 * time.Second)
	_, _ = m.Update("room", "newer", nil, nil)
	if _, err := m.Update("room", "third", nil, nil); !errors.Is(err, ErrStoreFull) {
		t.Fatalf("records younger than EvictAfter must not be evicted: %v", err)
	}
	clk.advance(45 * time.Second) // old idle 75s, newer idle 45s
	gen := m.Generation()
	if _, err := m.Update("room", "third", nil, nil); err != nil {
		t.Fatalf("idle record should be evicted: %v", err)
	}
	if m.Get("room", "old").Revision != 0 || m.Get("room", "newer").Revision == 0 || m.Get("room", "third").Revision == 0 {
		t.Fatal("least-recently-updated idle record must be the one evicted")
	}
	if m.Generation() < gen+2 { // eviction bump + update bump
		t.Fatalf("eviction must bump generation: %d -> %d", gen, m.Generation())
	}
	// A recreated record's revision is strictly greater than before eviction.
	clk.advance(2 * time.Minute)
	recreated, err := m.Update("room", "old", nil, nil)
	if err != nil {
		t.Fatalf("recreate: %v", err)
	}
	if recreated.Revision <= oldPref.Revision {
		t.Fatalf("recreated revision %d must exceed evicted revision %d", recreated.Revision, oldPref.Revision)
	}
}

func TestStoreFullNeverEvictsLiveListeners(t *testing.T) {
	m, clk := newTestManager(Options{MaxPreferences: 2, EvictAfter: time.Minute})
	live := map[string]bool{"alice": true}
	m.SetLivenessCheck(func(room, identity string) bool { return room == "room" && live[identity] })
	_, _ = m.Update("room", "alice", nil, map[string]SpeakerPreference{"bob": {Volume: 2}})
	clk.advance(time.Second)
	_, _ = m.Update("room", "carol", nil, nil)
	clk.advance(time.Hour)
	if _, err := m.Update("room", "dave", nil, nil); err != nil {
		t.Fatalf("offline carol should be evicted: %v", err)
	}
	if p := m.Get("room", "alice"); p.Revision == 0 || p.Speakers["bob"].Volume != 2 {
		t.Fatalf("live alice was evicted: %+v", p)
	}
	live["dave"] = true
	if _, err := m.Update("room", "erin", nil, nil); !errors.Is(err, ErrStoreFull) {
		t.Fatalf("all-live store must report ErrStoreFull, got %v", err)
	}
}

func TestEvictionWakesLongPoll(t *testing.T) {
	m, clk := newTestManager(Options{MaxPreferences: 1, EvictAfter: time.Minute})
	_, _ = m.Update("room", "old", nil, nil)
	clk.advance(2 * time.Minute)
	gen := m.Generation()
	done := make(chan uint64, 1)
	go func() { done <- m.Wait(context.Background(), gen, 10*time.Second) }()
	time.Sleep(20 * time.Millisecond)
	if _, err := m.Update("room", "new", nil, nil); err != nil {
		t.Fatalf("Update: %v", err)
	}
	select {
	case got := <-done:
		if got <= gen {
			t.Fatalf("generation not advanced: %d", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("long-poll not woken")
	}
}
