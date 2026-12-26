package attachments

import (
	"bytes"
	"fmt"
	"strings"
)

// ProcessEncryptedBlob validates basic size and defense-in-depth header constraints
// for an opaque client-encrypted attachment without inspecting, decoding, or
// generating thumbnails from the ciphertext.
func ProcessEncryptedBlob(raw []byte, maxBytes int64) (ProcessedImage, error) {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxBytes
	}
	if len(raw) == 0 {
		return ProcessedImage{}, fmt.Errorf("%w: empty payload", ErrInvalidEncryptedBlob)
	}
	if int64(len(raw)) > maxBytes {
		return ProcessedImage{}, fmt.Errorf("%w: limit is %d bytes", ErrTooLarge, maxBytes)
	}
	if hasPlaintextMagicSignature(raw) {
		return ProcessedImage{}, fmt.Errorf("%w: payload matches plaintext image or markup signature", ErrInvalidEncryptedBlob)
	}
	return ProcessedImage{
		MIMEType:      EncryptedMIMEType,
		ThumbMIMEType: "",
		Width:         0,
		Height:        0,
		ThumbWidth:    0,
		ThumbHeight:   0,
		Original:      raw,
		Thumb:         nil,
		ETag:          computeETag(raw),
		ThumbETag:     "",
	}, nil
}

// ProcessEncryptedLiveVideoBlob validates basic size and defense-in-depth header
// constraints for an opaque client-encrypted Live Photo companion video blob without
// inspecting or decoding the ciphertext.
func ProcessEncryptedLiveVideoBlob(raw []byte, maxBytes int64) (ProcessedLiveVideo, error) {
	if maxBytes <= 0 {
		maxBytes = DefaultLiveVideoMaxBytes
	}
	if len(raw) == 0 {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: empty payload", ErrInvalidEncryptedBlob)
	}
	if int64(len(raw)) > maxBytes {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: limit is %d bytes", ErrTooLarge, maxBytes)
	}
	if hasPlaintextMagicSignature(raw) || hasPlaintextBMFFSignature(raw) {
		return ProcessedLiveVideo{}, fmt.Errorf("%w: payload matches plaintext media or markup signature", ErrInvalidEncryptedBlob)
	}
	return ProcessedLiveVideo{
		MIMEType:   EncryptedMIMEType,
		Data:       raw,
		SizeBytes:  int64(len(raw)),
		ETag:       computeETag(raw),
		DurationMS: 0,
	}, nil
}

// hasPlaintextBMFFSignature detects unencrypted ISO BMFF ftyp container headers
// as a defense-in-depth guard against accidental plaintext video uploads marked encrypted=true.
func hasPlaintextBMFFSignature(raw []byte) bool {
	if len(raw) < 12 {
		return false
	}
	return bytes.Equal(raw[4:8], []byte("ftyp"))
}

// hasPlaintextMagicSignature checks only leading magic bytes as a guardrail
// against accidental plaintext image or markup uploads marked encrypted=true.
func hasPlaintextMagicSignature(raw []byte) bool {
	// Binary image magic signatures.
	if bytes.HasPrefix(raw, []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}) {
		return true
	}
	if len(raw) >= 3 && raw[0] == 0xff && raw[1] == 0xd8 && raw[2] == 0xff {
		return true
	}
	if bytes.HasPrefix(raw, []byte("GIF87a")) || bytes.HasPrefix(raw, []byte("GIF89a")) {
		return true
	}
	if bytes.HasPrefix(raw, []byte("RIFF")) && len(raw) >= 12 && bytes.Equal(raw[8:12], []byte("WEBP")) {
		return true
	}

	// Text/markup magic prefixes (after optional UTF-8 BOM and leading whitespace).
	prefix := raw[:min(len(raw), 512)]
	prefix = bytes.TrimPrefix(prefix, []byte{0xef, 0xbb, 0xbf})
	trimmed := strings.ToLower(strings.TrimSpace(string(prefix)))
	for _, forbidden := range []string{"<svg", "<?xml", "<!doctype", "<html"} {
		if strings.HasPrefix(trimmed, forbidden) {
			return true
		}
	}
	return false
}
