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
	"net/http/httptest"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestS3ConfigValidate(t *testing.T) {
	// Disabled config skips credential validation.
	if err := (S3Config{}).Validate(); err != nil {
		t.Fatalf("empty S3Config should validate: %v", err)
	}

	valid := S3Config{
		Bucket:          "mumbo-test-bucket",
		Endpoint:        "http://127.0.0.1:9000",
		Region:          "us-east-1",
		Prefix:          "mumbo/attachments",
		AccessKeyID:     "AKIAEXAMPLE123",
		SecretAccessKey: "super-secret-value-never-echo",
		PathStyle:       true,
	}
	if err := valid.Validate(); err != nil {
		t.Fatalf("valid S3Config failed: %v", err)
	}

	cases := []struct {
		name      string
		mutate    func(*S3Config)
		mustAvoid string
	}{
		{
			name:   "missing access key id",
			mutate: func(c *S3Config) { c.AccessKeyID = "" },
		},
		{
			name:   "missing secret access key",
			mutate: func(c *S3Config) { c.SecretAccessKey = "   " },
		},
		{
			name:      "embedded credentials in endpoint",
			mutate:    func(c *S3Config) { c.Endpoint = "https://s3user:s3pass-secret@s3.example.com" },
			mustAvoid: "s3pass-secret",
		},
		{
			name:   "unsupported scheme",
			mutate: func(c *S3Config) { c.Endpoint = "ftp://s3.example.com" },
		},
		{
			name:   "query params in endpoint",
			mutate: func(c *S3Config) { c.Endpoint = "https://s3.example.com?foo=bar" },
		},
		{
			name:   "fragment in endpoint",
			mutate: func(c *S3Config) { c.Endpoint = "https://s3.example.com#frag" },
		},
		{
			name:   "empty host in endpoint",
			mutate: func(c *S3Config) { c.Endpoint = "https:///path" },
		},
		{
			name:   "control char in bucket",
			mutate: func(c *S3Config) { c.Bucket = "bad\nbucket" },
		},
		{
			name:   "slash in bucket",
			mutate: func(c *S3Config) { c.Bucket = "bad/bucket" },
		},
		{
			name:      "control char in secret",
			mutate:    func(c *S3Config) { c.SecretAccessKey = "bad\r\nsecret-token" },
			mustAvoid: "secret-token",
		},
		{
			name:   "control char in prefix",
			mutate: func(c *S3Config) { c.Prefix = "a\x00b" },
		},
		{
			name:   "control char in endpoint",
			mutate: func(c *S3Config) { c.Endpoint = "https://s3.example.com/\n" },
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := valid
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil {
				t.Fatalf("expected error for %s, got nil", tc.name)
			}
			if tc.mustAvoid != "" && strings.Contains(err.Error(), tc.mustAvoid) {
				t.Fatalf("error %q leaked sensitive substring %q", err.Error(), tc.mustAvoid)
			}
			if strings.Contains(err.Error(), valid.SecretAccessKey) {
				t.Fatalf("error %q leaked SecretAccessKey", err.Error())
			}
		})
	}
}

