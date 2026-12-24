package profile

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	// MaxUserIDLength is the maximum rune length of a user identifier.
	MaxUserIDLength = 128
	// MaxDisplayNameLength is the maximum rune length of a user display name.
	MaxDisplayNameLength = 128
	// MaxBioBytes is the maximum UTF-8 byte length of a user bio.
	MaxBioBytes = 2048
	// DefaultMaxAvatarBytes is the default maximum size for uploaded avatars (2 MiB).
	DefaultMaxAvatarBytes int64 = 2 << 20

	profileSnapshotSchemaVersion = 1
)

var (
	// ErrInvalidInput indicates malformed or disallowed profile/avatar fields.
	ErrInvalidInput = errors.New("invalid profile input")
	// ErrBioTooLarge indicates a bio exceeds MaxBioBytes.
	ErrBioTooLarge = errors.New("bio exceeds maximum length")
	// ErrAvatarTooLarge indicates an avatar exceeds the configured max byte limit.
	ErrAvatarTooLarge = errors.New("avatar exceeds maximum size")
	// ErrUnsupportedMediaType indicates an avatar is not a supported PNG, JPEG, or WebP image.
	ErrUnsupportedMediaType = errors.New("unsupported avatar media type")
	// ErrAvatarNotFound indicates no avatar is stored for the user.
	ErrAvatarNotFound = errors.New("avatar not found")
)

var (
	rawHTMLTagPattern    = regexp.MustCompile(`(?i)</?[a-z][a-z0-9-]*(?:\s[^>]*)?/?>|<!--|<!doctype\b`)
	dangerousSchemeRegex = regexp.MustCompile(`(?i)\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html\b`)

	pngMagic  = []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}
	jpegMagic = []byte{0xFF, 0xD8, 0xFF}
	riffMagic = []byte("RIFF")
	webpMagic = []byte("WEBP")
)

// Profile represents a user's public profile metadata.
type Profile struct {
	UserID          string    `json:"user_id"`
	DisplayName     string    `json:"display_name,omitempty"`
	Bio             string    `json:"bio"`
	HasAvatar       bool      `json:"has_avatar"`
	AvatarETag      string    `json:"avatar_etag,omitempty"`
	AvatarMimeType  string    `json:"avatar_mime_type,omitempty"`
	AvatarSizeBytes int64     `json:"avatar_size_bytes,omitempty"`
	UpdatedAt       time.Time `json:"updated_at,omitempty"`
}

// PatchInput describes partial updates to a user's profile.
type PatchInput struct {
	DisplayName *string
	Bio         *string
}

// BioResetResult captures the outcome of an admin target bio reset.
type BioResetResult struct {
	Profile          Profile
	HadBio           bool
	PreviousBioBytes int
}

// AvatarMeta holds metadata for a stored avatar object.
type AvatarMeta struct {
	UserID      string    `json:"user_id"`
	ContentType string    `json:"content_type"`
	ETag        string    `json:"etag"`
	SizeBytes   int64     `json:"size_bytes"`
	UpdatedAt   time.Time `json:"updated_at"`
}

// AvatarObject holds raw avatar bytes and metadata.
type AvatarObject struct {
	AvatarMeta
	Data []byte
}

// ProfileStore defines the persistence contract for user profiles.
type ProfileStore interface {
	Get(ctx context.Context, userID string) (Profile, error)
	Patch(ctx context.Context, userID string, in PatchInput) (Profile, error)
	ResetBio(ctx context.Context, targetUserID string) (BioResetResult, error)
	SetAvatarMeta(ctx context.Context, userID string, meta AvatarMeta) (Profile, error)
	ClearAvatarMeta(ctx context.Context, userID string) (Profile, error)
}

// AvatarStorage defines the pluggable file/object storage contract for avatars (#26-D3=A).
// Implementations store raw validated image bytes without server-side transcoding.
type AvatarStorage interface {
	Put(ctx context.Context, userID string, data []byte, contentType string) (AvatarMeta, error)
	Get(ctx context.Context, userID string) (AvatarObject, error)
	Delete(ctx context.Context, userID string) error
}

