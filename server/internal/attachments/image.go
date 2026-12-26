package attachments

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"io"
	"math"
	"net/http"
	"strconv"
	"strings"
)

// ProcessOptions configures image validation, sanitization, and thumbnail bounds.
type ProcessOptions struct {
	MaxBytes          int64
	ThumbMaxDimension int
	MaxDimension      int
	MaxPixels         int64
}

func (o ProcessOptions) withDefaults() ProcessOptions {
	if o.MaxBytes <= 0 {
		o.MaxBytes = DefaultMaxBytes
	}
	if o.ThumbMaxDimension <= 0 {
		o.ThumbMaxDimension = DefaultThumbMaxDimension
	}
	if o.MaxDimension <= 0 {
		o.MaxDimension = DefaultMaxImageDimension
	}
	if o.MaxPixels <= 0 {
		o.MaxPixels = DefaultMaxImagePixels
	}
	return o
}

// ProcessedImage holds the validated, EXIF-stripped original image and its thumbnail.
type ProcessedImage struct {
	MIMEType      string
	ThumbMIMEType string
	Width         int
	Height        int
	ThumbWidth    int
	ThumbHeight   int
	Original      []byte
	Thumb         []byte
	ETag          string
	ThumbETag     string
	IsHDR         bool
	HDRFormat     string
}

// ProcessImage sniffs magic bytes to validate PNG/JPEG/WebP/GIF, enforces byte and
// dimension caps, strips EXIF/metadata via re-encoding (or chunk stripping for WebP),
// and generates a bounded aspect-preserving thumbnail.
func ProcessImage(raw []byte, opts ProcessOptions) (ProcessedImage, error) {
	opts = opts.withDefaults()
	if len(raw) == 0 {
		return ProcessedImage{}, fmt.Errorf("%w: empty payload", ErrInvalidImage)
	}
	if int64(len(raw)) > opts.MaxBytes {
		return ProcessedImage{}, fmt.Errorf("%w: limit is %d bytes", ErrTooLarge, opts.MaxBytes)
	}

	mimeType, err := sniffAllowedImageMIME(raw)
	if err != nil {
		return ProcessedImage{}, err
	}

	switch mimeType {
	case "image/png":
		return processPNG(raw, opts)
	case "image/jpeg":
		return processJPEG(raw, opts)
	case "image/gif":
		return processGIF(raw, opts)
	case "image/webp":
		return processWebP(raw, opts)
	default:
		return ProcessedImage{}, ErrUnsupportedMediaType
	}
}

// sniffAllowedImageMIME strictly validates magic bytes and rejects SVG, HTML,
// executables, archives, and non-image payloads.
func sniffAllowedImageMIME(raw []byte) (string, error) {
	if len(raw) < 12 {
		return "", ErrUnsupportedMediaType
	}

	// Explicitly reject text/markup/executable signatures before image checks.
	trimmedPrefix := strings.ToLower(strings.TrimSpace(string(raw[:min(len(raw), 512)])))
	for _, forbidden := range []string{"<svg", "<?xml", "<!doctype", "<html", "<script", "<head", "<body"} {
		if strings.HasPrefix(trimmedPrefix, forbidden) {
			return "", ErrUnsupportedMediaType
		}
	}

	var magicMIME string
	switch {
	case bytes.HasPrefix(raw, []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}):
		magicMIME = "image/png"
	case len(raw) >= 3 && raw[0] == 0xff && raw[1] == 0xd8 && raw[2] == 0xff:
		magicMIME = "image/jpeg"
	case bytes.HasPrefix(raw, []byte("GIF87a")) || bytes.HasPrefix(raw, []byte("GIF89a")):
		magicMIME = "image/gif"
	case bytes.HasPrefix(raw, []byte("RIFF")) && len(raw) >= 12 && bytes.Equal(raw[8:12], []byte("WEBP")):
		magicMIME = "image/webp"
	default:
		return "", ErrUnsupportedMediaType
	}

	detected := http.DetectContentType(raw)
	if detected != magicMIME {
		return "", ErrUnsupportedMediaType
	}
	return magicMIME, nil
}

func validateDimensions(w, h int, opts ProcessOptions) error {
	if w <= 0 || h <= 0 {
		return fmt.Errorf("%w: non-positive image dimensions", ErrInvalidImage)
	}
	if w > opts.MaxDimension || h > opts.MaxDimension {
		return fmt.Errorf("%w: %dx%d exceeds max dimension %d", ErrImageTooLargeDimensions, w, h, opts.MaxDimension)
	}
	if int64(w)*int64(h) > opts.MaxPixels {
		return fmt.Errorf("%w: %dx%d exceeds max pixel count %d", ErrImageTooLargeDimensions, w, h, opts.MaxPixels)
	}
	return nil
}

func processPNG(raw []byte, opts ProcessOptions) (ProcessedImage, error) {
	cfg, err := png.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}
	if err := validateDimensions(cfg.Width, cfg.Height, opts); err != nil {
		return ProcessedImage{}, err
	}

	img, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}

	// Re-encode PNG from decoded pixels to strip all EXIF/tEXt/iTXt/zTXt chunks and trailing bytes.
	var origBuf bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.DefaultCompression}
	if err := enc.Encode(&origBuf, img); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to re-encode png: %v", ErrInvalidImage, err)
	}
	origBytes := origBuf.Bytes()

	thumbImg := resizeImage(img, opts.ThumbMaxDimension)
	var thumbBuf bytes.Buffer
	if err := enc.Encode(&thumbBuf, thumbImg); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to encode png thumbnail: %v", ErrInvalidImage, err)
	}
	thumbBytes := thumbBuf.Bytes()
	tb := thumbImg.Bounds()

	return ProcessedImage{
		MIMEType:      "image/png",
		ThumbMIMEType: "image/png",
		Width:         cfg.Width,
		Height:        cfg.Height,
		ThumbWidth:    tb.Dx(),
		ThumbHeight:   tb.Dy(),
		Original:      origBytes,
		Thumb:         thumbBytes,
		ETag:          computeETag(origBytes),
		ThumbETag:     computeETag(thumbBytes),
	}, nil
}

