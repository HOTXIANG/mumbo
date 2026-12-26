package attachments

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	defaultS3HTTPTimeout = 30 * time.Second
	defaultS3Region      = "us-east-1"
	cloudflareR2Region   = "auto"
	s3ErrorSnippetLimit  = 512
	s3MaxListBodyBytes   = 16 << 20 // 16 MiB
	emptySHA256Hex       = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
)

// S3Option configures optional runtime dependencies on S3ObjectBackend.
type S3Option func(*S3ObjectBackend)

// WithS3HTTPClient overrides the HTTP client used for S3 requests.
func WithS3HTTPClient(client *http.Client) S3Option {
	return func(b *S3ObjectBackend) {
		if client != nil {
			b.httpClient = client
		}
	}
}

// WithS3Clock overrides the UTC clock used for AWS SigV4 request timestamps.
func WithS3Clock(now func() time.Time) S3Option {
	return func(b *S3ObjectBackend) {
		if now != nil {
			b.now = now
		}
	}
}

// S3ObjectBackend implements ObjectBackend over AWS S3, MinIO, and Cloudflare R2
// using only the Go standard library and AWS Signature Version 4.
type S3ObjectBackend struct {
	cfg        S3Config
	baseURL    *url.URL
	bucket     string
	region     string
	pathStyle  bool
	httpClient *http.Client
	now        func() time.Time
}

var (
	_ ObjectBackend      = (*S3ObjectBackend)(nil)
	_ RangeObjectBackend = (*S3ObjectBackend)(nil)
)

// NewS3ObjectBackend validates cfg and constructs a stdlib SigV4 S3ObjectBackend.
func NewS3ObjectBackend(cfg S3Config, opts ...S3Option) (*S3ObjectBackend, error) {
	if !cfg.Enabled() {
		return nil, errors.New("S3 bucket must not be empty")
	}
	if err := cfg.Validate(); err != nil {
		return nil, err
	}

	bucket := strings.TrimSpace(cfg.Bucket)
	rawEndpoint := strings.TrimSpace(cfg.Endpoint)
	region := strings.TrimSpace(cfg.Region)

	var baseURL *url.URL
	if rawEndpoint == "" {
		if region == "" {
			region = defaultS3Region
		}
		var err error
		baseURL, err = url.Parse("https://s3." + region + ".amazonaws.com")
		if err != nil {
			return nil, fmt.Errorf("build default S3 endpoint: %w", err)
		}
	} else {
		candidate := rawEndpoint
		if !strings.Contains(candidate, "://") {
			candidate = "https://" + candidate
		}
		u, err := url.Parse(candidate)
		if err != nil {
			return nil, errors.New("invalid S3 endpoint URL")
		}
		u.Path = strings.TrimRight(u.Path, "/")
		u.RawPath = ""
		u.RawQuery = ""
		u.Fragment = ""
		baseURL = u

		if region == "" {
			if strings.HasSuffix(strings.ToLower(u.Hostname()), ".r2.cloudflarestorage.com") {
				region = cloudflareR2Region
			} else {
				region = defaultS3Region
			}
		}
	}

	stripDefaultPort(baseURL)
	pathStyle := cfg.PathStyle || shouldUsePathStyle(baseURL.Hostname())

	cfg.Bucket = bucket
	cfg.Region = region
	cfg.Prefix = strings.Trim(strings.TrimSpace(cfg.Prefix), "/")
	cfg.AccessKeyID = strings.TrimSpace(cfg.AccessKeyID)
	cfg.SecretAccessKey = strings.TrimSpace(cfg.SecretAccessKey)
	cfg.PathStyle = pathStyle
	cfg.Endpoint = baseURL.String()

	b := &S3ObjectBackend{
		cfg:        cfg,
		baseURL:    baseURL,
		bucket:     bucket,
		region:     region,
		pathStyle:  pathStyle,
		httpClient: &http.Client{Timeout: defaultS3HTTPTimeout},
		now:        func() time.Time { return time.Now().UTC() },
	}
	for _, opt := range opts {
		if opt != nil {
			opt(b)
		}
	}
	return b, nil
}

