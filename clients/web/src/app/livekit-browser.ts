/**
 * Browser LiveKit JS SDK factory binding `livekit-client` into Mumbo's
 * SDK-decoupled `LiveKitWebVoiceTransport`.
 *
 * Kept separate from `src/mcp.ts`, `src/session.ts`, and `src/livekit-transport.ts`
 * so Node unit tests remain strictly zero-dependency.
 */

import { ExternalE2EEKeyProvider, Room, RoomEvent, Track } from "livekit-client";
import type { RoomOptions } from "livekit-client";
import type {
  ExternalE2EEKeyProviderLike,
  LiveKitByteStreamReaderLike,
  LiveKitEventHandler,
  LiveKitParticipantLike,
  LiveKitRoomConnectOptions,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitRoomOptions,
  LiveKitTextStreamReaderLike,
  LiveKitTrackLike,
  LiveKitTrackPublicationLike,
} from "../livekit-transport.ts";

function toLiveKitRoomOptions(options: LiveKitRoomOptions): RoomOptions {
  const mapped: RoomOptions = {
    adaptiveStream: options.adaptiveStream,
    dynacast: options.dynacast,
    singlePeerConnection: options.singlePeerConnection,
    webAudioMix: options.webAudioMix,
  };
  if (options.encryption) {
    mapped.encryption = {
      keyProvider: options.encryption.keyProvider as unknown as ExternalE2EEKeyProvider,
      worker: options.encryption.worker as Worker,
    };
  }
  if (options.audioCaptureDefaults) {
    mapped.audioCaptureDefaults = {
      ...options.audioCaptureDefaults,
      // Pre-VAD capture AGC must stay disabled unconditionally.
      autoGainControl: false,
    };
  }
  if (options.audioPublishDefaults) {
    const pub = options.audioPublishDefaults;
    const mappedPub: NonNullable<RoomOptions["publishDefaults"]> = {};
    if (typeof pub.dtx === "boolean") mappedPub.dtx = pub.dtx;
    if (typeof pub.red === "boolean") mappedPub.red = pub.red;
    if (typeof pub.forceStereo === "boolean") mappedPub.forceStereo = pub.forceStereo;
    if (
      pub.audioPreset &&
      typeof pub.audioPreset === "object" &&
      "maxBitrate" in pub.audioPreset &&
      typeof (pub.audioPreset as { maxBitrate?: unknown }).maxBitrate === "number"
    ) {
      mappedPub.audioPreset = {
        maxBitrate: (pub.audioPreset as { maxBitrate: number }).maxBitrate,
      };
    }
    mapped.publishDefaults = mappedPub;
  }
  return mapped;
}

class BrowserAudioElementHost {
  private readonly container: HTMLElement | null;
  private readonly attached = new Map<string, HTMLMediaElement>();

  constructor() {
    if (typeof document === "undefined") {
      this.container = null;
      return;
    }
    const existing = document.getElementById("mumbo-remote-audio-host");
    if (existing) {
      this.container = existing;
    } else {
      const host = document.createElement("div");
      host.id = "mumbo-remote-audio-host";
      host.setAttribute("aria-hidden", "true");
      host.style.display = "none";
      document.body.appendChild(host);
      this.container = host;
    }
  }

  attach(trackId: string, track: Track): void {
    if (!this.container || track.kind !== Track.Kind.Audio) return;
    this.detach(trackId);
    const el = track.attach();
    el.dataset.mumboTrackId = trackId;
    this.container.appendChild(el);
    this.attached.set(trackId, el);
  }

  detach(trackId: string): void {
    const el = this.attached.get(trackId);
    if (!el) return;
    el.remove();
    this.attached.delete(trackId);
  }

  clear(): void {
    for (const el of this.attached.values()) {
      el.remove();
    }
    this.attached.clear();
  }
}

