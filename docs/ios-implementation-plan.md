# iOS playback and publishing implementation plan

This plan supersedes the sequencing in [the initial investigation](ios-refactor.md). The baseline is `4f4a706`. Changes stay in Swift and use the published Moq wrapper.

## Decisions

- Keep `Player` on the main actor and `Session` on its own actor. Each player owns a serial playback queue. Audio conversion, video admission and video scheduling share that queue. Transport reads suspend outside it. The audio device pulls PCM independently. Avoid a task per frame or a generic bus for playback commands.
- Use synchronous, replayable decisions for track lifetimes, video scheduling, audio readiness and recovery. Each wait needs an external wakeup, a deadline on a running clock, or a terminal transition.
- Audio leads through a temporary underrun. On terminal audio loss keep viable video subscribed, switch the timebase to video control and report the track outcome once. End playback after the final track ends. A later play can subscribe again.
- Keep `stopAll()` reusable. Add terminal `close()` and reject later playback commands. Preserve raw track delivery, public media stream defaults, the display layer, and non-replayed bounded diagnostics.

## Work packages and acceptance checks

| Work | Scope | Acceptance |
|---|---|---|
| Safety | PCM storage, audio switches, decoder and target validation | Small targets, oversized packets, wrapped resizes, channel changes and non-20 ms Opus are safe. Compare PCM content and exercise unsafe copies under Address Sanitizer. |
| Sender timing | Shared encoder packet cursor and converter reset | Continuous input split at different boundaries produces consistent packet timestamps. Changing format resumes output. Verify the keyframe time bound and restart capture. |
| Playback recovery | Video timeline, drain decisions and clock handoff | Replay a sustained 200 ms delay step with a 100 ms target, slow drift, a paused clock, 1 fps video, audio end and failure. Judge lateness against the playhead. Preserve reference frames. |
| Lifecycle | Session connection, publication registration, listener cancellation, playback end | Close during connect cannot revive the connection. Duplicate publication cannot replace an active owner. Cancelled listeners stay silent. Stop, replay and close have distinct tests. |
| Ownership | One bounded ingress per player track, serialized processing, typed telemetry | Replay a fake input, overflow one consumer independently, switch and stop with frames in flight. Late work cannot mutate the next run. Compare event order and aggregate counts. |
| Device validation | Audio timebase, routes and interruptions, live playback | Compare synchronized flash and click on speaker, wired and Bluetooth outputs. Exercise calls, route changes, low frame rates and a live relay on iOS 16 and 17+. |

Safety and sender fixes can ship separately. Establish component regressions before migrating the corresponding policy. Keep native scheduling and the real-time callback outside policy code. Run `mise run ios:build`, `mise run ios:test` and the Swift host tests. Record which checks actually ran. A host test cannot certify device output timing.

## Implementation map

| Owner | Code to review | Regression coverage |
|---|---|---|
| PCM and codecs | `PcmRing`, `AudioDecoder`, `AudioRenderer` | `PcmRingTests` checks preserved samples, partial EOF and oversized writes. `AudioDecoderTests` covers Opus packet duration and native decoding. |
| Sender | `AudioPacketCursor`, `AudioPacketEncoder`, `PublisherClock`, `VideoEncoder`, capture sources | `PublisherTimingTests` covers packet carry and failed first writes. `MicrophoneCaptureTests` changes the sample rate midstream for both codecs. |
| Ingest | `MediaSubscriptionRegistry`, `PlaybackStream`, `PlaybackReader`, `AudioInput` | `PlaybackPacketBufferTests` covers overflow and isolation. `PlayerLifecycleTests` replays a finite source and compares events and drop counts. |
| Clock and video | `PlaybackCore`, `TrackTimeline`, `VideoDrainPolicy`, `VideoRenderer`, `MediaTimebase` | `VideoDrainPolicyTests`, `TrackTimelineTests` and `AudioDrivenClockTests` cover delayed and sparse frames, clock ownership and stale generations. |
| Public lifecycle | `Player`, `PlaybackController`, `PlayerEventHub`, `PlaybackStatsTracker`, `Session` | `PlayerLifecycleTests`, `PlaybackStatsTrackerTests` and `SessionLifecycleTests` cover end, replay, cancellation, competing publishers and connection shutdown. |