// Endpoint returns the normalized, credential-free S3 endpoint URL.
func (b *S3ObjectBackend) Endpoint() string {
	if b.baseURL == nil {
		return ""
	}
	u := *b.baseURL
	u.User = nil
	return u.String()
}

// Region returns the effective AWS SigV4 signing region.
func (b *S3ObjectBackend) Region() string {
	return b.region
}

// PathStyle reports whether path-style bucket addressing is active.
func (b *S3ObjectBackend) PathStyle() bool {
	return b.pathStyle
}

func (b *S3ObjectBackend) PutObject(ctx context.Context, key string, data []byte, contentType string) error {
	reqURL, err := b.buildObjectURL(key)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, reqURL.String(), bytes.NewReader(data))
	if err != nil {
		return errors.New("create S3 PUT request failed")
	}
	req.URL = reqURL
	req.Host = reqURL.Host
	req.ContentLength = int64(len(data))
	if ct := strings.TrimSpace(contentType); ct != "" {
		req.Header.Set("Content-Type", ct)
	} else {
		req.Header.Set("Content-Type", "application/octet-stream")
	}
	b.signRequest(req, sha256Hex(data), b.now())

	resp, err := b.httpClient.Do(req)
	if err != nil {
		return b.sanitizeTransportError("PUT", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil
	}
	return b.readAPIError("PUT", resp)
}

func (b *S3ObjectBackend) GetObject(ctx context.Context, key string) (io.ReadCloser, error) {
	reqURL, err := b.buildObjectURL(key)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL.String(), nil)
	if err != nil {
		return nil, errors.New("create S3 GET request failed")
	}
	req.URL = reqURL
	req.Host = reqURL.Host
	b.signRequest(req, emptySHA256Hex, b.now())

	resp, err := b.httpClient.Do(req)
	if err != nil {
		return nil, b.sanitizeTransportError("GET", err)
	}
	if resp.StatusCode == http.StatusNotFound {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		return nil, ErrNotFound
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return resp.Body, nil
	}
	defer func() { _ = resp.Body.Close() }()
	return nil, b.readAPIError("GET", resp)
}

// GetObjectRange fetches the inclusive byte range [start, end] (or [start, EOF] when end < 0)
// from S3 using an HTTP Range header. It returns the body reader and total object size.
func (b *S3ObjectBackend) GetObjectRange(ctx context.Context, key string, start, end int64) (io.ReadCloser, int64, error) {
	if start < 0 || (end >= 0 && end < start) {
		return nil, 0, ErrRangeNotSatisfiable
	}
	reqURL, err := b.buildObjectURL(key)
	if err != nil {
		return nil, 0, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL.String(), nil)
	if err != nil {
		return nil, 0, errors.New("create S3 GET range request failed")
	}
	req.URL = reqURL
	req.Host = reqURL.Host
	if end >= 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", start, end))
	} else {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", start))
	}
	b.signRequest(req, emptySHA256Hex, b.now())

	resp, err := b.httpClient.Do(req)
	if err != nil {
		return nil, 0, b.sanitizeTransportError("GET", err)
	}
	if resp.StatusCode == http.StatusNotFound {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		return nil, 0, ErrNotFound
	}
	if resp.StatusCode == http.StatusRequestedRangeNotSatisfiable {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()
		return nil, 0, ErrRangeNotSatisfiable
	}
	if resp.StatusCode == http.StatusPartialContent {
		total := parseContentRangeTotal(resp.Header.Get("Content-Range"))
		return resp.Body, total, nil
	}
	if resp.StatusCode == http.StatusOK {
		total := resp.ContentLength
		if total >= 0 && start >= total {
			_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
			_ = resp.Body.Close()
			return nil, total, ErrRangeNotSatisfiable
		}
		if start > 0 {
			if _, err := io.CopyN(io.Discard, resp.Body, start); err != nil {
				_ = resp.Body.Close()
				if errors.Is(err, io.EOF) {
					return nil, total, ErrRangeNotSatisfiable
				}
				return nil, 0, errors.New("read S3 GET fallback range offset failed")
			}
		}
		if end >= 0 {
			limit := end - start + 1
			if total >= 0 && end >= total {
				limit = total - start
			}
			return struct {
				io.Reader
				io.Closer
			}{
				Reader: io.LimitReader(resp.Body, limit),
				Closer: resp.Body,
			}, total, nil
		}
		return resp.Body, total, nil
	}
	defer func() { _ = resp.Body.Close() }()
	return nil, 0, b.readAPIError("GET", resp)
}