export function createBrowserLiveKitRoomFactory(): LiveKitRoomFactory {
  const audioHost = new BrowserAudioElementHost();

  return {
    createKeyProvider(options) {
      const provider = new ExternalE2EEKeyProvider({
        ratchetSalt: options?.ratchetSalt,
        ratchetWindowSize: options?.ratchetWindowSize,
        failureTolerance: options?.failureTolerance,
      });
      return provider as unknown as ExternalE2EEKeyProviderLike;
    },

    createE2EEWorker() {
      return new Worker(new URL("livekit-client/e2ee-worker", import.meta.url), {
        type: "module",
      });
    },

    createRoom(options: LiveKitRoomOptions): LiveKitRoomLike {
      const room = new Room(toLiveKitRoomOptions(options));
      const eventMap = new Map<string, RoomEvent>([
        ["connected", RoomEvent.Connected],
        ["reconnecting", RoomEvent.Reconnecting],
        ["reconnected", RoomEvent.Reconnected],
        ["disconnected", RoomEvent.Disconnected],
        ["recordingStatusChanged", RoomEvent.RecordingStatusChanged],
        ["activeSpeakersChanged", RoomEvent.ActiveSpeakersChanged],
        ["connectionQualityChanged", RoomEvent.ConnectionQualityChanged],
        ["participantConnected", RoomEvent.ParticipantConnected],
        ["participantDisconnected", RoomEvent.ParticipantDisconnected],
        ["trackPublished", RoomEvent.TrackPublished],
        ["trackUnpublished", RoomEvent.TrackUnpublished],
        ["trackSubscribed", RoomEvent.TrackSubscribed],
        ["trackUnsubscribed", RoomEvent.TrackUnsubscribed],
        ["localTrackPublished", RoomEvent.LocalTrackPublished],
        ["localTrackUnpublished", RoomEvent.LocalTrackUnpublished],
        ["trackMuted", RoomEvent.TrackMuted],
        ["trackUnmuted", RoomEvent.TrackUnmuted],
      ]);

      let audioAttachGuard:
        | ((
            track: LiveKitTrackLike,
            publication: LiveKitTrackPublicationLike,
            participant: LiveKitParticipantLike,
          ) => boolean)
        | null = null;

      room.on(RoomEvent.TrackSubscribed, (track, publication, participant) => {
        if (track.kind === Track.Kind.Audio) {
          if (
            audioAttachGuard &&
            !audioAttachGuard(
              track as unknown as LiveKitTrackLike,
              publication as unknown as LiveKitTrackPublicationLike,
              participant as unknown as LiveKitParticipantLike,
            )
          ) {
            return;
          }
          const trackId = track.sid ?? publication.trackSid;
          audioHost.attach(trackId, track);
        }
      });
      room.on(RoomEvent.TrackUnsubscribed, (track, publication) => {
        if (publication.isSubscribed) return;
        const trackId = track.sid ?? publication.trackSid;
        if (trackId) audioHost.detach(trackId);
      });
      room.on(RoomEvent.Disconnected, () => {
        audioHost.clear();
      });

      const wrapper: LiveKitRoomLike = {
        get isRecording() {
          return room.isRecording;
        },
        get localParticipant() {
          return room.localParticipant as unknown as LiveKitRoomLike["localParticipant"];
        },
        get remoteParticipants() {
          return room.remoteParticipants as unknown as LiveKitRoomLike["remoteParticipants"];
        },
        async prepareConnection(url: string, token?: string): Promise<void> {
          if (token !== undefined) {
            await room.prepareConnection(url, token);
          } else {
            await room.prepareConnection(url);
          }
        },
        async connect(
          url: string,
          token: string,
          connectOptions?: LiveKitRoomConnectOptions,
        ): Promise<void> {
          // Default to SDK autoSubscribe: true for non-LiveStage rooms (e.g. server loopback
          // subRoom); LiveKitWebVoiceTransport explicitly passes { autoSubscribe: false }.
          await room.connect(url, token, {
            autoSubscribe: connectOptions?.autoSubscribe ?? true,
          });
          // Fire-and-forget so browser autoplay restrictions never block connected state.
          void room.startAudio().catch(() => {
            // Browser autoplay policy may require a subsequent user gesture.
          });
        },
        async disconnect(stopTracks?: boolean): Promise<void> {
          audioHost.clear();
          await room.disconnect(stopTracks);
        },
        async setE2EEEnabled(enabled: boolean): Promise<void> {
          await room.setE2EEEnabled(enabled);
        },
        on(event: string, handler: LiveKitEventHandler): unknown {
          const mapped = eventMap.get(event) ?? (event as RoomEvent);
          return room.on(mapped, handler as (...args: never[]) => void);
        },
        off(event: string, handler: LiveKitEventHandler): unknown {
          const mapped = eventMap.get(event) ?? (event as RoomEvent);
          return room.off(mapped, handler as (...args: never[]) => void);
        },
        setAudioTrackAttachGuard(guard): void {
          audioAttachGuard = guard;
        },
        registerTextStreamHandler(
          topic: string,
          handler: (
            reader: LiveKitTextStreamReaderLike,
            participantInfo: { identity: string },
          ) => void | Promise<void>,
        ): void {
          room.registerTextStreamHandler(topic, (reader, participantInfo) => {
            void handler(
              reader as unknown as LiveKitTextStreamReaderLike,
              participantInfo,
            );
          });
        },
        unregisterTextStreamHandler(topic: string): void {
          room.unregisterTextStreamHandler(topic);
        },
        registerByteStreamHandler(
          topic: string,
          handler: (
            reader: LiveKitByteStreamReaderLike,
            participantInfo: { identity: string },
          ) => void | Promise<void>,
        ): void {
          room.registerByteStreamHandler(topic, (reader, participantInfo) => {
            void handler(
              reader as unknown as LiveKitByteStreamReaderLike,
              participantInfo,
            );
          });
        },
        unregisterByteStreamHandler(topic: string): void {
          room.unregisterByteStreamHandler(topic);
        },
      };

      return wrapper;
    },
  };
}
