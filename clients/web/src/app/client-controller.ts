/**
 * Framework-agnostic browser controller coordinating Mumbo control-plane API,
 * SSE public event stream, LiveKit voice transport, deterministic session
 * controller, chat streams, QoS polling, toasts, and optional MCP debug bridge.
 */

import {
  MumboAPIClient,
  MumboEventStreamClient,
  MumboWebClientMCPBridge,
  MUMBO_REALTIME_TOPICS,
  MUMBO_STREAM_LIMITS,
} from "../index.ts";
import type {
  Channel,
  LiveKitExtendedSnapshot,
  LiveKitRoomFactory,
  LiveKitWebVoiceTransport,
  MediaQoSSnapshot,
  MumboTextMessagePayload,
  PresenceParticipant,
  PublicEvent,
} from "../index.ts";
import {
  DualRoomServerLoopbackEngine,
  INITIAL_LOOPBACK_STATE,
  WebAudioLocalLoopbackEngine,
  clampLoopbackGain,
  getServerLoopbackDisabledReason,
} from "../loopback.ts";
import type { LoopbackMode, LoopbackStateSnapshot } from "../loopback.ts";
import {
  MumboWebSessionController,
  buildMumboInviteUrl,
  parseMumboInviteUrl,
} from "../session.ts";
import type { WebTransmitMode, WebVoiceSessionSnapshot } from "../session.ts";
import {
  CHAT_OPTIMISTIC_TIMEOUT_MS,
  INITIAL_WEB_APP_STATE,
  TOAST_CHAT_DURATION_MS,
  TOAST_SYSTEM_DURATION_MS,
  applyPublicEvent,
  sanitizeIdentity,
  snapVolumeGain,
} from "./state.ts";
import type {
  ChatMessageEntry,
  ThemePreference,
  ToastNotice,
  ToastTone,
  WebAppViewState,
} from "./state.ts";

export interface MumboWebClientControllerOptions {
  transport: LiveKitWebVoiceTransport;
  roomFactory?: LiveKitRoomFactory;
  fetchImpl?: typeof fetch;
  attachMcpBridge?: boolean;
  initialHref?: string;
}

export class MumboWebClientController {
  private readonly transport: LiveKitWebVoiceTransport;
  private readonly session: MumboWebSessionController;
  private readonly fetchImpl: typeof fetch;
  private readonly mcpBridge: MumboWebClientMCPBridge;
  private readonly localLoopback: WebAudioLocalLoopbackEngine;
  private readonly serverLoopback: DualRoomServerLoopbackEngine | null;
  private readonly listeners = new Set<(state: WebAppViewState) => void>();
  private readonly toastTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly pendingChatTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly unregisterStreamHandlers: Array<() => void> = [];

  private api: MumboAPIClient | null = null;
  private eventStream: MumboEventStreamClient | null = null;
  private state: WebAppViewState = { ...INITIAL_WEB_APP_STATE };
  private disposed = false;
  private serverConnectGen = 0;
  private loopbackGen = 0;
  private nextToastId = 1;
  private nextMsgSeq = 1;
  private unsubSession?: () => void;
  private unsubExtended?: () => void;
  private unloadHandler?: () => void;