func parseContentRangeTotal(raw string) int64 {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(strings.ToLower(trimmed), "bytes ") {
		return -1
	}
	_, slash, ok := strings.Cut(trimmed, "/")
	if !ok {
		return -1
	}
	slash = strings.TrimSpace(slash)
	if slash == "" || slash == "*" {
		return -1
	}
	total, err := strconv.ParseInt(slash, 10, 64)
	if err != nil || total < 0 {
		return -1
	}
	return total
}

func (b *S3ObjectBackend) DeleteObject(ctx context.Context, key string) error {
	reqURL, err := b.buildObjectURL(key)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, reqURL.String(), nil)
	if err != nil {
		return errors.New("create S3 DELETE request failed")
	}
	req.URL = reqURL
	req.Host = reqURL.Host
	b.signRequest(req, emptySHA256Hex, b.now())

	resp, err := b.httpClient.Do(req)
	if err != nil {
		return b.sanitizeTransportError("DELETE", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode == http.StatusOK || resp.StatusCode == http.StatusNoContent || resp.StatusCode == http.StatusNotFound {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil
	}
	return b.readAPIError("DELETE", resp)
}

type listBucketResultXML struct {
	Contents []struct {
		Key string `xml:"Key"`
	} `xml:"Contents"`
	IsTruncated           bool   `xml:"IsTruncated"`
	NextContinuationToken string `xml:"NextContinuationToken"`
}

func (b *S3ObjectBackend) ListKeys(ctx context.Context, prefix string) ([]string, error) {
	var (
		keys              []string
		continuationToken string
		seenTokens        = make(map[string]struct{})
	)

	for {
		params := map[string]string{
			"list-type": "2",
		}
		if prefix != "" {
			params["prefix"] = prefix
		}
		if continuationToken != "" {
			params["continuation-token"] = continuationToken
		}

		reqURL := b.buildBucketURL(params)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL.String(), nil)
		if err != nil {
			return nil, errors.New("create S3 ListObjectsV2 request failed")
		}
		req.URL = reqURL
		req.Host = reqURL.Host
		b.signRequest(req, emptySHA256Hex, b.now())

		resp, err := b.httpClient.Do(req)
		if err != nil {
			return nil, b.sanitizeTransportError("ListObjectsV2", err)
		}
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			apiErr := b.readAPIError("ListObjectsV2", resp)
			_ = resp.Body.Close()
			return nil, apiErr
		}

		raw, err := io.ReadAll(io.LimitReader(resp.Body, s3MaxListBodyBytes+1))
		_ = resp.Body.Close()
		if err != nil {
			return nil, errors.New("read S3 ListObjectsV2 response failed")
		}
		if len(raw) > s3MaxListBodyBytes {
			return nil, errors.New("S3 ListObjectsV2 response exceeds maximum allowed size")
		}

		var parsed listBucketResultXML
		if err := xml.Unmarshal(raw, &parsed); err != nil {
			return nil, errors.New("decode S3 ListObjectsV2 XML failed")
		}
		for _, item := range parsed.Contents {
			if item.Key != "" {
				keys = append(keys, item.Key)
			}
		}

		if !parsed.IsTruncated {
			return keys, nil
		}
		next := parsed.NextContinuationToken
		if next == "" {
			return nil, errors.New("S3 ListObjectsV2 response truncated without continuation token")
		}
		if _, dup := seenTokens[next]; dup {
			return nil, errors.New("S3 ListObjectsV2 returned repeated continuation token")
		}
		seenTokens[next] = struct{}{}
		continuationToken = next
	}
}