func processJPEG(raw []byte, opts ProcessOptions) (ProcessedImage, error) {
	orientation := readJPEGExifOrientation(raw)

	// Detect and sanitize HDR Gain-Map JPEGs (ISO 21496-1 / Ultra HDR / Apple Gain Map)
	// while keeping orientation == 1 so no EXIF Orientation tag is needed or leaked.
	if orientation == 1 {
		hdrImg, handled, err := processHDRGainMapJPEG(raw, opts)
		if err != nil {
			return ProcessedImage{}, err
		}
		if handled {
			return hdrImg, nil
		}
	}

	cfg, err := jpeg.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}
	width, height := cfg.Width, cfg.Height
	if orientation >= 5 && orientation <= 8 {
		width, height = height, width
	}
	if err := validateDimensions(width, height, opts); err != nil {
		return ProcessedImage{}, err
	}

	img, err := jpeg.Decode(bytes.NewReader(raw))
	if err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}
	img = applyExifOrientation(img, orientation)
	b := img.Bounds()
	width, height = b.Dx(), b.Dy()

	// Re-encode JPEG from decoded pixels to strip all EXIF/APP1/XMP/COM segments and trailing bytes.
	var origBuf bytes.Buffer
	if err := jpeg.Encode(&origBuf, img, &jpeg.Options{Quality: 88}); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to re-encode jpeg: %v", ErrInvalidImage, err)
	}
	origBytes := origBuf.Bytes()

	thumbImg := resizeImage(img, opts.ThumbMaxDimension)
	var thumbBuf bytes.Buffer
	if err := jpeg.Encode(&thumbBuf, thumbImg, &jpeg.Options{Quality: DefaultThumbJPEGQuality}); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to encode jpeg thumbnail: %v", ErrInvalidImage, err)
	}
	thumbBytes := thumbBuf.Bytes()
	tb := thumbImg.Bounds()

	return ProcessedImage{
		MIMEType:      "image/jpeg",
		ThumbMIMEType: "image/jpeg",
		Width:         width,
		Height:        height,
		ThumbWidth:    tb.Dx(),
		ThumbHeight:   tb.Dy(),
		Original:      origBytes,
		Thumb:         thumbBytes,
		ETag:          computeETag(origBytes),
		ThumbETag:     computeETag(thumbBytes),
	}, nil
}

