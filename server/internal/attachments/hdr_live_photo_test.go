package attachments

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func makeTestJPEGBytes(t *testing.T, w, h int, c color.RGBA) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, c)
		}
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: 85}); err != nil {
		t.Fatalf("encode jpeg: %v", err)
	}
	return buf.Bytes()
}

func injectJPEGSegmentsBeforeSOS(t *testing.T, base []byte, segs [][]byte) []byte {
	t.Helper()
	if len(base) < 4 || base[0] != 0xff || base[1] != 0xd8 {
		t.Fatal("invalid base jpeg")
	}
	sosIdx := bytes.Index(base[2:], []byte{0xff, 0xda})
	if sosIdx < 0 {
		t.Fatal("missing SOS in base jpeg")
	}
	sosIdx += 2
	var out bytes.Buffer
	out.Write(base[:sosIdx])
	for _, s := range segs {
		out.Write(s)
	}
	out.Write(base[sosIdx:])
	return out.Bytes()
}

func makeRawJPEGSegment(marker byte, payload []byte) []byte {
	var buf bytes.Buffer
	buf.WriteByte(0xff)
	buf.WriteByte(marker)
	var lb [2]byte
	binary.BigEndian.PutUint16(lb[:], uint16(len(payload)+2))
	buf.Write(lb[:])
	buf.Write(payload)
	return buf.Bytes()
}

func makeExifSegmentWithOrientationAndGPS(orientation uint16) []byte {
	// Little-endian TIFF with IFD0 containing Orientation (0x0112), Make (0x010F), and GPS string payload.
	var tiff bytes.Buffer
	tiff.WriteString("II")
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x002a))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(8))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(2)) // 2 entries
	// Entry 1: Orientation (0x0112)
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x0112))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(3))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(1))
	_ = binary.Write(&tiff, binary.LittleEndian, orientation)
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0))
	// Entry 2: Make (0x010F) pointing to offset 38
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(0x010f))
	_ = binary.Write(&tiff, binary.LittleEndian, uint16(2))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(12))
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(38))
	// Next IFD = 0
	_ = binary.Write(&tiff, binary.LittleEndian, uint32(0))
	tiff.WriteString("SECRET-GPS\x00\x00")
	payload := append([]byte("Exif\x00\x00"), tiff.Bytes()...)
	return makeRawJPEGSegment(0xe1, payload)
}

func makeICCDisplayP3Segment() []byte {
	// Minimal valid ICC_PROFILE\x00 segment (seq=1, count=1, fake Display P3 descriptor bytes).
	payload := append([]byte("ICC_PROFILE\x00\x01\x01"), []byte("FAKE_DISPLAY_P3_ICC_PROFILE_BYTES")...)
	return makeRawJPEGSegment(0xe2, payload)
}

func makeUltraHDRXMPSegment(gainMapLen int, includePrivacy bool) []byte {
	privacyAttrs := ""
	privacyElems := ""
	if includePrivacy {
		privacyAttrs = ` xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" exif:GPSLatitude="37,46.5N" exif:GPSLongitude="122,25.1W" tiff:Make="SecretCam" tiff:Model="UltraSecretX" xmp:CreateDate="2026-01-01T12:00:00Z" photoshop:DateCreated="2026-01-01"`
		privacyElems = `<exif:UserComment>TOP_SECRET_SERIAL_999</exif:UserComment>`
	}
	xmlStr := `<x:xmpmeta xmlns:x="adobe:ns:meta/">` +
		`<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">` +
		`<rdf:Description rdf:about=""` +
		` xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"` +
		` xmlns:Container="http://ns.google.com/photos/1.0/container/"` +
		` xmlns:Item="http://ns.google.com/photos/1.0/container/item/"` +
		privacyAttrs +
		` hdrgm:Version="1.0" hdrgm:GainMapMax="2.5">` +
		privacyElems +
		`<Container:Directory><rdf:Seq>` +
		`<rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li>` +
		`<rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="` + itoa(gainMapLen) + `"/></rdf:li>` +
		`</rdf:Seq></Container:Directory>` +
		`</rdf:Description></rdf:RDF></x:xmpmeta>`
	payload := append([]byte(jpegXMPSignature), []byte(xmlStr)...)
	return makeRawJPEGSegment(0xe1, payload)
}

