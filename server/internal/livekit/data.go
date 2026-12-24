package livekit

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"strings"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

// Standardized realtime transport topics and limits aligned with protocol/openapi.yaml.
const (
	// TopicLegacyChat is kept read-compatible during migration from raw data packets.
	TopicLegacyChat = "mumbo.chat"

	// TopicTextPrefix namespaces LiveKit Text Stream topics (chat, typing, captions).
	TopicTextPrefix  = "mumbo.text."
	TopicTextChat    = "mumbo.text.chat"
	TopicTextTyping  = "mumbo.text.typing"
	TopicTextCaption = "mumbo.text.caption"

	// TopicBytesPrefix namespaces LiveKit Byte Stream topics (attachments, DAW presets).
	TopicBytesPrefix     = "mumbo.bytes."
	TopicBytesAttachment = "mumbo.bytes.attachment"
	TopicBytesPreset     = "mumbo.bytes.preset"

	// TopicTelemetryPrefix namespaces LiveKit Data Track names (low-latency lossy telemetry).
	TopicTelemetryPrefix     = "mumbo.telemetry."
	TopicTelemetryAudioLevel = "mumbo.telemetry.audio_level"
	TopicTelemetrySpatial    = "mumbo.telemetry.spatial"
	TopicTelemetryState      = "mumbo.telemetry.state"

	// TopicRPCPrefix namespaces Participant-to-Participant RPC method names.
	TopicRPCPrefix        = "mumbo.rpc."
	TopicRPCPing          = "mumbo.rpc.ping"
	TopicRPCChannelSync   = "mumbo.rpc.channel_sync"
	TopicRPCPresetRequest = "mumbo.rpc.preset_request"

	// ReservedLiveKitRPCPrefix is reserved for LiveKit SDK internal RPC v2 transport.
	ReservedLiveKitRPCPrefix = "lk.rpc"

	// RealtimePayloadVersion is the current schema version for structured Mumbo payloads.
	RealtimePayloadVersion = 1

	// DataNonceSize is the fixed length in bytes of the anti-replay/dedup nonce sent with SendData.
	DataNonceSize = 16

	// MaxSendDataBytes caps server-originated SendData payloads to 64 KiB.
	MaxSendDataBytes = 65536

	// MaxTopicBytes caps topic names accepted by SendData.
	MaxTopicBytes = 256
)

// ErrInvalidSendDataRequest indicates invalid parameters passed to SendData.
var ErrInvalidSendDataRequest = errors.New("invalid send data request")

// SendData sends a room-scoped data packet via LiveKit RoomService.SendData.
// A fresh 16-byte cryptographic nonce is generated once per call and reused across
// transient retries so the SFU and recipients can deduplicate retried deliveries.
func (m *TwirpRoomManager) SendData(
	ctx context.Context,
	roomName string,
	data []byte,
	kind lkproto.DataPacket_Kind,
	topic string,
	destinationIdentities []string,
) error {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return fmt.Errorf("%w: room name must not be empty", ErrInvalidSendDataRequest)
	}
	if len(data) == 0 {
		return fmt.Errorf("%w: data payload must not be empty", ErrInvalidSendDataRequest)
	}
	if len(data) > MaxSendDataBytes {
		return fmt.Errorf("%w: data payload exceeds max %d bytes", ErrInvalidSendDataRequest, MaxSendDataBytes)
	}
	if kind != lkproto.DataPacket_RELIABLE && kind != lkproto.DataPacket_LOSSY {
		return fmt.Errorf("%w: unsupported data packet kind %v", ErrInvalidSendDataRequest, kind)
	}

	topic = strings.TrimSpace(topic)
	if len(topic) > MaxTopicBytes {
		return fmt.Errorf("%w: topic exceeds max %d bytes", ErrInvalidSendDataRequest, MaxTopicBytes)
	}
	if strings.HasPrefix(topic, ReservedLiveKitRPCPrefix) {
		return fmt.Errorf("%w: topic prefix %q is reserved", ErrInvalidSendDataRequest, ReservedLiveKitRPCPrefix)
	}

	destinations, err := normalizeDestinationIdentities(destinationIdentities)
	if err != nil {
		return err
	}

	var nonce [DataNonceSize]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return fmt.Errorf("generate send data nonce: %w", err)
	}

	var topicPtr *string
	if topic != "" {
		topicPtr = &topic
	}

	// Copy caller slice so retries always transmit an immutable payload.
	payload := append([]byte(nil), data...)

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.SendData(callCtx, &lkproto.SendDataRequest{
			Room:                  roomName,
			Data:                  payload,
			Kind:                  kind,
			Topic:                 topicPtr,
			DestinationIdentities: destinations,
			Nonce:                 nonce[:],
		})
		if isTwirpCode(err, twirp.NotFound) {
			return fmt.Errorf("%w: %w", ErrRoomNotFound, err)
		}
		return err
	})
}

func normalizeDestinationIdentities(identities []string) ([]string, error) {
	if len(identities) == 0 {
		return nil, nil
	}
	seen := make(map[string]struct{}, len(identities))
	out := make([]string, 0, len(identities))
	for _, raw := range identities {
		id := strings.TrimSpace(raw)
		if id == "" {
			return nil, fmt.Errorf("%w: destination identity must not be empty", ErrInvalidSendDataRequest)
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}