// readJPEGExifOrientation scans JPEG APP1 (0xFFE1) segments for an Exif TIFF
// header (little-endian "II" or big-endian "MM") and returns IFD0 tag 0x0112
// (Orientation, 1..8). Returns 1 when absent or malformed.
func readJPEGExifOrientation(raw []byte) int {
	if len(raw) < 4 || raw[0] != 0xff || raw[1] != 0xd8 {
		return 1
	}
	pos := 2
	for pos < len(raw) {
		for pos < len(raw) && raw[pos] == 0xff {
			pos++
		}
		if pos >= len(raw) {
			return 1
		}
		marker := raw[pos]
		pos++
		if marker == 0xda || marker == 0xd9 || marker == 0x00 {
			return 1
		}
		// Standalone markers without a length field.
		if (marker >= 0xd0 && marker <= 0xd8) || marker == 0x01 {
			continue
		}
		if pos+2 > len(raw) {
			return 1
		}
		segLen := int(binary.BigEndian.Uint16(raw[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(raw) {
			return 1
		}
		payload := raw[pos+2 : pos+segLen]
		if marker == 0xe1 && len(payload) >= 14 && bytes.HasPrefix(payload, []byte("Exif\x00\x00")) {
			if orient, ok := parseTIFFOrientation(payload[6:]); ok {
				return orient
			}
		}
		pos += segLen
	}
	return 1
}

func parseTIFFOrientation(tiff []byte) (int, bool) {
	if len(tiff) < 8 {
		return 1, false
	}
	var bo binary.ByteOrder
	switch {
	case tiff[0] == 'I' && tiff[1] == 'I':
		bo = binary.LittleEndian
	case tiff[0] == 'M' && tiff[1] == 'M':
		bo = binary.BigEndian
	default:
		return 1, false
	}
	if bo.Uint16(tiff[2:4]) != 0x002a {
		return 1, false
	}
	ifdOffset := uint64(bo.Uint32(tiff[4:8]))
	tiffLen := uint64(len(tiff))
	if ifdOffset < 8 || ifdOffset+2 > tiffLen {
		return 1, false
	}
	count := uint64(bo.Uint16(tiff[ifdOffset : ifdOffset+2]))
	entriesStart := ifdOffset + 2
	if count > (tiffLen-entriesStart)/12 {
		return 1, false
	}
	for i := uint64(0); i < count; i++ {
		off := entriesStart + i*12
		if bo.Uint16(tiff[off:off+2]) != 0x0112 {
			continue
		}
		fieldType := bo.Uint16(tiff[off+2 : off+4])
		valCount := bo.Uint32(tiff[off+4 : off+8])
		if fieldType != 3 || valCount != 1 {
			return 1, false
		}
		orient := int(bo.Uint16(tiff[off+8 : off+10]))
		if orient >= 1 && orient <= 8 {
			return orient, true
		}
		return 1, false
	}
	return 1, false
}

// applyExifOrientation transforms decoded pixels according to EXIF Orientation
// values 1..8 so the image is upright before re-encoding without EXIF metadata.
func applyExifOrientation(img image.Image, orientation int) image.Image {
	if orientation <= 1 || orientation > 8 {
		return img
	}
	sb := img.Bounds()
	w, h := sb.Dx(), sb.Dy()
	if w <= 0 || h <= 0 {
		return img
	}

	var dst *image.NRGBA
	if orientation >= 5 {
		dst = image.NewNRGBA(image.Rect(0, 0, h, w))
	} else {
		dst = image.NewNRGBA(image.Rect(0, 0, w, h))
	}

	for sy := 0; sy < h; sy++ {
		for sx := 0; sx < w; sx++ {
			c := toNRGBA(img.At(sb.Min.X+sx, sb.Min.Y+sy))
			var dx, dy int
			switch orientation {
			case 2: // Flip horizontal
				dx, dy = w-1-sx, sy
			case 3: // Rotate 180
				dx, dy = w-1-sx, h-1-sy
			case 4: // Flip vertical
				dx, dy = sx, h-1-sy
			case 5: // Transpose
				dx, dy = sy, sx
			case 6: // Rotate 90 CW
				dx, dy = h-1-sy, sx
			case 7: // Transverse
				dx, dy = h-1-sy, w-1-sx
			case 8: // Rotate 270 CW
				dx, dy = sy, w-1-sx
			}
			dst.SetNRGBA(dx, dy, c)
		}
	}
	return dst
}

func processGIF(raw []byte, opts ProcessOptions) (ProcessedImage, error) {
	cfg, err := gif.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}
	if err := validateDimensions(cfg.Width, cfg.Height, opts); err != nil {
		return ProcessedImage{}, err
	}

	decoded, err := gif.DecodeAll(bytes.NewReader(raw))
	if err != nil || len(decoded.Image) == 0 {
		return ProcessedImage{}, fmt.Errorf("%w: failed to decode gif", ErrInvalidImage)
	}

	// Re-encode GIF to strip comment/application metadata and trailing polyglot bytes.
	var origBuf bytes.Buffer
	if err := gif.EncodeAll(&origBuf, decoded); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to re-encode gif: %v", ErrInvalidImage, err)
	}
	origBytes := origBuf.Bytes()

	thumbImg := resizeImage(decoded.Image[0], opts.ThumbMaxDimension)
	var thumbBuf bytes.Buffer
	if err := png.Encode(&thumbBuf, thumbImg); err != nil {
		return ProcessedImage{}, fmt.Errorf("%w: failed to encode gif thumbnail: %v", ErrInvalidImage, err)
	}
	thumbBytes := thumbBuf.Bytes()
	tb := thumbImg.Bounds()

	return ProcessedImage{
		MIMEType:      "image/gif",
		ThumbMIMEType: "image/png",
		Width:         cfg.Width,
		Height:        cfg.Height,
		ThumbWidth:    tb.Dx(),
		ThumbHeight:   tb.Dy(),
		Original:      origBytes,
		Thumb:         thumbBytes,
		ETag:          computeETag(origBytes),
		ThumbETag:     computeETag(thumbBytes),
	}, nil
}

// processWebP strictly validates the RIFF/WEBP container (rejecting trailing
// polyglot bytes and unknown chunks), extracts image dimensions from VP8/VP8L/VP8X,
// and strips EXIF and XMP metadata chunks without requiring external dependencies.
//
// Note: WebP thumbnail pixel downscaling is intentionally deferred pending a
// separate dependency decision to adopt golang.org/x/image/webp (or CGO libwebp).
// Returning Thumb == sanitized with ThumbETag == ETag allows LocalDiskStore to
// skip writing a redundant .thumb file and serve .orig for ?variant=thumb.
func processWebP(raw []byte, opts ProcessOptions) (ProcessedImage, error) {
	if len(raw) < 20 {
		return ProcessedImage{}, fmt.Errorf("%w: truncated webp header", ErrInvalidImage)
	}
	riffSize := int(binary.LittleEndian.Uint32(raw[4:8]))
	if riffSize < 12 || 8+riffSize != len(raw) {
		return ProcessedImage{}, fmt.Errorf("%w: invalid webp container length or trailing data", ErrInvalidImage)
	}

	var (
		width, height int
		foundImage    bool
		chunksOut     bytes.Buffer
	)
	offset := 12
	for offset < len(raw) {
		if offset+8 > len(raw) {
			return ProcessedImage{}, fmt.Errorf("%w: truncated webp chunk header", ErrInvalidImage)
		}
		fourCC := string(raw[offset : offset+4])
		chunkSize := int(binary.LittleEndian.Uint32(raw[offset+4 : offset+8]))
		payloadStart := offset + 8
		payloadEnd := payloadStart + chunkSize
		paddedEnd := payloadEnd + (chunkSize & 1)
		if chunkSize < 0 || payloadEnd > len(raw) || paddedEnd > len(raw) {
			return ProcessedImage{}, fmt.Errorf("%w: truncated webp chunk %q", ErrInvalidImage, fourCC)
		}
		payload := raw[payloadStart:payloadEnd]

		switch fourCC {
		case "VP8 ":
			w, h, err := parseVP8Dimensions(payload)
			if err != nil {
				return ProcessedImage{}, err
			}
			if !foundImage {
				width, height = w, h
				foundImage = true
			}
			writeRIFFChunk(&chunksOut, fourCC, payload)

		case "VP8L":
			w, h, err := parseVP8LDimensions(payload)
			if err != nil {
				return ProcessedImage{}, err
			}
			if !foundImage {
				width, height = w, h
				foundImage = true
			}
			writeRIFFChunk(&chunksOut, fourCC, payload)

		case "VP8X":
			if len(payload) != 10 {
				return ProcessedImage{}, fmt.Errorf("%w: invalid VP8X chunk size", ErrInvalidImage)
			}
			w := 1 + (int(payload[4]) | (int(payload[5]) << 8) | (int(payload[6]) << 16))
			h := 1 + (int(payload[7]) | (int(payload[8]) << 8) | (int(payload[9]) << 16))
			if !foundImage {
				width, height = w, h
				foundImage = true
			}
			// Clear EXIF (bit 3 = 0x08) and XMP (bit 2 = 0x04) metadata flags.
			sanitizedVP8X := make([]byte, len(payload))
			copy(sanitizedVP8X, payload)
			sanitizedVP8X[0] &^= 0x08 | 0x04
			writeRIFFChunk(&chunksOut, fourCC, sanitizedVP8X)

		case "EXIF", "XMP ":
			// Strip metadata chunks.

		case "ALPH", "ANIM", "ANMF", "ICCP":
			writeRIFFChunk(&chunksOut, fourCC, payload)

		default:
			return ProcessedImage{}, fmt.Errorf("%w: disallowed webp chunk %q", ErrUnsupportedMediaType, fourCC)
		}

		offset = paddedEnd
	}

	if !foundImage {
		return ProcessedImage{}, fmt.Errorf("%w: missing webp image bitstream", ErrInvalidImage)
	}
	if err := validateDimensions(width, height, opts); err != nil {
		return ProcessedImage{}, err
	}

	var out bytes.Buffer
	out.Grow(12 + chunksOut.Len())
	out.WriteString("RIFF")
	var sizeBuf [4]byte
	binary.LittleEndian.PutUint32(sizeBuf[:], uint32(4+chunksOut.Len()))
	out.Write(sizeBuf[:])
	out.WriteString("WEBP")
	out.Write(chunksOut.Bytes())

	sanitized := out.Bytes()
	etag := computeETag(sanitized)

	return ProcessedImage{
		MIMEType:      "image/webp",
		ThumbMIMEType: "image/webp",
		Width:         width,
		Height:        height,
		ThumbWidth:    width,
		ThumbHeight:   height,
		Original:      sanitized,
		Thumb:         sanitized,
		ETag:          etag,
		ThumbETag:     etag,
	}, nil
}

func parseVP8Dimensions(payload []byte) (int, int, error) {
	if len(payload) < 10 {
		return 0, 0, fmt.Errorf("%w: truncated VP8 frame header", ErrInvalidImage)
	}
	// Bit 0 must be 0 for a keyframe; bytes 3..5 must be the VP8 sync code 0x9d 0x01 0x2a.
	if payload[0]&1 != 0 || payload[3] != 0x9d || payload[4] != 0x01 || payload[5] != 0x2a {
		return 0, 0, fmt.Errorf("%w: invalid VP8 keyframe header", ErrInvalidImage)
	}
	w := int(binary.LittleEndian.Uint16(payload[6:8]) & 0x3fff)
	h := int(binary.LittleEndian.Uint16(payload[8:10]) & 0x3fff)
	return w, h, nil
}

func parseVP8LDimensions(payload []byte) (int, int, error) {
	if len(payload) < 5 || payload[0] != 0x2f {
		return 0, 0, fmt.Errorf("%w: invalid VP8L header", ErrInvalidImage)
	}
	bits := binary.LittleEndian.Uint32(payload[1:5])
	w := int(bits&0x3fff) + 1
	h := int((bits>>14)&0x3fff) + 1
	return w, h, nil
}

func writeRIFFChunk(dst *bytes.Buffer, fourCC string, payload []byte) {
	dst.WriteString(fourCC)
	var sz [4]byte
	binary.LittleEndian.PutUint32(sz[:], uint32(len(payload)))
	dst.Write(sz[:])
	dst.Write(payload)
	if len(payload)&1 == 1 {
		dst.WriteByte(0)
	}
}

// ThumbnailBounds computes aspect-preserving thumbnail dimensions bounded by maxDim.
// Images already within maxDim are not upscaled.
func ThumbnailBounds(srcW, srcH, maxDim int) (int, int) {
	if srcW <= 0 || srcH <= 0 || maxDim <= 0 {
		return srcW, srcH
	}
	if srcW <= maxDim && srcH <= maxDim {
		return srcW, srcH
	}
	if srcW >= srcH {
		dstW := maxDim
		dstH := max(1, int(math.Round(float64(srcH)*float64(maxDim)/float64(srcW))))
		return dstW, dstH
	}
	dstH := maxDim
	dstW := max(1, int(math.Round(float64(srcW)*float64(maxDim)/float64(srcH))))
	return dstW, dstH
}

// resizeImage downscales src using bilinear interpolation in pure Go stdlib.
// If src already fits within maxDim, it returns a normalized NRGBA copy without upscaling.
func resizeImage(src image.Image, maxDim int) *image.NRGBA {
	sb := src.Bounds()
	srcW, srcH := sb.Dx(), sb.Dy()
	dstW, dstH := ThumbnailBounds(srcW, srcH, maxDim)
	dst := image.NewNRGBA(image.Rect(0, 0, dstW, dstH))

	if dstW == srcW && dstH == srcH {
		for y := 0; y < dstH; y++ {
			for x := 0; x < dstW; x++ {
				dst.Set(x, y, color.NRGBAModel.Convert(src.At(sb.Min.X+x, sb.Min.Y+y)))
			}
		}
		return dst
	}

	xRatio := float64(srcW) / float64(dstW)
	yRatio := float64(srcH) / float64(dstH)

	for y := 0; y < dstH; y++ {
		sy := (float64(y)+0.5)*yRatio - 0.5
		if sy < 0 {
			sy = 0
		}
		y0 := int(math.Floor(sy))
		y1 := min(y0+1, srcH-1)
		wy := sy - float64(y0)

		for x := 0; x < dstW; x++ {
			sx := (float64(x)+0.5)*xRatio - 0.5
			if sx < 0 {
				sx = 0
			}
			x0 := int(math.Floor(sx))
			x1 := min(x0+1, srcW-1)
			wx := sx - float64(x0)

			c00 := toNRGBA(src.At(sb.Min.X+x0, sb.Min.Y+y0))
			c10 := toNRGBA(src.At(sb.Min.X+x1, sb.Min.Y+y0))
			c01 := toNRGBA(src.At(sb.Min.X+x0, sb.Min.Y+y1))
			c11 := toNRGBA(src.At(sb.Min.X+x1, sb.Min.Y+y1))

			dst.SetNRGBA(x, y, bilerp(c00, c10, c01, c11, wx, wy))
		}
	}
	return dst
}

func toNRGBA(c color.Color) color.NRGBA {
	return color.NRGBAModel.Convert(c).(color.NRGBA)
}

func bilerp(c00, c10, c01, c11 color.NRGBA, wx, wy float64) color.NRGBA {
	lerp := func(a, b, c, d uint8) uint8 {
		top := float64(a)*(1-wx) + float64(b)*wx
		bot := float64(c)*(1-wx) + float64(d)*wx
		v := math.Round(top*(1-wy) + bot*wy)
		if v < 0 {
			return 0
		}
		if v > 255 {
			return 255
		}
		return uint8(v)
	}
	return color.NRGBA{
		R: lerp(c00.R, c10.R, c01.R, c11.R),
		G: lerp(c00.G, c10.G, c01.G, c11.G),
		B: lerp(c00.B, c10.B, c01.B, c11.B),
		A: lerp(c00.A, c10.A, c01.A, c11.A),
	}
}

func computeETag(data []byte) string {
	sum := sha256.Sum256(data)
	return `"` + hex.EncodeToString(sum[:16]) + `"`
}

const (
	jpegXMPSignature         = "http://ns.adobe.com/xap/1.0/\x00"
	jpegExtendedXMPSignature = "http://ns.adobe.com/xmp/extension/\x00"
	jpegExifSignature        = "Exif\x00\x00"
	jpegICCSignature         = "ICC_PROFILE\x00"
	jpegMPFSignature         = "MPF\x00"
	jpegISO21496Signature    = "urn:iso:std:iso:ts:21496:-1\x00"
)

var allowedHDRXMPNamespaces = map[string]string{
	"adobe:ns:meta/": "x",
	"http://www.w3.org/1999/02/22-rdf-syntax-ns#":     "rdf",
	"http://ns.adobe.com/hdr-gain-map/1.0/":           "hdrgm",
	"http://ns.apple.com/HDRGainMap/1.0/":             "HDRGainMap",
	"http://ns.google.com/photos/1.0/container/":      "Container",
	"http://ns.google.com/photos/1.0/container/item/": "Item",
}

type jpegSegment struct {
	marker       byte
	start        int // offset of 0xFF marker byte
	payloadStart int // offset right after 2-byte length
	end          int // end offset of segment
	payload      []byte
}

type mpfEntry struct {
	attr   uint32
	size   uint32
	offset uint32
	dep1   uint16
	dep2   uint16
}

type mpfInfo struct {
	byteOrder    binary.ByteOrder
	version      [4]byte
	entries      []mpfEntry
	tiffStart    int // offset of II/MM header within raw JPEG bytes
	segmentIndex int
}

// scanJPEGFrame parses header segments of a single JPEG image starting at start
// and returns its segments before SOS, the offset of the SOS marker, and the
// exclusive end offset immediately after EOI (0xFF 0xD9).
func scanJPEGFrame(raw []byte, start int) (segs []jpegSegment, sosOffset int, eoiEnd int, err error) {
	if start+4 > len(raw) || raw[start] != 0xff || raw[start+1] != 0xd8 {
		return nil, 0, 0, fmt.Errorf("%w: missing JPEG SOI", ErrInvalidImage)
	}
	pos := start + 2
	for pos < len(raw) {
		markerStart := pos
		for pos < len(raw) && raw[pos] == 0xff {
			pos++
		}
		if pos >= len(raw) {
			return nil, 0, 0, fmt.Errorf("%w: truncated JPEG marker", ErrInvalidImage)
		}
		marker := raw[pos]
		pos++
		if marker == 0x00 {
			return nil, 0, 0, fmt.Errorf("%w: unexpected stuffed byte in JPEG header", ErrInvalidImage)
		}
		if marker == 0xd9 {
			return segs, -1, pos, nil
		}
		if (marker >= 0xd0 && marker <= 0xd8) || marker == 0x01 {
			continue
		}
		if marker == 0xda {
			// Start of scan: find EOI across entropy data (and any progressive scans).
			end, ok := findJPEGEOI(raw, markerStart)
			if !ok {
				return nil, 0, 0, fmt.Errorf("%w: missing JPEG EOI", ErrInvalidImage)
			}
			return segs, markerStart, end, nil
		}
		if pos+2 > len(raw) {
			return nil, 0, 0, fmt.Errorf("%w: truncated JPEG segment length", ErrInvalidImage)
		}
		segLen := int(binary.BigEndian.Uint16(raw[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(raw) {
			return nil, 0, 0, fmt.Errorf("%w: invalid JPEG segment length", ErrInvalidImage)
		}
		payloadStart := pos + 2
		segEnd := pos + segLen
		segs = append(segs, jpegSegment{
			marker:       marker,
			start:        markerStart,
			payloadStart: payloadStart,
			end:          segEnd,
			payload:      raw[payloadStart:segEnd],
		})
		pos = segEnd
	}
	return nil, 0, 0, fmt.Errorf("%w: truncated JPEG stream", ErrInvalidImage)
}

func findJPEGEOI(raw []byte, sosStart int) (int, bool) {
	pos := sosStart
	for pos < len(raw) {
		if raw[pos] != 0xff {
			pos++
			continue
		}
		for pos < len(raw) && raw[pos] == 0xff {
			pos++
		}
		if pos >= len(raw) {
			return 0, false
		}
		marker := raw[pos]
		pos++
		switch {
		case marker == 0x00:
			// Byte-stuffed 0xFF within entropy data.
			continue
		case marker >= 0xd0 && marker <= 0xd7:
			// Restart marker (no length field).
			continue
		case marker == 0xd9:
			return pos, true
		case marker == 0xda || marker == 0xc4 || marker == 0xdb || marker == 0xdd ||
			(marker >= 0xc0 && marker <= 0xcf) || (marker >= 0xe0 && marker <= 0xef) || marker == 0xfe:
			if pos+2 > len(raw) {
				return 0, false
			}
			segLen := int(binary.BigEndian.Uint16(raw[pos : pos+2]))
			if segLen < 2 || pos+segLen > len(raw) {
				return 0, false
			}
			pos += segLen
		}
	}
	return 0, false
}

func parseMPFSegment(raw []byte, seg jpegSegment, segIdx int) (mpfInfo, bool) {
	if seg.marker != 0xe2 || len(seg.payload) < 4+8 || !bytes.HasPrefix(seg.payload, []byte(jpegMPFSignature)) {
		return mpfInfo{}, false
	}
	tiff := seg.payload[4:]
	var bo binary.ByteOrder
	switch {
	case tiff[0] == 'I' && tiff[1] == 'I':
		bo = binary.LittleEndian
	case tiff[0] == 'M' && tiff[1] == 'M':
		bo = binary.BigEndian
	default:
		return mpfInfo{}, false
	}
	if bo.Uint16(tiff[2:4]) != 0x002a {
		return mpfInfo{}, false
	}
	ifdOff := uint64(bo.Uint32(tiff[4:8]))
	tiffLen := uint64(len(tiff))
	if ifdOff < 8 || ifdOff+2 > tiffLen {
		return mpfInfo{}, false
	}
	count := uint64(bo.Uint16(tiff[ifdOff : ifdOff+2]))
	entriesStart := ifdOff + 2
	if count > (tiffLen-entriesStart)/12 {
		return mpfInfo{}, false
	}

	info := mpfInfo{
		byteOrder:    bo,
		version:      [4]byte{'0', '1', '0', '0'},
		tiffStart:    seg.payloadStart + 4,
		segmentIndex: segIdx,
	}
	var numImages uint32
	var mpEntryBytes []byte
	for i := uint64(0); i < count; i++ {
		off := entriesStart + i*12
		tag := bo.Uint16(tiff[off : off+2])
		fieldType := bo.Uint16(tiff[off+2 : off+4])
		valCount := bo.Uint32(tiff[off+4 : off+8])
		switch tag {
		case 0xb000: // MPFVersion
			if valCount == 4 {
				copy(info.version[:], tiff[off+8:off+12])
			}
		case 0xb001: // NumberOfImages
			if fieldType == 4 && valCount == 1 {
				numImages = bo.Uint32(tiff[off+8 : off+12])
			}
		case 0xb002: // MPEntry
			total := uint64(valCount)
			if total < 16 || total%16 != 0 {
				return mpfInfo{}, false
			}
			valOff := uint64(bo.Uint32(tiff[off+8 : off+12]))
			if valOff > tiffLen || total > tiffLen-valOff {
				return mpfInfo{}, false
			}
			mpEntryBytes = tiff[valOff : valOff+total]
		}
	}
	if numImages < 2 || len(mpEntryBytes) < int(numImages)*16 {
		return mpfInfo{}, false
	}
	if numImages > 16 {
		return mpfInfo{}, false
	}
	info.entries = make([]mpfEntry, numImages)
	for i := uint32(0); i < numImages; i++ {
		base := int(i) * 16
		info.entries[i] = mpfEntry{
			attr:   bo.Uint32(mpEntryBytes[base : base+4]),
			size:   bo.Uint32(mpEntryBytes[base+4 : base+8]),
			offset: bo.Uint32(mpEntryBytes[base+8 : base+12]),
			dep1:   bo.Uint16(mpEntryBytes[base+12 : base+14]),
			dep2:   bo.Uint16(mpEntryBytes[base+14 : base+16]),
		}
	}
	return info, true
}

func buildMPFSegment(bo binary.ByteOrder, version [4]byte, entries []mpfEntry) []byte {
	// Payload layout:
	//   4B "MPF\x00"
	//   8B TIFF header ("II"/"MM", 0x002a, IFD offset 8)
	//   2B entry count (3)
	//   36B IFD entries (0xB000, 0xB001, 0xB002)
	//   4B next IFD offset (0)
	//   N*16B MPEntry array
	mpEntrySize := len(entries) * 16
	payloadLen := 4 + 8 + 2 + 36 + 4 + mpEntrySize
	segLen := payloadLen + 2
	out := make([]byte, 2+segLen)
	out[0] = 0xff
	out[1] = 0xe2
	binary.BigEndian.PutUint16(out[2:4], uint16(segLen))
	copy(out[4:8], jpegMPFSignature)

	tiff := out[8:]
	if bo == binary.LittleEndian {
		tiff[0], tiff[1] = 'I', 'I'
	} else {
		bo = binary.BigEndian
		tiff[0], tiff[1] = 'M', 'M'
	}
	bo.PutUint16(tiff[2:4], 0x002a)
	bo.PutUint32(tiff[4:8], 8)

	bo.PutUint16(tiff[8:10], 3) // 3 IFD tags
	// Tag 0xB000: MPFVersion (UNDEFINED, count=4, inline)
	bo.PutUint16(tiff[10:12], 0xb000)
	bo.PutUint16(tiff[12:14], 7)
	bo.PutUint32(tiff[14:18], 4)
	copy(tiff[18:22], version[:])
	// Tag 0xB001: NumberOfImages (LONG, count=1, inline)
	bo.PutUint16(tiff[22:24], 0xb001)
	bo.PutUint16(tiff[24:26], 4)
	bo.PutUint32(tiff[26:30], 1)
	bo.PutUint32(tiff[30:34], uint32(len(entries)))
	// Tag 0xB002: MPEntry (UNDEFINED, count=N*16, offset=50)
	bo.PutUint16(tiff[34:36], 0xb002)
	bo.PutUint16(tiff[36:38], 7)
	bo.PutUint32(tiff[38:42], uint32(mpEntrySize))
	bo.PutUint32(tiff[42:46], 50)
	// Next IFD offset = 0
	bo.PutUint32(tiff[46:50], 0)

	for i, e := range entries {
		base := 50 + i*16
		bo.PutUint32(tiff[base:base+4], e.attr)
		bo.PutUint32(tiff[base+4:base+8], e.size)
		bo.PutUint32(tiff[base+8:base+12], e.offset)
		bo.PutUint16(tiff[base+12:base+14], e.dep1)
		bo.PutUint16(tiff[base+14:base+16], e.dep2)
	}
	return out
}

func isValidICCProfileSegment(payload []byte) bool {
	if len(payload) <= len(jpegICCSignature)+2 || !bytes.HasPrefix(payload, []byte(jpegICCSignature)) {
		return false
	}
	seq := payload[len(jpegICCSignature)]
	count := payload[len(jpegICCSignature)+1]
	return seq >= 1 && count >= 1 && seq <= count
}

func isHDRGainMapXMP(xmlBytes []byte) bool {
	return bytes.Contains(xmlBytes, []byte("hdrgm:")) ||
		bytes.Contains(xmlBytes, []byte("http://ns.adobe.com/hdr-gain-map/1.0/")) ||
		bytes.Contains(xmlBytes, []byte("HDRGainMap")) ||
		bytes.Contains(xmlBytes, []byte("http://ns.apple.com/HDRGainMap/1.0/"))
}

func sanitizeHDRGainMapXMP(xmlBytes []byte, newGainMapLen int) ([]byte, bool) {
	if !isHDRGainMapXMP(xmlBytes) {
		return nil, false
	}
	dec := xml.NewDecoder(bytes.NewReader(xmlBytes))
	var (
		out         bytes.Buffer
		skipDepth   int
		hasHDRProp  bool
		elemStack   []string
		inGainMapEl bool
	)

	for {
		tok, err := dec.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, false
		}
		if skipDepth > 0 {
			switch tok.(type) {
			case xml.StartElement:
				skipDepth++
			case xml.EndElement:
				skipDepth--
			}
			continue
		}

		switch t := tok.(type) {
		case xml.StartElement:
			prefix, ok := allowedHDRXMPNamespaces[t.Name.Space]
			if !ok {
				skipDepth = 1
				continue
			}
			qname := prefix + ":" + t.Name.Local
			if prefix == "hdrgm" || prefix == "HDRGainMap" {
				hasHDRProp = true
			}
			if prefix == "Container" && t.Name.Local == "Item" {
				for _, a := range t.Attr {
					if a.Name.Space == "http://ns.google.com/photos/1.0/container/item/" &&
						a.Name.Local == "Semantic" && a.Value == "GainMap" {
						inGainMapEl = true
					}
				}
			}

			out.WriteByte('<')
			out.WriteString(qname)
			for _, a := range t.Attr {
				if a.Name.Space == "xmlns" {
					if nsPrefix, allowed := allowedHDRXMPNamespaces[a.Value]; allowed {
						out.WriteString(" xmlns:")
						out.WriteString(nsPrefix)
						out.WriteString(`="`)
						_ = xml.EscapeText(&out, []byte(a.Value))
						out.WriteByte('"')
					}
					continue
				}
				attrPrefix, allowed := allowedHDRXMPNamespaces[a.Name.Space]
				if !allowed {
					continue
				}
				if attrPrefix == "hdrgm" || attrPrefix == "HDRGainMap" {
					hasHDRProp = true
				}
				val := a.Value
				if inGainMapEl && newGainMapLen > 0 && attrPrefix == "Item" && a.Name.Local == "Length" {
					val = strconv.Itoa(newGainMapLen)
				}
				out.WriteByte(' ')
				out.WriteString(attrPrefix)
				out.WriteByte(':')
				out.WriteString(a.Name.Local)
				out.WriteString(`="`)
				_ = xml.EscapeText(&out, []byte(val))
				out.WriteByte('"')
			}
			out.WriteByte('>')
			elemStack = append(elemStack, qname)
			inGainMapEl = false

		case xml.EndElement:
			prefix, ok := allowedHDRXMPNamespaces[t.Name.Space]
			if !ok || len(elemStack) == 0 {
				continue
			}
			qname := prefix + ":" + t.Name.Local
			last := elemStack[len(elemStack)-1]
			elemStack = elemStack[:len(elemStack)-1]
			if last != qname {
				return nil, false
			}
			out.WriteString("</")
			out.WriteString(qname)
			out.WriteByte('>')

		case xml.CharData:
			if len(elemStack) > 0 {
				_ = xml.EscapeText(&out, t)
			}
		}
	}

	if len(elemStack) != 0 || !hasHDRProp {
		return nil, false
	}
	res := out.Bytes()
	if len(res)+len(jpegXMPSignature)+2 > 65535 {
		return nil, false
	}
	return res, true
}

func writeJPEGSegment(dst *bytes.Buffer, marker byte, payload []byte) bool {
	segLen := len(payload) + 2
	if segLen > 65535 {
		return false
	}
	dst.WriteByte(0xff)
	dst.WriteByte(marker)
	var lb [2]byte
	binary.BigEndian.PutUint16(lb[:], uint16(segLen))
	dst.Write(lb[:])
	dst.Write(payload)
	return true
}

func isSecondaryFrameClean(segs []jpegSegment) bool {
	for _, seg := range segs {
		switch seg.marker {
		case 0xe0, 0xee:
			continue
		case 0xe1:
			if bytes.HasPrefix(seg.payload, []byte(jpegXMPSignature)) {
				if isHDRGainMapXMP(seg.payload[len(jpegXMPSignature):]) {
					// Still verify whether non-HDR tags exist inside this XMP.
					if sanitized, ok := sanitizeHDRGainMapXMP(seg.payload[len(jpegXMPSignature):], 0); ok {
						if bytes.Equal(sanitized, seg.payload[len(jpegXMPSignature):]) {
							continue
						}
					}
				}
			}
			return false
		case 0xe2:
			if isValidICCProfileSegment(seg.payload) || bytes.HasPrefix(seg.payload, []byte(jpegISO21496Signature)) {
				continue
			}
			return false
		case 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xeb, 0xec, 0xed, 0xef, 0xfe:
			return false
		}
	}
	return true
}

func sanitizeSecondaryJPEG(frame []byte) ([]byte, bool, error) {
	segs, sosOff, eoiEnd, err := scanJPEGFrame(frame, 0)
	if err != nil || sosOff < 0 {
		return nil, false, fmt.Errorf("%w: invalid secondary gain-map jpeg", ErrInvalidImage)
	}
	hasHDR := false
	for _, seg := range segs {
		if seg.marker == 0xe1 && bytes.HasPrefix(seg.payload, []byte(jpegXMPSignature)) && isHDRGainMapXMP(seg.payload[len(jpegXMPSignature):]) {
			hasHDR = true
		}
		if seg.marker == 0xe2 && bytes.HasPrefix(seg.payload, []byte(jpegISO21496Signature)) {
			hasHDR = true
		}
	}
	if isSecondaryFrameClean(segs) && eoiEnd == len(frame) {
		return frame, hasHDR, nil
	}
	var out bytes.Buffer
	out.Grow(len(frame))
	out.Write([]byte{0xff, 0xd8})
	for _, seg := range segs {
		switch seg.marker {
		case 0xe0, 0xee:
			writeJPEGSegment(&out, seg.marker, seg.payload)
		case 0xe1:
			if bytes.HasPrefix(seg.payload, []byte(jpegXMPSignature)) {
				if sanitized, ok := sanitizeHDRGainMapXMP(seg.payload[len(jpegXMPSignature):], 0); ok {
					payload := make([]byte, len(jpegXMPSignature)+len(sanitized))
					copy(payload, jpegXMPSignature)
					copy(payload[len(jpegXMPSignature):], sanitized)
					writeJPEGSegment(&out, 0xe1, payload)
				}
			}
		case 0xe2:
			if isValidICCProfileSegment(seg.payload) || bytes.HasPrefix(seg.payload, []byte(jpegISO21496Signature)) {
				writeJPEGSegment(&out, 0xe2, seg.payload)
			}
		case 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xeb, 0xec, 0xed, 0xef, 0xfe:
			// Strip Exif/IPTC/COM/unknown APP segments.
		default:
			// Core JPEG segments (DQT, DHT, SOF, DRI, etc.).
			out.Write(frame[seg.start:seg.end])
		}
	}
	out.Write(frame[sosOff:eoiEnd])
	return out.Bytes(), hasHDR, nil
}

func processHDRGainMapJPEG(raw []byte, opts ProcessOptions) (ProcessedImage, bool, error) {
	segs, sosOff, primaryEOI, err := scanJPEGFrame(raw, 0)
	if err != nil || sosOff < 0 {
		return ProcessedImage{}, false, nil
	}

	var (
		hasMPF     bool
		mpf        mpfInfo
		primaryHDR bool
	)
	for i, seg := range segs {
		switch seg.marker {
		case 0xe1:
			if bytes.HasPrefix(seg.payload, []byte(jpegXMPSignature)) && isHDRGainMapXMP(seg.payload[len(jpegXMPSignature):]) {
				primaryHDR = true
			}
		case 0xe2:
			if bytes.HasPrefix(seg.payload, []byte(jpegISO21496Signature)) {
				primaryHDR = true
			}
			if !hasMPF {
				if parsed, ok := parseMPFSegment(raw, seg, i); ok {
					mpf = parsed
					hasMPF = true
				}
			}
		}
	}
	if !hasMPF {
		return ProcessedImage{}, false, nil
	}

	// Locate and validate secondary frames referenced by MPF.
	secFrames := make([][]byte, 0, len(mpf.entries)-1)
	anySecondaryHDR := false
	for i := 1; i < len(mpf.entries); i++ {
		entry := mpf.entries[i]
		secStart := mpf.tiffStart + int(entry.offset)
		if entry.offset == 0 || secStart < primaryEOI || secStart+4 > len(raw) {
			return ProcessedImage{}, false, nil
		}
		if raw[secStart] != 0xff || raw[secStart+1] != 0xd8 || raw[secStart+2] != 0xff {
			return ProcessedImage{}, false, nil
		}
		var secEnd int
		if entry.size > 0 {
			if int64(secStart)+int64(entry.size) > int64(len(raw)) {
				return ProcessedImage{}, false, fmt.Errorf("%w: truncated secondary gain-map frame", ErrInvalidImage)
			}
			secEnd = secStart + int(entry.size)
		} else {
			_, _, end, serr := scanJPEGFrame(raw, secStart)
			if serr != nil {
				return ProcessedImage{}, false, fmt.Errorf("%w: corrupt secondary gain-map frame", ErrInvalidImage)
			}
			secEnd = end
		}

		// Validate secondary frame dimensions & decodeability (pixel-bomb guard).
		secRaw := raw[secStart:secEnd]
		secCfg, cerr := jpeg.DecodeConfig(bytes.NewReader(secRaw))
		if cerr != nil {
			if primaryHDR {
				return ProcessedImage{}, false, fmt.Errorf("%w: invalid secondary gain-map jpeg: %v", ErrInvalidImage, cerr)
			}
			return ProcessedImage{}, false, nil
		}
		if derr := validateDimensions(secCfg.Width, secCfg.Height, opts); derr != nil {
			return ProcessedImage{}, false, derr
		}
		if _, derr := jpeg.Decode(bytes.NewReader(secRaw)); derr != nil {
			if primaryHDR {
				return ProcessedImage{}, false, fmt.Errorf("%w: corrupt secondary gain-map jpeg: %v", ErrInvalidImage, derr)
			}
			return ProcessedImage{}, false, nil
		}

		sanitizedSec, secHDR, serr := sanitizeSecondaryJPEG(secRaw)
		if serr != nil {
			return ProcessedImage{}, false, serr
		}
		if secHDR {
			anySecondaryHDR = true
		}
		secFrames = append(secFrames, sanitizedSec)
	}

	if !primaryHDR && !anySecondaryHDR {
		return ProcessedImage{}, false, nil
	}

	// Validate primary frame dimensions and decode it once for the SDR thumbnail.
	primaryRaw := raw[:primaryEOI]
	cfg, err := jpeg.DecodeConfig(bytes.NewReader(primaryRaw))
	if err != nil {
		return ProcessedImage{}, false, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}
	if err := validateDimensions(cfg.Width, cfg.Height, opts); err != nil {
		return ProcessedImage{}, false, err
	}
	img, err := jpeg.Decode(bytes.NewReader(primaryRaw))
	if err != nil {
		return ProcessedImage{}, false, fmt.Errorf("%w: %v", ErrInvalidImage, err)
	}

	// Build sanitized primary JPEG header while preserving ICC, ISO 21496-1,
	// sanitized HDR XMP, and a placeholder MPF segment of exact final length.
	newGainMapLen := len(secFrames[0])
	var primaryBuf bytes.Buffer
	primaryBuf.Grow(primaryEOI)
	primaryBuf.Write([]byte{0xff, 0xd8})

	mpfSegStart := -1
	mpfTIFFStart := -1
	placeholderEntries := make([]mpfEntry, len(mpf.entries))
	copy(placeholderEntries, mpf.entries)
	mpfPlaceholder := buildMPFSegment(mpf.byteOrder, mpf.version, placeholderEntries)

	for i, seg := range segs {
		switch seg.marker {
		case 0xe0, 0xee:
			// Preserve JFIF (APP0) and Adobe color transform (APP14).
			writeJPEGSegment(&primaryBuf, seg.marker, seg.payload)
		case 0xe1:
			// Strip Exif\x00\x00 and Extended XMP completely; sanitize HDR gain-map XMP only.
			if bytes.HasPrefix(seg.payload, []byte(jpegXMPSignature)) {
				if sanitized, ok := sanitizeHDRGainMapXMP(seg.payload[len(jpegXMPSignature):], newGainMapLen); ok {
					payload := make([]byte, len(jpegXMPSignature)+len(sanitized))
					copy(payload, jpegXMPSignature)
					copy(payload[len(jpegXMPSignature):], sanitized)
					writeJPEGSegment(&primaryBuf, 0xe1, payload)
				}
			}
		case 0xe2:
			if i == mpf.segmentIndex {
				mpfSegStart = primaryBuf.Len()
				mpfTIFFStart = mpfSegStart + 8
				primaryBuf.Write(mpfPlaceholder)
			} else if isValidICCProfileSegment(seg.payload) || bytes.HasPrefix(seg.payload, []byte(jpegISO21496Signature)) {
				writeJPEGSegment(&primaryBuf, 0xe2, seg.payload)
			}
		case 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xeb, 0xec, 0xed, 0xef, 0xfe:
			// Strip IPTC (APP13), COM (0xFFFE), and unknown APP segments.
		default:
			// Preserve core JPEG segments (DQT, DHT, SOF*, DRI, DAC, etc.).
			primaryBuf.Write(raw[seg.start:seg.end])
		}
	}
	primaryBuf.Write(raw[sosOff:primaryEOI])

	if mpfSegStart < 0 {
		return ProcessedImage{}, false, nil
	}

	newPrimaryBytes := primaryBuf.Bytes()
	newPrimaryLen := len(newPrimaryBytes)

	// Recompute exact MPF offsets relative to mpfTIFFStart.
	recomputed := make([]mpfEntry, len(mpf.entries))
	copy(recomputed, mpf.entries)
	recomputed[0].size = uint32(newPrimaryLen)
	recomputed[0].offset = 0
	curOffset := newPrimaryLen
	for i, sec := range secFrames {
		recomputed[i+1].size = uint32(len(sec))
		recomputed[i+1].offset = uint32(curOffset - mpfTIFFStart)
		curOffset += len(sec)
	}
	rebuiltMPF := buildMPFSegment(mpf.byteOrder, mpf.version, recomputed)
	copy(newPrimaryBytes[mpfSegStart:mpfSegStart+len(rebuiltMPF)], rebuiltMPF)

	var finalBuf bytes.Buffer
	finalBuf.Grow(curOffset)
	finalBuf.Write(newPrimaryBytes)
	for _, sec := range secFrames {
		finalBuf.Write(sec)
	}
	origBytes := finalBuf.Bytes()

	// Generate aspect-preserving SDR thumbnail bounded by opts.ThumbMaxDimension.
	thumbImg := resizeImage(img, opts.ThumbMaxDimension)
	var thumbBuf bytes.Buffer
	if err := jpeg.Encode(&thumbBuf, thumbImg, &jpeg.Options{Quality: DefaultThumbJPEGQuality}); err != nil {
		return ProcessedImage{}, false, fmt.Errorf("%w: failed to encode hdr jpeg thumbnail: %v", ErrInvalidImage, err)
	}
	thumbBytes := thumbBuf.Bytes()
	tb := thumbImg.Bounds()

	return ProcessedImage{
		MIMEType:      "image/jpeg",
		ThumbMIMEType: "image/jpeg",
		Width:         cfg.Width,
		Height:        cfg.Height,
		ThumbWidth:    tb.Dx(),
		ThumbHeight:   tb.Dy(),
		Original:      origBytes,
		Thumb:         thumbBytes,
		ETag:          computeETag(origBytes),
		ThumbETag:     computeETag(thumbBytes),
		IsHDR:         true,
		HDRFormat:     HDRFormatGainMapJPEG,
	}, true, nil
}
