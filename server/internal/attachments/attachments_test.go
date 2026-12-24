package attachments

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func makeTestPNG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetNRGBA(x, y, color.NRGBA{R: uint8(x % 256), G: uint8(y % 256), B: 120, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode png: %v", err)
	}
	return buf.Bytes()
}

func makeTestJPEG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, color.RGBA{R: uint8((x * 3) % 256), G: uint8((y * 5) % 256), B: 90, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: 90}); err != nil {
		t.Fatalf("encode jpeg: %v", err)
	}
	return buf.Bytes()
}

func makeTestGIF(t *testing.T, w, h int) []byte {
	t.Helper()
	palette := color.Palette{color.Black, color.White, color.RGBA{R: 255, A: 255}}
	img := image.NewPaletted(image.Rect(0, 0, w, h), palette)
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetColorIndex(x, y, uint8((x+y)%3))
		}
	}
	var buf bytes.Buffer
	if err := gif.Encode(&buf, img, nil); err != nil {
		t.Fatalf("encode gif: %v", err)
	}
	return buf.Bytes()
}

// injectJPEGExif inserts a synthetic APP1 EXIF segment right after the SOI marker (0xFF 0xD8).
func injectJPEGExif(raw []byte, secret string) []byte {
	payload := append([]byte("Exif\x00\x00"), []byte(secret)...)
	segLen := len(payload) + 2
	var out bytes.Buffer
	out.Write(raw[:2])
	out.Write([]byte{0xff, 0xe1, byte(segLen >> 8), byte(segLen & 0xff)})
	out.Write(payload)
	out.Write(raw[2:])
	return out.Bytes()
}

// injectPNGTextChunk inserts a tEXt chunk before IEND in a PNG byte slice.
func injectPNGTextChunk(raw []byte, keyword, text string) []byte {
	// IEND chunk is always the last 12 bytes of a valid PNG.
	data := append([]byte(keyword+"\x00"), []byte(text)...)
	var chunk bytes.Buffer
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(data)))
	chunk.Write(lenBuf[:])
	chunk.WriteString("tEXt")
	chunk.Write(data)
	crc := crc32.ChecksumIEEE(append([]byte("tEXt"), data...))
	binary.BigEndian.PutUint32(lenBuf[:], crc)
	chunk.Write(lenBuf[:])

	var out bytes.Buffer
	out.Write(raw[:len(raw)-12])
	out.Write(chunk.Bytes())
	out.Write(raw[len(raw)-12:])
	return out.Bytes()
}

// makeSyntheticWebPVPX builds a valid RIFF/WEBP VP8X container with optional EXIF and XMP chunks.
func makeSyntheticWebPVPX(w, h int, exifData, xmpData []byte) []byte {
	var chunks bytes.Buffer
	var vp8x [10]byte
	if len(exifData) > 0 {
		vp8x[0] |= 0x08
	}
	if len(xmpData) > 0 {
		vp8x[0] |= 0x04
	}
	wm1 := w - 1
	hm1 := h - 1
	vp8x[4], vp8x[5], vp8x[6] = byte(wm1), byte(wm1>>8), byte(wm1>>16)
	vp8x[7], vp8x[8], vp8x[9] = byte(hm1), byte(hm1>>8), byte(hm1>>16)
	writeRIFFChunk(&chunks, "VP8X", vp8x[:])

	// Minimal valid VP8L chunk header matching dimensions.
	var vp8l [5]byte
	vp8l[0] = 0x2f
	bits := uint32((w-1)&0x3fff) | (uint32((h-1)&0x3fff) << 14)
	binary.LittleEndian.PutUint32(vp8l[1:5], bits)
	writeRIFFChunk(&chunks, "VP8L", vp8l[:])

	if len(exifData) > 0 {
		writeRIFFChunk(&chunks, "EXIF", exifData)
	}
	if len(xmpData) > 0 {
		writeRIFFChunk(&chunks, "XMP ", xmpData)
	}

	var out bytes.Buffer
	out.WriteString("RIFF")
	var sz [4]byte
	binary.LittleEndian.PutUint32(sz[:], uint32(4+chunks.Len()))
	out.Write(sz[:])
	out.WriteString("WEBP")
	out.Write(chunks.Bytes())
	return out.Bytes()
}