func TestS3ObjectBackendURLAndRegionDefaults(t *testing.T) {
	// Default AWS endpoint and region.
	awsBackend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "my-bucket",
		AccessKeyID:     "AKIA123456",
		SecretAccessKey: "secret-key",
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend aws default: %v", err)
	}
	if awsBackend.Region() != "us-east-1" || awsBackend.PathStyle() {
		t.Fatalf("unexpected aws defaults: region=%q pathStyle=%v", awsBackend.Region(), awsBackend.PathStyle())
	}
	if awsBackend.Endpoint() != "https://s3.us-east-1.amazonaws.com" {
		t.Fatalf("unexpected aws endpoint: %q", awsBackend.Endpoint())
	}
	objURL, err := awsBackend.buildObjectURL("mumbo/attachments/att_abc.orig")
	if err != nil {
		t.Fatalf("buildObjectURL aws: %v", err)
	}
	if objURL.String() != "https://my-bucket.s3.us-east-1.amazonaws.com/mumbo/attachments/att_abc.orig" {
		t.Fatalf("unexpected virtual-hosted URL: %q", objURL.String())
	}

	// Cloudflare R2 endpoint without scheme defaults to https + region "auto".
	r2Backend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "r2-bucket",
		Endpoint:        "acct123.r2.cloudflarestorage.com/",
		AccessKeyID:     "R2KEY123",
		SecretAccessKey: "r2-secret",
		Prefix:          "/mumbo/att/",
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend r2: %v", err)
	}
	if r2Backend.Region() != "auto" || r2Backend.PathStyle() {
		t.Fatalf("unexpected r2 defaults: region=%q pathStyle=%v", r2Backend.Region(), r2Backend.PathStyle())
	}
	r2URL, err := r2Backend.buildObjectURL("mumbo/att/file name+1.png")
	if err != nil {
		t.Fatalf("buildObjectURL r2: %v", err)
	}
	if r2URL.Host != "r2-bucket.acct123.r2.cloudflarestorage.com" {
		t.Fatalf("unexpected r2 host: %q", r2URL.Host)
	}
	if r2URL.RawPath != "/mumbo/att/file%20name%2B1.png" {
		t.Fatalf("unexpected RFC3986 encoded RawPath: %q", r2URL.RawPath)
	}

	// IP endpoint automatically selects path-style.
	ipBackend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "local-bucket",
		Endpoint:        "http://127.0.0.1:9000/",
		AccessKeyID:     "minioadmin",
		SecretAccessKey: "minioadmin-secret",
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend ip: %v", err)
	}
	if !ipBackend.PathStyle() || ipBackend.Region() != "us-east-1" {
		t.Fatalf("expected path-style + us-east-1 for IP endpoint, got pathStyle=%v region=%q", ipBackend.PathStyle(), ipBackend.Region())
	}
	ipURL, err := ipBackend.buildObjectURL("/att_123.meta.json")
	if err != nil {
		t.Fatalf("buildObjectURL ip: %v", err)
	}
	if ipURL.String() != "http://127.0.0.1:9000/local-bucket/att_123.meta.json" {
		t.Fatalf("unexpected path-style IP URL: %q", ipURL.String())
	}

	// localhost endpoint automatically selects path-style.
	localBackend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "local-bucket",
		Endpoint:        "http://localhost:9000",
		AccessKeyID:     "minioadmin",
		SecretAccessKey: "minioadmin-secret",
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend localhost: %v", err)
	}
	if !localBackend.PathStyle() {
		t.Fatal("expected path-style for localhost endpoint")
	}

	// Default port stripped for consistent Host header signing.
	portBackend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "my-bucket",
		Endpoint:        "https://s3.eu-west-1.amazonaws.com:443",
		Region:          "eu-west-1",
		AccessKeyID:     "AKIA123456",
		SecretAccessKey: "secret-key",
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend default port: %v", err)
	}
	if portBackend.Endpoint() != "https://s3.eu-west-1.amazonaws.com" {
		t.Fatalf("expected :443 stripped, got %q", portBackend.Endpoint())
	}
}

func TestS3SigV4DeterministicAuthorizationHeader(t *testing.T) {
	const (
		accessKey = "AKIDEXAMPLE"
		secretKey = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
		region    = "us-east-1"
		bucket    = "examplebucket"
	)
	fixedTime := time.Date(2026, 12, 25, 1, 2, 3, 0, time.UTC)
	payload := []byte("hello-mumbo-s3")

	var (
		gotMethod  string
		gotPath    string
		gotHost    string
		gotAmzDate string
		gotHash    string
		gotAuth    string
		gotCT      string
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod = r.Method
		gotPath = r.URL.EscapedPath()
		gotHost = r.Host
		gotAmzDate = r.Header.Get("x-amz-date")
		gotHash = r.Header.Get("x-amz-content-sha256")
		gotAuth = r.Header.Get("Authorization")
		gotCT = r.Header.Get("Content-Type")
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	backend, err := NewS3ObjectBackend(
		S3Config{
			Bucket:          bucket,
			Endpoint:        srv.URL,
			Region:          region,
			AccessKeyID:     accessKey,
			SecretAccessKey: secretKey,
			PathStyle:       true,
		},
		WithS3Clock(func() time.Time { return fixedTime }),
	)
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}

	if err := backend.PutObject(context.Background(), "mumbo/attachments/test file.png", payload, "image/png"); err != nil {
		t.Fatalf("PutObject: %v", err)
	}

	if gotMethod != http.MethodPut {
		t.Fatalf("method: got %q, want PUT", gotMethod)
	}
	if gotPath != "/examplebucket/mumbo/attachments/test%20file.png" {
		t.Fatalf("escaped path: got %q", gotPath)
	}
	if gotAmzDate != "20261225T010203Z" {
		t.Fatalf("x-amz-date: got %q", gotAmzDate)
	}
	if gotCT != "image/png" {
		t.Fatalf("content-type: got %q", gotCT)
	}

	// Independently compute expected AWS SigV4 Authorization header.
	payloadSum := sha256.Sum256(payload)
	wantHash := hex.EncodeToString(payloadSum[:])
	if gotHash != wantHash {
		t.Fatalf("x-amz-content-sha256: got %q, want %q", gotHash, wantHash)
	}

	canonicalHeaders := fmt.Sprintf(
		"content-type:%s\nhost:%s\nx-amz-content-sha256:%s\nx-amz-date:%s\n",
		"image/png", gotHost, wantHash, "20261225T010203Z",
	)
	signedHeaders := "content-type;host;x-amz-content-sha256;x-amz-date"
	canonicalReq := strings.Join([]string{
		"PUT",
		"/examplebucket/mumbo/attachments/test%20file.png",
		"",
		canonicalHeaders,
		signedHeaders,
		wantHash,
	}, "\n")
	creqSum := sha256.Sum256([]byte(canonicalReq))
	scope := "20261225/us-east-1/s3/aws4_request"
	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		"20261225T010203Z",
		scope,
		hex.EncodeToString(creqSum[:]),
	}, "\n")

	hmacFn := func(key []byte, data string) []byte {
		m := hmac.New(sha256.New, key)
		m.Write([]byte(data))
		return m.Sum(nil)
	}
	kSigning := hmacFn(hmacFn(hmacFn(hmacFn([]byte("AWS4"+secretKey), "20261225"), region), "s3"), "aws4_request")
	wantSig := hex.EncodeToString(hmacFn(kSigning, stringToSign))
	wantAuth := fmt.Sprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		accessKey, scope, signedHeaders, wantSig,
	)
	if gotAuth != wantAuth {
		t.Fatalf("Authorization mismatch:\n got: %s\nwant: %s", gotAuth, wantAuth)
	}
}