func makeNonHDRXMPSegment() []byte {
	xmlStr := `<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:creator>NON_HDR_PRIVATE_AUTHOR</dc:creator></rdf:Description></rdf:RDF></x:xmpmeta>`
	payload := append([]byte(jpegXMPSignature), []byte(xmlStr)...)
	return makeRawJPEGSegment(0xe1, payload)
}

func makeHDRGainMapJPEG(t *testing.T, primary, secondary []byte, orientation uint16, includePrivacy bool) []byte {
	t.Helper()
	iccSeg := makeICCDisplayP3Segment()
	exifSeg := makeExifSegmentWithOrientationAndGPS(orientation)
	xmpSeg := makeUltraHDRXMPSegment(len(secondary), includePrivacy)
	iptcSeg := makeRawJPEGSegment(0xed, []byte("Photoshop 3.0\x00SECRET_IPTC"))
	comSeg := makeRawJPEGSegment(0xfe, []byte("SECRET_COMMENT"))
	nonHDRXMP := makeNonHDRXMPSegment()

	entries := []mpfEntry{
		{attr: 0x00030000, size: 0, offset: 0},
		{attr: 0x00000000, size: uint32(len(secondary)), offset: 0},
	}
	mpfSeg := buildMPFSegment(binary.BigEndian, [4]byte{'0', '1', '0', '0'}, entries)

	segs := [][]byte{iccSeg, exifSeg, xmpSeg, nonHDRXMP, iptcSeg, comSeg, mpfSeg}
	primWithMeta := injectJPEGSegmentsBeforeSOS(t, primary, segs)

	mpfSigIdx := bytes.Index(primWithMeta, []byte(jpegMPFSignature))
	if mpfSigIdx < 0 {
		t.Fatal("missing MPF segment")
	}
	mpfTIFFStart := mpfSigIdx + 4
	mpfSegStart := mpfSigIdx - 4
	entries[0].size = uint32(len(primWithMeta))
	entries[1].size = uint32(len(secondary))
	entries[1].offset = uint32(len(primWithMeta) - mpfTIFFStart)
	rebuilt := buildMPFSegment(binary.BigEndian, [4]byte{'0', '1', '0', '0'}, entries)
	copy(primWithMeta[mpfSegStart:mpfSegStart+len(rebuilt)], rebuilt)

	return append(primWithMeta, secondary...)
}

func itoa(v int) string {
	if v == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for v > 0 {
		i--
		b[i] = byte('0' + v%10)
		v /= 10
	}
	return string(b[i:])
}

