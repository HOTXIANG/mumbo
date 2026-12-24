package channel

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Persistence loads and atomically saves channel store snapshots.
type Persistence interface {
	Load() ([]Channel, error)
	Save([]Channel) error
}

// JSONFilePersistence persists channels as a JSON array on disk using atomic
// temp-file write, fsync, close, and rename.
type JSONFilePersistence struct {
	path string
}

// NewJSONFilePersistence creates a JSONFilePersistence targeting the given file path.
func NewJSONFilePersistence(path string) (*JSONFilePersistence, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("persistence file path must not be empty")
	}
	return &JSONFilePersistence{path: cleaned}, nil
}

// Path returns the configured JSON file path.
func (p *JSONFilePersistence) Path() string {
	return p.path
}

// PasswordHash returns the stored PBKDF2 password hash for persistence adapters.
// It is intentionally excluded from JSON serialization on Channel.
func (c Channel) PasswordHash() string {
	return c.passwordHash
}

// SetPasswordHash sets the stored PBKDF2 password hash and updates HasPassword.
// Intended for persistence adapters loading channel records from storage.
func (c *Channel) SetPasswordHash(hash string) {
	c.passwordHash = hash
	c.HasPassword = hash != ""
}

// persistedChannel keeps password_hash on disk while Channel never serializes it
// over HTTP, SSE, or MCP JSON responses.
type persistedChannel struct {
	Channel
	PasswordHash string `json:"password_hash,omitempty"`
}

// Load reads persisted channels from disk. If the file does not yet exist,
// Load returns (nil, nil).
func (p *JSONFilePersistence) Load() ([]Channel, error) {
	data, err := os.ReadFile(p.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, fmt.Errorf("read channels file %q: %w", p.path, err)
	}

	var raw []persistedChannel
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("decode channels file %q: %w", p.path, err)
	}
	channels := make([]Channel, len(raw))
	for i, item := range raw {
		ch := item.Channel
		ch.passwordHash = item.PasswordHash
		ch.HasPassword = ch.passwordHash != ""
		channels[i] = ch
	}
	return channels, nil
}

// Save atomically writes the channel snapshot to disk (temp file in the same
// directory -> sync -> close -> rename).
func (p *JSONFilePersistence) Save(channels []Channel) error {
	records := make([]persistedChannel, len(channels))
	for i, ch := range channels {
		ch.HasPassword = ch.passwordHash != ""
		records[i] = persistedChannel{
			Channel:      ch,
			PasswordHash: ch.passwordHash,
		}
	}

	payload, err := json.MarshalIndent(records, "", "  ")
	if err != nil {
		return fmt.Errorf("encode channels snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(p.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("create data directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".channels-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp channels file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp channels file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp channels file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp channels file: %w", err)
	}
	if err := os.Rename(tmpName, p.path); err != nil {
		return fmt.Errorf("rename temp channels file to %q: %w", p.path, err)
	}
	cleanup = false
	return nil
}
