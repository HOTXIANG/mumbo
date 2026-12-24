package adminui

import (
	"bytes"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	// ContentSecurityPolicy enforces strict same-origin browser policies for the admin UI.
	ContentSecurityPolicy = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'; object-src 'none'"
	// PermissionsPolicy disables unnecessary browser hardware/location APIs.
	PermissionsPolicy = "camera=(), microphone=(), geolocation=()"
	// CacheControlNoStore disables caching for sensitive API responses and SPA entry HTML.
	CacheControlNoStore = "no-store"
	// CacheControlImmutable marks fingerprinted static assets as indefinitely cacheable.
	CacheControlImmutable = "public, max-age=31536000, immutable"
	// CacheControlRevalidate forces revalidation for non-fingerprinted static assets.
	CacheControlRevalidate = "no-cache"
)

var (
	errPathTraversal = errors.New("path escapes admin UI root")
	hashedAssetRe    = regexp.MustCompile(`-[A-Za-z0-9_-]{8,}\.[A-Za-z0-9]+$`)
)

// ApplySecurityHeaders applies the required hardening headers to admin HTTP responses.
func ApplySecurityHeaders(h http.Header) {
	h.Set("Content-Security-Policy", ContentSecurityPolicy)
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("X-Frame-Options", "DENY")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Permissions-Policy", PermissionsPolicy)
}

type handler struct {
	uiDir string
	fsys  fs.FS
}

// NewHandler returns an HTTP handler that serves admin UI assets from uiDir when
// non-empty (with strict path-traversal protection) or from the embedded build-tag
// filesystem otherwise. In default (!adminui) builds with an empty uiDir, the
// handler responds with 404 and security headers.
func NewHandler(uiDir string) http.Handler {
	dir := strings.TrimSpace(uiDir)
	if dir != "" {
		return &handler{uiDir: dir}
	}
	return &handler{fsys: embeddedFS()}
}

// NewHandlerWithFS returns an HTTP handler backed by the supplied fs.FS (useful
// for offline unit tests).
func NewHandlerWithFS(fsys fs.FS) http.Handler {
	return &handler{fsys: fsys}
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ApplySecurityHeaders(w.Header())

	if hasTraversalAttempt(r) {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.Error(w, "invalid path", http.StatusBadRequest)
		return
	}

	clean := path.Clean("/" + r.URL.Path)
	if isReservedPath(clean) {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
		return
	}

	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	if h.uiDir == "" && h.fsys == nil {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte("admin UI assets are not embedded in this build\n"))
		return
	}

	rel := strings.TrimPrefix(clean, "/")
	if rel != "" && rel != "." {
		served, err := h.tryServeFile(w, r, rel)
		if err != nil {
			if errors.Is(err, errPathTraversal) {
				w.Header().Set("Cache-Control", CacheControlNoStore)
				http.Error(w, "invalid path", http.StatusBadRequest)
				return
			}
			w.Header().Set("Cache-Control", CacheControlNoStore)
			http.Error(w, "failed to read admin UI asset", http.StatusInternalServerError)
			return
		}
		if served {
			return
		}
	}

	if !allowSPAFallback(r.Method, rel) {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		if r.Method == http.MethodHead {
			w.Header().Set("Allow", "GET")
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		http.NotFound(w, r)
		return
	}

	served, err := h.tryServeFile(w, r, "index.html")
	if err != nil {
		if errors.Is(err, errPathTraversal) {
			w.Header().Set("Cache-Control", CacheControlNoStore)
			http.Error(w, "invalid path", http.StatusBadRequest)
			return
		}
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.Error(w, "failed to read admin UI entrypoint", http.StatusInternalServerError)
		return
	}
	if !served {
		w.Header().Set("Cache-Control", CacheControlNoStore)
		http.NotFound(w, r)
	}
}

func (h *handler) tryServeFile(w http.ResponseWriter, r *http.Request, rel string) (bool, error) {
	if h.uiDir != "" {
		return h.serveFromDisk(w, r, rel)
	}
	return h.serveFromFS(w, r, rel)
}