func TestProcessImageHDRGainMapJPEG(t *testing.T) {
	primary := makeTestJPEGBytes(t, 1200, 800, color.RGBA{R: 200, G: 100, B: 50, A: 255})
	secondaryBase := makeTestJPEGBytes(t, 600, 400, color.RGBA{R: 128, G: 128, B: 128, A: 255})
	// Also inject a secret EXIF + COM into secondary to ensure even secondary leaks nothing.
	secondary := injectJPEGSegmentsBeforeSOS(t, secondaryBase, [][]byte{
		makeExifSegmentWithOrientationAndGPS(1),
		makeRawJPEGSegment(0xfe, []byte("SEC_SECRET_COMMENT")),
	})
	raw := makeHDRGainMapJPEG(t, primary, secondary, 1, true)

	processed, err := ProcessImage(raw, ProcessOptions{MaxBytes: 10 << 20, ThumbMaxDimension: 1024})
	if err != nil {
		t.Fatalf("ProcessImage HDR failed: %v", err)
	}
	if !processed.IsHDR || processed.HDRFormat != HDRFormatGainMapJPEG {
		t.Fatalf("expected IsHDR=true HDRFormat=%q, got IsHDR=%v HDRFormat=%q", HDRFormatGainMapJPEG, processed.IsHDR, processed.HDRFormat)
	}
	if processed.Width != 1200 || processed.Height != 800 {
		t.Fatalf("unexpected primary dims: %dx%d", processed.Width, processed.Height)
	}
	if processed.ThumbWidth > 1024 || processed.ThumbHeight > 1024 || processed.ThumbWidth != 1024 {
		t.Fatalf("unexpected SDR thumbnail dims: %dx%d", processed.ThumbWidth, processed.ThumbHeight)
	}

	out := processed.Original
	for _, forbidden := range []string{
		"Exif\x00\x00",
		"SECRET-GPS",
		"SECRET_IPTC",
		"SECRET_COMMENT",
		"SEC_SECRET_COMMENT",
		"NON_HDR_PRIVATE_AUTHOR",
		"37,46.5N",
		"122,25.1W",
		"SecretCam",
		"UltraSecretX",
		"TOP_SECRET_SERIAL_999",
		"2026-01-01",
		"photoshop:DateCreated",
	} {
		if bytes.Contains(out, []byte(forbidden)) {
			t.Errorf("sanitized HDR JPEG leaked forbidden bytes %q", forbidden)
		}
	}

	if !bytes.Contains(out, []byte("FAKE_DISPLAY_P3_ICC_PROFILE_BYTES")) {
		t.Error("expected Display P3 ICC profile to be preserved")
	}
	if !bytes.Contains(out, []byte(`hdrgm:GainMapMax="2.5"`)) {
		t.Error("expected hdrgm:GainMapMax XMP property to be preserved")
	}

	// Verify MPF offsets accurately locate the sanitized secondary gain-map JPEG frame.
	segs, _, primaryEOI, err := scanJPEGFrame(out, 0)
	if err != nil {
		t.Fatalf("scan sanitized HDR JPEG: %v", err)
	}
	var mpf mpfInfo
	foundMPF := false
	for i, seg := range segs {
		if parsed, ok := parseMPFSegment(out, seg, i); ok {
			mpf = parsed
			foundMPF = true
			break
		}
	}
	if !foundMPF {
		t.Fatal("sanitized HDR JPEG missing MPF segment")
	}
	secStart := mpf.tiffStart + int(mpf.entries[1].offset)
	secSize := int(mpf.entries[1].size)
	if secStart != primaryEOI {
		t.Fatalf("MPF secondary offset points to %d, want primaryEOI %d", secStart, primaryEOI)
	}
	if secStart+secSize != len(out) {
		t.Fatalf("MPF secondary end %d != len(out) %d", secStart+secSize, len(out))
	}
	secSlice := out[secStart : secStart+secSize]
	if secSlice[0] != 0xff || secSlice[1] != 0xd8 || secSlice[len(secSlice)-2] != 0xff || secSlice[len(secSlice)-1] != 0xd9 {
		t.Fatal("MPF secondary slice is not a valid JPEG SOI..EOI frame")
	}
	if _, err := jpeg.Decode(bytes.NewReader(secSlice)); err != nil {
		t.Fatalf("secondary gain-map frame failed to decode: %v", err)
	}
	// Verify Item:Length matches sanitized secondary size.
	wantLenAttr := `Item:Length="` + itoa(secSize) + `"`
	if !bytes.Contains(out, []byte(wantLenAttr)) {
		t.Errorf("expected updated %s in sanitized XMP", wantLenAttr)
	}
	// Verify SDR thumbnail is clean JPEG with no EXIF/HDR.
	if bytes.Contains(processed.Thumb, []byte("Exif\x00\x00")) || bytes.Contains(processed.Thumb, []byte("hdrgm:")) {
		t.Error("expected SDR thumbnail to be clean without EXIF or hdrgm metadata")
	}
}

