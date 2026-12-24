package adminui

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	// ContentSecurityPolicy is the strict CSP applied to admin UI and API responses.
	ContentSecurityPolicy = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'"
	// PermissionsPolicy disables browser capabilities unused by the ops panel.
	PermissionsPolicy = "camera=(), microphone=(), geolocation=()"
	// CacheControlNoStore prevents caching of HTML shells and admin API responses.
	CacheControlNoStore = "no-store"
	// CacheControlImmutable caches Vite content-hashed static assets permanently.
	CacheControlImmutable = "public, max-age=31536000, immutable"
	// CacheControlRevalidate applies to unhashed static assets.
	CacheControlRevalidate = "no-cache"
)

var hashedAssetPattern = regexp.MustCompile(`^assets/.+-[A-Za-z0-9_-]{6,}\.[A-Za-z0-9]+$`)

var fallbackMIMETypes = map[string]string{
	".html":  "text/html; charset=utf-8",
	".js":    "text/javascript; charset=utf-8",
	".mjs":   "text/javascript; charset=utf-8",
	".css":   "text/css; charset=utf-8",
	".json":  "application/json; charset=utf-8",
	".svg":   "image/svg+xml",
	".png":   "image/png",
	".jpg":   "image/jpeg",
	".jpeg":  "image/jpeg",
	".webp":  "image/webp",
	".ico":   "image/x-icon",
	".woff":  "font/woff",
	".woff2": "font/woff2",
	".wasm":  "application/wasm",
	".txt":   "text/plain; charset=utf-8",
	".map":   "application/json; charset=utf-8",
}

// Options configures the admin UI HTTP handler.
type Options struct {
	// UIDir optionally overrides embedded assets with a directory on disk
	// (configured via MUMBO_ADMIN_UI_DIR).
	UIDir string
	// FS optionally supplies a custom asset filesystem (primarily for testing).
	FS fs.FS
}

// SetSecurityHeaders applies strict browser hardening headers for admin routes
// and ensures no wildcard CORS header is emitted.
func SetSecurityHeaders(h http.Header) {
	h.Set("Content-Security-Policy", ContentSecurityPolicy)
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Permissions-Policy", PermissionsPolicy)
	h.Del("Access-Control-Allow-Origin")
}

// NewHandler constructs a static SPA HTTP handler backed by opts.UIDir, opts.FS,
// or embedded assets (when built with -tags adminui). When no UI source is
// configured or embedded, the returned handler responds 404 with security headers.
func NewHandler(opts Options) (http.Handler, error) {
	var (
		diskRoot string
		assetFS  fs.FS
	)

	if rawDir := strings.TrimSpace(opts.UIDir); rawDir != "" {
		absDir, err := filepath.Abs(rawDir)
		if err != nil {
			return nil, fmt.Errorf("resolve MUMBO_ADMIN_UI_DIR: %w", err)
		}
		realDir, err := filepath.EvalSymlinks(absDir)
		if err != nil {
			return nil, fmt.Errorf("resolve MUMBO_ADMIN_UI_DIR symlinks: %w", err)
		}
		info, err := os.Stat(realDir)
		if err != nil {
			return nil, fmt.Errorf("stat MUMBO_ADMIN_UI_DIR: %w", err)
		}
		if !info.IsDir() {
			return nil, fmt.Errorf("MUMBO_ADMIN_UI_DIR %q is not a directory", rawDir)
		}
		diskRoot = realDir
	} else if opts.FS != nil {
		assetFS = opts.FS
	} else {
		assetFS = embeddedFS()
	}

	return &handler{
		diskRoot: diskRoot,
		assetFS:  assetFS,
	}, nil
}

// Available reports whether either an explicit disk override directory or
// embedded admin UI assets are available.
func Available(uiDir string) bool {
	return strings.TrimSpace(uiDir) != "" || HasEmbedded()
}

type handler struct {
	diskRoot string
	assetFS  fs.FS
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	SetSecurityHeaders(w.Header())

	if hasTraversalAttempt(r.URL.Path, r.URL.RawPath) {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.Error(w, "invalid path", http.StatusBadRequest)
		return
	}

	cleanPath := path.Clean("/" + r.URL.Path)
	if isReservedPath(cleanPath) {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
		return
	}

	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	if h.diskRoot == "" && h.assetFS == nil {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
		return
	}

	rel := strings.TrimPrefix(cleanPath, "/")
	if rel != "" && rel != "." {
		if served := h.tryServeAsset(w, r, rel); served {
			return
		}
		// Never fall back to index.html for missing hashed assets or file-like paths.
		if strings.HasPrefix(rel, "assets/") || path.Ext(rel) != "" {
			w.Header().Set("Cache-Control", CacheControlNoStore)
			http.NotFound(w, r)
			return
		}
	}

	// Restrict SPA fallback strictly to GET (never shadow non-GET methods).
	if r.Method != http.MethodGet {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
		return
	}

	h.serveIndex(w, r)
}

