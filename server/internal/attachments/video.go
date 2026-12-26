package attachments

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"math"
	"math/bits"
	"sort"
	"strings"
)

const (
	maxBMFFDepth = 16
)

var (
	allowedMP4Brands = map[string]struct{}{
		"isom": {},
		"iso2": {},
		"avc1": {},
		"mp41": {},
		"mp42": {},
		"M4V ": {},
		"hvc1": {},
		"hevc": {},
	}
	allowedQuickTimeBrands = map[string]struct{}{
		"qt  ": {},
	}
)

type bmffBox struct {
	typ         string
	start       uint64
	end         uint64
	headerSize  uint64
	extendToEOF bool
}

type byteRange struct {
	start uint64
	end   uint64
}

// ProcessLiveVideo validates a plaintext Live Photo companion video (ISO BMFF MP4/MOV),
// enforces maxBytes and maxDurationMS via moov/mvhd, strips privacy location/metadata
// atoms (udta, meta, ©xyz, loci), recomputes ancestor box sizes, and adjusts stco/co64
// chunk offsets so the output remains playable across native players.
func ProcessLiveVideo(raw []byte, maxBytes, maxDurationMS int64) (ProcessedLiveVideo, error) {
	if maxBytes <= 0 {
		maxBytes = DefaultLiveVideoMaxBytes
	}
	if maxDurationMS <= 0 {
		maxDurationMS = MaxLiveVideoDurationMS
	}
	if len(raw) == 0 {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: empty video payload", ErrInvalidVideo)
	}
	if int64(len(raw)) > maxBytes {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: limit is %d bytes", ErrTooLarge, maxBytes)
	}

	// Reject obvious non-BMFF markup/image payloads with ErrUnsupportedMediaType.
	if hasPlaintextMagicSignature(raw) {
		return ProcessedLiveVideo{}, ErrUnsupportedMediaType
	}
	if len(raw) < 16 || !bytes.Equal(raw[4:8], []byte("ftyp")) {
		// Check if trimmed prefix looks like SVG/HTML/XML text.
		trimmed := strings.ToLower(strings.TrimSpace(string(raw[:min(len(raw), 512)])))
		for _, forbidden := range []string{"<svg", "<?xml", "<!doctype", "<html", "<script", "<head", "<body"} {
			if strings.HasPrefix(trimmed, forbidden) {
				return ProcessedLiveVideo{}, ErrUnsupportedMediaType
			}
		}
		return ProcessedLiveVideo{}, ErrUnsupportedMediaType
	}

	topBoxes, err := parseBMFFBoxes(raw, 0, uint64(len(raw)), true)
	if err != nil {
		return ProcessedLiveVideo{}, err
	}
	if len(topBoxes) == 0 || topBoxes[0].typ != "ftyp" {
		return ProcessedLiveVideo{}, ErrUnsupportedMediaType
	}

	mimeType, err := validateFTYPBox(raw, topBoxes[0])
	if err != nil {
		return ProcessedLiveVideo{}, err
	}

	var (
		hasMoov    bool
		hasMdat    bool
		durationMS int64
	)
	for _, b := range topBoxes {
		switch b.typ {
		case "moov":
			if hasMoov {
				return ProcessedLiveVideo{}, fmt.Errorf("%w: duplicate moov box", ErrInvalidVideo)
			}
			hasMoov = true
			dur, err := parseMoovDurationMS(raw, b)
			if err != nil {
				return ProcessedLiveVideo{}, err
			}
			durationMS = dur
		case "mdat":
			hasMdat = true
		}
	}
	if !hasMoov {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: missing moov box", ErrInvalidVideo)
	}
	if !hasMdat {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: missing mdat box", ErrInvalidVideo)
	}
	if durationMS <= 0 {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: video duration must be positive", ErrInvalidVideo)
	}
	if durationMS > maxDurationMS {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: duration %dms exceeds limit %dms", ErrVideoTooLong, durationMS, maxDurationMS)
	}

	// Collect all removed privacy atom intervals first so stco/co64 offsets can be adjusted accurately.
	var removed []byteRange
	for _, b := range topBoxes {
		if shouldStripBMFFBox(b.typ) {
			removed = append(removed, byteRange{start: b.start, end: b.end})
			continue
		}
		if isBMFFContainer(b.typ) {
			if err := collectStrippedBMFFBoxes(raw, b, 1, &removed); err != nil {
				return ProcessedLiveVideo{}, err
			}
		}
	}
	sort.Slice(removed, func(i, j int) bool {
		if removed[i].start != removed[j].start {
			return removed[i].start < removed[j].start
		}
		return removed[i].end < removed[j].end
	})

	// Rebuild top-level boxes with privacy atoms removed, parent sizes updated, and stco/co64 adjusted.
	var out bytes.Buffer
	out.Grow(len(raw))
	for _, b := range topBoxes {
		if shouldStripBMFFBox(b.typ) {
			continue
		}
		if isBMFFContainer(b.typ) {
			rebuilt, err := rebuildBMFFContainer(raw, b, 1, removed, uint64(len(raw)))
			if err != nil {
				return ProcessedLiveVideo{}, err
			}
			out.Write(rebuilt)
		} else {
			out.Write(raw[b.start:b.end])
		}
	}

	sanitized := out.Bytes()
	if len(sanitized) == 0 {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: empty sanitized video output", ErrInvalidVideo)
	}

	// Verify adjusted chunk offsets fit inside the sanitized output when non-zero.
	if err := verifySanitizedChunkOffsets(sanitized, uint64(len(sanitized))); err != nil {
		return ProcessedLiveVideo{}, err
	}

	return ProcessedLiveVideo{
		MIMEType:   mimeType,
		Data:       sanitized,
		SizeBytes:  int64(len(sanitized)),
		ETag:       computeETag(sanitized),
		DurationMS: durationMS,
	}, nil
}