// ValidateUserID validates and normalizes a user identity path parameter.
func ValidateUserID(raw string) (string, error) {
	id := strings.TrimSpace(raw)
	if id == "" {
		return "", fmt.Errorf("%w: user id is required", ErrInvalidInput)
	}
	if !utf8.ValidString(id) {
		return "", fmt.Errorf("%w: user id must be valid UTF-8", ErrInvalidInput)
	}
	if utf8.RuneCountInString(id) > MaxUserIDLength {
		return "", fmt.Errorf("%w: user id exceeds %d characters", ErrInvalidInput, MaxUserIDLength)
	}
	for _, r := range id {
		if unicode.IsControl(r) || r == '/' || r == '\\' {
			return "", fmt.Errorf("%w: user id contains disallowed characters", ErrInvalidInput)
		}
	}
	if id == "." || id == ".." {
		return "", fmt.Errorf("%w: user id is invalid", ErrInvalidInput)
	}
	return id, nil
}

// SanitizeDisplayName validates and cleans an optional user display name.
func SanitizeDisplayName(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: display_name must be valid UTF-8", ErrInvalidInput)
	}
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if unicode.IsControl(r) {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.TrimSpace(b.String())
	if utf8.RuneCountInString(cleaned) > MaxDisplayNameLength {
		return "", fmt.Errorf("%w: display_name exceeds %d characters", ErrInvalidInput, MaxDisplayNameLength)
	}
	if rawHTMLTagPattern.MatchString(cleaned) {
		return "", fmt.Errorf("%w: raw HTML is not permitted in display_name", ErrInvalidInput)
	}
	if dangerousSchemeRegex.MatchString(cleaned) {
		return "", fmt.Errorf("%w: unsafe URI scheme is not permitted in display_name", ErrInvalidInput)
	}
	return cleaned, nil
}

// SanitizeBio strips NUL and non-whitespace control characters, enforces UTF-8
// and MaxBioBytes, and rejects unsanitized raw HTML or dangerous URI schemes.
// An empty bio is allowed (clearing the user's bio).
func SanitizeBio(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", fmt.Errorf("%w: bio must be valid UTF-8", ErrInvalidInput)
	}
	if len(raw) > MaxBioBytes {
		return "", fmt.Errorf("%w: limit is %d bytes", ErrBioTooLarge, MaxBioBytes)
	}
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if r == 0 || r == '\r' {
			continue
		}
		if unicode.IsControl(r) && r != '\n' && r != '\t' {
			continue
		}
		b.WriteRune(r)
	}
	cleaned := strings.TrimSpace(b.String())
	if len(cleaned) > MaxBioBytes {
		return "", fmt.Errorf("%w: limit is %d bytes", ErrBioTooLarge, MaxBioBytes)
	}
	if rawHTMLTagPattern.MatchString(cleaned) {
		return "", fmt.Errorf("%w: raw HTML is not permitted in bio", ErrInvalidInput)
	}
	if dangerousSchemeRegex.MatchString(cleaned) {
		return "", fmt.Errorf("%w: unsafe URI scheme is not permitted in bio", ErrInvalidInput)
	}
	return cleaned, nil
}

// DetectAvatarContentType inspects magic bytes to validate PNG, JPEG, or WebP images.
// It performs zero transcoding and ignores untrusted client-supplied MIME claims.
func DetectAvatarContentType(data []byte) (string, error) {
	if len(data) == 0 {
		return "", fmt.Errorf("%w: avatar payload must not be empty", ErrInvalidInput)
	}
	if len(data) >= len(pngMagic) && bytes.Equal(data[:len(pngMagic)], pngMagic) {
		return "image/png", nil
	}
	if len(data) >= len(jpegMagic) && bytes.Equal(data[:len(jpegMagic)], jpegMagic) {
		return "image/jpeg", nil
	}
	if len(data) >= 12 && bytes.Equal(data[0:4], riffMagic) && bytes.Equal(data[8:12], webpMagic) {
		return "image/webp", nil
	}
	return "", fmt.Errorf("%w: avatar must be a valid PNG, JPEG, or WebP image", ErrUnsupportedMediaType)
}

