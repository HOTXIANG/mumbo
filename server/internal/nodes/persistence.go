package nodes

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Persistence loads and atomically saves media node snapshots.
type Persistence interface {
	Load() ([]MediaNode, error)
	Save([]MediaNode) error
}

// persistedNode persists api_key and api_secret strictly on disk while MediaNode
// keeps both tagged json:"-" so they never leak over HTTP, SSE, or MCP JSON.
type persistedNode struct {
	MediaNode
	APIKey    string `json:"api_key,omitempty"`
	APISecret string `json:"api_secret,omitempty"`
}

// JSONFilePersistence persists media nodes as a JSON array on disk using atomic
// temp-file write, fsync, close, and rename with restrictive 0o600 permissions.
type JSONFilePersistence struct {
	path string
}

// NewJSONFilePersistence creates a JSONFilePersistence targeting path.
func NewJSONFilePersistence(path string) (*JSONFilePersistence, error) {
	cleaned := strings.TrimSpace(path)
	if cleaned == "" {
		return nil, errors.New("media nodes persistence file path must not be empty")
	}
	return &JSONFilePersistence{path: cleaned}, nil
}

// Path returns the configured JSON file path.
func (p *JSONFilePersistence) Path() string {
	return p.path
}

// Load reads persisted media nodes from disk. Returns (nil, nil) when absent.
func (p *JSONFilePersistence) Load() ([]MediaNode, error) {
	data, err := os.ReadFile(p.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, fmt.Errorf("read media nodes file %q: %w", p.path, err)
	}
	var raw []persistedNode
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("decode media nodes file %q: %w", p.path, err)
	}
	out := make([]MediaNode, len(raw))
	for i, item := range raw {
		n := item.MediaNode
		n.APIKey = item.APIKey
		n.APISecret = item.APISecret
		out[i] = n
	}
	return out, nil
}

// Save atomically writes media nodes to disk with 0o600 permissions.
func (p *JSONFilePersistence) Save(nodes []MediaNode) error {
	records := make([]persistedNode, len(nodes))
	for i, n := range nodes {
		records[i] = persistedNode{
			MediaNode: cloneNode(n),
			APIKey:    n.APIKey,
			APISecret: n.APISecret,
		}
	}

	payload, err := json.MarshalIndent(records, "", "  ")
	if err != nil {
		return fmt.Errorf("encode media nodes snapshot: %w", err)
	}
	payload = append(payload, '\n')

	dir := filepath.Dir(p.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create media nodes directory %q: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".media-nodes-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp media nodes file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp media nodes file: %w", err)
	}
	if _, err := tmp.Write(payload); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp media nodes file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp media nodes file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp media nodes file: %w", err)
	}
	if err := os.Rename(tmpName, p.path); err != nil {
		return fmt.Errorf("rename temp media nodes file to %q: %w", p.path, err)
	}
	cleanup = false
	return nil
}