func shouldStripBMFFBox(typ string) bool {
	switch typ {
	case "udta", "meta", "\xa9xyz", "loci":
		return true
	default:
		return false
	}
}

func isBMFFContainer(typ string) bool {
	switch typ {
	case "moov", "trak", "mdia", "minf", "stbl", "edts", "dinf":
		return true
	default:
		return false
	}
}

func parseBMFFBoxes(data []byte, start, end uint64, allowExtendEOF bool) ([]bmffBox, error) {
	if end > uint64(len(data)) || start > end {
		return nil, fmt.Errorf("%w: invalid box container bounds", ErrInvalidVideo)
	}
	var boxes []bmffBox
	pos := start
	for pos < end {
		remaining := end - pos
		if remaining < 8 {
			return nil, fmt.Errorf("%w: truncated box header", ErrInvalidVideo)
		}
		size32 := uint64(binary.BigEndian.Uint32(data[pos : pos+4]))
		typ := string(data[pos+4 : pos+8])
		headerSize := uint64(8)
		var boxSize uint64
		extendToEOF := false

		switch size32 {
		case 1:
			if remaining < 16 {
				return nil, fmt.Errorf("%w: truncated 64-bit box header for %q", ErrInvalidVideo, typ)
			}
			boxSize = binary.BigEndian.Uint64(data[pos+8 : pos+16])
			headerSize = 16
			if boxSize < headerSize {
				return nil, fmt.Errorf("%w: invalid 64-bit box size for %q", ErrInvalidVideo, typ)
			}
		case 0:
			if !allowExtendEOF {
				return nil, fmt.Errorf("%w: open-ended box %q not allowed in container", ErrInvalidVideo, typ)
			}
			boxSize = remaining
			extendToEOF = true
		default:
			boxSize = size32
			if boxSize < headerSize {
				return nil, fmt.Errorf("%w: invalid box size %d for %q", ErrInvalidVideo, boxSize, typ)
			}
		}

		if boxSize > remaining {
			return nil, fmt.Errorf("%w: box %q extends beyond container", ErrInvalidVideo, typ)
		}
		boxes = append(boxes, bmffBox{
			typ:         typ,
			start:       pos,
			end:         pos + boxSize,
			headerSize:  headerSize,
			extendToEOF: extendToEOF,
		})
		pos += boxSize
		if extendToEOF && pos < end {
			return nil, fmt.Errorf("%w: trailing bytes after open-ended box %q", ErrInvalidVideo, typ)
		}
	}
	return boxes, nil
}