## Opus review follow-up

| Findings | Implementation | Regression tests |
|---|---|---|
| 1, 5 · Rewind and takeover | Read an audio-led playhead directly. On takeover, position the clock within already submitted media before requesting another display callback. | `VideoRendererTests` rewinds from 600 s to 1 s and hands off a full recording target while the clock is still at zero. |
| 2, 7, 8 · Audio lifetime and handoff | Wait up to five seconds for automatic resumption. Otherwise report audio loss and let video continue. Publish paired media and host timestamps atomically. Preserve old PCM until the new track starts. | `AudioPlaybackRecoveryTests` covers timeout, duplicate notifications, absent resume hints and the timestamp mailbox. `PlayerLifecycleTests` uses offline rendering across a switch. |
| 3 · Clock domains | Keep a per-track timestamp origin separate from the adaptive delivery estimate. Refresh it for publisher resets and epoch changes. | `TrackTimelineTests` adds a 2.5 s delay to video only and tests a jitter burst with different timestamp origins. |
| 4 · Reordered pictures | Preserve compressed input order for reference pictures. Schedule reordered pictures whose display slot is still available. | `FrameBufferTests` covers buffered reference order. `VideoRendererTests` inspects display flags for future and obsolete pictures. |
| 6 · Sender drift | Compare capture time with cumulative input duration. Limit each correction to 0.1% of a packet interval and reset on an error greater than one packet. | `PublisherTimingTests` simulates an hour at ±50 ppm. `MicrophoneCaptureTests` checks AAC carry across alternating jitter and a true gap. |
| 9 · Capture restart | Clear the failed ReplayKit run without affecting a new one. Wait for any old start request to settle. | `ScreenCaptureTests` injects recorder errors during delivery and startup. |

## Native audio follow-up

The host decoder produced 360 samples from the first 10 ms Opus packet at 48 kHz,
then 480 on subsequent packets. Both tested converter priming modes withheld the
same 120 samples. The decoder now places 2.5 ms of silence before the first PCM
samples only on a matching initial short read. This avoids inserting silence
between the first two packets. `AudioDecoderTests` checks startup at four durations,
the exact stereo sample sequence, and an unrelated short read.

## Release checks still requiring a device or relay

1. **Measure output sync.** Use a common flash and click source with known media timestamps. Record both outputs externally on speaker, wired and Bluetooth routes. Compare offset at startup, steady state, after a route change and after an interruption. Check for double counting of output latency.
2. **Replay transport impairments.** Run video-only and A/V against the same source. Increase transit delay by 200 ms at a 100 ms target, sustain the step, then restore it. Check visible progress and measure skew independently. End audio while video continues. Repeat with a static screen share, decoder restart, a rendition switch and a third-party stream with B-frames.
3. **Check resource limits.** Profile queue residence and audio callback deadlines during a slow decoder, a latency resize, repeated pause and restart, and competing observers. Run Thread Sanitizer over concurrent switching and close. Check both the iOS 16 display layer and the newer sample buffer renderer.
4. **Check publishing.** Switch capture formats, interrupt and restart camera and screen delivery, and restart a ReplayKit broadcast during setup. Measure keyframe spacing when actual frame rate is below its configured maximum. Compare source PTS against packets when audio and video callbacks arrive in reverse order.

## Limits of this change

The player keeps native scheduling and the PCM ring lock. Clock correction estimates presentation time and cannot compensate for media that has yet to arrive. A silent transport with no terminal signal still counts as a temporary stall. On clean end the adapters allow buffered output to drain with a finite deadline. The first successful sender write sets the shared epoch, so an earlier timestamp arriving later still clamps to zero. A sender startup alignment window would add latency and needs separate measurement.