  constructor(options: MumboWebClientControllerOptions) {
    this.transport = options.transport;
    this.session = new MumboWebSessionController(this.transport);
    this.fetchImpl = options.fetchImpl ?? ((input, init) => globalThis.fetch(input, init));
    this.mcpBridge = new MumboWebClientMCPBridge({ platform: "web" });
    this.localLoopback = new WebAudioLocalLoopbackEngine();
    this.serverLoopback = options.roomFactory
      ? new DualRoomServerLoopbackEngine(options.roomFactory, (telemetry) => {
          if (this.state.loopback.mode === "server") {
            this.patchLoopback({ telemetry });
          }
        })
      : null;
    if (typeof window !== "undefined" && typeof window.addEventListener === "function") {
      this.unloadHandler = () => {
        void this.stopLoopback();
      };
      window.addEventListener("pagehide", this.unloadHandler);
      window.addEventListener("beforeunload", this.unloadHandler);
    }

    if (options.attachMcpBridge) {
      this.mcpBridge.attachGlobalDebugBridge();
    }

    const href = options.initialHref ?? (typeof window !== "undefined" ? window.location.href : "");
    if (href) {
      const invite = parseMumboInviteUrl(href);
      if (invite) {
        this.state = {
          ...this.state,
          serverUrl: invite.server,
          inviteChannelId: invite.channel,
          inviteChannelName: invite.name ?? null,
          selectedChannelId: invite.channel,
        };
      }
    }

    this.unsubSession = this.session.subscribe((snap) => {
      this.handleSessionSnapshot(snap);
    });
    this.unsubExtended = this.transport.subscribeExtended((ext) => {
      this.handleExtendedSnapshot(ext);
    });
  }

  getState(): WebAppViewState {
    return this.state;
  }

  subscribe(listener: (state: WebAppViewState) => void): () => void {
    this.listeners.add(listener);
    listener(this.state);
    return () => {
      this.listeners.delete(listener);
    };
  }

  handleQoSUpdate(snapshot: MediaQoSSnapshot): void {
    this.mcpBridge.setMediaQoS(snapshot);
    this.patch({ qos: snapshot, connectionQuality: snapshot.connection_quality });
  }

  setTheme(theme: ThemePreference): void {
    this.patch({ theme });
  }

  setServerUrl(serverUrl: string): void {
    this.patch({ serverUrl, serverError: null });
  }

  setDisplayName(displayName: string): void {
    this.patch({ displayName, serverError: null });
  }

  setIdentity(identity: string): void {
    this.patch({ identity, serverError: null });
  }

  setChannelQuery(channelQuery: string): void {
    this.patch({ channelQuery });
  }

  toggleChannelCollapsed(channelId: string): void {
    const exists = this.state.collapsedChannelIds.includes(channelId);
    const collapsedChannelIds = exists
      ? this.state.collapsedChannelIds.filter((id) => id !== channelId)
      : [...this.state.collapsedChannelIds, channelId];
    this.patch({ collapsedChannelIds });
  }

  selectChannel(channelId: string): void {
    this.patch({ selectedChannelId: channelId });
    this.syncMcpSelection(channelId);
  }

  dismissToast(id: string): void {
    const timer = this.toastTimers.get(id);
    if (timer) {
      clearTimeout(timer);
      this.toastTimers.delete(id);
    }
    this.patch({ toasts: this.state.toasts.filter((t) => t.id !== id) });
  }

  pushToast(tone: ToastTone, title: string, detail?: string, durationMs?: number): void {
    const id = `toast-${this.nextToastId++}`;
    const timeout = durationMs ?? TOAST_SYSTEM_DURATION_MS;
    const notice: ToastNotice = {
      id,
      tone,
      title,
      detail,
      createdAtMs: Date.now(),
      durationMs: timeout,
    };
    const nextToasts = [...this.state.toasts.slice(-3), notice];
    this.patch({ toasts: nextToasts });
    const timer = setTimeout(() => {
      this.dismissToast(id);
    }, timeout);
    this.toastTimers.set(id, timer);
  }