func validateFTYPBox(data []byte, box bmffBox) (string, error) {
	payload := data[box.start+box.headerSize : box.end]
	if len(payload) < 8 || (len(payload)-8)%4 != 0 {
		return "", fmt.Errorf("%w: malformed ftyp box", ErrInvalidVideo)
	}
	majorBrand := string(payload[0:4])
	if _, ok := allowedQuickTimeBrands[majorBrand]; ok {
		return "video/quicktime", nil
	}
	if _, ok := allowedMP4Brands[majorBrand]; ok {
		return "video/mp4", nil
	}
	return "", fmt.Errorf("%w: unsupported ftyp brand %q", ErrUnsupportedMediaType, majorBrand)
}

func parseMoovDurationMS(data []byte, moov bmffBox) (int64, error) {
	children, err := parseBMFFBoxes(data, moov.start+moov.headerSize, moov.end, false)
	if err != nil {
		return 0, err
	}
	var mvhd *bmffBox
	for i := range children {
		if children[i].typ == "mvhd" {
			if mvhd != nil {
				return 0, fmt.Errorf("%w: duplicate mvhd box", ErrInvalidVideo)
			}
			mvhd = &children[i]
		}
	}
	if mvhd == nil {
		return 0, fmt.Errorf("%w: missing mvhd box", ErrInvalidVideo)
	}

	payload := data[mvhd.start+mvhd.headerSize : mvhd.end]
	if len(payload) < 4 {
		return 0, fmt.Errorf("%w: truncated mvhd box", ErrInvalidVideo)
	}
	version := payload[0]
	var (
		timescale uint64
		duration  uint64
	)
	switch version {
	case 0:
		if len(payload) < 20 {
			return 0, fmt.Errorf("%w: truncated mvhd v0 box", ErrInvalidVideo)
		}
		timescale = uint64(binary.BigEndian.Uint32(payload[12:16]))
		duration = uint64(binary.BigEndian.Uint32(payload[16:20]))
	case 1:
		if len(payload) < 32 {
			return 0, fmt.Errorf("%w: truncated mvhd v1 box", ErrInvalidVideo)
		}
		timescale = uint64(binary.BigEndian.Uint32(payload[20:24]))
		duration = binary.BigEndian.Uint64(payload[24:32])
	default:
		return 0, fmt.Errorf("%w: unsupported mvhd version %d", ErrInvalidVideo, version)
	}
	if timescale == 0 || duration == 0 {
		return 0, fmt.Errorf("%w: invalid mvhd timescale or duration", ErrInvalidVideo)
	}

	sec := duration / timescale
	rem := duration % timescale
	const maxSec = uint64(math.MaxInt64) / 1000
	if sec > maxSec {
		return 0, fmt.Errorf("%w: video duration overflows limit", ErrVideoTooLong)
	}
	ms := sec * 1000
	hi, lo := bits.Mul64(rem, 1000)
	q, r := bits.Div64(hi, lo, timescale)
	if r > 0 {
		q++
	}
	if q > uint64(math.MaxInt64)-ms {
		return 0, fmt.Errorf("%w: video duration overflows limit", ErrVideoTooLong)
	}
	return int64(ms + q), nil
}

func collectStrippedBMFFBoxes(data []byte, parent bmffBox, depth int, removed *[]byteRange) error {
	if depth > maxBMFFDepth {
		return fmt.Errorf("%w: box nesting exceeds maximum depth", ErrInvalidVideo)
	}
	children, err := parseBMFFBoxes(data, parent.start+parent.headerSize, parent.end, false)
	if err != nil {
		return err
	}
	for _, ch := range children {
		if shouldStripBMFFBox(ch.typ) {
			*removed = append(*removed, byteRange{start: ch.start, end: ch.end})
			continue
		}
		if isBMFFContainer(ch.typ) {
			if err := collectStrippedBMFFBoxes(data, ch, depth+1, removed); err != nil {
				return err
			}
		}
	}
	return nil
}

