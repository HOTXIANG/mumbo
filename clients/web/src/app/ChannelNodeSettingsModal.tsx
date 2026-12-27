import { useEffect, useMemo, useState } from "preact/hooks";
import type { Channel, MediaNodeCapability, MediaNodeSummary } from "../index.ts";
import { formatMediaNodeHealthLabel, formatMediaNodeOptionLabel } from "./state.ts";
import { IconAlert, IconBranch, IconClose, IconRefresh } from "./Icons.tsx";

interface ChannelNodeSettingsModalProps {
  channel: Channel;
  mediaNodes: readonly MediaNodeSummary[];
  loading: boolean;
  error: string | null;
  onRefresh: () => void;
  onSave: (voiceNodeId: string, streamNodeId: string) => Promise<{ ok: boolean; error?: string }>;
  onClose: () => void;
}

function healthDotClass(status: MediaNodeSummary["health_status"]): string {
  switch (status) {
    case "healthy":
      return "healthy";
    case "degraded":
      return "degraded";
    case "unhealthy":
      return "unhealthy";
    default:
      return "unknown";
  }
}

function filterNodeCandidates(
  nodes: readonly MediaNodeSummary[],
  capability: MediaNodeCapability,
  currentlyBoundId: string,
): MediaNodeSummary[] {
  return nodes.filter(
    (node) =>
      node.id === currentlyBoundId ||
      (node.enabled && node.capabilities.includes(capability)),
  );
}