  async connectToServer(rawServerUrl?: string): Promise<boolean> {
    const serverUrl = (rawServerUrl ?? this.state.serverUrl).trim().replace(/\/+$/, "");
    let parsed: URL;
    try {
      parsed = new URL(serverUrl);
    } catch {
      this.patch({ serverError: "Enter a valid http:// or https:// Mumbo server URL." });
      return false;
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      this.patch({ serverError: "Server URL must use http:// or https://." });
      return false;
    }
    if (parsed.username || parsed.password) {
      this.patch({ serverError: "Server URL must not contain embedded credentials." });
      return false;
    }

    const gen = ++this.serverConnectGen;
    this.stopEventStream();
    this.api = new MumboAPIClient(serverUrl, this.fetchImpl);
    this.patch({
      serverUrl,
      serverConnecting: true,
      serverError: null,
    });

    try {
      const startMs = performance.now();
      await this.api.healthz();
      const serverRttMs = Math.max(0, Math.round(performance.now() - startMs));
      const [serverInfo, channels, participants] = await Promise.all([
        this.api.getServerInfo(),
        this.api.listChannels(),
        this.api.listPresence(),
      ]);
      if (gen !== this.serverConnectGen || this.disposed) return false;

      const selectedChannelId = this.pickInitialChannel(channels);
      this.patch({
        serverConnected: true,
        serverConnecting: false,
        serverInfo,
        serverRttMs,
        channels,
        participants,
        selectedChannelId,
        serverError: null,
      });

      this.syncMcpChannels(channels);
      if (selectedChannelId) {
        this.syncMcpSelection(selectedChannelId);
      }

      this.startEventStream(serverUrl);
      this.pushToast("success", `Connected to ${serverInfo.name}`, `${channels.length} channels`);

      // If opened via invite URL with a target channel, auto-select it cleanly.
      // Cold-start never activates the microphone until the user clicks Join.
      return true;
    } catch (err) {
      if (gen !== this.serverConnectGen || this.disposed) return false;
      const message = err instanceof Error ? err.message : "Failed to reach Mumbo server";
      this.patch({
        serverConnected: false,
        serverConnecting: false,
        serverError: message,
      });
      this.pushToast("error", "Connection failed", message);
      return false;
    }
  }

  async refreshServerData(): Promise<void> {
    if (!this.api || !this.state.serverConnected) return;
    try {
      const startMs = performance.now();
      const [channels, participants] = await Promise.all([
        this.api.listChannels(),
        this.api.listPresence(),
      ]);
      const serverRttMs = Math.max(0, Math.round(performance.now() - startMs));
      this.patch({ channels, participants, serverRttMs });
      this.syncMcpChannels(channels);
    } catch (err) {
      const message = err instanceof Error ? err.message : "Failed to refresh channels";
      this.pushToast("error", "Sync error", message);
    }
  }

  async joinChannel(channelId?: string): Promise<boolean> {
    const targetId = channelId ?? this.state.selectedChannelId ?? this.state.inviteChannelId;
    if (!this.api) {
      this.pushToast("error", "Not connected", "Connect to a Mumbo server first.");
      return false;
    }
    if (!targetId) {
      this.pushToast("error", "No channel selected", "Select a channel to join.");
      return false;
    }
    const displayName = this.state.displayName.trim() || "Web Guest";
    const identity = this.state.identity.trim() || sanitizeIdentity(displayName);
    this.patch({
      selectedChannelId: targetId,
      displayName,
      identity,
    });

    try {
      await this.stopLoopback();
      const join = await this.api.requestJoinToken(targetId, {
        identity,
        display_name: displayName,
      });
      this.clearStreamHandlers();
      await this.session.connect({
        url: join.url,
        token: join.token,
        channel_id: join.channel_id,
        room_name: join.room_name,
        identity: join.identity,
        display_name: join.display_name,
      });
      this.registerChatStreamHandlers(join.channel_id);
      this.patch({
        joinedChannelId: join.channel_id,
        joinedRoomName: join.room_name,
        e2eeEnabled: Boolean(join.e2ee_enabled),
      });
      const channelName = this.resolveChannelName(join.channel_id);
      this.appendSystemMessage(join.channel_id, `Joined ${channelName} as ${join.display_name}`);
      this.pushToast("success", `Joined ${channelName}`);
      return true;
    } catch (err) {
      const message = err instanceof Error ? err.message : "Unable to join channel";
      this.pushToast("error", "Join failed", message);
      return false;
    }
  }