func TestProcessImageHDRGainMapRejectsSecondaryPixelBombAndOrientationFallback(t *testing.T) {
	primary := makeTestJPEGBytes(t, 64, 64, color.RGBA{R: 10, G: 20, B: 30, A: 255})
	secondary := makeTestJPEGBytes(t, 256, 256, color.RGBA{R: 128, G: 128, B: 128, A: 255})
	raw := makeHDRGainMapJPEG(t, primary, secondary, 1, false)

	// Secondary exceeds MaxDimension=128 -> must fail with ErrImageTooLargeDimensions.
	_, err := ProcessImage(raw, ProcessOptions{MaxBytes: 10 << 20, MaxDimension: 128, ThumbMaxDimension: 1024})
	if !errors.Is(err, ErrImageTooLargeDimensions) {
		t.Fatalf("expected ErrImageTooLargeDimensions for secondary pixel bomb, got %v", err)
	}

	// Non-1 orientation must fall back safely to SDR with rotated pixels and zero EXIF.
	orientedRaw := makeHDRGainMapJPEG(t, makeTestJPEGBytes(t, 80, 40, color.RGBA{R: 255, G: 0, B: 0, A: 255}), makeTestJPEGBytes(t, 40, 20, color.RGBA{G: 255, A: 255}), 6, true)
	sdr, err := ProcessImage(orientedRaw, ProcessOptions{MaxBytes: 10 << 20, ThumbMaxDimension: 1024})
	if err != nil {
		t.Fatalf("oriented HDR fallback failed: %v", err)
	}
	if sdr.IsHDR {
		t.Fatal("expected oriented HDR JPEG to fall back to SDR")
	}
	if sdr.Width != 40 || sdr.Height != 80 {
		t.Fatalf("expected rotated dimensions 40x80, got %dx%d", sdr.Width, sdr.Height)
	}
	if bytes.Contains(sdr.Original, []byte("Exif\x00\x00")) || bytes.Contains(sdr.Original, []byte("SECRET-GPS")) {
		t.Fatal("oriented fallback leaked EXIF bytes")
	}
}

func makeBMFFBox(typ string, payload []byte) []byte {
	var buf bytes.Buffer
	_ = binary.Write(&buf, binary.BigEndian, uint32(8+len(payload)))
	buf.WriteString(typ)
	buf.Write(payload)
	return buf.Bytes()
}

func makeMVHDv0(timescale, duration uint32) []byte {
	var p [100]byte
	p[0] = 0 // version 0
	binary.BigEndian.PutUint32(p[12:16], timescale)
	binary.BigEndian.PutUint32(p[16:20], duration)
	return makeBMFFBox("mvhd", p[:])
}

func makeMVHDv1(timescale uint32, duration uint64) []byte {
	var p [112]byte
	p[0] = 1 // version 1
	binary.BigEndian.PutUint32(p[20:24], timescale)
	binary.BigEndian.PutUint64(p[24:32], duration)
	return makeBMFFBox("mvhd", p[:])
}

func makeSTCO(offsets ...uint32) []byte {
	var buf bytes.Buffer
	buf.Write([]byte{0, 0, 0, 0}) // version+flags
	_ = binary.Write(&buf, binary.BigEndian, uint32(len(offsets)))
	for _, o := range offsets {
		_ = binary.Write(&buf, binary.BigEndian, o)
	}
	return makeBMFFBox("stco", buf.Bytes())
}

func makeCO64(offsets ...uint64) []byte {
	var buf bytes.Buffer
	buf.Write([]byte{0, 0, 0, 0}) // version+flags
	_ = binary.Write(&buf, binary.BigEndian, uint32(len(offsets)))
	for _, o := range offsets {
		_ = binary.Write(&buf, binary.BigEndian, o)
	}
	return makeBMFFBox("co64", buf.Bytes())
}

func makeSyntheticLiveVideo(brand string, mvhd []byte, useCO64, fastStart bool, withGPS bool) ([]byte, int) {
	ftypPayload := append([]byte(brand), 0, 0, 0, 0)
	ftypPayload = append(ftypPayload, []byte(brand)...)
	ftyp := makeBMFFBox("ftyp", ftypPayload)
	mdatPayload := []byte("0123456789ABCDEFVIDEO_FRAME_DATA")
	mdat := makeBMFFBox("mdat", mdatPayload)

	var gpsBoxes []byte
	if withGPS {
		xyz := makeBMFFBox("\xa9xyz", []byte("+37.7749-122.4194/"))
		udta := makeBMFFBox("udta", append(xyz, makeBMFFBox("loci", []byte("GPS_LOCATION"))...))
		meta := makeBMFFBox("meta", []byte("com.apple.quicktime.location.ISO6709"))
		gpsBoxes = append(udta, meta...)
	}

	buildMoov := func(chunkOffset uint64) []byte {
		var chunkBox []byte
		if useCO64 {
			chunkBox = makeCO64(chunkOffset)
		} else {
			chunkBox = makeSTCO(uint32(chunkOffset))
		}
		stbl := makeBMFFBox("stbl", chunkBox)
		minf := makeBMFFBox("minf", stbl)
		mdia := makeBMFFBox("mdia", minf)
		trakBody := append(mdia, gpsBoxes...)
		trak := makeBMFFBox("trak", trakBody)
		moovBody := append(append([]byte(nil), mvhd...), trak...)
		moovBody = append(moovBody, gpsBoxes...)
		return makeBMFFBox("moov", moovBody)
	}

	if fastStart {
		// Measure moov size first with dummy offset of identical length.
		dummyMoov := buildMoov(0)
		mdatPayloadStart := uint64(len(ftyp) + len(dummyMoov) + 8)
		moov := buildMoov(mdatPayloadStart)
		out := append(append(append([]byte(nil), ftyp...), moov...), mdat...)
		return out, int(mdatPayloadStart)
	}
	mdatPayloadStart := uint64(len(ftyp) + 8)
	moov := buildMoov(mdatPayloadStart)
	out := append(append(append([]byte(nil), ftyp...), mdat...), moov...)
	return out, int(mdatPayloadStart)
}

