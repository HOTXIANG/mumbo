import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { Channel, PresenceParticipant } from "../index.ts";
import { buildChannelTree, flattenChannelTree } from "../index.ts";
import { canMoveParticipant } from "./state.ts";
import { IconClose, IconHash, IconLock, IconSearch } from "./Icons.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";

interface MoveParticipantModalProps {
  participant: PresenceParticipant;
  selfIdentity: string;
  channels: readonly Channel[];
  canModerateParticipants: boolean;
  onSelectTarget: (targetChannelId: string) => void;
  onClose: () => void;
}

export function MoveParticipantModal({
  participant,
  selfIdentity,
  channels,
  canModerateParticipants,
  onSelectTarget,
  onClose,
}: MoveParticipantModalProps) {
  const [query, setQuery] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);
  const listRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    inputRef.current?.focus();
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const rows = useMemo(() => {
    const flat = flattenChannelTree(buildChannelTree([...channels]));
    const needle = query.trim().toLowerCase();
    if (!needle) return flat;
    return flat.filter(
      ({ channel }) =>
        channel.name.toLowerCase().includes(needle) ||
        channel.description.toLowerCase().includes(needle),
    );
  }, [channels, query]);

  const displayName = participant.display_name || participant.identity;
  const { edges: listEdges } = useScrollEdges(listRef, {
    hasContent: rows.length > 0,
    deps: [rows.length, query],
  });

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={`Move ${displayName} to channel`}
      onClick={onClose}
    >
      <div class="glass-modal move-picker-modal" onClick={(e) => e.stopPropagation()}>
        <div class="modal-header">
          <h3>Move {displayName}</h3>
          <button type="button" class="btn-ghost" onClick={onClose} aria-label="Close">
            <IconClose />
          </button>
        </div>

        <div class="move-picker-search-wrap">
          <span class="move-picker-search-icon" aria-hidden="true">
            <IconSearch size={13} />
          </span>
          <input
            ref={inputRef}
            type="search"
            class="move-picker-search"
            placeholder="Filter channels..."
            value={query}
            onInput={(e) => setQuery((e.currentTarget as HTMLInputElement).value)}
            aria-label="Filter destination channels"
          />
        </div>

        <div class="scroll-edge-host move-picker-scroll-host">
          <div ref={listRef} class="move-picker-list" role="listbox" aria-label="Destination channels">
          {rows.length === 0 ? (
            <div class="move-picker-empty">No matching channels.</div>
          ) : (
            rows.map(({ channel, depth }) => {
              const isCurrent = channel.id === participant.channel_id;
              const allowed = canMoveParticipant({
                participantIdentity: participant.identity,
                selfIdentity,
                sourceChannelId: participant.channel_id,
                targetChannelId: channel.id,
                channels,
                canModerateParticipants,
              });
              return (
                <button
                  key={channel.id}
                  type="button"
                  role="option"
                  aria-selected={false}
                  aria-disabled={!allowed}
                  disabled={!allowed}
                  class={`move-picker-row${isCurrent ? " current" : ""}`}
                  style={{ paddingLeft: `${12 + depth * 14}px` }}
                  onClick={() => {
                    if (!allowed) return;
                    onSelectTarget(channel.id);
                  }}
                >
                  <span class={`move-picker-hash${isCurrent ? " current" : allowed ? " allowed" : ""}`}>
                    <IconHash size={12} />
                  </span>
                  <span class="move-picker-row-copy">
                    <span class="move-picker-row-name">{channel.name}</span>
                    {isCurrent && (
                      <span class="move-picker-row-sub">Current channel</span>
                    )}
                    {!isCurrent && !allowed && (
                      <span class="move-picker-row-sub">Move permission required</span>
                    )}
                  </span>
                  {channel.e2ee_enabled && (
                    <span class="move-picker-lock" title="Encrypted channel">
                      <IconLock size={11} />
                    </span>
                  )}
                </button>
              );
            })
          )}
          </div>
          <ScrollEdgeOverlays edges={listEdges} />
        </div>
      </div>
    </div>
  );
}

interface MovePasswordModalProps {
  participantName: string;
  targetChannelName: string;
  errorMessage?: string | null;
  submitting: boolean;
  onSubmit: (password: string) => void;
  onClose: () => void;
}

export function MovePasswordModal({
  participantName,
  targetChannelName,
  errorMessage,
  submitting,
  onSubmit,
  onClose,
}: MovePasswordModalProps) {
  const [password, setPassword] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    inputRef.current?.focus();
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const handleSubmit = (e: Event) => {
    e.preventDefault();
    if (!password || submitting) return;
    const submitted = password;
    setPassword("");
    onSubmit(submitted);
  };

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={`Enter password for ${targetChannelName}`}
      onClick={onClose}
    >
      <form class="glass-modal" onSubmit={handleSubmit} onClick={(e) => e.stopPropagation()}>
        <div class="modal-header">
          <h3>Channel Password Required</h3>
          <button type="button" class="btn-ghost" onClick={onClose} aria-label="Close">
            <IconClose />
          </button>
        </div>

        <p class="move-password-desc">
          Enter the password for <strong>#{targetChannelName}</strong> to move {participantName}.
        </p>

        <div class="field-group">
          <label for="mumbo-move-password">Password</label>
          <input
            ref={inputRef}
            id="mumbo-move-password"
            type="password"
            autocomplete="off"
            value={password}
            onInput={(e) => setPassword((e.currentTarget as HTMLInputElement).value)}
            placeholder="Channel password"
          />
          {errorMessage && (
            <span class="move-password-error" role="alert">
              {errorMessage}
            </span>
          )}
        </div>

        <div style={{ display: "flex", justifyContent: "flex-end", gap: "8px" }}>
          <button type="button" class="btn-glass-pill" onClick={onClose}>
            Cancel
          </button>
          <button type="submit" class="btn-primary" disabled={!password || submitting}>
            {submitting ? "Moving…" : "Move"}
          </button>
        </div>
      </form>
    </div>
  );
}
