package attachments

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"regexp"
	"strings"
	"time"
)

const (
	// DefaultMaxBytes is the default maximum accepted upload size (10 MiB).
	DefaultMaxBytes int64 = 10 << 20
	// DefaultLiveVideoMaxBytes is the default maximum accepted Live Photo companion video size (15 MiB).
	DefaultLiveVideoMaxBytes int64 = 15 << 20
	// MaxLiveVideoDurationMS is the maximum allowed duration for a Live Photo companion video (6000 ms).
	MaxLiveVideoDurationMS int64 = 6000
	// HDRFormatGainMapJPEG identifies an ISO 21496-1 / Ultra HDR / Apple Gain-Map JPEG image.
	HDRFormatGainMapJPEG = "gain_map_jpeg"
	// MediaKindImage identifies a standard still image attachment.
	MediaKindImage = "image"
	// MediaKindLivePhoto identifies a still image attachment with a companion video variant.
	MediaKindLivePhoto = "live_photo"
	// EncryptedMIMEType is the canonical MIME type for opaque client-encrypted blobs.
	EncryptedMIMEType = "application/octet-stream"
	// DefaultMaxTotalBytes is the default total storage quota (0 = unlimited).
	DefaultMaxTotalBytes int64 = 0
	// DefaultMaxUploaderBytes is the default per-uploader storage quota (0 = unlimited).
	DefaultMaxUploaderBytes int64 = 0
	// DefaultThumbMaxDimension is the default maximum width/height of generated thumbnails.
	DefaultThumbMaxDimension = 1024
	// MinThumbMaxDimension is the minimum allowed non-zero thumbnail max dimension.
	MinThumbMaxDimension = 128
	// MaxThumbMaxDimension is the maximum allowed thumbnail max dimension.
	MaxThumbMaxDimension = 2048
	// DefaultThumbJPEGQuality is the JPEG encoding quality used for generated thumbnails.
	DefaultThumbJPEGQuality = 90
	// DefaultMaxImageDimension caps width and height to prevent decompression bombs.
	DefaultMaxImageDimension = 8192
	// DefaultMaxImagePixels caps total decoded pixel count (32 megapixels).
	DefaultMaxImagePixels int64 = 32 * 1024 * 1024
	// DefaultOrphanTTL is the default lifetime for unreferenced uploads before cleanup.
	DefaultOrphanTTL = time.Hour
	// DefaultCleanupInterval is the default interval between orphan cleanup sweeps.
	DefaultCleanupInterval = 5 * time.Minute
	// MaxAttachmentsPerMessage caps how many attachment IDs can be bound to one message.
	MaxAttachmentsPerMessage = 10
)

// Variant identifies which stored representation of an attachment to serve.
type Variant string

const (
	// VariantOriginal serves the sanitized original image.
	VariantOriginal Variant = "original"
	// VariantThumb serves the server-generated thumbnail image.
	VariantThumb Variant = "thumb"
	// VariantLiveVideo serves the Live Photo companion video blob.
	VariantLiveVideo Variant = "live_video"
)

// ParseVariant validates and normalizes the requested variant query parameter.
func ParseVariant(raw string) (Variant, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" || trimmed == string(VariantOriginal) {
		return VariantOriginal, nil
	}
	if trimmed == string(VariantThumb) {
		return VariantThumb, nil
	}
	if trimmed == string(VariantLiveVideo) {
		return VariantLiveVideo, nil
	}
	return "", ErrInvalidVariant
}

// Scope describes the access control scope of an attachment.
type Scope string

const (
	// ScopeUnbound indicates an uploaded attachment not yet bound to a channel or DM.
	ScopeUnbound Scope = ""
	// ScopeChannel indicates an attachment visible to members of ChannelID.
	ScopeChannel Scope = "channel"
	// ScopeTree indicates an attachment broadcast across a channel subtree rooted at ChannelID.
	ScopeTree Scope = "tree"
	// ScopeDirect indicates an attachment strictly visible to UploaderIdentity and RecipientIdentity.
	ScopeDirect Scope = "direct"
)