// ComputeETag returns the lowercase SHA-256 hex digest for avatar bytes.
func ComputeETag(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// FormatHTTPETag formats a raw SHA-256 hex digest as a strong quoted HTTP ETag.
func FormatHTTPETag(rawETag string) string {
	trimmed := strings.Trim(strings.TrimSpace(rawETag), `"`)
	if trimmed == "" {
		return ""
	}
	return `"` + trimmed + `"`
}

// MatchesIfNoneMatch reports whether an HTTP If-None-Match header matches rawETag
// using RFC 9110 weak comparison for GET/HEAD requests.
func MatchesIfNoneMatch(headerVal, rawETag string) bool {
	target := strings.Trim(strings.TrimSpace(rawETag), `"`)
	if target == "" {
		return false
	}
	header := strings.TrimSpace(headerVal)
	if header == "" {
		return false
	}
	for _, candidate := range strings.Split(header, ",") {
		c := strings.TrimSpace(candidate)
		if c == "" {
			continue
		}
		if c == "*" {
			return true
		}
		c = strings.TrimPrefix(c, "W/")
		c = strings.TrimPrefix(c, "w/")
		c = strings.Trim(strings.TrimSpace(c), `"`)
		if c == target {
			return true
		}
	}
	return false
}

// MemoryProfileStore is a thread-safe in-memory ProfileStore implementation.
type MemoryProfileStore struct {
	mu       sync.RWMutex
	profiles map[string]Profile
	now      func() time.Time
}

// NewMemoryProfileStore constructs an empty in-memory ProfileStore.
func NewMemoryProfileStore() *MemoryProfileStore {
	return &MemoryProfileStore{
		profiles: make(map[string]Profile),
		now:      func() time.Time { return time.Now().UTC() },
	}
}

func (s *MemoryProfileStore) Get(ctx context.Context, userID string) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if p, ok := s.profiles[id]; ok {
		return p, nil
	}
	return Profile{UserID: id}, nil
}

func (s *MemoryProfileStore) Patch(ctx context.Context, userID string, in PatchInput) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}

	var (
		cleanName string
		cleanBio  string
	)
	if in.DisplayName != nil {
		cleanName, err = SanitizeDisplayName(*in.DisplayName)
		if err != nil {
			return Profile{}, err
		}
	}
	if in.Bio != nil {
		cleanBio, err = SanitizeBio(*in.Bio)
		if err != nil {
			return Profile{}, err
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	p, ok := s.profiles[id]
	if !ok {
		p = Profile{UserID: id}
	}
	if in.DisplayName != nil {
		p.DisplayName = cleanName
	}
	if in.Bio != nil {
		p.Bio = cleanBio
	}
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p
	return p, nil
}

func (s *MemoryProfileStore) ResetBio(ctx context.Context, targetUserID string) (BioResetResult, error) {
	if err := ctx.Err(); err != nil {
		return BioResetResult{}, err
	}
	id, err := ValidateUserID(targetUserID)
	if err != nil {
		return BioResetResult{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	p, ok := s.profiles[id]
	if !ok {
		p = Profile{UserID: id}
	}
	prevBytes := len(p.Bio)
	hadBio := prevBytes > 0
	p.Bio = ""
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p

	return BioResetResult{
		Profile:          p,
		HadBio:           hadBio,
		PreviousBioBytes: prevBytes,
	}, nil
}

func (s *MemoryProfileStore) SetAvatarMeta(ctx context.Context, userID string, meta AvatarMeta) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	p, ok := s.profiles[id]
	if !ok {
		p = Profile{UserID: id}
	}
	p.HasAvatar = true
	p.AvatarETag = meta.ETag
	p.AvatarMimeType = meta.ContentType
	p.AvatarSizeBytes = meta.SizeBytes
	if !meta.UpdatedAt.IsZero() {
		p.UpdatedAt = meta.UpdatedAt.UTC()
	} else {
		p.UpdatedAt = s.now().UTC()
	}
	s.profiles[id] = p
	return p, nil
}

func (s *MemoryProfileStore) ClearAvatarMeta(ctx context.Context, userID string) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	p, ok := s.profiles[id]
	if !ok {
		return Profile{UserID: id}, nil
	}
	p.HasAvatar = false
	p.AvatarETag = ""
	p.AvatarMimeType = ""
	p.AvatarSizeBytes = 0
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p
	return p, nil
}

type profileSnapshot struct {
	SchemaVersion int                `json:"schema_version"`
	Profiles      map[string]Profile `json:"profiles"`
}

// JSONFileProfileStore persists profiles durably as an atomically-written JSON file.
type JSONFileProfileStore struct {
	mu       sync.RWMutex
	path     string
	profiles map[string]Profile
	now      func() time.Time
}

// NewJSONFileProfileStore opens or initializes a durable JSON file-backed ProfileStore.
func NewJSONFileProfileStore(path string) (*JSONFileProfileStore, error) {
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return nil, errors.New("profile store path must not be empty")
	}
	s := &JSONFileProfileStore{
		path:     cleanPath,
		profiles: make(map[string]Profile),
		now:      func() time.Time { return time.Now().UTC() },
	}
	if err := s.loadLocked(); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *JSONFileProfileStore) loadLocked() error {
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read profile store: %w", err)
	}
	if len(bytes.TrimSpace(raw)) == 0 {
		return nil
	}
	var snap profileSnapshot
	if err := json.Unmarshal(raw, &snap); err != nil {
		return fmt.Errorf("decode profile store: %w", err)
	}
	if snap.Profiles != nil {
		s.profiles = snap.Profiles
	}
	return nil
}