func (h *handler) tryServeAsset(w http.ResponseWriter, r *http.Request, rel string) bool {
	if rel == "index.html" {
		if r.Method != http.MethodGet {
			w.Header().Set("Cache-Control", CacheControlNoStore)
			h.serveIndexHead(w)
			return true
		}
		h.serveIndex(w, r)
		return true
	}

	data, modTime, ok := h.readFile(rel)
	if !ok {
		return false
	}

	if hashedAssetPattern.MatchString(rel) {
		w.Header().Set("Cache-Control", CacheControlImmutable)
	} else {
		w.Header().Set("Cache-Control", CacheControlRevalidate)
	}
	setContentType(w.Header(), rel)
	http.ServeContent(w, r, path.Base(rel), modTime, bytes.NewReader(data))
	return true
}

func (h *handler) serveIndex(w http.ResponseWriter, r *http.Request) {
	data, _, ok := h.readFile("index.html")
	if !ok {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", CacheControlNoStore)
	w.WriteHeader(http.StatusOK)
	if r.Method != http.MethodHead {
		_, _ = w.Write(data)
	}
}

func (h *handler) serveIndexHead(w http.ResponseWriter) {
	if _, _, ok := h.readFile("index.html"); !ok {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		w.WriteHeader(http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", CacheControlNoStore)
	w.WriteHeader(http.StatusOK)
}

func (h *handler) readFile(rel string) ([]byte, time.Time, bool) {
	if rel == "" || strings.HasPrefix(rel, "/") || strings.ContainsRune(rel, '\x00') || strings.Contains(rel, `\`) {
		return nil, time.Time{}, false
	}
	for _, seg := range strings.Split(rel, "/") {
		if seg == ".." {
			return nil, time.Time{}, false
		}
	}

	if h.diskRoot != "" {
		return h.readDiskFile(rel)
	}
	return h.readFSFile(rel)
}

func (h *handler) readDiskFile(rel string) ([]byte, time.Time, bool) {
	candidate := filepath.Join(h.diskRoot, filepath.FromSlash(rel))
	if !isWithinRoot(h.diskRoot, candidate) {
		return nil, time.Time{}, false
	}
	realTarget, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return nil, time.Time{}, false
	}
	if !isWithinRoot(h.diskRoot, realTarget) {
		return nil, time.Time{}, false
	}
	info, err := os.Stat(realTarget)
	if err != nil || info.IsDir() || !info.Mode().IsRegular() {
		return nil, time.Time{}, false
	}
	data, err := os.ReadFile(realTarget)
	if err != nil {
		return nil, time.Time{}, false
	}
	return data, info.ModTime(), true
}

func (h *handler) readFSFile(rel string) ([]byte, time.Time, bool) {
	if !fs.ValidPath(rel) {
		return nil, time.Time{}, false
	}
	f, err := h.assetFS.Open(rel)
	if err != nil {
		return nil, time.Time{}, false
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil || info.IsDir() {
		return nil, time.Time{}, false
	}
	data, err := io.ReadAll(f)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, time.Time{}, false
	}
	return data, info.ModTime(), true
}

func isWithinRoot(root, target string) bool {
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return false
	}
	if rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return false
	}
	return !filepath.IsAbs(rel)
}

func hasTraversalAttempt(cleanPath, rawPath string) bool {
	for _, candidate := range []string{cleanPath, rawPath} {
		if candidate == "" {
			continue
		}
		if strings.ContainsRune(candidate, '\x00') || strings.Contains(candidate, `\`) {
			return true
		}
		lower := strings.ToLower(candidate)
		if strings.Contains(lower, "%2f") || strings.Contains(lower, "%5c") || strings.Contains(lower, "%00") {
			return true
		}
		for _, seg := range strings.Split(candidate, "/") {
			if seg == ".." {
				return true
			}
			if decoded, err := url.PathUnescape(seg); err == nil {
				if decoded == ".." || strings.Contains(decoded, `\`) || strings.ContainsRune(decoded, '\x00') || strings.Contains(decoded, "/") {
					return true
				}
			}
		}
	}
	return false
}

func isReservedPath(p string) bool {
	switch p {
	case "/api", "/mcp", "/healthz", "/readyz", "/metrics":
		return true
	}
	return strings.HasPrefix(p, "/api/") || strings.HasPrefix(p, "/mcp/")
}

func setContentType(h http.Header, rel string) {
	ext := strings.ToLower(path.Ext(rel))
	if ct, ok := fallbackMIMETypes[ext]; ok {
		h.Set("Content-Type", ct)
		return
	}
	if ct := mime.TypeByExtension(ext); ct != "" {
		h.Set("Content-Type", ct)
	}
}