var (
	// ErrInvalidID indicates a malformed attachment identifier.
	ErrInvalidID = errors.New("invalid attachment id")
	// ErrInvalidVariant indicates an unsupported variant query parameter.
	ErrInvalidVariant = errors.New("variant must be 'original', 'thumb', or 'live_video'")
	// ErrNotFound indicates the attachment does not exist or has expired.
	ErrNotFound = errors.New("attachment not found")
	// ErrExpired indicates the attachment has passed its orphan or retention TTL.
	ErrExpired = errors.New("attachment has expired")
	// ErrUnsupportedMediaType indicates the payload is not an allowed PNG, JPEG, WebP, or GIF image.
	ErrUnsupportedMediaType = errors.New("unsupported media type; only PNG, JPEG, WebP, and GIF images are allowed")
	// ErrTooLarge indicates the upload exceeds the configured byte limit.
	ErrTooLarge = errors.New("attachment exceeds maximum allowed size")
	// ErrStorageFull indicates total attachment storage byte quota is exceeded.
	ErrStorageFull = errors.New("attachment storage quota exceeded")
	// ErrQuotaExceeded indicates the uploader's attachment byte quota is exceeded.
	ErrQuotaExceeded = errors.New("uploader attachment quota exceeded")
	// ErrInvalidImage indicates a corrupt, truncated, or unsafe image payload.
	ErrInvalidImage = errors.New("invalid or corrupt image payload")
	// ErrImageTooLargeDimensions indicates image dimensions exceed safety bounds.
	ErrImageTooLargeDimensions = errors.New("image dimensions exceed maximum allowed bounds")
	// ErrForbidden indicates the caller is not permitted to access or bind the attachment.
	ErrForbidden = errors.New("attachment access forbidden")
	// ErrAlreadyBound indicates an attachment is already bound to a different scope/target.
	ErrAlreadyBound = errors.New("attachment is already bound to another target")
	// ErrPathTraversal indicates an attempted path escape in local storage.
	ErrPathTraversal = errors.New("path traversal detected")
	// ErrE2EEPlaintextForbidden indicates a plaintext attachment was uploaded or bound to an E2EE channel.
	ErrE2EEPlaintextForbidden = errors.New("plaintext attachments are forbidden on E2EE-enabled channels")
	// ErrInvalidEncryptedBlob indicates an encrypted blob payload is empty or matches plaintext image/markup headers.
	ErrInvalidEncryptedBlob = errors.New("invalid encrypted blob payload")
	// ErrVariantUnavailable indicates the requested variant is not available for this attachment.
	ErrVariantUnavailable = errors.New("attachment variant unavailable")
	// ErrInvalidVideo indicates a corrupt, truncated, or invalid ISO BMFF video payload.
	ErrInvalidVideo = errors.New("invalid or corrupt video payload")
	// ErrVideoTooLong indicates a Live Photo companion video exceeds MaxLiveVideoDurationMS.
	ErrVideoTooLong = errors.New("live video duration exceeds maximum allowed length")
	// ErrLiveVideoNotAllowed indicates a Live Photo companion video is incompatible with the attachment mode.
	ErrLiveVideoNotAllowed = errors.New("live video is not allowed for this attachment")
	// ErrRangeNotSatisfiable indicates the requested HTTP byte range cannot be satisfied.
	ErrRangeNotSatisfiable = errors.New("requested byte range is not satisfiable")
)

var validIDPattern = regexp.MustCompile(`^att_[0-9a-f]{32}$`)

// GenerateID generates a cryptographically random, path-safe attachment identifier.
func GenerateID() (string, error) {
	return generateIDWithReader(rand.Reader)
}

func generateIDWithReader(r io.Reader) (string, error) {
	var buf [16]byte
	if _, err := io.ReadFull(r, buf[:]); err != nil {
		return "", fmt.Errorf("attachments: crypto/rand failed: %w", err)
	}
	return "att_" + hex.EncodeToString(buf[:]), nil
}

// NewID generates a cryptographically random, path-safe attachment identifier.
// Production handlers should prefer GenerateID so RNG failures return an error.
func NewID() string {
	id, err := GenerateID()
	if err != nil {
		panic(err.Error())
	}
	return id
}

// IsValidID reports whether id matches the strict canonical attachment ID format.
func IsValidID(id string) bool {
	return validIDPattern.MatchString(id)
}

// ExtensionForMIME returns the canonical file extension (without dot) for an allowed MIME type.
func ExtensionForMIME(mimeType string) string {
	switch strings.ToLower(strings.TrimSpace(mimeType)) {
	case "image/png":
		return "png"
	case "image/jpeg":
		return "jpg"
	case "image/gif":
		return "gif"
	case "image/webp":
		return "webp"
	case "video/mp4":
		return "mp4"
	case "video/quicktime":
		return "mov"
	case EncryptedMIMEType:
		return "enc"
	default:
		return "bin"
	}
}