export function ChannelNodeSettingsModal({
  channel,
  mediaNodes,
  loading,
  error,
  onRefresh,
  onSave,
  onClose,
}: ChannelNodeSettingsModalProps) {
  const initialVoiceId = channel.voice_node_id?.trim() ?? "";
  const initialStreamId = channel.stream_node_id?.trim() ?? "";

  const [voiceNodeId, setVoiceNodeId] = useState(initialVoiceId);
  const [streamNodeId, setStreamNodeId] = useState(initialStreamId);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);

  useEffect(() => {
    setVoiceNodeId(initialVoiceId);
    setStreamNodeId(initialStreamId);
    setSaveError(null);
  }, [channel.id, initialVoiceId, initialStreamId]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const voiceCandidates = useMemo(
    () => filterNodeCandidates(mediaNodes, "voice", initialVoiceId),
    [mediaNodes, initialVoiceId],
  );
  const streamCandidates = useMemo(
    () => filterNodeCandidates(mediaNodes, "stream", initialStreamId),
    [mediaNodes, initialStreamId],
  );

  const selectedVoiceNode = useMemo(
    () => voiceCandidates.find((n) => n.id === voiceNodeId) ?? null,
    [voiceCandidates, voiceNodeId],
  );
  const selectedStreamNode = useMemo(
    () => streamCandidates.find((n) => n.id === streamNodeId) ?? null,
    [streamCandidates, streamNodeId],
  );

  const isSplitActive =
    streamNodeId.trim().length > 0 && streamNodeId.trim() !== voiceNodeId.trim();
  const isDirty = voiceNodeId !== initialVoiceId || streamNodeId !== initialStreamId;
  const activeError = saveError ?? error;

  const handleSave = async () => {
    if (!isDirty || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      const res = await onSave(voiceNodeId, streamNodeId);
      if (res.ok) {
        onClose();
      } else {
        setSaveError(res.error ?? "Failed to update channel media nodes.");
      }
    } finally {
      setSaving(false);
    }
  };

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={`Media nodes for ${channel.name}`}
      onClick={onClose}
    >
      <div class="glass-modal channel-nodes-modal" onClick={(e) => e.stopPropagation()}>
        <div class="modal-header">
          <div class="channel-nodes-title-group">
            <h3>Media Nodes</h3>
            <span class="channel-nodes-subtitle">#{channel.name}</span>
          </div>
          <div class="channel-nodes-header-actions">
            <button
              type="button"
              class="btn-ghost"
              onClick={onRefresh}
              disabled={loading || saving}
              aria-label="Refresh media nodes"
              title="Refresh media nodes"
            >
              <IconRefresh size={14} />
            </button>
            <button
              type="button"
              class="btn-ghost"
              onClick={onClose}
              aria-label="Close"
            >
              <IconClose />
            </button>
          </div>
        </div>

        <div class="channel-nodes-group">
          <label class="channel-nodes-row" for="mumbo-channel-voice-node">
            <span class="channel-nodes-label">Voice Node</span>
            <span class="channel-nodes-control">
              {selectedVoiceNode && (
                <span
                  class={`channel-node-health-dot ${healthDotClass(selectedVoiceNode.health_status)}`}
                  title={formatMediaNodeHealthLabel(selectedVoiceNode.health_status)}
                  aria-hidden="true"
                />
              )}
              <select
                id="mumbo-channel-voice-node"
                class="channel-nodes-select"
                value={voiceNodeId}
                disabled={saving}
                onChange={(e) => {
                  setVoiceNodeId((e.currentTarget as HTMLSelectElement).value);
                  setSaveError(null);
                }}
              >
                <option value="">Default Node</option>
                {voiceCandidates.map((node) => (
                  <option key={node.id} value={node.id}>
                    {formatMediaNodeOptionLabel(node)}
                    {!node.enabled ? " (Disabled)" : ""}
                    {` · ${formatMediaNodeHealthLabel(node.health_status)}`}
                  </option>
                ))}
              </select>
            </span>
          </label>

          <div class="channel-nodes-divider" aria-hidden="true" />

          <label class="channel-nodes-row" for="mumbo-channel-stream-node">
            <span class="channel-nodes-label">Live-Stream Node</span>
            <span class="channel-nodes-control">
              {selectedStreamNode && (
                <span
                  class={`channel-node-health-dot ${healthDotClass(selectedStreamNode.health_status)}`}
                  title={formatMediaNodeHealthLabel(selectedStreamNode.health_status)}
                  aria-hidden="true"
                />
              )}
              <select
                id="mumbo-channel-stream-node"
                class="channel-nodes-select"
                value={streamNodeId}
                disabled={saving}
                onChange={(e) => {
                  setStreamNodeId((e.currentTarget as HTMLSelectElement).value);
                  setSaveError(null);
                }}
              >
                <option value="">Follow Voice Node (Default)</option>
                {streamCandidates.map((node) => (
                  <option key={node.id} value={node.id}>
                    {formatMediaNodeOptionLabel(node)}
                    {!node.enabled ? " (Disabled)" : ""}
                    {` · ${formatMediaNodeHealthLabel(node.health_status)}`}
                  </option>
                ))}
              </select>
            </span>
          </label>

          {isSplitActive && (
            <>
              <div class="channel-nodes-divider" aria-hidden="true" />
              <div class="channel-nodes-callout" role="status">
                <IconBranch size={13} className="channel-nodes-callout-icon" />
                <span>
                  Split routing active: screen share and WHIP run in an isolated Live-Stream room.
                </span>
              </div>
            </>
          )}
        </div>

        <p class="channel-nodes-footer">
          Leave set to Default Node for standard single-node routing. Assign a separate Live-Stream node to offload video and WHIP traffic.
        </p>

        {activeError && (
          <div class="channel-nodes-error" role="alert">
            <IconAlert size={13} />
            <span>{activeError}</span>
          </div>
        )}

        <div class="channel-nodes-actions">
          <button type="button" class="btn-secondary" onClick={onClose} disabled={saving}>
            Cancel
          </button>
          <button
            type="button"
            class="btn-primary"
            onClick={() => void handleSave()}
            disabled={!isDirty || saving}
          >
            {saving ? "Saving…" : "Save"}
          </button>
        </div>
      </div>
    </div>
  );
}