func (h *handler) serveFromDisk(w http.ResponseWriter, r *http.Request, rel string) (bool, error) {
	absRoot, err := filepath.Abs(h.uiDir)
	if err != nil {
		return false, err
	}
	evalRoot, err := filepath.EvalSymlinks(absRoot)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}

	nativeRel := filepath.FromSlash(rel)
	if filepath.IsAbs(nativeRel) || strings.HasPrefix(nativeRel, ".."+string(filepath.Separator)) || nativeRel == ".." {
		return false, errPathTraversal
	}

	candidate := filepath.Join(evalRoot, nativeRel)
	relCheck, err := filepath.Rel(evalRoot, candidate)
	if err != nil || relCheck == ".." || strings.HasPrefix(relCheck, ".."+string(filepath.Separator)) {
		return false, errPathTraversal
	}

	evalTarget, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	targetRel, err := filepath.Rel(evalRoot, evalTarget)
	if err != nil || targetRel == ".." || strings.HasPrefix(targetRel, ".."+string(filepath.Separator)) {
		return false, errPathTraversal
	}

	root, err := os.OpenRoot(evalRoot)
	if err != nil {
		return false, err
	}
	defer func() { _ = root.Close() }()

	f, err := root.Open(filepath.FromSlash(targetRel))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil {
		return false, err
	}
	if info.IsDir() {
		return false, nil
	}

	setAssetHeaders(w.Header(), rel)
	http.ServeContent(w, r, path.Base(rel), info.ModTime(), f)
	return true, nil
}

func (h *handler) serveFromFS(w http.ResponseWriter, r *http.Request, rel string) (bool, error) {
	if !fs.ValidPath(rel) {
		return false, errPathTraversal
	}
	f, err := h.fsys.Open(rel)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return false, nil
		}
		return false, err
	}
	defer func() { _ = f.Close() }()

	info, err := f.Stat()
	if err != nil {
		return false, err
	}
	if info.IsDir() {
		return false, nil
	}

	data, err := io.ReadAll(f)
	if err != nil {
		return false, err
	}

	setAssetHeaders(w.Header(), rel)
	var modTime time.Time
	if !info.ModTime().IsZero() {
		modTime = info.ModTime()
	}
	http.ServeContent(w, r, path.Base(rel), modTime, bytes.NewReader(data))
	return true, nil
}

func setAssetHeaders(h http.Header, rel string) {
	if ct := contentTypeForPath(rel); ct != "" {
		h.Set("Content-Type", ct)
	}
	switch {
	case rel == "index.html":
		h.Set("Cache-Control", CacheControlNoStore)
	case isHashedAsset(rel):
		h.Set("Cache-Control", CacheControlImmutable)
	default:
		h.Set("Cache-Control", CacheControlRevalidate)
	}
}

func contentTypeForPath(rel string) string {
	ext := strings.ToLower(path.Ext(rel))
	switch ext {
	case ".html", ".htm":
		return "text/html; charset=utf-8"
	case ".js", ".mjs":
		return "text/javascript; charset=utf-8"
	case ".css":
		return "text/css; charset=utf-8"
	case ".json":
		return "application/json; charset=utf-8"
	case ".svg":
		return "image/svg+xml"
	case ".woff2":
		return "font/woff2"
	case ".woff":
		return "font/woff"
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".webp":
		return "image/webp"
	case ".ico":
		return "image/x-icon"
	default:
		return mime.TypeByExtension(ext)
	}
}

func isHashedAsset(rel string) bool {
	if strings.HasPrefix(rel, "assets/") {
		return true
	}
	return hashedAssetRe.MatchString(path.Base(rel))
}

func allowSPAFallback(method, rel string) bool {
	if method != http.MethodGet {
		return false
	}
	if rel == "" || rel == "." {
		return true
	}
	if rel == "assets" || strings.HasPrefix(rel, "assets/") {
		return false
	}
	return path.Ext(path.Base(rel)) == ""
}

func isReservedPath(clean string) bool {
	for _, prefix := range []string{"/api", "/mcp", "/metrics", "/readyz", "/healthz"} {
		if clean == prefix || strings.HasPrefix(clean, prefix+"/") {
			return true
		}
	}
	return false
}

func hasTraversalAttempt(r *http.Request) bool {
	rawPath := r.URL.Path
	if containsUnsafeDecoded(rawPath) {
		return true
	}
	escaped := strings.ToLower(r.URL.EscapedPath())
	if containsUnsafeEncoded(escaped) {
		return true
	}
	if uri := r.RequestURI; uri != "" {
		uriPath, _, _ := strings.Cut(uri, "?")
		uriPath, _, _ = strings.Cut(uriPath, "#")
		if containsUnsafeDecoded(uriPath) || containsUnsafeEncoded(strings.ToLower(uriPath)) {
			return true
		}
	}
	return false
}

func containsUnsafeDecoded(p string) bool {
	if strings.ContainsRune(p, '\x00') || strings.Contains(p, `\`) {
		return true
	}
	for _, seg := range strings.Split(p, "/") {
		if seg == ".." {
			return true
		}
	}
	return false
}

func containsUnsafeEncoded(lower string) bool {
	for _, bad := range []string{"%2e%2e", "%2e.", ".%2e", "%5c", "%00", "%2f"} {
		if strings.Contains(lower, bad) {
			return true
		}
	}
	return false
}