  async leaveChannel(): Promise<void> {
    await this.stopLoopback();
    const prevChannelId = this.state.joinedChannelId;
    this.clearStreamHandlers();
    try {
      await this.session.disconnect();
    } catch {
      // Ignore disconnect errors during teardown.
    }
    this.mcpBridge.setMediaQoS(null);
    this.patch({
      joinedChannelId: null,
      joinedRoomName: null,
      e2eeEnabled: false,
      qos: null,
      connectionQuality: "unknown",
      activeSpeakerIds: [],
      isRecording: false,
    });
    if (prevChannelId) {
      this.appendSystemMessage(prevChannelId, `Left ${this.resolveChannelName(prevChannelId)}`);
    }
    this.pushToast("info", "Left voice channel");
  }

  async disconnectServer(): Promise<void> {
    await this.stopLoopback();
    this.serverConnectGen += 1;
    this.stopEventStream();
    this.clearStreamHandlers();
    if (this.state.connectionState.status !== "disconnected") {
      try {
        await this.session.disconnect();
      } catch {
        // Ignore teardown errors.
      }
    }
    this.api = null;
    this.mcpBridge.setMediaQoS(null);
    this.patch({
      serverConnected: false,
      serverConnecting: false,
      serverInfo: null,
      serverRttMs: null,
      channels: [],
      participants: [],
      joinedChannelId: null,
      joinedRoomName: null,
      qos: null,
      activeSpeakerIds: [],
      isRecording: false,
      e2eeEnabled: false,
      connectionQuality: "unknown",
      eventStreamState: "closed",
    });
  }

  async toggleMuted(): Promise<void> {
    try {
      const next = this.state.isDeafened ? false : !this.state.isMuted;
      if (this.state.isDeafened) {
        this.localLoopback.setMuted(false);
        this.serverLoopback?.setMuted(false);
        await this.session.setDeafened(false);
      }
      await this.session.setMuted(next);
    } catch (err) {
      this.pushToast("error", "Microphone error", err instanceof Error ? err.message : String(err));
    }
  }

  async toggleDeafened(): Promise<void> {
    try {
      const nextDeafened = !this.state.isDeafened;
      this.localLoopback.setMuted(nextDeafened);
      this.serverLoopback?.setMuted(nextDeafened);
      await this.session.setDeafened(nextDeafened);
    } catch (err) {
      this.pushToast("error", "Audio output error", err instanceof Error ? err.message : String(err));
    }
  }

  getServerLoopbackDisabledReason(): string | null {
    return getServerLoopbackDisabledReason(this.state.serverConnected, this.state.serverInfo);
  }

  setLoopbackGain(rawGain: number): void {
    const gain = clampLoopbackGain(rawGain);
    this.localLoopback.setGain(gain);
    this.serverLoopback?.setGain(gain);
    this.patchLoopback({ gain });
  }