func rebuildBMFFContainer(data []byte, parent bmffBox, depth int, removed []byteRange, origFileLen uint64) ([]byte, error) {
	if depth > maxBMFFDepth {
		return nil, fmt.Errorf("%w: box nesting exceeds maximum depth", ErrInvalidVideo)
	}
	children, err := parseBMFFBoxes(data, parent.start+parent.headerSize, parent.end, false)
	if err != nil {
		return nil, err
	}
	var body bytes.Buffer
	for _, ch := range children {
		if shouldStripBMFFBox(ch.typ) {
			continue
		}
		switch {
		case isBMFFContainer(ch.typ):
			rebuilt, err := rebuildBMFFContainer(data, ch, depth+1, removed, origFileLen)
			if err != nil {
				return nil, err
			}
			body.Write(rebuilt)
		case ch.typ == "stco":
			rebuilt, err := adjustSTCO(data[ch.start:ch.end], ch.headerSize, removed, origFileLen)
			if err != nil {
				return nil, err
			}
			body.Write(rebuilt)
		case ch.typ == "co64":
			rebuilt, err := adjustCO64(data[ch.start:ch.end], ch.headerSize, removed, origFileLen)
			if err != nil {
				return nil, err
			}
			body.Write(rebuilt)
		default:
			body.Write(data[ch.start:ch.end])
		}
	}
	return encodeBMFFBox(parent.typ, parent.headerSize, parent.extendToEOF, body.Bytes())
}

func encodeBMFFBox(typ string, headerSize uint64, extendToEOF bool, body []byte) ([]byte, error) {
	if len(typ) != 4 {
		return nil, fmt.Errorf("%w: invalid box type length", ErrInvalidVideo)
	}
	totalSize := headerSize + uint64(len(body))
	if extendToEOF {
		out := make([]byte, 8+len(body))
		copy(out[4:8], typ)
		copy(out[8:], body)
		return out, nil
	}
	if headerSize == 16 {
		out := make([]byte, 16+len(body))
		binary.BigEndian.PutUint32(out[0:4], 1)
		copy(out[4:8], typ)
		binary.BigEndian.PutUint64(out[8:16], totalSize)
		copy(out[16:], body)
		return out, nil
	}
	if totalSize > math.MaxUint32 {
		return nil, fmt.Errorf("%w: box %q exceeds 32-bit size", ErrInvalidVideo, typ)
	}
	out := make([]byte, 8+len(body))
	binary.BigEndian.PutUint32(out[0:4], uint32(totalSize))
	copy(out[4:8], typ)
	copy(out[8:], body)
	return out, nil
}

func adjustedChunkOffset(off uint64, removed []byteRange, origFileLen uint64) (uint64, error) {
	if off > origFileLen {
		return 0, fmt.Errorf("%w: chunk offset %d exceeds file length %d", ErrInvalidVideo, off, origFileLen)
	}
	var delta uint64
	for _, r := range removed {
		if r.end <= off {
			delta += r.end - r.start
		} else if off >= r.start && off < r.end {
			return 0, fmt.Errorf("%w: chunk offset %d points inside stripped metadata box", ErrInvalidVideo, off)
		}
	}
	if delta > off {
		return 0, fmt.Errorf("%w: negative adjusted chunk offset", ErrInvalidVideo)
	}
	return off - delta, nil
}