func (b *S3ObjectBackend) buildBucketURL(queryParams map[string]string) *url.URL {
	u := *b.baseURL
	u.User = nil
	basePath := strings.TrimRight(u.Path, "/")
	if b.pathStyle {
		u.Path = basePath + "/" + b.bucket
	} else {
		u.Host = b.bucket + "." + u.Host
		if basePath == "" {
			u.Path = "/"
		} else {
			u.Path = basePath
		}
	}
	canonicalPath := awsEncode(u.Path, false)
	if canonicalPath != u.Path {
		u.RawPath = canonicalPath
	} else {
		u.RawPath = ""
	}
	u.RawQuery = canonicalQueryString(queryParams)
	return &u
}

func (b *S3ObjectBackend) buildObjectURL(key string) (*url.URL, error) {
	cleanedKey := strings.TrimLeft(key, "/")
	if cleanedKey == "" {
		return nil, errors.New("S3 object key must not be empty")
	}
	if hasControlChars(cleanedKey) {
		return nil, errors.New("S3 object key contains control characters")
	}

	u := *b.baseURL
	u.User = nil
	basePath := strings.TrimRight(u.Path, "/")
	if b.pathStyle {
		u.Path = basePath + "/" + b.bucket + "/" + cleanedKey
	} else {
		u.Host = b.bucket + "." + u.Host
		u.Path = basePath + "/" + cleanedKey
	}
	canonicalPath := awsEncode(u.Path, false)
	if canonicalPath != u.Path {
		u.RawPath = canonicalPath
	} else {
		u.RawPath = ""
	}
	u.RawQuery = ""
	return &u, nil
}

func (b *S3ObjectBackend) signRequest(req *http.Request, payloadHash string, now time.Time) {
	ts := now.UTC()
	amzDate := ts.Format("20060102T150405Z")
	dateStamp := ts.Format("20060102")
	credentialScope := dateStamp + "/" + b.region + "/s3/aws4_request"

	req.Header.Set("x-amz-date", amzDate)
	req.Header.Set("x-amz-content-sha256", payloadHash)

	host := req.Host
	if host == "" {
		host = req.URL.Host
	}

	canonicalHeaderMap := map[string]string{
		"host":                 strings.TrimSpace(host),
		"x-amz-content-sha256": payloadHash,
		"x-amz-date":           amzDate,
	}
	if ct := strings.TrimSpace(req.Header.Get("Content-Type")); ct != "" {
		canonicalHeaderMap["content-type"] = collapseSpaces(ct)
	}

	headerNames := make([]string, 0, len(canonicalHeaderMap))
	for k := range canonicalHeaderMap {
		headerNames = append(headerNames, k)
	}
	sort.Strings(headerNames)

	var canonicalHeaders strings.Builder
	for _, k := range headerNames {
		canonicalHeaders.WriteString(k)
		canonicalHeaders.WriteByte(':')
		canonicalHeaders.WriteString(canonicalHeaderMap[k])
		canonicalHeaders.WriteByte('\n')
	}
	signedHeaders := strings.Join(headerNames, ";")

	canonicalURI := req.URL.RawPath
	if canonicalURI == "" {
		canonicalURI = awsEncode(req.URL.Path, false)
	}
	if canonicalURI == "" {
		canonicalURI = "/"
	}

	canonicalRequest := strings.Join([]string{
		req.Method,
		canonicalURI,
		req.URL.RawQuery,
		canonicalHeaders.String(),
		signedHeaders,
		payloadHash,
	}, "\n")

	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		amzDate,
		credentialScope,
		sha256Hex([]byte(canonicalRequest)),
	}, "\n")

	signingKey := deriveSigningKey(b.cfg.SecretAccessKey, dateStamp, b.region, "s3")
	signature := hex.EncodeToString(hmacSHA256(signingKey, stringToSign))

	authHeader := fmt.Sprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		b.cfg.AccessKeyID,
		credentialScope,
		signedHeaders,
		signature,
	)
	req.Header.Set("Authorization", authHeader)
}

type s3ErrorXML struct {
	Code    string `xml:"Code"`
	Message string `xml:"Message"`
}