  async setLoopbackMode(mode: LoopbackMode): Promise<void> {
    if (mode === "off") {
      await this.stopLoopback();
      return;
    }

    if (mode === "server") {
      const reason = this.getServerLoopbackDisabledReason();
      if (reason) {
        this.patchLoopback({ error: reason });
        this.pushToast("error", "Server loopback unavailable", reason);
        return;
      }
      if (!this.serverLoopback || !this.api) {
        const msg = "Server loopback transport is not configured.";
        this.patchLoopback({ error: msg });
        return;
      }
    }

    const gen = ++this.loopbackGen;
    await this.stopLoopbackInternal(false);
    this.patchLoopback({ error: null });

    // Pause normal room uplink immediately when entering local or server loopback.
    if (this.state.connectionState.status === "connected" && !this.state.isMuted) {
      try {
        await this.session.setMuted(true);
      } catch {
        // Best-effort mute to guarantee zero channel leakage.
      }
    }

    if (mode === "local") {
      try {
        await this.localLoopback.start(this.state.loopback.gain, this.state.isDeafened);
        if (gen !== this.loopbackGen || this.disposed) {
          await this.localLoopback.stop();
          return;
        }
        this.patchLoopback({
          mode: "local",
          uplinkPaused: true,
          activeSessionId: null,
          telemetry: null,
          error: null,
        });
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Failed to start local loopback.";
        this.patchLoopback({
          mode: "off",
          uplinkPaused: false,
          audioLevel: 0,
          error: msg,
        });
        this.pushToast("error", "Loopback error", msg);
      }
      return;
    }

    const api = this.api!;
    const engine = this.serverLoopback!;
    let createdSessionId: string | null = null;
    try {
      const displayName = this.state.displayName.trim() || "Web Guest";
      const identity = this.state.identity.trim() || sanitizeIdentity(displayName);
      const session = await api.createLoopbackSession({
        identity,
        display_name: displayName,
        channel_id: this.state.joinedChannelId ?? this.state.selectedChannelId ?? undefined,
      });
      createdSessionId = session.session_id;

      if (gen !== this.loopbackGen || this.disposed) {
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
        return;
      }

      await engine.start(session, this.state.loopback.gain, this.state.isDeafened);
      if (gen !== this.loopbackGen || this.disposed) {
        await engine.stop();
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
        return;
      }

      this.patchLoopback({
        mode: "server",
        uplinkPaused: true,
        activeSessionId: createdSessionId,
        telemetry: engine.getTelemetry(),
        error: null,
      });
    } catch (err) {
      if (createdSessionId) {
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
      }
      const msg = err instanceof Error ? err.message : "Failed to start server loopback.";
      this.patchLoopback({
        mode: "off",
        uplinkPaused: false,
        audioLevel: 0,
        activeSessionId: null,
        telemetry: null,
        error: msg,
      });
      this.pushToast("error", "Server loopback failed", msg);
    }
  }

  async stopLoopback(): Promise<void> {
    await this.stopLoopbackInternal(true);
  }

  private async stopLoopbackInternal(bumpGen: boolean): Promise<void> {
    if (bumpGen) {
      this.loopbackGen += 1;
    }
    const prevSessionId = this.state.loopback.activeSessionId;
    const api = this.api;

    this.patchLoopback({
      ...INITIAL_LOOPBACK_STATE,
      gain: this.state.loopback.gain,
    });

    await this.localLoopback.stop();
    const engineSessionId = this.serverLoopback ? await this.serverLoopback.stop() : null;
    const sessionToDelete = engineSessionId ?? prevSessionId;
    if (sessionToDelete && api) {
      await api.deleteLoopbackSession(sessionToDelete).catch(() => undefined);
    }
  }

  private patchLoopback(partial: Partial<LoopbackStateSnapshot>): void {
    this.patch({
      loopback: {
        ...this.state.loopback,
        ...partial,
      },
    });
  }

  async setTransmitMode(mode: WebTransmitMode): Promise<void> {
    try {
      await this.session.setTransmitMode(mode);
      this.pushToast("info", mode === "ptt" ? "Push-to-Talk enabled" : "Voice Activity enabled");
    } catch (err) {
      this.pushToast("error", "Transmit mode error", err instanceof Error ? err.message : String(err));
    }
  }

  async setPttPressed(pressed: boolean): Promise<void> {
    if (this.state.transmitMode !== "ptt") return;
    if (this.state.isPttPressed === pressed) return;
    try {
      await this.session.setPttPressed(pressed);
    } catch (err) {
      this.pushToast("error", "PTT error", err instanceof Error ? err.message : String(err));
    }
  }