func readFirstChunkOffset(t *testing.T, data []byte, useCO64 bool) uint64 {
	t.Helper()
	needle := []byte("stco")
	if useCO64 {
		needle = []byte("co64")
	}
	idx := bytes.Index(data, needle)
	if idx < 0 {
		t.Fatalf("missing %s box", string(needle))
	}
	if useCO64 {
		return binary.BigEndian.Uint64(data[idx+12 : idx+20])
	}
	return uint64(binary.BigEndian.Uint32(data[idx+12 : idx+16]))
}

func TestProcessLiveVideoSanitizationAndChunkOffsets(t *testing.T) {
	cases := []struct {
		name      string
		brand     string
		wantMIME  string
		mvhd      []byte
		wantDurMS int64
		useCO64   bool
		fastStart bool
	}{
		{"mp4_faststart_stco_v0", "isom", "video/mp4", makeMVHDv0(1000, 2500), 2500, false, true},
		{"mov_faststart_co64_v1", "qt  ", "video/quicktime", makeMVHDv1(600, 1800), 3000, true, true},
		{"mp4_trailing_moov_stco", "mp42", "video/mp4", makeMVHDv0(1000, 6000), 6000, false, false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			raw, _ := makeSyntheticLiveVideo(tc.brand, tc.mvhd, tc.useCO64, tc.fastStart, true)
			got, err := ProcessLiveVideo(raw, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS)
			if err != nil {
				t.Fatalf("ProcessLiveVideo failed: %v", err)
			}
			if got.MIMEType != tc.wantMIME {
				t.Fatalf("mime = %q, want %q", got.MIMEType, tc.wantMIME)
			}
			if got.DurationMS != tc.wantDurMS {
				t.Fatalf("duration = %d, want %d", got.DurationMS, tc.wantDurMS)
			}
			for _, secret := range []string{"+37.7749-122.4194", "GPS_LOCATION", "com.apple.quicktime.location.ISO6709", "udta", "meta"} {
				if bytes.Contains(got.Data, []byte(secret)) {
					t.Errorf("sanitized video leaked %q", secret)
				}
			}
			// Verify adjusted chunk offset points directly to mdat payload start ("0123456789ABCDEF").
			off := readFirstChunkOffset(t, got.Data, tc.useCO64)
			if off+16 > uint64(len(got.Data)) || string(got.Data[off:off+16]) != "0123456789ABCDEF" {
				t.Fatalf("adjusted chunk offset %d does not point to mdat payload (len=%d)", off, len(got.Data))
			}
		})
	}
}

