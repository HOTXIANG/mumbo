# Native microphone bitrate under weak uplinks

Each native client resolves `audio_profile` and `audio_preset` from the join response before publishing the microphone. A low-bandwidth declaration in either field limits Opus to **12,000 bps**. Narrower custom voice and music limits also apply. Standard voice (128 kbps) and music (256 kbps) recommendations leave room for supported user overrides. Android retains the SDK's 48 kbps target when the room permits it. An older server can omit both fields. No network decision writes a preference.

These are encoder ceilings. RTP headers, encryption, redundancy and other tracks also consume bandwidth. A 12 kbps setting cannot guarantee a 12 kbps total connection.

## Detecting pressure

The existing QoS loop reads the local microphone's outbound RTP counters and follows `remoteId` to the [receiver's RTCP report](https://www.w3.org/TR/webrtc-stats/#dom-rtcremoteinboundrtpstreamstats). Room-wide packet loss, subscribed audio and screen sharing do not drive the decision. A missing measurement, a sender change, a gap over 15 seconds or fewer than 20 newly sent packets breaks a run. Duplicate reports cannot count twice.

For mono speech, compare each RTT with the minimum over the past 60 seconds. A high, steady RTT alone leaves the ceiling unchanged.

| Consecutive fresh reports | Loss fraction | RTT above baseline | Next ceiling |
| --- | --- | --- | --- |
| 2 congested | ≥ 5% | ≥ 60 ms | Half, down to 16 kbps or the lower room/user limit |
| 4 healthy | ≤ 2% | ≤ 30 ms | Grow by 50%, up to the original effective ceiling |

Music, stereo and Hi-Res bypass adaptive cuts. Room limits still apply. The thresholds are Mumbo heuristics for testing and tuning. [WebRTC speech bitrate research](https://doi.org/10.1145/3458751) motivates changing Opus rates. The [SIGCOMM 2025 study of WebRTC deployment](https://pages.mmlab.top/publications/SIGCOMM25-Harnessing.pdf) and [WebRTC's loss-based estimator](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/congestion_controller/goog_cc/loss_based_bwe_v2.cc) motivate checking delay before acting on loss. WebRTC continues to control the live connection.

## When a limit takes effect

The pinned native SDKs expose audio encoding options at publication time. Polling alone never restarts capture, unmutes a participant or changes the current publication. The next eligible publication uses the latest unexpired decision. A 60-second expiry affects the next decision only. A running publication can retain its previous ceiling until replaced.

| Client | When a new microphone ceiling can take effect |
| --- | --- |
| iOS and macOS, LiveKit Swift 2.21 | A fresh publication, including a warm handoff to the same server and identity. Software mute keeps the existing track running. |
| Android, LiveKit 2.32 | A manual unmute outside push-to-talk, if the current microphone is already muted and the limit changed. A new room starts from its own policy. |
| Windows and Linux, LiveKit Rust 0.15 | A fresh publication, a same-server and same-identity warm handoff, or the first authorized transmit after manual unmute when the muted publication needs a different limit. |

Each new sender starts fresh counters. An ordinary push-to-talk press or voice activity transition keeps the publication warm. Rejoining another server drops the previous path's decision. The [Web client](../../clients/web/src/microphone-uplink.ts) can apply a new limit to an existing sender via browser APIs.

## Reproduction

1. Join a low-bandwidth room with a higher user target. Inspect the microphone publish options for 12 kbps. Switch to a custom 48 kbps voice room, then a default room. Check that the saved target survives both switches.
2. For a 128 kbps voice target, start with 40 ms RTT, then provide two fresh reports at 200 ms RTT and 10% loss with 100 new packets per report. Expect 64 kbps at the next eligible boundary. With 10% loss at constant 40 ms, expect no change.
3. Reestablish the baseline after a new publication. Four fresh healthy reports at 40 ms and zero loss should allow 96 kbps. Repeat with only downlink loss, a stale report, a new identity and music mode. None should cause a speech cut.
4. Test with PTT released and while deafened. Check that no polling or handoff opens the microphone. Verify that speech continues through the congestion decision without a publication restart.

Offline traces live in `MicrophoneUplinkPolicyTests.swift`, `MicrophoneUplinkTest.kt`, and `core/crates/mumbo-voice/src/uplink.rs`. Run `cargo test -p mumbo-voice --features livekit --lib` in `core/` on a host with the [native build dependencies](../../clients/linux/README.md#optional-real-livekit-voice-backend---features-livekit-voice) to include the LiveKit stats and publication mapping tests.