  setParticipantAudio(participantId: string, partial: { gain?: number; muted?: boolean }): void {
    const prev = this.state.participantAudio[participantId] ?? { gain: 1, muted: false };
    const next = {
      gain: partial.gain !== undefined ? snapVolumeGain(partial.gain) : prev.gain,
      muted: partial.muted !== undefined ? partial.muted : prev.muted,
    };
    this.transport.setParticipantAudioMix(participantId, {
      gain: next.gain,
      muted: next.muted,
    });
    this.patch({
      participantAudio: {
        ...this.state.participantAudio,
        [participantId]: next,
      },
    });
  }

  resetParticipantAudio(participantId: string): void {
    this.setParticipantAudio(participantId, { gain: 1, muted: false });
  }

  async sendChatMessage(rawBody: string, retryMessageId?: string): Promise<void> {
    const body = rawBody.trim();
    const channelId = this.state.joinedChannelId ?? this.state.selectedChannelId;
    if (!body || !channelId) return;

    if (this.state.connectionState.status !== "connected" || this.state.joinedChannelId !== channelId) {
      this.pushToast("error", "Join channel to chat", "Room chat streams require an active voice session.");
      return;
    }

    const msgId = retryMessageId ?? `msg-${Date.now()}-${this.nextMsgSeq++}`;
    const sentAtIso = new Date().toISOString();
    const senderId = this.state.identity || "local-user";
    const senderName = this.state.displayName || senderId;

    const entry: ChatMessageEntry = {
      id: msgId,
      channelId,
      kind: "chat",
      senderId,
      senderName,
      body,
      sentAtIso,
      status: "pending",
    };
    this.upsertMessage(channelId, entry);

    const timeoutHandle = setTimeout(() => {
      this.pendingChatTimers.delete(msgId);
      this.updateMessageStatus(channelId, msgId, "failed", "Not sent (timed out)");
    }, CHAT_OPTIMISTIC_TIMEOUT_MS);
    this.pendingChatTimers.set(msgId, timeoutHandle);

    const payload: MumboTextMessagePayload = {
      version: MUMBO_STREAM_LIMITS.payloadVersion,
      id: msgId,
      topic: MUMBO_REALTIME_TOPICS.textChat,
      sender_id: senderId,
      sender_name: senderName,
      channel_id: channelId,
      body,
      operation: "create",
      generated: false,
      sent_at: sentAtIso,
    };

    try {
      await this.transport.sendChatMessage(payload);
      this.clearPendingChatTimer(msgId);
      this.updateMessageStatus(channelId, msgId, "sent");
    } catch (err) {
      this.clearPendingChatTimer(msgId);
      const message = err instanceof Error ? err.message : "Not sent";
      this.updateMessageStatus(channelId, msgId, "failed", message);
    }
  }

  buildCurrentInviteUrl(): string | null {
    const channelId = this.state.selectedChannelId ?? this.state.joinedChannelId;
    if (!this.state.serverUrl || !channelId) return null;
    try {
      const origin = typeof window !== "undefined" ? `${window.location.origin}${window.location.pathname}` : "http://127.0.0.1:5173/";
      return buildMumboInviteUrl(origin, {
        server: this.state.serverUrl,
        channel: channelId,
        name: this.resolveChannelName(channelId),
      });
    } catch {
      return null;
    }
  }

  dispose(): void {
    this.disposed = true;
    if (
      this.unloadHandler &&
      typeof window !== "undefined" &&
      typeof window.removeEventListener === "function"
    ) {
      window.removeEventListener("pagehide", this.unloadHandler);
      window.removeEventListener("beforeunload", this.unloadHandler);
      this.unloadHandler = undefined;
    }
    void this.stopLoopback();
    this.stopEventStream();
    this.clearStreamHandlers();
    this.unsubSession?.();
    this.unsubExtended?.();
    this.session.dispose();
    for (const timer of this.toastTimers.values()) clearTimeout(timer);
    this.toastTimers.clear();
    for (const timer of this.pendingChatTimers.values()) clearTimeout(timer);
    this.pendingChatTimers.clear();
    this.listeners.clear();
  }