func TestProcessImageMagicByteSniffingAndRejections(t *testing.T) {
	cases := []struct {
		name    string
		payload []byte
		wantErr error
	}{
		{
			name:    "svg",
			payload: []byte(`<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"></svg>`),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "xml_svg",
			payload: []byte(`<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg"></svg>`),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "html",
			payload: []byte(`<!DOCTYPE html><html><script>alert(1)</script></html>`),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "elf_binary",
			payload: append([]byte{0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0}, make([]byte, 32)...),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "zip_archive",
			payload: append([]byte{'P', 'K', 0x03, 0x04}, make([]byte, 32)...),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "plain_text",
			payload: []byte("just some plain text pretending to be an image"),
			wantErr: ErrUnsupportedMediaType,
		},
		{
			name:    "webp_with_trailing_polyglot",
			payload: append(makeSyntheticWebPVPX(64, 64, nil, nil), []byte("<script>alert(1)</script>")...),
			wantErr: ErrInvalidImage,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ProcessImage(tc.payload, ProcessOptions{})
			if !errors.Is(err, tc.wantErr) {
				t.Fatalf("ProcessImage(%s) err = %v, want %v", tc.name, err, tc.wantErr)
			}
		})
	}
}

func TestProcessImageEXIFStrippingAndThumbnailBounds(t *testing.T) {
	t.Run("jpeg_exif_stripped_and_downscaled", func(t *testing.T) {
		raw := injectJPEGExif(makeTestJPEG(t, 800, 400), "GPS_SECRET_COORDS_37.7749N")
		if !bytes.Contains(raw, []byte("GPS_SECRET_COORDS")) {
			t.Fatal("expected injected EXIF marker in raw input")
		}
		proc, err := ProcessImage(raw, ProcessOptions{ThumbMaxDimension: 320})
		if err != nil {
			t.Fatalf("ProcessImage(jpeg): %v", err)
		}
		if proc.MIMEType != "image/jpeg" || proc.ThumbMIMEType != "image/jpeg" {
			t.Fatalf("unexpected mime types: orig=%s thumb=%s", proc.MIMEType, proc.ThumbMIMEType)
		}
		if proc.Width != 800 || proc.Height != 400 {
			t.Fatalf("unexpected dims: %dx%d", proc.Width, proc.Height)
		}
		if proc.ThumbWidth != 320 || proc.ThumbHeight != 160 {
			t.Fatalf("unexpected thumb dims: %dx%d, want 320x160", proc.ThumbWidth, proc.ThumbHeight)
		}
		if bytes.Contains(proc.Original, []byte("GPS_SECRET_COORDS")) {
			t.Fatal("EXIF payload leaked into re-encoded JPEG")
		}
		if proc.ETag == "" || proc.ThumbETag == "" || proc.ETag == proc.ThumbETag {
			t.Fatalf("expected distinct non-empty ETags, got orig=%q thumb=%q", proc.ETag, proc.ThumbETag)
		}
	})

	t.Run("png_text_and_polyglot_stripped_portrait", func(t *testing.T) {
		raw := injectPNGTextChunk(makeTestPNG(t, 200, 600), "Comment", "SENSITIVE_CAMERA_INFO")
		// Append HTML polyglot payload after IEND; re-encode must destroy it.
		raw = append(raw, []byte("<html><script>evil()</script></html>")...)

		proc, err := ProcessImage(raw, ProcessOptions{ThumbMaxDimension: 300})
		if err != nil {
			t.Fatalf("ProcessImage(png): %v", err)
		}
		if proc.ThumbWidth != 100 || proc.ThumbHeight != 300 {
			t.Fatalf("unexpected portrait thumb dims: %dx%d, want 100x300", proc.ThumbWidth, proc.ThumbHeight)
		}
		if bytes.Contains(proc.Original, []byte("SENSITIVE_CAMERA_INFO")) {
			t.Fatal("PNG tEXt metadata leaked into re-encoded output")
		}
		if bytes.Contains(proc.Original, []byte("<script>")) {
			t.Fatal("polyglot trailing HTML leaked into re-encoded output")
		}
	})

	t.Run("gif_small_not_upscaled", func(t *testing.T) {
		raw := makeTestGIF(t, 64, 48)
		proc, err := ProcessImage(raw, ProcessOptions{ThumbMaxDimension: 320})
		if err != nil {
			t.Fatalf("ProcessImage(gif): %v", err)
		}
		if proc.MIMEType != "image/gif" || proc.ThumbMIMEType != "image/png" {
			t.Fatalf("unexpected gif mime types: orig=%s thumb=%s", proc.MIMEType, proc.ThumbMIMEType)
		}
		if proc.ThumbWidth != 64 || proc.ThumbHeight != 48 {
			t.Fatalf("small image should not upscale: got %dx%d", proc.ThumbWidth, proc.ThumbHeight)
		}
	})

	t.Run("webp_exif_and_xmp_stripped", func(t *testing.T) {
		raw := makeSyntheticWebPVPX(640, 480, []byte("EXIF_SECRET_DATA"), []byte("<x:xmpmeta>SECRET</x:xmpmeta>"))
		proc, err := ProcessImage(raw, ProcessOptions{})
		if err != nil {
			t.Fatalf("ProcessImage(webp): %v", err)
		}
		if proc.MIMEType != "image/webp" || proc.Width != 640 || proc.Height != 480 {
			t.Fatalf("unexpected webp result: %+v", proc)
		}
		if bytes.Contains(proc.Original, []byte("EXIF_SECRET_DATA")) || bytes.Contains(proc.Original, []byte("xmpmeta")) {
			t.Fatal("WebP EXIF/XMP metadata was not stripped")
		}
	})

	t.Run("size_and_dimension_caps", func(t *testing.T) {
		raw := makeTestPNG(t, 200, 200)
		if _, err := ProcessImage(raw, ProcessOptions{MaxBytes: 10}); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("expected ErrTooLarge, got %v", err)
		}
		if _, err := ProcessImage(raw, ProcessOptions{MaxDimension: 100}); !errors.Is(err, ErrImageTooLargeDimensions) {
			t.Fatalf("expected ErrImageTooLargeDimensions, got %v", err)
		}
	})
}

