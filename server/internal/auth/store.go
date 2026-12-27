package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const snapshotSchemaVersion = 1

// Store defines the pluggable persistence contract for users, token families,
// access sessions, rotating refresh tokens, and invite codes.
// Future SQLite or PostgreSQL adapters implement this interface without changing HTTP handlers.
type Store interface {
	CreateUser(ctx context.Context, user UserRecord) error
	GetUser(ctx context.Context, userID string) (UserRecord, bool, error)
	GetUserByUsername(ctx context.Context, username string) (UserRecord, bool, error)
	UpdateUser(ctx context.Context, user UserRecord) error

	CreateSessionBundle(ctx context.Context, family TokenFamily, access AccessSessionRecord, refresh RefreshTokenRecord) error
	GetAccessSessionByHash(ctx context.Context, tokenHash string) (AccessSessionRecord, TokenFamily, bool, error)
	RotateRefreshToken(ctx context.Context, currentHash string, now time.Time, newAccess AccessSessionRecord, newRefresh RefreshTokenRecord) (RotationResult, error)
	RevokeFamily(ctx context.Context, familyID, reason string, now time.Time) error
	RevokeFamilyByAccessHash(ctx context.Context, tokenHash, reason string, now time.Time) (string, bool, error)
	RevokeFamilyByRefreshHash(ctx context.Context, tokenHash, reason string, now time.Time) (string, bool, error)

	CreateInvite(ctx context.Context, invite InviteRecord) error
	GetInvite(ctx context.Context, inviteID string) (InviteRecord, bool, error)
	ListInvites(ctx context.Context, includeRevoked bool) ([]InviteRecord, error)
	UpdateInvite(ctx context.Context, inviteID string, expectedVersion int64, fn func(*InviteRecord) error) (InviteRecord, error)
	DeleteInvite(ctx context.Context, inviteID string, expectedVersion int64) (InviteRecord, error)
	RevokeChannelInvites(ctx context.Context, channelID, revokedBy string, now time.Time) ([]string, error)
	ConsumeInviteByCodeHash(ctx context.Context, codeHash string, now time.Time) (InviteRecord, error)
}

type persistedSnapshot struct {
	SchemaVersion int                   `json:"schema_version"`
	Users         []UserRecord          `json:"users"`
	Families      []TokenFamily         `json:"families"`
	AccessTokens  []AccessSessionRecord `json:"access_tokens"`
	RefreshTokens []RefreshTokenRecord  `json:"refresh_tokens"`
	Invites       []InviteRecord        `json:"invites"`
}

// StoreOption configures a LocalStore.
type StoreOption func(*LocalStore)

// WithStoreClock overrides the clock used for cleanup timestamps.
func WithStoreClock(now func() time.Time) StoreOption {
	return func(s *LocalStore) {
		if now != nil {
			s.now = func() time.Time { return now().UTC() }
		}
	}
}

// LocalStore is a thread-safe pure-Go Store supporting in-memory mode and
// atomic JSON file persistence (temp file -> fsync -> close -> rename, mode 0600).
// Only cryptographic hashes of tokens, passwords, and invite codes are stored.
type LocalStore struct {
	mu            sync.RWMutex
	path          string
	now           func() time.Time
	users         map[string]UserRecord
	usernames     map[string]string // lower(username) -> user_id
	families      map[string]TokenFamily
	accessByHash  map[string]AccessSessionRecord
	refreshByHash map[string]RefreshTokenRecord
	invites       map[string]InviteRecord
	inviteByHash  map[string]string // code_hash -> invite_id
}

// NewMemoryStore creates an in-memory LocalStore with no disk persistence.
func NewMemoryStore(opts ...StoreOption) *LocalStore {
	s := &LocalStore{
		now:           func() time.Time { return time.Now().UTC() },
		users:         make(map[string]UserRecord),
		usernames:     make(map[string]string),
		families:      make(map[string]TokenFamily),
		accessByHash:  make(map[string]AccessSessionRecord),
		refreshByHash: make(map[string]RefreshTokenRecord),
		invites:       make(map[string]InviteRecord),
		inviteByHash:  make(map[string]string),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(s)
		}
	}
	return s
}

// NewFileStore creates a LocalStore backed by an atomic JSON file at path.
func NewFileStore(path string, opts ...StoreOption) (*LocalStore, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("auth file path must not be empty")
	}
	s := NewMemoryStore(opts...)
	s.path = cleaned
	if err := s.loadFromDisk(); err != nil {
		return nil, err
	}
	return s, nil
}