  private pickInitialChannel(channels: readonly Channel[]): string | null {
    if (channels.length === 0) return null;
    if (
      this.state.inviteChannelId &&
      channels.some((c) => c.id === this.state.inviteChannelId)
    ) {
      return this.state.inviteChannelId;
    }
    if (
      this.state.selectedChannelId &&
      channels.some((c) => c.id === this.state.selectedChannelId)
    ) {
      return this.state.selectedChannelId;
    }
    const rootId = this.state.serverInfo?.root_channel_id;
    if (rootId && channels.some((c) => c.id === rootId)) return rootId;
    return channels[0].id;
  }

  private resolveChannelName(channelId: string): string {
    const match = this.state.channels.find((c) => c.id === channelId);
    return match?.name ?? channelId;
  }

  private startEventStream(serverUrl: string): void {
    this.stopEventStream();
    try {
      const stream = new MumboEventStreamClient({
        baseUrl: serverUrl,
        onEvent: (event) => this.handlePublicEvent(event),
        onLag: () => {
          void this.refreshServerData();
        },
        onStateChange: (eventStreamState) => {
          this.patch({ eventStreamState });
        },
      });
      this.eventStream = stream;
      stream.start();
    } catch {
      this.patch({ eventStreamState: "closed" });
    }
  }

  private stopEventStream(): void {
    if (this.eventStream) {
      this.eventStream.stop();
      this.eventStream = null;
    }
  }

  private handlePublicEvent(event: PublicEvent): void {
    const next = applyPublicEvent(this.state.channels, this.state.participants, event);
    const activeChannelStillExists =
      this.state.selectedChannelId === null ||
      next.channels.some((c) => c.id === this.state.selectedChannelId);
    this.patch({
      channels: next.channels,
      participants: next.participants,
      selectedChannelId: activeChannelStillExists
        ? this.state.selectedChannelId
        : (next.channels[0]?.id ?? null),
    });
    if (
      event.type === "channel_created" ||
      event.type === "channel_updated" ||
      event.type === "channel_deleted"
    ) {
      this.syncMcpChannels(next.channels);
    }
  }

  private handleSessionSnapshot(snap: WebVoiceSessionSnapshot): void {
    this.patch({
      connectionState: snap.connection_state,
      isMuted: snap.is_muted,
      isDeafened: snap.is_deafened,
      transmitMode: snap.transmit_mode,
      isPttPressed: snap.is_ptt_pressed,
      joinedChannelId: snap.connection_state.status === "disconnected" ? null : (snap.channel_id ?? this.state.joinedChannelId),
      joinedRoomName: snap.connection_state.status === "disconnected" ? null : (snap.room_name ?? this.state.joinedRoomName),
    });
  }

  private handleExtendedSnapshot(ext: LiveKitExtendedSnapshot): void {
    this.patch({
      isRecording: ext.is_recording,
      activeSpeakerIds: ext.active_speaker_identities,
      connectionQuality: ext.connection_quality,
      e2eeEnabled: ext.e2ee_enabled,
    });
    if (ext.duplicate_identity_kicked) {
      this.pushToast("error", "Disconnected", "Another session joined with your identity.");
    }
  }