// Metadata describes a stored image attachment and its access control binding.
type Metadata struct {
	ID                  string    `json:"id"`
	MIMEType            string    `json:"mime_type"`
	ThumbMIMEType       string    `json:"thumb_mime_type"`
	Width               int       `json:"width"`
	Height              int       `json:"height"`
	ThumbWidth          int       `json:"thumb_width"`
	ThumbHeight         int       `json:"thumb_height"`
	SizeBytes           int64     `json:"size_bytes"`
	ThumbSizeBytes      int64     `json:"thumb_size_bytes"`
	ETag                string    `json:"etag"`
	ThumbETag           string    `json:"thumb_etag"`
	UploaderIdentity    string    `json:"uploader_identity"`
	Scope               Scope     `json:"scope,omitempty"`
	ChannelID           string    `json:"channel_id,omitempty"`
	RecipientIdentity   string    `json:"recipient_identity,omitempty"`
	MessageID           string    `json:"message_id,omitempty"`
	CreatedAt           time.Time `json:"created_at"`
	ExpiresAt           time.Time `json:"expires_at,omitempty"`
	Referenced          bool      `json:"referenced"`
	Encrypted           bool      `json:"encrypted,omitempty"`
	IsHDR               bool      `json:"is_hdr,omitempty"`
	HDRFormat           string    `json:"hdr_format,omitempty"`
	MediaKind           string    `json:"media_kind,omitempty"`
	LiveVideoMIMEType   string    `json:"live_video_mime_type,omitempty"`
	LiveVideoSizeBytes  int64     `json:"live_video_size_bytes,omitempty"`
	LiveVideoETag       string    `json:"live_video_etag,omitempty"`
	LiveVideoDurationMS int64     `json:"live_video_duration_ms,omitempty"`
}

// ProcessedLiveVideo holds a validated, metadata-sanitized (or encrypted) Live Photo companion video.
type ProcessedLiveVideo struct {
	MIMEType   string
	Data       []byte
	SizeBytes  int64
	ETag       string
	DurationMS int64
}

// LiveVideoStore is an optional interface implemented by attachment stores that
// attach a Live Photo companion video blob under an existing canonical attachment ID.
type LiveVideoStore interface {
	PutLiveVideo(ctx context.Context, id string, video ProcessedLiveVideo) (Metadata, error)
}

// RangeOpener is an optional interface implemented by attachment stores that
// support byte-range reads for streaming variants (e.g., variant=live_video).
type RangeOpener interface {
	OpenRange(ctx context.Context, id string, variant Variant, start, end int64) (Metadata, io.ReadCloser, int64, error)
}

// BindRequest attaches one or more uploaded attachments to a persisted message and access scope.
type BindRequest struct {
	AttachmentIDs     []string
	UploaderIdentity  string
	Scope             Scope
	ChannelID         string
	RecipientIdentity string
	MessageID         string
}

// Store defines the pluggable persistence contract for image attachments.
// Local disk, in-memory, and S3-compatible object backends implement this interface.
type Store interface {
	// Put stores sanitized original and thumbnail blobs alongside attachment metadata.
	Put(ctx context.Context, meta Metadata, original, thumb []byte) (Metadata, error)

	// GetMetadata returns stored metadata for id.
	GetMetadata(ctx context.Context, id string) (Metadata, error)

	// Open returns attachment metadata and a reader for the requested variant.
	Open(ctx context.Context, id string, variant Variant) (Metadata, io.ReadCloser, error)

	// ValidateForMessage verifies that every attachment ID exists, is owned by
	// UploaderIdentity, is not expired, and is compatible with the target scope.
	ValidateForMessage(ctx context.Context, req BindRequest) error

	// BindMessage marks attachments as referenced by a message and binds their
	// channel or direct-message access control scope.
	BindMessage(ctx context.Context, req BindRequest) error

	// Delete removes an attachment and all of its stored variants.
	Delete(ctx context.Context, id string) error

	// CleanupOrphans deletes unreferenced expired uploads (and any referenced
	// attachments past retention expiration) and returns the number removed.
	CleanupOrphans(ctx context.Context, now time.Time) (int, error)
}

// Stats reports privacy-safe aggregate storage metrics for an attachment store.
// It never includes filesystem paths, S3 credentials, object keys, or DM identities.
type Stats struct {
	Backend          string           `json:"backend"`
	TotalCount       int64            `json:"total_count"`
	ReferencedCount  int64            `json:"referenced_count"`
	OrphanCount      int64            `json:"orphan_count"`
	TotalBytes       int64            `json:"total_bytes"`
	OriginalBytes    int64            `json:"original_bytes"`
	ThumbBytes       int64            `json:"thumb_bytes"`
	MaxTotalBytes    int64            `json:"max_total_bytes"`
	MaxUploaderBytes int64            `json:"max_uploader_bytes"`
	ByMIMEType       map[string]int64 `json:"by_mime_type"`
	BytesByMIMEType  map[string]int64 `json:"bytes_by_mime_type"`
	ByScope          map[string]int64 `json:"by_scope"`
}