func adjustSTCO(boxData []byte, headerSize uint64, removed []byteRange, origFileLen uint64) ([]byte, error) {
	out := make([]byte, len(boxData))
	copy(out, boxData)
	payload := out[headerSize:]
	if len(payload) < 8 {
		return nil, fmt.Errorf("%w: truncated stco box", ErrInvalidVideo)
	}
	count := uint64(binary.BigEndian.Uint32(payload[4:8]))
	if count > uint64(len(payload)-8)/4 {
		return nil, fmt.Errorf("%w: stco entry count exceeds box size", ErrInvalidVideo)
	}
	for i := uint64(0); i < count; i++ {
		pos := 8 + i*4
		oldOff := uint64(binary.BigEndian.Uint32(payload[pos : pos+4]))
		newOff, err := adjustedChunkOffset(oldOff, removed, origFileLen)
		if err != nil {
			return nil, err
		}
		if newOff > math.MaxUint32 {
			return nil, fmt.Errorf("%w: adjusted stco offset overflows uint32", ErrInvalidVideo)
		}
		binary.BigEndian.PutUint32(payload[pos:pos+4], uint32(newOff))
	}
	return out, nil
}

func adjustCO64(boxData []byte, headerSize uint64, removed []byteRange, origFileLen uint64) ([]byte, error) {
	out := make([]byte, len(boxData))
	copy(out, boxData)
	payload := out[headerSize:]
	if len(payload) < 8 {
		return nil, fmt.Errorf("%w: truncated co64 box", ErrInvalidVideo)
	}
	count := uint64(binary.BigEndian.Uint32(payload[4:8]))
	if count > uint64(len(payload)-8)/8 {
		return nil, fmt.Errorf("%w: co64 entry count exceeds box size", ErrInvalidVideo)
	}
	for i := uint64(0); i < count; i++ {
		pos := 8 + i*8
		oldOff := binary.BigEndian.Uint64(payload[pos : pos+8])
		newOff, err := adjustedChunkOffset(oldOff, removed, origFileLen)
		if err != nil {
			return nil, err
		}
		binary.BigEndian.PutUint64(payload[pos:pos+8], newOff)
	}
	return out, nil
}

func verifySanitizedChunkOffsets(data []byte, totalLen uint64) error {
	topBoxes, err := parseBMFFBoxes(data, 0, totalLen, true)
	if err != nil {
		return err
	}
	for _, b := range topBoxes {
		if b.typ == "moov" {
			if err := verifyContainerChunkOffsets(data, b, 1, totalLen); err != nil {
				return err
			}
		}
	}
	return nil
}

func verifyContainerChunkOffsets(data []byte, parent bmffBox, depth int, totalLen uint64) error {
	if depth > maxBMFFDepth {
		return fmt.Errorf("%w: box nesting exceeds maximum depth", ErrInvalidVideo)
	}
	children, err := parseBMFFBoxes(data, parent.start+parent.headerSize, parent.end, false)
	if err != nil {
		return err
	}
	for _, ch := range children {
		if isBMFFContainer(ch.typ) {
			if err := verifyContainerChunkOffsets(data, ch, depth+1, totalLen); err != nil {
				return err
			}
			continue
		}
		payload := data[ch.start+ch.headerSize : ch.end]
		switch ch.typ {
		case "stco":
			if len(payload) < 8 {
				return fmt.Errorf("%w: truncated stco box", ErrInvalidVideo)
			}
			count := uint64(binary.BigEndian.Uint32(payload[4:8]))
			if count > uint64(len(payload)-8)/4 {
				return fmt.Errorf("%w: stco entry count exceeds box size", ErrInvalidVideo)
			}
			for i := uint64(0); i < count; i++ {
				off := uint64(binary.BigEndian.Uint32(payload[8+i*4 : 12+i*4]))
				if off > totalLen {
					return fmt.Errorf("%w: sanitized stco offset out of bounds", ErrInvalidVideo)
				}
			}
		case "co64":
			if len(payload) < 8 {
				return fmt.Errorf("%w: truncated co64 box", ErrInvalidVideo)
			}
			count := uint64(binary.BigEndian.Uint32(payload[4:8]))
			if count > uint64(len(payload)-8)/8 {
				return fmt.Errorf("%w: co64 entry count exceeds box size", ErrInvalidVideo)
			}
			for i := uint64(0); i < count; i++ {
				off := binary.BigEndian.Uint64(payload[8+i*8 : 16+i*8])
				if off > totalLen {
					return fmt.Errorf("%w: sanitized co64 offset out of bounds", ErrInvalidVideo)
				}
			}
		}
	}
	return nil
}