  private registerChatStreamHandlers(channelId: string): void {
    this.clearStreamHandlers();
    const handleIncoming = async (
      reader: { readAll(): Promise<string>; info?: { id?: string } },
      participantInfo: { identity: string },
    ): Promise<void> => {
      try {
        const raw = await reader.readAll();
        if (!raw) return;
        let body = raw;
        let id = reader.info?.id || `rx-${Date.now()}-${this.nextMsgSeq++}`;
        let sentAtIso = new Date().toISOString();
        try {
          const parsed = JSON.parse(raw) as Partial<MumboTextMessagePayload>;
          if (typeof parsed.body === "string") {
            body = parsed.body;
          }
          if (typeof parsed.id === "string" && parsed.id.length > 0) {
            id = parsed.id;
          }
          if (typeof parsed.sent_at === "string" && parsed.sent_at.length > 0) {
            sentAtIso = parsed.sent_at;
          }
        } catch {
          // Treat plain text payloads cleanly.
        }
        // Always attribute sender using SFU-verified participantInfo.identity.
        const verifiedSenderId = participantInfo.identity || "unknown";
        const participant = this.findParticipant(verifiedSenderId);
        const senderName = participant?.display_name || verifiedSenderId;
        this.clearPendingChatTimer(id);
        this.upsertMessage(channelId, {
          id,
          channelId,
          kind: "chat",
          senderId: verifiedSenderId,
          senderName,
          body,
          sentAtIso,
          status: "sent",
        });
        if (verifiedSenderId !== this.state.identity && this.state.selectedChannelId !== channelId) {
          this.pushToast("info", senderName, body, TOAST_CHAT_DURATION_MS);
        }
      } catch {
        // Ignore malformed incoming stream frames.
      }
    };

    try {
      this.unregisterStreamHandlers.push(
        this.transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.textChat, handleIncoming),
      );
    } catch {
      // Room may not support text streams in minimal test doubles.
    }
    try {
      this.unregisterStreamHandlers.push(
        this.transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.legacyChat, handleIncoming),
      );
    } catch {
      // Ignore unsupported legacy registration.
    }
  }

  private clearStreamHandlers(): void {
    while (this.unregisterStreamHandlers.length > 0) {
      const fn = this.unregisterStreamHandlers.pop();
      try {
        fn?.();
      } catch {
        // Ignore cleanup errors.
      }
    }
  }

  private findParticipant(identity: string): PresenceParticipant | undefined {
    return this.state.participants.find((p) => p.identity === identity);
  }

  private appendSystemMessage(channelId: string, body: string): void {
    const entry: ChatMessageEntry = {
      id: `sys-${Date.now()}-${this.nextMsgSeq++}`,
      channelId,
      kind: "system",
      senderId: "system",
      senderName: "System",
      body,
      sentAtIso: new Date().toISOString(),
      status: "sent",
    };
    this.upsertMessage(channelId, entry);
  }

  private upsertMessage(channelId: string, entry: ChatMessageEntry): void {
    const existing = this.state.messagesByChannel[channelId] ?? [];
    const idx = existing.findIndex((m) => m.id === entry.id);
    const nextList =
      idx >= 0
        ? existing.map((m, i) => (i === idx ? entry : m))
        : [...existing.slice(-249), entry];
    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [channelId]: nextList,
      },
    });
  }

  private updateMessageStatus(
    channelId: string,
    msgId: string,
    status: ChatMessageEntry["status"],
    errorMessage?: string,
  ): void {
    const existing = this.state.messagesByChannel[channelId];
    if (!existing) return;
    const nextList = existing.map((m) =>
      m.id === msgId ? { ...m, status, errorMessage } : m,
    );
    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [channelId]: nextList,
      },
    });
  }

  private clearPendingChatTimer(msgId: string): void {
    const timer = this.pendingChatTimers.get(msgId);
    if (timer) {
      clearTimeout(timer);
      this.pendingChatTimers.delete(msgId);
    }
  }

  private syncMcpChannels(channels: readonly Channel[]): void {
    try {
      this.mcpBridge.handleRequest({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: {
          name: "client_sync_channels",
          arguments: { channels },
        },
      });
    } catch {
      // Non-fatal debug bridge sync error.
    }
  }

  private syncMcpSelection(channelId: string): void {
    try {
      this.mcpBridge.handleRequest({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: {
          name: "client_select_channel",
          arguments: { channel_id: channelId },
        },
      });
    } catch {
      // Non-fatal debug bridge sync error.
    }
  }

  private patch(partial: Partial<WebAppViewState>): void {
    this.state = { ...this.state, ...partial };
    for (const listener of this.listeners) {
      listener(this.state);
    }
  }
}