// StatsProvider is an optional interface implemented by attachment stores that
// expose aggregate storage statistics.
type StatsProvider interface {
	Stats(ctx context.Context) (Stats, error)
}

// RetentionController is an optional interface implemented by attachment stores
// that support race-free dynamic updates to referenced attachment retention TTL.
type RetentionController interface {
	SetRetentionTTL(ttl time.Duration)
	RetentionTTL() time.Duration
}

// SweepBytesCleaner is an optional interface implemented by attachment stores
// that report freed storage bytes during orphan/retention sweeps.
type SweepBytesCleaner interface {
	CleanupOrphansWithBytes(ctx context.Context, now time.Time) (removed int, freedBytes int64, err error)
}

// ObjectBackend defines a minimal S3-compatible object storage contract so
// operators can wire an S3/MinIO/R2 client without changing attachment handlers.
type ObjectBackend interface {
	PutObject(ctx context.Context, key string, data []byte, contentType string) error
	GetObject(ctx context.Context, key string) (io.ReadCloser, error)
	DeleteObject(ctx context.Context, key string) error
	ListKeys(ctx context.Context, prefix string) ([]string, error)
}

// RangeObjectBackend is an optional interface implemented by ObjectBackend
// implementations that support HTTP byte-range reads without buffering the full object.
type RangeObjectBackend interface {
	GetObjectRange(ctx context.Context, key string, start, end int64) (io.ReadCloser, int64, error)
}

// S3Config holds optional S3-compatible bucket configuration.
type S3Config struct {
	Bucket          string
	Endpoint        string
	Region          string
	Prefix          string
	AccessKeyID     string
	SecretAccessKey string
	PathStyle       bool
}

// Enabled reports whether an S3 bucket is configured.
func (c S3Config) Enabled() bool {
	return strings.TrimSpace(c.Bucket) != ""
}

// Validate checks S3Config when an S3 bucket is configured.
// Error messages never echo credentials or embedded endpoint userinfo.
func (c S3Config) Validate() error {
	if !c.Enabled() {
		return nil
	}
	if hasControlChars(c.Bucket) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_BUCKET: must not contain control characters")
	}
	bucket := strings.TrimSpace(c.Bucket)
	if strings.ContainsAny(bucket, `/\?# `) || strings.Contains(bucket, "..") {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_BUCKET: must not contain slashes, spaces, or control characters")
	}
	if hasControlChars(c.Region) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_REGION: must not contain control characters")
	}
	if hasControlChars(c.Prefix) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_PREFIX: must not contain control characters")
	}
	if hasControlChars(c.AccessKeyID) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID: must not contain control characters")
	}
	accessKeyID := strings.TrimSpace(c.AccessKeyID)
	if accessKeyID == "" {
		return errors.New("MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID must be set when MUMBO_ATTACHMENT_S3_BUCKET is configured")
	}
	if hasControlChars(c.SecretAccessKey) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY: must not contain control characters")
	}
	secretAccessKey := strings.TrimSpace(c.SecretAccessKey)
	if secretAccessKey == "" {
		return errors.New("MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY must be set when MUMBO_ATTACHMENT_S3_BUCKET is configured")
	}
	if hasControlChars(c.Endpoint) {
		return errors.New("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: must not contain control characters")
	}
	endpoint := strings.TrimSpace(c.Endpoint)
	if endpoint != "" {
		candidate := endpoint
		if !strings.Contains(candidate, "://") {
			candidate = "https://" + candidate
		}
		u, err := url.Parse(candidate)
		if err != nil {
			return errors.New("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: malformed URL")
		}
		scheme := strings.ToLower(u.Scheme)
		if scheme != "http" && scheme != "https" {
			return fmt.Errorf("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: unsupported scheme %q (must be http or https)", u.Scheme)
		}
		if u.User != nil {
			return errors.New("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: embedded credentials are not allowed")
		}
		if strings.TrimSpace(u.Hostname()) == "" {
			return errors.New("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: host must not be empty")
		}
		if u.RawQuery != "" || u.Fragment != "" {
			return errors.New("invalid MUMBO_ATTACHMENT_S3_ENDPOINT: query parameters and fragments are not allowed")
		}
	}
	return nil
}

func hasControlChars(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}