func TestLocalDiskStorePathTraversalAndOrphanCleanup(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store, err := NewLocalDiskStore(dir, StoreOptions{
		OrphanTTL: time.Hour,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}

	// Path traversal & invalid IDs must always be rejected.
	for _, badID := range []string{
		"../etc/passwd",
		"att_../secret",
		"/etc/passwd",
		"att_1234",
		"att_" + strings.Repeat("A", 32), // uppercase rejected
		"att_" + strings.Repeat("a", 31) + "/",
	} {
		if _, err := store.GetMetadata(context.Background(), badID); !errors.Is(err, ErrInvalidID) {
			t.Errorf("GetMetadata(%q) = %v, want ErrInvalidID", badID, err)
		}
		if _, _, err := store.Open(context.Background(), badID, VariantOriginal); !errors.Is(err, ErrInvalidID) {
			t.Errorf("Open(%q) = %v, want ErrInvalidID", badID, err)
		}
	}

	// Put two attachments: one bound to a message, one left as an orphan.
	idBound := NewID()
	idOrphan := NewID()
	for _, id := range []string{idBound, idOrphan} {
		_, err := store.Put(context.Background(), Metadata{
			ID:               id,
			MIMEType:         "image/png",
			ThumbMIMEType:    "image/png",
			Width:            10,
			Height:           10,
			ThumbWidth:       10,
			ThumbHeight:      10,
			SizeBytes:        4,
			ThumbSizeBytes:   4,
			ETag:             `"orig"`,
			ThumbETag:        `"thumb"`,
			UploaderIdentity: "alice",
		}, []byte("ORIG"), []byte("THMB"))
		if err != nil {
			t.Fatalf("Put(%s): %v", id, err)
		}
	}

	// Verify 0600 file permissions on disk.
	info, err := os.Stat(filepath.Join(dir, idBound+".orig"))
	if err != nil {
		t.Fatalf("stat orig: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	// Non-owner cannot bind alice's attachment.
	if err := store.BindMessage(context.Background(), BindRequest{
		AttachmentIDs:    []string{idBound},
		UploaderIdentity: "bob",
		Scope:            ScopeChannel,
		ChannelID:        "root",
		MessageID:        "msg-1",
	}); !errors.Is(err, ErrForbidden) {
		t.Fatalf("expected ErrForbidden for non-owner bind, got %v", err)
	}

	// Owner binds idBound.
	if err := store.BindMessage(context.Background(), BindRequest{
		AttachmentIDs:    []string{idBound},
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "root",
		MessageID:        "msg-1",
	}); err != nil {
		t.Fatalf("BindMessage: %v", err)
	}

	// Advance clock past orphan TTL and sweep.
	now = now.Add(2 * time.Hour)
	cleaner := NewCleaner(store, time.Minute, nil)
	cleaner.now = func() time.Time { return now }
	removed := cleaner.Sweep(context.Background())
	if removed != 1 {
		t.Fatalf("expected 1 orphan removed, got %d", removed)
	}

	if _, err := store.GetMetadata(context.Background(), idOrphan); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected orphan to be deleted, got %v", err)
	}
	meta, rc, err := store.Open(context.Background(), idBound, VariantThumb)
	if err != nil {
		t.Fatalf("expected bound attachment to survive cleanup, got %v", err)
	}
	defer func() { _ = rc.Close() }()
	data, _ := io.ReadAll(rc)
	if string(data) != "THMB" || !meta.Referenced || meta.ChannelID != "root" {
		t.Fatalf("unexpected bound attachment state: data=%q meta=%+v", string(data), meta)
	}
}

type mockObjectBackend struct {
	mu      sync.Mutex
	objects map[string][]byte
}

func (m *mockObjectBackend) PutObject(_ context.Context, key string, data []byte, _ string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.objects[key] = append([]byte(nil), data...)
	return nil
}

func (m *mockObjectBackend) GetObject(_ context.Context, key string) (io.ReadCloser, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	data, ok := m.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(data)), nil
}

func (m *mockObjectBackend) DeleteObject(_ context.Context, key string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.objects, key)
	return nil
}