func TestProcessLiveVideoRejections(t *testing.T) {
	// Duration > 6000ms
	tooLong, _ := makeSyntheticLiveVideo("isom", makeMVHDv0(1000, 6001), false, true, false)
	if _, err := ProcessLiveVideo(tooLong, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrVideoTooLong) {
		t.Fatalf("expected ErrVideoTooLong, got %v", err)
	}
	// Overflow-safe v1 huge duration
	overflow, _ := makeSyntheticLiveVideo("isom", makeMVHDv1(1000, ^uint64(0)), false, true, false)
	if _, err := ProcessLiveVideo(overflow, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrVideoTooLong) {
		t.Fatalf("expected ErrVideoTooLong for huge v1 duration, got %v", err)
	}
	// Zero duration
	zeroDur, _ := makeSyntheticLiveVideo("isom", makeMVHDv0(1000, 0), false, true, false)
	if _, err := ProcessLiveVideo(zeroDur, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrInvalidVideo) {
		t.Fatalf("expected ErrInvalidVideo for zero duration, got %v", err)
	}
	// Disallowed brand
	badBrand, _ := makeSyntheticLiveVideo("avif", makeMVHDv0(1000, 1000), false, true, false)
	if _, err := ProcessLiveVideo(badBrand, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrUnsupportedMediaType) {
		t.Fatalf("expected ErrUnsupportedMediaType for bad brand, got %v", err)
	}
	// Trailing garbage
	valid, _ := makeSyntheticLiveVideo("isom", makeMVHDv0(1000, 1000), false, true, false)
	trailing := append(append([]byte(nil), valid...), []byte("GARBAGE")...)
	if _, err := ProcessLiveVideo(trailing, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrInvalidVideo) {
		t.Fatalf("expected ErrInvalidVideo for trailing bytes, got %v", err)
	}
	// SVG/HTML/JPEG rejected as unsupported media type
	for _, payload := range [][]byte{
		[]byte("<svg xmlns='http://www.w3.org/2000/svg'></svg>"),
		[]byte("<html><body>x</body></html>"),
		makeTestJPEGBytes(t, 16, 16, color.RGBA{R: 1, A: 255}),
	} {
		if _, err := ProcessLiveVideo(payload, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS); !errors.Is(err, ErrUnsupportedMediaType) {
			t.Fatalf("expected ErrUnsupportedMediaType for non-BMFF, got %v", err)
		}
	}
}

func TestProcessEncryptedLiveVideoBlobRejectsPlaintextFTYP(t *testing.T) {
	rawVideo, _ := makeSyntheticLiveVideo("isom", makeMVHDv0(1000, 1000), false, true, false)
	if _, err := ProcessEncryptedLiveVideoBlob(rawVideo, DefaultLiveVideoMaxBytes); !errors.Is(err, ErrInvalidEncryptedBlob) {
		t.Fatalf("expected ErrInvalidEncryptedBlob for plaintext ftyp, got %v", err)
	}
	cipher := bytes.Repeat([]byte{0xa7, 0x3b, 0x19, 0xfe}, 16)
	got, err := ProcessEncryptedLiveVideoBlob(cipher, DefaultLiveVideoMaxBytes)
	if err != nil {
		t.Fatalf("expected opaque ciphertext to pass, got %v", err)
	}
	if got.MIMEType != EncryptedMIMEType || got.DurationMS != 0 || got.SizeBytes != int64(len(cipher)) {
		t.Fatalf("unexpected encrypted live video metadata: %+v", got)
	}
}

type mockRangeBackend struct {
	objects map[string][]byte
	calls   int
}

func (m *mockRangeBackend) PutObject(_ context.Context, key string, data []byte, _ string) error {
	m.objects[key] = append([]byte(nil), data...)
	return nil
}

func (m *mockRangeBackend) GetObject(_ context.Context, key string) (io.ReadCloser, error) {
	data, ok := m.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(data)), nil
}

func (m *mockRangeBackend) DeleteObject(_ context.Context, key string) error {
	delete(m.objects, key)
	return nil
}

func (m *mockRangeBackend) ListKeys(_ context.Context, prefix string) ([]string, error) {
	var out []string
	for k := range m.objects {
		if strings.HasPrefix(k, prefix) {
			out = append(out, k)
		}
	}
	return out, nil
}

type mockNonRangeBackend struct {
	*mockRangeBackend
}

func (m *mockRangeBackend) GetObjectRange(_ context.Context, key string, start, end int64) (io.ReadCloser, int64, error) {
	m.calls++
	data, ok := m.objects[key]
	if !ok {
		return nil, 0, ErrNotFound
	}
	total := int64(len(data))
	if start < 0 || start >= total || end < start {
		return nil, total, ErrRangeNotSatisfiable
	}
	if end >= total {
		end = total - 1
	}
	return io.NopCloser(bytes.NewReader(data[start : end+1])), total, nil
}