// Path returns the configured persistence file path, or empty in memory mode.
func (s *LocalStore) Path() string {
	return s.path
}

func (s *LocalStore) CreateUser(_ context.Context, user UserRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if strings.TrimSpace(user.ID) == "" {
		return fmt.Errorf("%w: user_id is required", ErrInvalidInput)
	}
	if _, exists := s.users[user.ID]; exists {
		return fmt.Errorf("%w: user_id already exists", ErrConflict)
	}
	uname := strings.ToLower(strings.TrimSpace(user.Username))
	if uname != "" {
		if _, taken := s.usernames[uname]; taken {
			return ErrUsernameTaken
		}
		user.Username = uname
		s.usernames[uname] = user.ID
	}
	s.users[user.ID] = cloneUser(user)
	if err := s.persistLocked(); err != nil {
		delete(s.users, user.ID)
		if uname != "" {
			delete(s.usernames, uname)
		}
		return err
	}
	return nil
}

func (s *LocalStore) GetUser(_ context.Context, userID string) (UserRecord, bool, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	u, ok := s.users[strings.TrimSpace(userID)]
	if !ok {
		return UserRecord{}, false, nil
	}
	return cloneUser(u), true, nil
}

func (s *LocalStore) GetUserByUsername(_ context.Context, username string) (UserRecord, bool, error) {
	uname := strings.ToLower(strings.TrimSpace(username))
	if uname == "" {
		return UserRecord{}, false, nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	id, ok := s.usernames[uname]
	if !ok {
		return UserRecord{}, false, nil
	}
	u, ok := s.users[id]
	if !ok {
		return UserRecord{}, false, nil
	}
	return cloneUser(u), true, nil
}

func (s *LocalStore) UpdateUser(_ context.Context, user UserRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	prev, exists := s.users[user.ID]
	if !exists {
		return ErrUserNotFound
	}
	s.users[user.ID] = cloneUser(user)
	if err := s.persistLocked(); err != nil {
		s.users[user.ID] = prev
		return err
	}
	return nil
}

func (s *LocalStore) CreateSessionBundle(_ context.Context, family TokenFamily, access AccessSessionRecord, refresh RefreshTokenRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if family.ID == "" || access.TokenHash == "" || refresh.TokenHash == "" {
		return fmt.Errorf("%w: incomplete session bundle", ErrInvalidInput)
	}
	s.families[family.ID] = cloneFamily(family)
	s.accessByHash[access.TokenHash] = cloneAccess(access)
	s.refreshByHash[refresh.TokenHash] = cloneRefresh(refresh)
	if err := s.persistLocked(); err != nil {
		delete(s.families, family.ID)
		delete(s.accessByHash, access.TokenHash)
		delete(s.refreshByHash, refresh.TokenHash)
		return err
	}
	return nil
}

func (s *LocalStore) GetAccessSessionByHash(_ context.Context, tokenHash string) (AccessSessionRecord, TokenFamily, bool, error) {
	if tokenHash == "" {
		return AccessSessionRecord{}, TokenFamily{}, false, nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	acc, ok := s.accessByHash[tokenHash]
	if !ok {
		return AccessSessionRecord{}, TokenFamily{}, false, nil
	}
	fam, ok := s.families[acc.FamilyID]
	if !ok {
		return AccessSessionRecord{}, TokenFamily{}, false, nil
	}
	return cloneAccess(acc), cloneFamily(fam), true, nil
}

func (s *LocalStore) RotateRefreshToken(_ context.Context, currentHash string, now time.Time, newAccess AccessSessionRecord, newRefresh RefreshTokenRecord) (RotationResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now = now.UTC()

	rec, ok := s.refreshByHash[currentHash]
	if !ok {
		return RotationResult{NotFound: true}, nil
	}
	fam, famOK := s.families[rec.FamilyID]
	if !famOK {
		return RotationResult{NotFound: true}, nil
	}

	// Reuse detection: presenting an already-consumed refresh token revokes the entire family.
	if rec.ConsumedAt != nil {
		undo := s.revokeFamilyLocked(fam.ID, "refresh_token_reuse", now)
		if err := s.persistLocked(); err != nil {
			undo()
			return RotationResult{}, err
		}
		return RotationResult{
			UserID:     rec.UserID,
			FamilyID:   rec.FamilyID,
			AuthMethod: fam.AuthMethod,
			Reused:     true,
			Revoked:    true,
		}, nil
	}

	if fam.RevokedAt != nil || rec.RevokedAt != nil {
		return RotationResult{
			UserID:     rec.UserID,
			FamilyID:   rec.FamilyID,
			AuthMethod: fam.AuthMethod,
			Revoked:    true,
		}, nil
	}

	if !now.Before(rec.ExpiresAt) {
		return RotationResult{
			UserID:     rec.UserID,
			FamilyID:   rec.FamilyID,
			AuthMethod: fam.AuthMethod,
			Expired:    true,
		}, nil
	}

	prevRec := cloneRefresh(rec)
	prevFam := cloneFamily(fam)
	prevUser, hadUser := s.users[rec.UserID]

	consumedAt := now
	rec.ConsumedAt = &consumedAt
	rec.ReplacedByID = newRefresh.ID
	s.refreshByHash[currentHash] = rec

	newAccess.FamilyID = fam.ID
	newAccess.UserID = rec.UserID
	newRefresh.FamilyID = fam.ID
	newRefresh.UserID = rec.UserID

	s.accessByHash[newAccess.TokenHash] = cloneAccess(newAccess)
	s.refreshByHash[newRefresh.TokenHash] = cloneRefresh(newRefresh)

	fam.UpdatedAt = now
	s.families[fam.ID] = fam

	if hadUser {
		u := prevUser
		u.LastSeenAt = now
		u.UpdatedAt = now
		s.users[rec.UserID] = u
	}

	if err := s.persistLocked(); err != nil {
		s.refreshByHash[currentHash] = prevRec
		delete(s.accessByHash, newAccess.TokenHash)
		delete(s.refreshByHash, newRefresh.TokenHash)
		s.families[fam.ID] = prevFam
		if hadUser {
			s.users[rec.UserID] = prevUser
		}
		return RotationResult{}, err
	}
	return RotationResult{
		UserID:     rec.UserID,
		FamilyID:   fam.ID,
		AuthMethod: fam.AuthMethod,
	}, nil
}

func (s *LocalStore) RevokeFamily(_ context.Context, familyID, reason string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.families[familyID]; !ok {
		return nil
	}
	undo := s.revokeFamilyLocked(familyID, reason, now.UTC())
	if err := s.persistLocked(); err != nil {
		undo()
		return err
	}
	return nil
}

func (s *LocalStore) RevokeFamilyByAccessHash(_ context.Context, tokenHash, reason string, now time.Time) (string, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	acc, ok := s.accessByHash[tokenHash]
	if !ok {
		return "", false, nil
	}
	undo := s.revokeFamilyLocked(acc.FamilyID, reason, now.UTC())
	if err := s.persistLocked(); err != nil {
		undo()
		return "", false, err
	}
	return acc.FamilyID, true, nil
}

func (s *LocalStore) RevokeFamilyByRefreshHash(_ context.Context, tokenHash, reason string, now time.Time) (string, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rec, ok := s.refreshByHash[tokenHash]
	if !ok {
		return "", false, nil
	}
	undo := s.revokeFamilyLocked(rec.FamilyID, reason, now.UTC())
	if err := s.persistLocked(); err != nil {
		undo()
		return "", false, err
	}
	return rec.FamilyID, true, nil
}

func (s *LocalStore) revokeFamilyLocked(familyID, reason string, now time.Time) func() {
	fam, ok := s.families[familyID]
	if !ok {
		return func() {}
	}
	prevFam := cloneFamily(fam)
	prevAccess := make(map[string]AccessSessionRecord)
	prevRefresh := make(map[string]RefreshTokenRecord)

	if fam.RevokedAt == nil {
		ts := now
		fam.RevokedAt = &ts
		fam.RevokeReason = reason
		fam.UpdatedAt = now
		s.families[familyID] = fam
	}
	for hash, acc := range s.accessByHash {
		if acc.FamilyID == familyID && acc.RevokedAt == nil {
			prevAccess[hash] = cloneAccess(acc)
			ts := now
			acc.RevokedAt = &ts
			s.accessByHash[hash] = acc
		}
	}
	for hash, rt := range s.refreshByHash {
		if rt.FamilyID == familyID && rt.RevokedAt == nil {
			prevRefresh[hash] = cloneRefresh(rt)
			ts := now
			rt.RevokedAt = &ts
			s.refreshByHash[hash] = rt
		}
	}
	return func() {
		s.families[familyID] = prevFam
		for hash, acc := range prevAccess {
			s.accessByHash[hash] = acc
		}
		for hash, rt := range prevRefresh {
			s.refreshByHash[hash] = rt
		}
	}
}

func (s *LocalStore) CreateInvite(_ context.Context, invite InviteRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if strings.TrimSpace(invite.ID) == "" || strings.TrimSpace(invite.CodeHash) == "" {
		return fmt.Errorf("%w: invite id and code_hash are required", ErrInvalidInput)
	}
	if _, exists := s.invites[invite.ID]; exists {
		return fmt.Errorf("%w: invite id already exists", ErrConflict)
	}
	if _, dup := s.inviteByHash[invite.CodeHash]; dup {
		return fmt.Errorf("%w: invite code already exists", ErrConflict)
	}
	if invite.Version <= 0 {
		invite.Version = 1
	}
	s.invites[invite.ID] = cloneInvite(invite)
	s.inviteByHash[invite.CodeHash] = invite.ID
	if err := s.persistLocked(); err != nil {
		delete(s.invites, invite.ID)
		delete(s.inviteByHash, invite.CodeHash)
		return err
	}
	return nil
}

func (s *LocalStore) GetInvite(_ context.Context, inviteID string) (InviteRecord, bool, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	inv, ok := s.invites[strings.TrimSpace(inviteID)]
	if !ok {
		return InviteRecord{}, false, nil
	}
	return cloneInvite(inv), true, nil
}

func (s *LocalStore) ListInvites(_ context.Context, includeRevoked bool) ([]InviteRecord, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]InviteRecord, 0, len(s.invites))
	for _, inv := range s.invites {
		if !includeRevoked && inv.RevokedAt != nil {
			continue
		}
		out = append(out, cloneInvite(inv))
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.After(out[j].CreatedAt)
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

func (s *LocalStore) UpdateInvite(_ context.Context, inviteID string, expectedVersion int64, fn func(*InviteRecord) error) (InviteRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	inv, ok := s.invites[strings.TrimSpace(inviteID)]
	if !ok {
		return InviteRecord{}, ErrInviteNotFound
	}
	if expectedVersion > 0 && inv.Version != expectedVersion {
		return InviteRecord{}, ErrConflict
	}
	updated := cloneInvite(inv)
	if err := fn(&updated); err != nil {
		return InviteRecord{}, err
	}
	updated.Version = inv.Version + 1
	updated.UpdatedAt = s.now()
	s.invites[updated.ID] = cloneInvite(updated)
	if err := s.persistLocked(); err != nil {
		s.invites[inv.ID] = inv
		return InviteRecord{}, err
	}
	return cloneInvite(updated), nil
}

func (s *LocalStore) DeleteInvite(_ context.Context, inviteID string, expectedVersion int64) (InviteRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := strings.TrimSpace(inviteID)
	inv, ok := s.invites[id]
	if !ok {
		return InviteRecord{}, ErrInviteNotFound
	}
	if expectedVersion > 0 && inv.Version != expectedVersion {
		return InviteRecord{}, ErrConflict
	}
	delete(s.invites, id)
	delete(s.inviteByHash, inv.CodeHash)
	if err := s.persistLocked(); err != nil {
		s.invites[id] = inv
		s.inviteByHash[inv.CodeHash] = id
		return InviteRecord{}, err
	}
	return cloneInvite(inv), nil
}

func (s *LocalStore) RevokeChannelInvites(_ context.Context, channelID, revokedBy string, now time.Time) ([]string, error) {
	if channelID == "" {
		return nil, nil
	}
	now = now.UTC()
	s.mu.Lock()
	defer s.mu.Unlock()
	var prev []InviteRecord
	for id, inv := range s.invites {
		if inv.ChannelID != channelID || inv.RevokedAt != nil {
			continue
		}
		prev = append(prev, inv)
		revokedAt := now
		inv.RevokedAt = &revokedAt
		inv.RevokedBy = revokedBy
		inv.UpdatedAt = now
		inv.Version++
		s.invites[id] = inv
	}
	if len(prev) == 0 {
		return nil, nil
	}
	if err := s.persistLocked(); err != nil {
		for _, inv := range prev {
			s.invites[inv.ID] = inv
		}
		return nil, err
	}
	ids := make([]string, len(prev))
	for i, inv := range prev {
		ids[i] = inv.ID
	}
	sort.Strings(ids)
	return ids, nil
}

func (s *LocalStore) ConsumeInviteByCodeHash(_ context.Context, codeHash string, now time.Time) (InviteRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now = now.UTC()
	id, ok := s.inviteByHash[codeHash]
	if !ok {
		return InviteRecord{}, ErrInvalidInvite
	}
	inv, ok := s.invites[id]
	if !ok {
		return InviteRecord{}, ErrInvalidInvite
	}
	if inv.RevokedAt != nil {
		return InviteRecord{}, ErrInviteRevoked
	}
	if inv.ExpiresAt != nil && !now.Before(*inv.ExpiresAt) {
		return InviteRecord{}, ErrInviteExpired
	}
	if inv.MaxUses > 0 && inv.Uses >= inv.MaxUses {
		return InviteRecord{}, ErrInviteExhausted
	}
	prev := cloneInvite(inv)
	inv.Uses++
	inv.UpdatedAt = now
	inv.Version++
	s.invites[inv.ID] = inv
	if err := s.persistLocked(); err != nil {
		s.invites[prev.ID] = prev
		return InviteRecord{}, err
	}
	return cloneInvite(inv), nil
}

func (s *LocalStore) loadFromDisk() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read auth store file: %w", err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}
	var snap persistedSnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return fmt.Errorf("parse auth store file: %w", err)
	}
	if snap.SchemaVersion != 0 && snap.SchemaVersion != snapshotSchemaVersion {
		return fmt.Errorf("unsupported auth store schema_version %d", snap.SchemaVersion)
	}
	for _, u := range snap.Users {
		s.users[u.ID] = cloneUser(u)
		if uname := strings.ToLower(strings.TrimSpace(u.Username)); uname != "" {
			s.usernames[uname] = u.ID
		}
	}
	for _, f := range snap.Families {
		s.families[f.ID] = cloneFamily(f)
	}
	for _, a := range snap.AccessTokens {
		s.accessByHash[a.TokenHash] = cloneAccess(a)
	}
	for _, r := range snap.RefreshTokens {
		s.refreshByHash[r.TokenHash] = cloneRefresh(r)
	}
	for _, inv := range snap.Invites {
		s.invites[inv.ID] = cloneInvite(inv)
		s.inviteByHash[inv.CodeHash] = inv.ID
	}
	return nil
}