func (s *JSONFileProfileStore) persistLocked() error {
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create profile store dir: %w", err)
	}
	snap := profileSnapshot{
		SchemaVersion: profileSnapshotSchemaVersion,
		Profiles:      s.profiles,
	}
	encoded, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("encode profile store: %w", err)
	}
	encoded = append(encoded, '\n')
	return atomicWriteFile(s.path, encoded, 0o600)
}

func (s *JSONFileProfileStore) Get(ctx context.Context, userID string) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if p, ok := s.profiles[id]; ok {
		return p, nil
	}
	return Profile{UserID: id}, nil
}

func (s *JSONFileProfileStore) Patch(ctx context.Context, userID string, in PatchInput) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}
	var (
		cleanName string
		cleanBio  string
	)
	if in.DisplayName != nil {
		cleanName, err = SanitizeDisplayName(*in.DisplayName)
		if err != nil {
			return Profile{}, err
		}
	}
	if in.Bio != nil {
		cleanBio, err = SanitizeBio(*in.Bio)
		if err != nil {
			return Profile{}, err
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	prev, existed := s.profiles[id]
	p := prev
	if !existed {
		p = Profile{UserID: id}
	}
	if in.DisplayName != nil {
		p.DisplayName = cleanName
	}
	if in.Bio != nil {
		p.Bio = cleanBio
	}
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p
	if err := s.persistLocked(); err != nil {
		if existed {
			s.profiles[id] = prev
		} else {
			delete(s.profiles, id)
		}
		return Profile{}, err
	}
	return p, nil
}

func (s *JSONFileProfileStore) ResetBio(ctx context.Context, targetUserID string) (BioResetResult, error) {
	if err := ctx.Err(); err != nil {
		return BioResetResult{}, err
	}
	id, err := ValidateUserID(targetUserID)
	if err != nil {
		return BioResetResult{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	prev, existed := s.profiles[id]
	p := prev
	if !existed {
		p = Profile{UserID: id}
	}
	prevBytes := len(p.Bio)
	hadBio := prevBytes > 0
	p.Bio = ""
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p
	if err := s.persistLocked(); err != nil {
		if existed {
			s.profiles[id] = prev
		} else {
			delete(s.profiles, id)
		}
		return BioResetResult{}, err
	}
	return BioResetResult{
		Profile:          p,
		HadBio:           hadBio,
		PreviousBioBytes: prevBytes,
	}, nil
}

func (s *JSONFileProfileStore) SetAvatarMeta(ctx context.Context, userID string, meta AvatarMeta) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	prev, existed := s.profiles[id]
	p := prev
	if !existed {
		p = Profile{UserID: id}
	}
	p.HasAvatar = true
	p.AvatarETag = meta.ETag
	p.AvatarMimeType = meta.ContentType
	p.AvatarSizeBytes = meta.SizeBytes
	if !meta.UpdatedAt.IsZero() {
		p.UpdatedAt = meta.UpdatedAt.UTC()
	} else {
		p.UpdatedAt = s.now().UTC()
	}
	s.profiles[id] = p
	if err := s.persistLocked(); err != nil {
		if existed {
			s.profiles[id] = prev
		} else {
			delete(s.profiles, id)
		}
		return Profile{}, err
	}
	return p, nil
}

func (s *JSONFileProfileStore) ClearAvatarMeta(ctx context.Context, userID string) (Profile, error) {
	if err := ctx.Err(); err != nil {
		return Profile{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return Profile{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	prev, existed := s.profiles[id]
	if !existed {
		return Profile{UserID: id}, nil
	}
	p := prev
	p.HasAvatar = false
	p.AvatarETag = ""
	p.AvatarMimeType = ""
	p.AvatarSizeBytes = 0
	p.UpdatedAt = s.now().UTC()
	s.profiles[id] = p
	if err := s.persistLocked(); err != nil {
		s.profiles[id] = prev
		return Profile{}, err
	}
	return p, nil
}

// MemoryAvatarStorage is an in-memory AvatarStorage implementation.
type MemoryAvatarStorage struct {
	mu       sync.RWMutex
	maxBytes int64
	objects  map[string]AvatarObject
	now      func() time.Time
}

// NewMemoryAvatarStorage constructs an in-memory AvatarStorage with the given size limit.
func NewMemoryAvatarStorage(maxBytes int64) *MemoryAvatarStorage {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxAvatarBytes
	}
	return &MemoryAvatarStorage{
		maxBytes: maxBytes,
		objects:  make(map[string]AvatarObject),
		now:      func() time.Time { return time.Now().UTC() },
	}
}

func (s *MemoryAvatarStorage) Put(ctx context.Context, userID string, data []byte, contentType string) (AvatarMeta, error) {
	if err := ctx.Err(); err != nil {
		return AvatarMeta{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return AvatarMeta{}, err
	}
	if int64(len(data)) > s.maxBytes {
		return AvatarMeta{}, fmt.Errorf("%w: limit is %d bytes", ErrAvatarTooLarge, s.maxBytes)
	}
	detected, err := DetectAvatarContentType(data)
	if err != nil {
		return AvatarMeta{}, err
	}
	if ct := normalizeContentType(contentType); ct != "" && ct != "application/octet-stream" && ct != detected {
		return AvatarMeta{}, fmt.Errorf("%w: content-type %q does not match detected image type %q", ErrUnsupportedMediaType, ct, detected)
	}

	copied := make([]byte, len(data))
	copy(copied, data)
	meta := AvatarMeta{
		UserID:      id,
		ContentType: detected,
		ETag:        ComputeETag(copied),
		SizeBytes:   int64(len(copied)),
		UpdatedAt:   s.now().UTC(),
	}

	s.mu.Lock()
	s.objects[id] = AvatarObject{
		AvatarMeta: meta,
		Data:       copied,
	}
	s.mu.Unlock()
	return meta, nil
}

func (s *MemoryAvatarStorage) Get(ctx context.Context, userID string) (AvatarObject, error) {
	if err := ctx.Err(); err != nil {
		return AvatarObject{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return AvatarObject{}, err
	}
	s.mu.RLock()
	obj, ok := s.objects[id]
	s.mu.RUnlock()
	if !ok {
		return AvatarObject{}, ErrAvatarNotFound
	}
	copied := make([]byte, len(obj.Data))
	copy(copied, obj.Data)
	obj.Data = copied
	return obj, nil
}

func (s *MemoryAvatarStorage) Delete(ctx context.Context, userID string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return err
	}
	s.mu.Lock()
	delete(s.objects, id)
	s.mu.Unlock()
	return nil
}

// FileAvatarStorage stores raw avatar blobs and JSON metadata sidecars on disk.
// Keys are SHA-256 hashes of userID so arbitrary user IDs cannot traverse paths.
type FileAvatarStorage struct {
	mu       sync.RWMutex
	dir      string
	maxBytes int64
	now      func() time.Time
}

// NewFileAvatarStorage initializes a filesystem-backed AvatarStorage rooted at dir.
func NewFileAvatarStorage(dir string, maxBytes int64) (*FileAvatarStorage, error) {
	cleanDir := strings.TrimSpace(dir)
	if cleanDir == "" {
		return nil, errors.New("avatar storage directory must not be empty")
	}
	if maxBytes <= 0 {
		maxBytes = DefaultMaxAvatarBytes
	}
	if err := os.MkdirAll(cleanDir, 0o700); err != nil {
		return nil, fmt.Errorf("create avatar storage directory: %w", err)
	}
	return &FileAvatarStorage{
		dir:      cleanDir,
		maxBytes: maxBytes,
		now:      func() time.Time { return time.Now().UTC() },
	}, nil
}

func (s *FileAvatarStorage) pathsForUser(userID string) (blobPath, metaPath string) {
	sum := sha256.Sum256([]byte(userID))
	key := hex.EncodeToString(sum[:])
	return filepath.Join(s.dir, key+".bin"), filepath.Join(s.dir, key+".meta.json")
}

func (s *FileAvatarStorage) Put(ctx context.Context, userID string, data []byte, contentType string) (AvatarMeta, error) {
	if err := ctx.Err(); err != nil {
		return AvatarMeta{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return AvatarMeta{}, err
	}
	if int64(len(data)) > s.maxBytes {
		return AvatarMeta{}, fmt.Errorf("%w: limit is %d bytes", ErrAvatarTooLarge, s.maxBytes)
	}
	detected, err := DetectAvatarContentType(data)
	if err != nil {
		return AvatarMeta{}, err
	}
	if ct := normalizeContentType(contentType); ct != "" && ct != "application/octet-stream" && ct != detected {
		return AvatarMeta{}, fmt.Errorf("%w: content-type %q does not match detected image type %q", ErrUnsupportedMediaType, ct, detected)
	}

	meta := AvatarMeta{
		UserID:      id,
		ContentType: detected,
		ETag:        ComputeETag(data),
		SizeBytes:   int64(len(data)),
		UpdatedAt:   s.now().UTC(),
	}
	metaJSON, err := json.Marshal(meta)
	if err != nil {
		return AvatarMeta{}, fmt.Errorf("marshal avatar metadata: %w", err)
	}
	metaJSON = append(metaJSON, '\n')

	blobPath, metaPath := s.pathsForUser(id)

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := atomicWriteFile(blobPath, data, 0o600); err != nil {
		return AvatarMeta{}, fmt.Errorf("write avatar blob: %w", err)
	}
	if err := atomicWriteFile(metaPath, metaJSON, 0o600); err != nil {
		return AvatarMeta{}, fmt.Errorf("write avatar metadata: %w", err)
	}
	return meta, nil
}

func (s *FileAvatarStorage) Get(ctx context.Context, userID string) (AvatarObject, error) {
	if err := ctx.Err(); err != nil {
		return AvatarObject{}, err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return AvatarObject{}, err
	}
	blobPath, metaPath := s.pathsForUser(id)

	s.mu.RLock()
	defer s.mu.RUnlock()

	data, err := os.ReadFile(blobPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return AvatarObject{}, ErrAvatarNotFound
		}
		return AvatarObject{}, fmt.Errorf("read avatar blob: %w", err)
	}

	var meta AvatarMeta
	if rawMeta, err := os.ReadFile(metaPath); err == nil {
		_ = json.Unmarshal(rawMeta, &meta)
	}
	if meta.ContentType == "" {
		detected, err := DetectAvatarContentType(data)
		if err != nil {
			return AvatarObject{}, err
		}
		meta.ContentType = detected
	}
	if meta.ETag == "" {
		meta.ETag = ComputeETag(data)
	}
	meta.UserID = id
	meta.SizeBytes = int64(len(data))

	return AvatarObject{
		AvatarMeta: meta,
		Data:       data,
	}, nil
}

func (s *FileAvatarStorage) Delete(ctx context.Context, userID string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	id, err := ValidateUserID(userID)
	if err != nil {
		return err
	}
	blobPath, metaPath := s.pathsForUser(id)

	s.mu.Lock()
	defer s.mu.Unlock()

	for _, p := range []string{blobPath, metaPath} {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("delete avatar file: %w", err)
		}
	}
	return nil
}

func normalizeContentType(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if idx := strings.IndexByte(trimmed, ';'); idx >= 0 {
		trimmed = trimmed[:idx]
	}
	return strings.ToLower(strings.TrimSpace(trimmed))
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