type fakeS3Server struct {
	mu          sync.Mutex
	objects     map[string]fakeS3Obj
	pageSize    int
	bucket      string
	forceErr    int
	forceErrMsg string
}

type fakeS3Obj struct {
	data        []byte
	contentType string
}

func newFakeS3Server(t *testing.T, bucket string, pageSize int) (*httptest.Server, *fakeS3Server) {
	t.Helper()
	state := &fakeS3Server{
		objects:  make(map[string]fakeS3Obj),
		pageSize: pageSize,
		bucket:   bucket,
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		state.mu.Lock()
		defer state.mu.Unlock()

		if state.forceErr != 0 {
			w.WriteHeader(state.forceErr)
			_, _ = fmt.Fprintf(w, `<Error><Code>AccessDenied</Code><Message>%s</Message></Error>`, state.forceErrMsg)
			return
		}

		prefixPath := "/" + state.bucket
		if r.Method == http.MethodGet && r.URL.Path == prefixPath && r.URL.Query().Get("list-type") == "2" {
			filterPrefix := r.URL.Query().Get("prefix")
			token := r.URL.Query().Get("continuation-token")

			var matched []string
			for k := range state.objects {
				if strings.HasPrefix(k, filterPrefix) {
					matched = append(matched, k)
				}
			}
			sort.Strings(matched)

			start := 0
			if token != "" {
				for i, k := range matched {
					if k == token {
						start = i
						break
					}
				}
			}
			end := len(matched)
			truncated := false
			nextToken := ""
			if state.pageSize > 0 && start+state.pageSize < len(matched) {
				end = start + state.pageSize
				truncated = true
				nextToken = matched[end]
			}

			type entry struct {
				Key string `xml:"Key"`
			}
			type result struct {
				XMLName               xml.Name `xml:"ListBucketResult"`
				Contents              []entry  `xml:"Contents"`
				IsTruncated           bool     `xml:"IsTruncated"`
				NextContinuationToken string   `xml:"NextContinuationToken,omitempty"`
			}
			res := result{
				IsTruncated:           truncated,
				NextContinuationToken: nextToken,
			}
			for _, k := range matched[start:end] {
				res.Contents = append(res.Contents, entry{Key: k})
			}
			w.Header().Set("Content-Type", "application/xml")
			_ = xml.NewEncoder(w).Encode(res)
			return
		}

		if !strings.HasPrefix(r.URL.Path, prefixPath+"/") {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		key := strings.TrimPrefix(r.URL.Path, prefixPath+"/")

		switch r.Method {
		case http.MethodPut:
			body, _ := io.ReadAll(r.Body)
			state.objects[key] = fakeS3Obj{
				data:        body,
				contentType: r.Header.Get("Content-Type"),
			}
			w.WriteHeader(http.StatusOK)
		case http.MethodGet:
			obj, ok := state.objects[key]
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				_, _ = io.WriteString(w, `<Error><Code>NoSuchKey</Code><Message>not found</Message></Error>`)
				return
			}
			w.Header().Set("Content-Type", obj.contentType)
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(obj.data)
		case http.MethodDelete:
			if _, ok := state.objects[key]; !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			delete(state.objects, key)
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, state
}

func TestS3ObjectBackendCRUDAndPagination(t *testing.T) {
	srv, _ := newFakeS3Server(t, "mumbo-bucket", 2)
	backend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "mumbo-bucket",
		Endpoint:        srv.URL,
		Region:          "us-east-1",
		AccessKeyID:     "AKIA-TEST-KEY",
		SecretAccessKey: "super-secret-s3-value",
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}

	ctx := context.Background()
	wantKeys := []string{
		"mumbo/att/k1",
		"mumbo/att/k2",
		"mumbo/att/k3",
		"mumbo/att/k4",
		"mumbo/att/k5",
	}
	for _, k := range wantKeys {
		if err := backend.PutObject(ctx, k, []byte("payload-"+k), "application/octet-stream"); err != nil {
			t.Fatalf("PutObject(%s): %v", k, err)
		}
	}
	if err := backend.PutObject(ctx, "other/skip", []byte("skip"), "text/plain"); err != nil {
		t.Fatalf("PutObject(other/skip): %v", err)
	}

	// ListKeys spans 3 paginated ListObjectsV2 pages (2 + 2 + 1).
	keys, err := backend.ListKeys(ctx, "mumbo/att/")
	if err != nil {
		t.Fatalf("ListKeys: %v", err)
	}
	if len(keys) != len(wantKeys) {
		t.Fatalf("ListKeys count: got %d (%v), want %d", len(keys), keys, len(wantKeys))
	}
	for i, k := range wantKeys {
		if keys[i] != k {
			t.Fatalf("ListKeys[%d]: got %q, want %q", i, keys[i], k)
		}
	}

	// GetObject returns exact payload.
	rc, err := backend.GetObject(ctx, "mumbo/att/k3")
	if err != nil {
		t.Fatalf("GetObject: %v", err)
	}
	data, _ := io.ReadAll(rc)
	_ = rc.Close()
	if string(data) != "payload-mumbo/att/k3" {
		t.Fatalf("GetObject payload: got %q", string(data))
	}

	// GetObject maps 404 to ErrNotFound.
	if _, err := backend.GetObject(ctx, "mumbo/att/missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for missing key, got %v", err)
	}

	// DeleteObject is idempotent for 204 and 404.
	if err := backend.DeleteObject(ctx, "mumbo/att/k3"); err != nil {
		t.Fatalf("DeleteObject existing: %v", err)
	}
	if err := backend.DeleteObject(ctx, "mumbo/att/k3"); err != nil {
		t.Fatalf("DeleteObject missing should be idempotent, got %v", err)
	}
}

