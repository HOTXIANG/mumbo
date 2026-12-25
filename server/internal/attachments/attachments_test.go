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

	// Verify 0700 shard directory permissions and 0600 file permissions on disk.
	shard1Dir := filepath.Join(dir, idBound[4:6])
	shard2Dir := filepath.Join(shard1Dir, idBound[6:8])
	for _, d := range []string{shard1Dir, shard2Dir} {
		di, err := os.Stat(d)
		if err != nil {
			t.Fatalf("stat shard dir %s: %v", d, err)
		}
		if perm := di.Mode().Perm(); perm != 0o700 {
			t.Fatalf("expected 0700 shard dir permissions on %s, got %o", d, perm)
		}
	}
	info, err := os.Stat(filepath.Join(shard2Dir, idBound+".orig"))
	if err != nil {
		t.Fatalf("stat sharded orig: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}
	// Ensure no flat file was written under rootDir.
	if _, err := os.Stat(filepath.Join(dir, idBound+".orig")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected no flat legacy file for new sharded write, got err=%v", err)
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

// buildTIFFOrientationPayload builds a minimal TIFF header + IFD0 containing tag 0x0112.
func buildTIFFOrientationPayload(bo binary.ByteOrder, orientation uint16) []byte {
	var buf bytes.Buffer
	if bo == binary.LittleEndian {
		buf.WriteString("II")
	} else {
		buf.WriteString("MM")
	}
	var u16 [2]byte
	var u32 [4]byte
	bo.PutUint16(u16[:], 0x002a)
	buf.Write(u16[:])
	bo.PutUint32(u32[:], 8) // IFD0 immediately follows 8-byte header
	buf.Write(u32[:])
	bo.PutUint16(u16[:], 1) // 1 entry
	buf.Write(u16[:])
	// Tag 0x0112 (Orientation), Type 3 (SHORT), Count 1, Value (inline 2 bytes + 2 pad bytes)
	bo.PutUint16(u16[:], 0x0112)
	buf.Write(u16[:])
	bo.PutUint16(u16[:], 3)
	buf.Write(u16[:])
	bo.PutUint32(u32[:], 1)
	buf.Write(u32[:])
	bo.PutUint16(u16[:], orientation)
	buf.Write(u16[:])
	buf.Write([]byte{0, 0})
	// Next IFD offset = 0
	bo.PutUint32(u32[:], 0)
	buf.Write(u32[:])
	return buf.Bytes()
}

func injectJPEGExifSegment(raw, app1Payload []byte) []byte {
	segLen := len(app1Payload) + 2
	var out bytes.Buffer
	out.Write(raw[:2])
	out.Write([]byte{0xff, 0xe1, byte(segLen >> 8), byte(segLen & 0xff)})
	out.Write(app1Payload)
	out.Write(raw[2:])
	return out.Bytes()
}

func makeQuadrantImage(w, h int) *image.NRGBA {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	tl := color.NRGBA{R: 255, G: 0, B: 0, A: 255}   // top-left: red
	tr := color.NRGBA{R: 0, G: 255, B: 0, A: 255}   // top-right: green
	bl := color.NRGBA{R: 0, G: 0, B: 255, A: 255}   // bottom-left: blue
	br := color.NRGBA{R: 255, G: 255, B: 0, A: 255} // bottom-right: yellow
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			switch {
			case x < w/2 && y < h/2:
				img.SetNRGBA(x, y, tl)
			case x >= w/2 && y < h/2:
				img.SetNRGBA(x, y, tr)
			case x < w/2 && y >= h/2:
				img.SetNRGBA(x, y, bl)
			default:
				img.SetNRGBA(x, y, br)
			}
		}
	}
	return img
}

func colorClose(a, b color.Color, tol int) bool {
	ar, ag, ab, _ := a.RGBA()
	br, bg, bb, _ := b.RGBA()
	diff := func(x, y uint32) int {
		d := int(x>>8) - int(y>>8)
		if d < 0 {
			return -d
		}
		return d
	}
	return diff(ar, br) <= tol && diff(ag, bg) <= tol && diff(ab, bb) <= tol
}

func TestJPEGExifOrientationAllValuesAndByteOrders(t *testing.T) {
	red := color.NRGBA{R: 255, G: 0, B: 0, A: 255}
	green := color.NRGBA{R: 0, G: 255, B: 0, A: 255}
	blue := color.NRGBA{R: 0, G: 0, B: 255, A: 255}
	yellow := color.NRGBA{R: 255, G: 255, B: 0, A: 255}

	// Expected post-transform corner colors [TL, TR, BL, BR] and swapped flag.
	cases := []struct {
		orient   uint16
		swapDims bool
		tl, tr   color.NRGBA
		bl, br   color.NRGBA
	}{
		{1, false, red, green, blue, yellow},
		{2, false, green, red, yellow, blue},
		{3, false, yellow, blue, green, red},
		{4, false, blue, yellow, red, green},
		{5, true, red, blue, green, yellow},
		{6, true, blue, red, yellow, green},
		{7, true, yellow, green, blue, red},
		{8, true, green, yellow, red, blue},
	}

	const srcW, srcH = 64, 32
	src := makeQuadrantImage(srcW, srcH)
	var baseJPEG bytes.Buffer
	if err := jpeg.Encode(&baseJPEG, src, &jpeg.Options{Quality: 95}); err != nil {
		t.Fatalf("encode quadrant jpeg: %v", err)
	}

	for _, boCase := range []struct {
		name string
		bo   binary.ByteOrder
	}{
		{"little_endian_II", binary.LittleEndian},
		{"big_endian_MM", binary.BigEndian},
	} {
		for _, tc := range cases {
			t.Run(boCase.name+"_orient_"+string(rune('0'+tc.orient)), func(t *testing.T) {
				app1 := append([]byte("Exif\x00\x00"), buildTIFFOrientationPayload(boCase.bo, tc.orient)...)
				raw := injectJPEGExifSegment(baseJPEG.Bytes(), app1)

				if got := readJPEGExifOrientation(raw); got != int(tc.orient) {
					t.Fatalf("readJPEGExifOrientation = %d, want %d", got, tc.orient)
				}

				proc, err := ProcessImage(raw, ProcessOptions{ThumbMaxDimension: 16})
				if err != nil {
					t.Fatalf("ProcessImage: %v", err)
				}
				wantW, wantH := srcW, srcH
				wantTW, wantTH := 16, 8
				if tc.swapDims {
					wantW, wantH = srcH, srcW
					wantTW, wantTH = 8, 16
				}
				if proc.Width != wantW || proc.Height != wantH {
					t.Fatalf("dims = %dx%d, want %dx%d", proc.Width, proc.Height, wantW, wantH)
				}
				if proc.ThumbWidth != wantTW || proc.ThumbHeight != wantTH {
					t.Fatalf("thumb dims = %dx%d, want %dx%d", proc.ThumbWidth, proc.ThumbHeight, wantTW, wantTH)
				}

				// Confirm APP1 EXIF marker is stripped from re-encoded outputs.
				if bytes.Contains(proc.Original, []byte{0xff, 0xe1}) || bytes.Contains(proc.Original, []byte("Exif\x00\x00")) {
					t.Fatal("APP1/EXIF leaked into re-encoded JPEG original")
				}
				if bytes.Contains(proc.Thumb, []byte{0xff, 0xe1}) || bytes.Contains(proc.Thumb, []byte("Exif\x00\x00")) {
					t.Fatal("APP1/EXIF leaked into re-encoded JPEG thumb")
				}

				decoded, err := jpeg.Decode(bytes.NewReader(proc.Original))
				if err != nil {
					t.Fatalf("decode processed jpeg: %v", err)
				}
				b := decoded.Bounds()
				if b.Dx() != wantW || b.Dy() != wantH {
					t.Fatalf("decoded bounds = %dx%d, want %dx%d", b.Dx(), b.Dy(), wantW, wantH)
				}

				sample := func(x, y int) color.Color { return decoded.At(b.Min.X+x, b.Min.Y+y) }
				cx, cy := wantW/4, wantH/4
				if !colorClose(sample(cx, cy), tc.tl, 35) {
					t.Fatalf("TL pixel = %v, want ~%v", sample(cx, cy), tc.tl)
				}
				if !colorClose(sample(wantW-cx, cy), tc.tr, 35) {
					t.Fatalf("TR pixel = %v, want ~%v", sample(wantW-cx, cy), tc.tr)
				}
				if !colorClose(sample(cx, wantH-cy), tc.bl, 35) {
					t.Fatalf("BL pixel = %v, want ~%v", sample(cx, wantH-cy), tc.bl)
				}
				if !colorClose(sample(wantW-cx, wantH-cy), tc.br, 35) {
					t.Fatalf("BR pixel = %v, want ~%v", sample(wantW-cx, wantH-cy), tc.br)
				}
			})
		}
	}
}

func TestReadJPEGExifOrientationMalformedAndEdgeCases(t *testing.T) {
	baseJPEG := makeTestJPEG(t, 16, 16)
	malformed := []struct {
		name string
		raw  []byte
	}{
		{"empty", nil},
		{"too_short", []byte{0xff, 0xd8}},
		{"non_jpeg", []byte("not a jpeg at all")},
		{"truncated_marker", []byte{0xff, 0xd8, 0xff}},
		{"truncated_length", []byte{0xff, 0xd8, 0xff, 0xe1, 0x00}},
		{"length_less_than_2", []byte{0xff, 0xd8, 0xff, 0xe1, 0x00, 0x01}},
		{"length_past_eof", []byte{0xff, 0xd8, 0xff, 0xe1, 0xff, 0xff, 'E', 'x'}},
		{"short_exif_header", injectJPEGExifSegment(baseJPEG, []byte("Exif\x00\x00II"))},
		{"bad_byte_order", injectJPEGExifSegment(baseJPEG, []byte("Exif\x00\x00XX\x00\x2a\x00\x00\x00\x08"))},
		{"bad_tiff_magic", injectJPEGExifSegment(baseJPEG, []byte("Exif\x00\x00II\x99\x99\x08\x00\x00\x00"))},
		{"oob_ifd_offset", injectJPEGExifSegment(baseJPEG, []byte("Exif\x00\x00II\x2a\x00\xff\xff\x00\x00"))},
		{"huge_ifd_count", injectJPEGExifSegment(baseJPEG, []byte("Exif\x00\x00II\x2a\x00\x08\x00\x00\x00\xff\xff"))},
		{"invalid_orient_0", injectJPEGExifSegment(baseJPEG, append([]byte("Exif\x00\x00"), buildTIFFOrientationPayload(binary.LittleEndian, 0)...))},
		{"invalid_orient_9", injectJPEGExifSegment(baseJPEG, append([]byte("Exif\x00\x00"), buildTIFFOrientationPayload(binary.LittleEndian, 9)...))},
		{"exif_wrong_type", func() []byte {
			tiff := buildTIFFOrientationPayload(binary.LittleEndian, 6)
			binary.LittleEndian.PutUint16(tiff[12:14], 4) // LONG instead of SHORT
			return injectJPEGExifSegment(baseJPEG, append([]byte("Exif\x00\x00"), tiff...))
		}()},
		{"exif_wrong_count", func() []byte {
			tiff := buildTIFFOrientationPayload(binary.LittleEndian, 6)
			binary.LittleEndian.PutUint32(tiff[14:18], 2) // count 2 instead of 1
			return injectJPEGExifSegment(baseJPEG, append([]byte("Exif\x00\x00"), tiff...))
		}()},
	}

	for _, tc := range malformed {
		t.Run(tc.name, func(t *testing.T) {
			if got := readJPEGExifOrientation(tc.raw); got != 1 {
				t.Fatalf("readJPEGExifOrientation(%s) = %d, want 1", tc.name, got)
			}
		})
	}

	// XMP APP1 preceding a valid EXIF APP1 must still be parsed cleanly.
	withExif := injectJPEGExifSegment(baseJPEG, append([]byte("Exif\x00\x00"), buildTIFFOrientationPayload(binary.BigEndian, 6)...))
	withXMPAndExif := injectJPEGExifSegment(withExif, []byte("http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta/>"))
	if got := readJPEGExifOrientation(withXMPAndExif); got != 6 {
		t.Fatalf("XMP before EXIF: got orientation %d, want 6", got)
	}
}

func TestLocalDiskStoreLegacyFlatCompatibilityAndEmptyShardPruning(t *testing.T) {
	dir := t.TempDir()
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store, err := NewLocalDiskStore(dir, StoreOptions{
		OrphanTTL: time.Hour,
		Now:       func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}

	// Seed two legacy flat attachments directly in rootDir.
	legacyBound := NewID()
	legacyOrphan := NewID()
	writeLegacy := func(id string, expiresAt time.Time) {
		meta := `{"id":"` + id + `","mime_type":"image/png","thumb_mime_type":"image/png","size_bytes":4,"thumb_size_bytes":4,"etag":"\"o\"","thumb_etag":"\"t\"","uploader_identity":"alice","created_at":"` + now.Format(time.RFC3339) + `","expires_at":"` + expiresAt.Format(time.RFC3339) + `","referenced":false}`
		if err := os.WriteFile(filepath.Join(dir, id+".meta.json"), []byte(meta), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, id+".orig"), []byte("ORIG"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, id+".thumb"), []byte("THMB"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	writeLegacy(legacyBound, now.Add(time.Hour))
	writeLegacy(legacyOrphan, now.Add(30*time.Minute))

	// Put a sharded orphan attachment too.
	shardedOrphan := NewID()
	if _, err := store.Put(context.Background(), Metadata{
		ID:               shardedOrphan,
		MIMEType:         "image/png",
		ThumbMIMEType:    "image/png",
		SizeBytes:        4,
		ThumbSizeBytes:   4,
		ETag:             `"so"`,
		ThumbETag:        `"st"`,
		UploaderIdentity: "alice",
	}, []byte("SORG"), []byte("STMB")); err != nil {
		t.Fatalf("Put shardedOrphan: %v", err)
	}

	// Legacy read works.
	if _, rc, err := store.Open(context.Background(), legacyBound, VariantOriginal); err != nil {
		t.Fatalf("Open legacyBound: %v", err)
	} else {
		data, _ := io.ReadAll(rc)
		_ = rc.Close()
		if string(data) != "ORIG" {
			t.Fatalf("legacyBound orig = %q, want ORIG", string(data))
		}
	}

	// BindMessage updates legacy meta.json in place without creating a sharded duplicate.
	if err := store.BindMessage(context.Background(), BindRequest{
		AttachmentIDs:    []string{legacyBound},
		UploaderIdentity: "alice",
		Scope:            ScopeChannel,
		ChannelID:        "root",
		MessageID:        "msg-legacy",
	}); err != nil {
		t.Fatalf("BindMessage legacyBound: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, legacyBound[4:6], legacyBound[6:8], legacyBound+".meta.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected BindMessage to update legacy flat meta in place, got err=%v", err)
	}

	// Advance clock past both orphan expiries and run CleanupOrphans.
	now = now.Add(2 * time.Hour)
	removed, err := store.CleanupOrphans(context.Background(), now)
	if err != nil {
		t.Fatalf("CleanupOrphans: %v", err)
	}
	if removed != 2 {
		t.Fatalf("removed = %d, want 2 (1 legacy + 1 sharded)", removed)
	}

	// Empty shard directories for shardedOrphan must be pruned.
	if _, err := os.Stat(filepath.Join(dir, shardedOrphan[4:6], shardedOrphan[6:8])); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected level-2 shard dir pruned, got err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, shardedOrphan[4:6])); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected level-1 shard dir pruned, got err=%v", err)
	}

	// Bound legacy attachment still accessible, then explicitly deleted.
	if _, err := store.GetMetadata(context.Background(), legacyBound); err != nil {
		t.Fatalf("expected legacyBound to survive cleanup, got %v", err)
	}
	if err := store.Delete(context.Background(), legacyBound); err != nil {
		t.Fatalf("Delete legacyBound: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, legacyBound+".orig")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected legacy flat .orig removed, got err=%v", err)
	}
}

func TestWebPContainersAndDiskThumbDeduplication(t *testing.T) {
	// 1. VP8 lossy container with EXIF chunk stripped.
	var vp8Chunks bytes.Buffer
	vp8Payload := []byte{0x00, 0x00, 0x00, 0x9d, 0x01, 0x2a, 0x40, 0x00, 0x30, 0x00}
	writeRIFFChunk(&vp8Chunks, "VP8 ", vp8Payload)
	writeRIFFChunk(&vp8Chunks, "EXIF", []byte("SECRET_VP8_EXIF"))
	var vp8Raw bytes.Buffer
	vp8Raw.WriteString("RIFF")
	var sz [4]byte
	binary.LittleEndian.PutUint32(sz[:], uint32(4+vp8Chunks.Len()))
	vp8Raw.Write(sz[:])
	vp8Raw.WriteString("WEBP")
	vp8Raw.Write(vp8Chunks.Bytes())

	vp8Proc, err := ProcessImage(vp8Raw.Bytes(), ProcessOptions{})
	if err != nil {
		t.Fatalf("ProcessImage(VP8): %v", err)
	}
	if vp8Proc.Width != 64 || vp8Proc.Height != 48 || vp8Proc.ThumbETag != vp8Proc.ETag || !bytes.Equal(vp8Proc.Original, vp8Proc.Thumb) {
		t.Fatalf("unexpected VP8 processed result: %+v", vp8Proc)
	}
	if bytes.Contains(vp8Proc.Original, []byte("SECRET_VP8_EXIF")) {
		t.Fatal("VP8 EXIF leaked")
	}

	// 2. VP8X/VP8L container stored on LocalDiskStore must skip writing .thumb file.
	webpRaw := makeSyntheticWebPVPX(128, 96, []byte("EXIF_DATA"), []byte("XMP_DATA"))
	proc, err := ProcessImage(webpRaw, ProcessOptions{})
	if err != nil {
		t.Fatalf("ProcessImage(VP8X): %v", err)
	}
	if proc.ThumbETag != proc.ETag || !bytes.Equal(proc.Original, proc.Thumb) {
		t.Fatal("expected WebP pass-through Thumb == Original with matching ETag")
	}

	dir := t.TempDir()
	origLen := int64(len(proc.Original))
	store, err := NewLocalDiskStore(dir, StoreOptions{
		MaxTotalBytes: origLen, // exact fit only if .thumb is NOT double-charged
	})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	id := NewID()
	if _, err := store.Put(context.Background(), Metadata{
		ID:               id,
		MIMEType:         proc.MIMEType,
		ThumbMIMEType:    proc.ThumbMIMEType,
		Width:            proc.Width,
		Height:           proc.Height,
		ThumbWidth:       proc.ThumbWidth,
		ThumbHeight:      proc.ThumbHeight,
		SizeBytes:        origLen,
		ThumbSizeBytes:   int64(len(proc.Thumb)),
		ETag:             proc.ETag,
		ThumbETag:        proc.ThumbETag,
		UploaderIdentity: "alice",
	}, proc.Original, proc.Thumb); err != nil {
		t.Fatalf("Put deduped WebP (exact quota fit): %v", err)
	}

	shard2 := filepath.Join(dir, id[4:6], id[6:8])
	if _, err := os.Stat(filepath.Join(shard2, id+".thumb")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected no redundant .thumb file on disk for deduped WebP, got err=%v", err)
	}
	_, rc, err := store.Open(context.Background(), id, VariantThumb)
	if err != nil {
		t.Fatalf("Open(VariantThumb) for deduped WebP: %v", err)
	}
	got, _ := io.ReadAll(rc)
	_ = rc.Close()
	if !bytes.Equal(got, proc.Original) {
		t.Fatal("deduped WebP VariantThumb bytes did not match original")
	}

	// Reopening LocalDiskStore preserves deduplicated accounting (SizeBytes only).
	reopened, err := NewLocalDiskStore(dir, StoreOptions{MaxTotalBytes: origLen})
	if err != nil {
		t.Fatalf("reopen NewLocalDiskStore: %v", err)
	}
	if reopened.totalBytes != origLen {
		t.Fatalf("reopened totalBytes = %d, want %d (deduped)", reopened.totalBytes, origLen)
	}
}

func TestStoreQuotasReloadAndConcurrency(t *testing.T) {
	makeMeta := func(id, uploader string, origLen, thumbLen int64) Metadata {
		return Metadata{
			ID:               id,
			MIMEType:         "image/png",
			ThumbMIMEType:    "image/png",
			SizeBytes:        origLen,
			ThumbSizeBytes:   thumbLen,
			ETag:             `"o-` + id + `"`,
			ThumbETag:        `"t-` + id + `"`,
			UploaderIdentity: uploader,
		}
	}

	for _, kind := range []string{"memory", "local_disk"} {
		t.Run(kind+"_limits_and_recovery", func(t *testing.T) {
			now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
			var store Store
			var dir string
			opts := StoreOptions{
				OrphanTTL:        time.Hour,
				MaxTotalBytes:    30,
				MaxUploaderBytes: 20,
				Now:              func() time.Time { return now },
			}
			if kind == "memory" {
				store = NewMemoryStore(opts)
			} else {
				dir = t.TempDir()
				var err error
				store, err = NewLocalDiskStore(dir, opts)
				if err != nil {
					t.Fatal(err)
				}
			}

			orig := []byte("0123456789") // 10 bytes
			thumb := []byte("01234")     // 5 bytes (total 15 bytes per item)

			id1 := NewID()
			if _, err := store.Put(context.Background(), makeMeta(id1, "alice", 10, 5), orig, thumb); err != nil {
				t.Fatalf("alice item 1: %v", err)
			}

			// Alice second item (15 + 15 = 30 > 20 uploader cap) -> ErrQuotaExceeded.
			idRejected := NewID()
			if _, err := store.Put(context.Background(), makeMeta(idRejected, "alice", 10, 5), orig, thumb); !errors.Is(err, ErrQuotaExceeded) {
				t.Fatalf("expected ErrQuotaExceeded, got %v", err)
			}
			if kind == "local_disk" {
				if _, err := os.Stat(filepath.Join(dir, idRejected[4:6], idRejected[6:8], idRejected+".orig")); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("rejected upload must not write blob to disk, got err=%v", err)
				}
			}

			// Overwriting id1 for alice stays within 20-byte uploader cap.
			if _, err := store.Put(context.Background(), makeMeta(id1, "alice", 10, 5), orig, thumb); err != nil {
				t.Fatalf("overwrite id1 should succeed: %v", err)
			}

			// Bob uses remaining 15 bytes (total 30/30).
			id2 := NewID()
			if _, err := store.Put(context.Background(), makeMeta(id2, "bob", 10, 5), orig, thumb); err != nil {
				t.Fatalf("bob item 1: %v", err)
			}

			// Charlie blocked by total cap (30 + 15 > 30) -> ErrStorageFull.
			id3 := NewID()
			if _, err := store.Put(context.Background(), makeMeta(id3, "charlie", 10, 5), orig, thumb); !errors.Is(err, ErrStorageFull) {
				t.Fatalf("expected ErrStorageFull, got %v", err)
			}

			// LocalDiskStore reload keeps accounting intact before deletion.
			if kind == "local_disk" {
				reopened, err := NewLocalDiskStore(dir, opts)
				if err != nil {
					t.Fatal(err)
				}
				if _, err := reopened.Put(context.Background(), makeMeta(NewID(), "charlie", 10, 5), orig, thumb); !errors.Is(err, ErrStorageFull) {
					t.Fatalf("reopened store should still enforce ErrStorageFull, got %v", err)
				}
				store = reopened
			}

			// Delete frees bob's 15 bytes; charlie can upload now.
			if err := store.Delete(context.Background(), id2); err != nil {
				t.Fatal(err)
			}
			if _, err := store.Put(context.Background(), makeMeta(id3, "charlie", 10, 5), orig, thumb); err != nil {
				t.Fatalf("charlie upload after delete: %v", err)
			}

			// CleanupOrphans frees alice + charlie (both expired).
			now = now.Add(2 * time.Hour)
			removed, err := store.CleanupOrphans(context.Background(), now)
			if err != nil || removed != 2 {
				t.Fatalf("CleanupOrphans: removed=%d err=%v", removed, err)
			}
			if _, err := store.Put(context.Background(), makeMeta(NewID(), "alice", 10, 5), orig, thumb); err != nil {
				t.Fatalf("upload after cleanup: %v", err)
			}
		})

		t.Run(kind+"_concurrent_quota_race", func(t *testing.T) {
			opts := StoreOptions{
				OrphanTTL:        time.Hour,
				MaxTotalBytes:    50, // room for exactly 5 x (5+5) uploads
				MaxUploaderBytes: 0,
			}
			var store Store
			if kind == "memory" {
				store = NewMemoryStore(opts)
			} else {
				var err error
				store, err = NewLocalDiskStore(t.TempDir(), opts)
				if err != nil {
					t.Fatal(err)
				}
			}

			const workers = 20
			var (
				wg        sync.WaitGroup
				mu        sync.Mutex
				succeeded int
				fullErrs  int
			)
			for i := 0; i < workers; i++ {
				wg.Add(1)
				go func() {
					defer wg.Done()
					id := NewID()
					_, err := store.Put(context.Background(), makeMeta(id, "alice", 5, 5), []byte("12345"), []byte("67890"))
					mu.Lock()
					defer mu.Unlock()
					switch {
					case err == nil:
						succeeded++
					case errors.Is(err, ErrStorageFull):
						fullErrs++
					default:
						t.Errorf("unexpected error: %v", err)
					}
				}()
			}
			wg.Wait()
			if succeeded != 5 || fullErrs != workers-5 {
				t.Fatalf("concurrent quota race: succeeded=%d fullErrs=%d (want 5 and %d)", succeeded, fullErrs, workers-5)
			}
		})
	}
}

func TestHighResThumbnailDefaultsAndBackwardCompat320px(t *testing.T) {
	if DefaultThumbMaxDimension != 1024 {
		t.Fatalf("DefaultThumbMaxDimension = %d, want 1024", DefaultThumbMaxDimension)
	}
	if MinThumbMaxDimension != 128 || MaxThumbMaxDimension != 2048 {
		t.Fatalf("unexpected thumb bounds: min=%d max=%d", MinThumbMaxDimension, MaxThumbMaxDimension)
	}
	if DefaultThumbJPEGQuality < 88 {
		t.Fatalf("DefaultThumbJPEGQuality = %d, want >= 88", DefaultThumbJPEGQuality)
	}

	// Default options downscale 2048x1024 JPEG -> 1024x512 cleanly at high quality.
	large := makeTestJPEG(t, 2048, 1024)
	proc, err := ProcessImage(large, ProcessOptions{})
	if err != nil {
		t.Fatalf("ProcessImage(2048x1024): %v", err)
	}
	if proc.ThumbWidth != 1024 || proc.ThumbHeight != 512 {
		t.Fatalf("thumb dims = %dx%d, want 1024x512", proc.ThumbWidth, proc.ThumbHeight)
	}
	decodedThumb, err := jpeg.Decode(bytes.NewReader(proc.Thumb))
	if err != nil {
		t.Fatalf("decode jpeg thumb: %v", err)
	}
	if b := decodedThumb.Bounds(); b.Dx() != 1024 || b.Dy() != 512 {
		t.Fatalf("decoded thumb bounds = %dx%d, want 1024x512", b.Dx(), b.Dy())
	}

	// Verify high-quality encode is strictly larger/higher fidelity than a low-quality (q=50) reference.
	var lowQ bytes.Buffer
	if err := jpeg.Encode(&lowQ, decodedThumb, &jpeg.Options{Quality: 50}); err != nil {
		t.Fatalf("encode lowQ jpeg: %v", err)
	}
	if len(proc.Thumb) <= lowQ.Len() {
		t.Fatalf("expected q=%d thumb (%d bytes) > q=50 (%d bytes)", DefaultThumbJPEGQuality, len(proc.Thumb), lowQ.Len())
	}

	// Images within 1024px are never upscaled.
	small := makeTestJPEG(t, 640, 480)
	smallProc, err := ProcessImage(small, ProcessOptions{})
	if err != nil {
		t.Fatalf("ProcessImage(640x480): %v", err)
	}
	if smallProc.ThumbWidth != 640 || smallProc.ThumbHeight != 480 {
		t.Fatalf("640x480 should not upscale: got %dx%d", smallProc.ThumbWidth, smallProc.ThumbHeight)
	}

	// Pre-existing 320x160 cached disk thumbnail continues serving intact with original ThumbETag.
	dir := t.TempDir()
	now := time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)
	store, err := NewLocalDiskStore(dir, StoreOptions{Now: func() time.Time { return now }})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	legacyProc, err := ProcessImage(makeTestJPEG(t, 800, 400), ProcessOptions{ThumbMaxDimension: 320})
	if err != nil {
		t.Fatalf("ProcessImage legacy 320: %v", err)
	}
	id := NewID()
	meta := Metadata{
		ID:               id,
		MIMEType:         legacyProc.MIMEType,
		ThumbMIMEType:    legacyProc.ThumbMIMEType,
		Width:            legacyProc.Width,
		Height:           legacyProc.Height,
		ThumbWidth:       legacyProc.ThumbWidth,
		ThumbHeight:      legacyProc.ThumbHeight,
		SizeBytes:        int64(len(legacyProc.Original)),
		ThumbSizeBytes:   int64(len(legacyProc.Thumb)),
		ETag:             legacyProc.ETag,
		ThumbETag:        legacyProc.ThumbETag,
		UploaderIdentity: "alice",
		CreatedAt:        now,
		ExpiresAt:        now.Add(time.Hour),
	}
	if _, err := store.Put(context.Background(), meta, legacyProc.Original, legacyProc.Thumb); err != nil {
		t.Fatalf("store.Put legacy: %v", err)
	}
	gotMeta, rc, err := store.Open(context.Background(), id, VariantThumb)
	if err != nil {
		t.Fatalf("store.Open legacy thumb: %v", err)
	}
	defer func() { _ = rc.Close() }()
	gotBytes, err := io.ReadAll(rc)
	if err != nil {
		t.Fatalf("read legacy thumb: %v", err)
	}
	if gotMeta.ThumbWidth != 320 || gotMeta.ThumbHeight != 160 || gotMeta.ThumbETag != legacyProc.ThumbETag {
		t.Fatalf("legacy thumb metadata altered: %+v", gotMeta)
	}
	if !bytes.Equal(gotBytes, legacyProc.Thumb) {
		t.Fatal("legacy 320px thumb bytes altered on read")
	}
}
