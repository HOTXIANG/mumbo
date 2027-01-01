package message

import (
	"fmt"

	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

// IsReservedReaderIdentity reports whether identity is a reserved service
// participant (the hidden ADR-0009 server mixer) that must never hold read
// cursors or contribute to read receipts / unread counts.
func IsReservedReaderIdentity(identity string) bool {
	return livekit.IsMixerIdentity(identity)
}

func rejectReservedReader(identity string) error {
	if IsReservedReaderIdentity(identity) {
		return fmt.Errorf("%w: identity is reserved and cannot hold read cursors", ErrInvalidInput)
	}
	return nil
}