func TestLiveVideoStoreQuotaCleanupAndRangeAllBackends(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	getNow := func() time.Time { return now }
	rawVideo, _ := makeSyntheticLiveVideo("isom", makeMVHDv0(1000, 1500), false, true, false)
	video, err := ProcessLiveVideo(rawVideo, DefaultLiveVideoMaxBytes, MaxLiveVideoDurationMS)
	if err != nil {
		t.Fatalf("ProcessLiveVideo: %v", err)
	}
	orig := []byte("ORIGINAL_IMAGE")
	thumb := []byte("THUMB")

	diskDir := t.TempDir()
	diskStore, err := NewLocalDiskStore(diskDir, StoreOptions{Now: getNow, OrphanTTL: time.Hour, MaxTotalBytes: int64(len(orig) + len(thumb) + len(video.Data) - 1)})
	if err != nil {
		t.Fatalf("NewLocalDiskStore: %v", err)
	}
	// Quota check on LocalDiskStore must reject live video exceeding remaining quota.
	idQuota := NewID()
	if _, err := diskStore.Put(ctx, Metadata{ID: idQuota, MIMEType: "image/jpeg", ThumbMIMEType: "image/jpeg", SizeBytes: int64(len(orig)), ThumbSizeBytes: int64(len(thumb)), UploaderIdentity: "alice"}, orig, thumb); err != nil {
		t.Fatalf("disk put: %v", err)
	}
	if _, err := diskStore.PutLiveVideo(ctx, idQuota, video); !errors.Is(err, ErrStorageFull) {
		t.Fatalf("expected ErrStorageFull on LocalDiskStore quota overflow, got %v", err)
	}

	s3RangeBackend := &mockRangeBackend{objects: make(map[string][]byte)}
	objStoreRange, _ := NewObjectStore(s3RangeBackend, "att", StoreOptions{Now: getNow, OrphanTTL: time.Hour})
	objStoreFallback, _ := NewObjectStore(&mockNonRangeBackend{&mockRangeBackend{objects: make(map[string][]byte)}}, "att", StoreOptions{Now: getNow, OrphanTTL: time.Hour, LiveVideoMaxBytes: DefaultLiveVideoMaxBytes})
	memStore := NewMemoryStore(StoreOptions{Now: getNow, OrphanTTL: time.Hour})
	diskStoreOK, _ := NewLocalDiskStore(t.TempDir(), StoreOptions{Now: getNow, OrphanTTL: time.Hour})

	stores := []struct {
		name  string
		store Store
	}{
		{"memory", memStore},
		{"disk", diskStoreOK},
		{"object_range", objStoreRange},
		{"object_fallback", objStoreFallback},
	}

	for _, tc := range stores {
		t.Run(tc.name, func(t *testing.T) {
			id := NewID()
			_, err := tc.store.Put(ctx, Metadata{
				ID:               id,
				MIMEType:         "image/jpeg",
				ThumbMIMEType:    "image/jpeg",
				SizeBytes:        int64(len(orig)),
				ThumbSizeBytes:   int64(len(thumb)),
				UploaderIdentity: "alice",
				MediaKind:        MediaKindImage,
			}, orig, thumb)
			if err != nil {
				t.Fatalf("Put: %v", err)
			}
			// Before PutLiveVideo, VariantLiveVideo returns ErrVariantUnavailable.
			if _, _, err := tc.store.Open(ctx, id, VariantLiveVideo); !errors.Is(err, ErrVariantUnavailable) {
				t.Fatalf("expected ErrVariantUnavailable, got %v", err)
			}
			ls := tc.store.(LiveVideoStore)
			updated, err := ls.PutLiveVideo(ctx, id, video)
			if err != nil {
				t.Fatalf("PutLiveVideo: %v", err)
			}
			if updated.MediaKind != MediaKindLivePhoto || updated.LiveVideoSizeBytes != video.SizeBytes {
				t.Fatalf("unexpected updated metadata: %+v", updated)
			}
			// Encryption mismatch rejected.
			if _, err := ls.PutLiveVideo(ctx, id, ProcessedLiveVideo{MIMEType: EncryptedMIMEType, Data: []byte("cipher")}); !errors.Is(err, ErrLiveVideoNotAllowed) {
				t.Fatalf("expected ErrLiveVideoNotAllowed, got %v", err)
			}
			// Range read check.
			ro := tc.store.(RangeOpener)
			_, rc, total, err := ro.OpenRange(ctx, id, VariantLiveVideo, 4, 11)
			if err != nil {
				t.Fatalf("OpenRange: %v", err)
			}
			gotSlice, _ := io.ReadAll(rc)
			_ = rc.Close()
			if total != video.SizeBytes || !bytes.Equal(gotSlice, video.Data[4:12]) {
				t.Fatalf("OpenRange mismatch: total=%d got=%q want=%q", total, gotSlice, video.Data[4:12])
			}
			// Stats include LiveVideoSizeBytes.
			stats, err := tc.store.(StatsProvider).Stats(ctx)
			if err != nil {
				t.Fatalf("Stats: %v", err)
			}
			wantTotal := int64(len(orig)+len(thumb)) + video.SizeBytes
			if stats.TotalBytes != wantTotal {
				t.Fatalf("Stats.TotalBytes = %d, want %d", stats.TotalBytes, wantTotal)
			}
			// Delete removes .live alongside .orig/.thumb/.meta.json.
			if err := tc.store.Delete(ctx, id); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			if _, err := tc.store.GetMetadata(ctx, id); !errors.Is(err, ErrNotFound) {
				t.Fatalf("expected ErrNotFound after Delete, got %v", err)
			}
		})
	}
	if s3RangeBackend.calls == 0 {
		t.Fatal("expected S3 RangeObjectBackend.GetObjectRange to be invoked")
	}
	if len(s3RangeBackend.objects) != 0 {
		t.Fatalf("expected S3 objects deleted including .live, remaining: %v", s3RangeBackend.objects)
	}
	// Verify LocalDiskStore Delete removed .live file from disk.
	liveMatches, _ := filepath.Glob(filepath.Join(diskStoreOK.RootDir(), "*", "*", "*.live"))
	if len(liveMatches) != 0 {
		t.Fatalf("expected .live files removed, found %v", liveMatches)
	}
	// Check unused os import not triggered; confirm empty shard cleaned.
	entries, _ := os.ReadDir(diskStoreOK.RootDir())
	if len(entries) != 0 {
		t.Fatalf("expected empty root dir after delete, found %d entries", len(entries))
	}
}