func (m *mockObjectBackend) ListKeys(_ context.Context, prefix string) ([]string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var keys []string
	for k := range m.objects {
		if strings.HasPrefix(k, prefix) {
			keys = append(keys, k)
		}
	}
	return keys, nil
}

func TestObjectStoreS3CompatibleInterface(t *testing.T) {
	backend := &mockObjectBackend{objects: make(map[string][]byte)}
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store, err := NewObjectStore(backend, "mumbo/attachments", StoreOptions{
		OrphanTTL: 30 * time.Minute,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewObjectStore: %v", err)
	}

	id := NewID()
	_, err = store.Put(context.Background(), Metadata{
		ID:               id,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		UploaderIdentity: "alice",
	}, []byte("S3ORIG"), []byte("S3THMB"))
	if err != nil {
		t.Fatalf("Put: %v", err)
	}

	_, rc, err := store.Open(context.Background(), id, VariantOriginal)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	got, _ := io.ReadAll(rc)
	_ = rc.Close()
	if string(got) != "S3ORIG" {
		t.Fatalf("got %q, want S3ORIG", string(got))
	}

	now = now.Add(time.Hour)
	removed, err := store.CleanupOrphans(context.Background(), now)
	if err != nil || removed != 1 {
		t.Fatalf("CleanupOrphans: removed=%d err=%v", removed, err)
	}
	if len(backend.objects) != 0 {
		t.Fatalf("expected empty backend after cleanup, got %d keys", len(backend.objects))
	}
}