func (s *LocalStore) persistLocked() error {
	if s.path == "" {
		return nil
	}
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create auth store directory: %w", err)
	}

	snap := persistedSnapshot{
		SchemaVersion: snapshotSchemaVersion,
		Users:         make([]UserRecord, 0, len(s.users)),
		Families:      make([]TokenFamily, 0, len(s.families)),
		AccessTokens:  make([]AccessSessionRecord, 0, len(s.accessByHash)),
		RefreshTokens: make([]RefreshTokenRecord, 0, len(s.refreshByHash)),
		Invites:       make([]InviteRecord, 0, len(s.invites)),
	}
	for _, u := range s.users {
		snap.Users = append(snap.Users, u)
	}
	for _, f := range s.families {
		snap.Families = append(snap.Families, f)
	}
	for _, a := range s.accessByHash {
		snap.AccessTokens = append(snap.AccessTokens, a)
	}
	for _, r := range s.refreshByHash {
		snap.RefreshTokens = append(snap.RefreshTokens, r)
	}
	for _, inv := range s.invites {
		snap.Invites = append(snap.Invites, inv)
	}

	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal auth store: %w", err)
	}

	tmp, err := os.CreateTemp(dir, ".auth-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp auth file: %w", err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp auth file: %w", err)
	}
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp auth file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("fsync temp auth file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp auth file: %w", err)
	}
	if err := os.Rename(tmpPath, s.path); err != nil {
		return fmt.Errorf("rename temp auth file: %w", err)
	}
	cleanup = false
	return nil
}

func cloneTimePtr(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	v := t.UTC()
	return &v
}

func cloneUser(u UserRecord) UserRecord {
	if len(u.ExternalIdentities) > 0 {
		ext := make([]ExternalIdentity, len(u.ExternalIdentities))
		copy(ext, u.ExternalIdentities)
		u.ExternalIdentities = ext
	}
	return u
}

func cloneFamily(f TokenFamily) TokenFamily {
	f.RevokedAt = cloneTimePtr(f.RevokedAt)
	return f
}

func cloneAccess(a AccessSessionRecord) AccessSessionRecord {
	a.RevokedAt = cloneTimePtr(a.RevokedAt)
	return a
}

func cloneRefresh(r RefreshTokenRecord) RefreshTokenRecord {
	r.ConsumedAt = cloneTimePtr(r.ConsumedAt)
	r.RevokedAt = cloneTimePtr(r.RevokedAt)
	return r
}

func cloneInvite(inv InviteRecord) InviteRecord {
	inv.ExpiresAt = cloneTimePtr(inv.ExpiresAt)
	inv.RevokedAt = cloneTimePtr(inv.RevokedAt)
	return inv
}