func (b *S3ObjectBackend) readAPIError(op string, resp *http.Response) error {
	snippet, _ := io.ReadAll(io.LimitReader(resp.Body, s3ErrorSnippetLimit))
	var parsed s3ErrorXML
	if len(snippet) > 0 && xml.Unmarshal(snippet, &parsed) == nil && (parsed.Code != "" || parsed.Message != "") {
		code := b.scrubSecrets(strings.TrimSpace(parsed.Code))
		msg := b.scrubSecrets(strings.TrimSpace(parsed.Message))
		if len(msg) > 200 {
			msg = msg[:200] + "..."
		}
		if code != "" && msg != "" {
			return fmt.Errorf("S3 %s failed with status %d (%s: %s)", op, resp.StatusCode, code, msg)
		}
		if code != "" {
			return fmt.Errorf("S3 %s failed with status %d (%s)", op, resp.StatusCode, code)
		}
	}
	return fmt.Errorf("S3 %s failed with status %d", op, resp.StatusCode)
}

func (b *S3ObjectBackend) sanitizeTransportError(op string, err error) error {
	msg := b.scrubSecrets(err.Error())
	return fmt.Errorf("S3 %s request failed: %s", op, msg)
}

func (b *S3ObjectBackend) scrubSecrets(s string) string {
	if b.cfg.SecretAccessKey != "" {
		s = strings.ReplaceAll(s, b.cfg.SecretAccessKey, "[REDACTED]")
	}
	if b.cfg.AccessKeyID != "" {
		s = strings.ReplaceAll(s, b.cfg.AccessKeyID, "[REDACTED]")
	}
	return s
}

func deriveSigningKey(secret, dateStamp, region, service string) []byte {
	kDate := hmacSHA256([]byte("AWS4"+secret), dateStamp)
	kRegion := hmacSHA256(kDate, region)
	kService := hmacSHA256(kRegion, service)
	return hmacSHA256(kService, "aws4_request")
}

func hmacSHA256(key []byte, data string) []byte {
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write([]byte(data))
	return mac.Sum(nil)
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func canonicalQueryString(params map[string]string) string {
	if len(params) == 0 {
		return ""
	}
	type pair struct {
		k string
		v string
	}
	pairs := make([]pair, 0, len(params))
	for k, v := range params {
		pairs = append(pairs, pair{
			k: awsEncode(k, true),
			v: awsEncode(v, true),
		})
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].k != pairs[j].k {
			return pairs[i].k < pairs[j].k
		}
		return pairs[i].v < pairs[j].v
	})
	var buf strings.Builder
	for i, p := range pairs {
		if i > 0 {
			buf.WriteByte('&')
		}
		buf.WriteString(p.k)
		buf.WriteByte('=')
		buf.WriteString(p.v)
	}
	return buf.String()
}

// awsEncode percent-encodes s per RFC 3986 (AWS Signature Version 4 rules).
func awsEncode(s string, encodeSlash bool) string {
	var buf strings.Builder
	buf.Grow(len(s))
	const upperHex = "0123456789ABCDEF"
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if (ch >= 'A' && ch <= 'Z') ||
			(ch >= 'a' && ch <= 'z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '-' || ch == '_' || ch == '.' || ch == '~' ||
			(!encodeSlash && ch == '/') {
			buf.WriteByte(ch)
		} else {
			buf.WriteByte('%')
			buf.WriteByte(upperHex[ch>>4])
			buf.WriteByte(upperHex[ch&0x0f])
		}
	}
	return buf.String()
}

func collapseSpaces(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

func stripDefaultPort(u *url.URL) {
	port := u.Port()
	if port == "" {
		return
	}
	if (strings.EqualFold(u.Scheme, "http") && port == "80") ||
		(strings.EqualFold(u.Scheme, "https") && port == "443") {
		host := u.Hostname()
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]"
		} else {
			u.Host = host
		}
	}
}

func shouldUsePathStyle(host string) bool {
	lower := strings.ToLower(strings.TrimSpace(host))
	if lower == "localhost" || strings.HasSuffix(lower, ".localhost") {
		return true
	}
	if _, err := netip.ParseAddr(lower); err == nil {
		return true
	}
	return false
}
