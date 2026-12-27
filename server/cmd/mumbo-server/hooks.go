package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/api"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

const banDisconnectTimeout = 5 * time.Second

func newAuditHook(store audit.Store, logger *slog.Logger) api.AuditHook {
	return func(ctx context.Context, entry api.AuditEntry) {
		if store == nil {
			return
		}
		if ctx == nil {
			ctx = context.Background()
		}

		meta := events.CloneMap(entry.Metadata)
		targetType := strings.TrimSpace(entry.TargetType)
		roomName := strings.TrimSpace(entry.RoomName)
		if meta == nil && (targetType != "" || roomName != "") {
			meta = make(map[string]any, 2)
		}
		if targetType != "" {
			meta["target_type"] = entry.TargetType
		}
		if roomName != "" {
			meta["room_name"] = entry.RoomName
		}

		if _, err := store.Append(ctx, audit.Entry{
			Actor:    entry.Actor,
			Role:     entry.ActorRole,
			Action:   entry.Action,
			Target:   entry.TargetID,
			Reason:   entry.Reason,
			Outcome:  "success",
			Metadata: meta,
		}); err != nil && logger != nil {
			logger.Warn("failed to persist audit entry",
				"action", entry.Action,
				"error", events.RedactString(err.Error()),
			)
		}
	}
}

func newPolicyAuditHook(store audit.Store, logger *slog.Logger) api.PolicyAuditHook {
	return func(ctx context.Context, event api.PolicyAuditEvent) {
		if store == nil {
			return
		}
		if ctx == nil {
			ctx = context.Background()
		}

		meta := events.CloneMap(event.Details)
		if _, err := store.Append(ctx, audit.Entry{
			Timestamp: event.Timestamp,
			Actor:     event.Actor,
			Role:      event.ActorRole,
			Action:    event.Action,
			Target:    event.Target,
			Outcome:   "success",
			Metadata:  meta,
		}); err != nil && logger != nil {
			logger.Warn("failed to persist policy audit entry",
				"action", event.Action,
				"error", events.RedactString(err.Error()),
			)
		}
	}
}

func newBanDisconnectHook(rooms livekit.RoomManager, tracker *presence.Tracker, logger *slog.Logger) api.DisconnectHook {
	return func(ctx context.Context, ban policy.Ban) (int, error) {
		if rooms == nil || tracker == nil {
			return 0, nil
		}
		if ctx == nil {
			ctx = context.Background()
		}

		targetIdentity := strings.TrimSpace(ban.Identity)
		if targetIdentity == "" {
			if logger != nil {
				logger.Info("skipping active-session disconnect for IP-only ban; participant client IPs are not tracked",
					"ban_id", ban.ID,
				)
			}
			return 0, nil
		}

		var (
			disconnected int
			errs         []error
		)
		for _, p := range tracker.ListParticipants() {
			if !strings.EqualFold(strings.TrimSpace(p.Identity), targetIdentity) {
				continue
			}
			if err := ctx.Err(); err != nil {
				errs = append(errs, fmt.Errorf("disconnect ban %q aborted: %w", ban.ID, err))
				break
			}

			kickCtx, cancel := context.WithTimeout(ctx, banDisconnectTimeout)
			err := rooms.RemoveParticipant(kickCtx, p.RoomName, p.Identity)
			cancel()
			if err != nil {
				errs = append(errs, fmt.Errorf("remove participant %q from room %q: %w", p.Identity, p.RoomName, err))
				continue
			}
			tracker.RemoveParticipant(p.RoomName, p.Identity)
			disconnected++
		}
		return disconnected, errors.Join(errs...)
	}
}