func TestS3ObjectBackendListLoopGuardsAndSanitizedErrors(t *testing.T) {
	const (
		accessKey = "AKIA-SECRET-ID-999"
		secretKey = "TOP-SECRET-S3-SIGNING-KEY-999"
	)

	// Truncated without token fails instead of looping forever.
	noTokenSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		_, _ = io.WriteString(w, `<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>`)
	}))
	defer noTokenSrv.Close()

	bNoTok, err := NewS3ObjectBackend(S3Config{
		Bucket:          "b",
		Endpoint:        noTokenSrv.URL,
		AccessKeyID:     accessKey,
		SecretAccessKey: secretKey,
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}
	if _, err := bNoTok.ListKeys(context.Background(), ""); err == nil {
		t.Fatal("expected error for truncated response without continuation token")
	}

	// Repeated continuation token fails instead of looping forever.
	dupTokenSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		_, _ = io.WriteString(w, `<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>tok-1</NextContinuationToken></ListBucketResult>`)
	}))
	defer dupTokenSrv.Close()

	bDup, err := NewS3ObjectBackend(S3Config{
		Bucket:          "b",
		Endpoint:        dupTokenSrv.URL,
		AccessKeyID:     accessKey,
		SecretAccessKey: secretKey,
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}
	if _, err := bDup.ListKeys(context.Background(), ""); err == nil {
		t.Fatal("expected error for repeated continuation token")
	}

	// 403/500 responses never leak secret key or access key ID.
	srv, state := newFakeS3Server(t, "b", 10)
	bErr, err := NewS3ObjectBackend(S3Config{
		Bucket:          "b",
		Endpoint:        srv.URL,
		AccessKeyID:     accessKey,
		SecretAccessKey: secretKey,
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}
	state.mu.Lock()
	state.forceErr = http.StatusForbidden
	state.forceErrMsg = "denied echoing " + secretKey + " and " + accessKey
	state.mu.Unlock()

	if err := bErr.PutObject(context.Background(), "k", []byte("x"), "image/png"); err == nil {
		t.Fatal("expected error for 403 response")
	} else if strings.Contains(err.Error(), secretKey) || strings.Contains(err.Error(), accessKey) {
		t.Fatalf("S3 error leaked credentials: %v", err)
	}

	state.mu.Lock()
	state.forceErr = http.StatusInternalServerError
	state.forceErrMsg = "boom " + secretKey
	state.mu.Unlock()

	if _, err := bErr.GetObject(context.Background(), "k"); err == nil {
		t.Fatal("expected error for 500 response")
	} else if strings.Contains(err.Error(), secretKey) {
		t.Fatalf("S3 500 error leaked secret: %v", err)
	}
}

func TestObjectStoreWithS3BackendRoundTrip(t *testing.T) {
	srv, state := newFakeS3Server(t, "mumbo-media", 2)
	backend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "mumbo-media",
		Endpoint:        srv.URL,
		Region:          "us-east-1",
		Prefix:          "mumbo/attachments",
		AccessKeyID:     "AKIA-ROUNDTRIP",
		SecretAccessKey: "secret-roundtrip",
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}

	now := time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)
	store, err := NewObjectStore(backend, "mumbo/attachments", StoreOptions{
		OrphanTTL: 30 * time.Minute,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewObjectStore: %v", err)
	}

	ctx := context.Background()
	idBound := NewID()
	idOrphan := NewID()

	if _, err := store.Put(ctx, Metadata{
		ID:               idBound,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		UploaderIdentity: "alice",
	}, []byte("ORIG-BOUND"), []byte("THUMB-BOUND")); err != nil {
		t.Fatalf("Put bound: %v", err)
	}
	if _, err := store.Put(ctx, Metadata{
		ID:               idOrphan,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		UploaderIdentity: "bob",
	}, []byte("ORIG-ORPHAN"), []byte("THUMB-ORPHAN")); err != nil {
		t.Fatalf("Put orphan: %v", err)
	}

	// Ensure prefix is NOT double-prepended.
	state.mu.Lock()
	_, hasSingle := state.objects["mumbo/attachments/"+idBound+".meta.json"]
	_, hasDouble := state.objects["mumbo/attachments/mumbo/attachments/"+idBound+".meta.json"]
	state.mu.Unlock()
	if !hasSingle || hasDouble {
		t.Fatalf("unexpected prefixing: hasSingle=%v hasDouble=%v", hasSingle, hasDouble)
	}

	// Open original & thumb.
	_, origRC, err := store.Open(ctx, idBound, VariantOriginal)
	if err != nil {
		t.Fatalf("Open original: %v", err)
	}
	origBytes, _ := io.ReadAll(origRC)
	_ = origRC.Close()
	if !bytes.Equal(origBytes, []byte("ORIG-BOUND")) {
		t.Fatalf("unexpected original bytes: %q", origBytes)
	}

	_, thumbRC, err := store.Open(ctx, idBound, VariantThumb)
	if err != nil {
		t.Fatalf("Open thumb: %v", err)
	}
	thumbBytes, _ := io.ReadAll(thumbRC)
	_ = thumbRC.Close()
	if !bytes.Equal(thumbBytes, []byte("THUMB-BOUND")) {
		t.Fatalf("unexpected thumb bytes: %q", thumbBytes)
	}

	// Bind idBound.
	if err := store.BindMessage(ctx, BindRequest{
		AttachmentIDs:    []string{idBound},
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "general",
		MessageID:        "msg-42",
	}); err != nil {
		t.Fatalf("BindMessage: %v", err)
	}

	// Advance clock and sweep orphans (spans multiple ListObjectsV2 pages).
	now = now.Add(time.Hour)
	removed, err := store.CleanupOrphans(ctx, now)
	if err != nil {
		t.Fatalf("CleanupOrphans: %v", err)
	}
	if removed != 1 {
		t.Fatalf("expected 1 orphan removed, got %d", removed)
	}
	if _, err := store.GetMetadata(ctx, idOrphan); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected orphan deleted, got %v", err)
	}

	meta, err := store.GetMetadata(ctx, idBound)
	if err != nil || !meta.Referenced || meta.ChannelID != "general" {
		t.Fatalf("expected bound attachment to survive, err=%v meta=%+v", err, meta)
	}

	// Explicit Delete removes bound attachment.
	if err := store.Delete(ctx, idBound); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if _, err := store.GetMetadata(ctx, idBound); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound after delete, got %v", err)
	}
}