func TestS3ObjectBackendGetObjectRange(t *testing.T) {
	payload := []byte("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rng := r.Header.Get("Range")
		if r.URL.Path == "/bucket/full-fallback" {
			w.Header().Set("Content-Length", itoa(len(payload)))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(payload)
			return
		}
		if r.URL.Path == "/bucket/missing" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if rng == "bytes=10-15" {
			w.Header().Set("Content-Range", "bytes 10-15/"+itoa(len(payload)))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(payload[10:16])
			return
		}
		w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
	}))
	defer srv.Close()

	backend, err := NewS3ObjectBackend(S3Config{
		Bucket:          "bucket",
		Endpoint:        srv.URL,
		Region:          "us-east-1",
		AccessKeyID:     "MYACCESSKEY",
		SecretAccessKey: "MYSECRETKEY",
		PathStyle:       true,
	})
	if err != nil {
		t.Fatalf("NewS3ObjectBackend: %v", err)
	}

	ctx := context.Background()
	rc, total, err := backend.GetObjectRange(ctx, "video.live", 10, 15)
	if err != nil {
		t.Fatalf("GetObjectRange 206: %v", err)
	}
	got, _ := io.ReadAll(rc)
	_ = rc.Close()
	if total != int64(len(payload)) || string(got) != "ABCDEF" {
		t.Fatalf("206 mismatch: total=%d got=%q", total, got)
	}

	// 200 OK fallback slices accurately.
	rc2, total2, err := backend.GetObjectRange(ctx, "full-fallback", 5, 9)
	if err != nil {
		t.Fatalf("GetObjectRange 200 fallback: %v", err)
	}
	got2, _ := io.ReadAll(rc2)
	_ = rc2.Close()
	if total2 != int64(len(payload)) || string(got2) != "56789" {
		t.Fatalf("200 fallback mismatch: total=%d got=%q", total2, got2)
	}

	// 416 -> ErrRangeNotSatisfiable
	if _, _, err := backend.GetObjectRange(ctx, "video.live", 99, 100); !errors.Is(err, ErrRangeNotSatisfiable) {
		t.Fatalf("expected ErrRangeNotSatisfiable, got %v", err)
	}
	// 404 -> ErrNotFound
	if _, _, err := backend.GetObjectRange(ctx, "missing", 0, 10); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}
}
