# Architecture

moq-kit provides native Swift and Kotlin SDKs for publishing and playing low-latency media
streams over QUIC. The repository does not implement the MoQ protocol itself; it builds on
the published platform packages backed by the Rust `moq-ffi` crate and adds platform-native
capture, encoding, playback, lifecycle, and demo-app integrations.

The stack is:

```text
moq-kit Swift / Kotlin APIs
moq-swift wrappers (iOS) / dev.moq Kotlin wrappers (Android)
moq-ffi UniFFI bindings
hang media and catalog layer
moq-lite transport
QUIC / WebTransport
```

moq-kit currently targets `moq-lite`, not the fast-moving IETF `moq-transport` wire format.

## Codemap

`Package.swift` defines the Swift package. The public Swift SDK lives under
`ios/Sources/MoQKit`. The Swift SDK depends on the upstream
`https://github.com/moq-dev/moq-swift` package, using its `Moq` module for stateful client,
session, origin, broadcast, track, and media wrappers plus its public record aliases. The
package supplies the generated UniFFI Swift bindings and binary artifacts underneath those
wrappers.

`android/moqkit` is the Android Gradle project. The publishable Kotlin SDK module is
`android/moqkit/moqkit`. Public Kotlin APIs live under `com.swmansion.moqkit`; the upstream
`dev.moq:moq` Maven dependency supplies the idiomatic `dev.moq` Kotlin facade, aliases, and
Flow helpers. Its transitive `dev.moq:moq-ffi` dependency supplies the generated UniFFI
bindings and JNI libraries.

`vendor/moq` is a git submodule pointing at `moq-dev/moq`. The important crate for moq-kit
is `moq-ffi`; iOS consumes the published `moq-swift` package, and Android consumes the
published `dev.moq:moq` wrapper with `dev.moq:moq-ffi` underneath it. `libmoq` also exists
in the submodule, but moq-kit does not use it for platform bindings.

`Session` is the main SDK entry point on both platforms. It owns one relay connection,
creates separate consume and publish origins, starts broadcast discovery, registers
publishers, exposes point-in-time `ConnectionStats` snapshots, and tears down active work
when the connection closes.

Publishing is centered on `Publisher`. A publisher collects track descriptors before start,
then connects frame sources to encoders and writes encoded frames or data objects to Moq
producers. `Session.publish` creates the broadcast's route at the chosen path before
`Publisher.start`. The publisher holds the route for the lifetime of the publication.
Camera, multi-camera capture, microphone, screen capture, and raw data emitters are
platform-specific sources feeding the same publish shape.

Camera and microphone hardware have explicit reusable start/stop lifetimes, independent
of preview and publication. Audio/video registration returns `PublishedMediaTrack`;
`setEnabled(bool)` awaits encoder/media-producer setup or teardown without starting capture.
`PublishedTrack.stop`, `Publisher.stop`, and capture `close` are terminal and await cleanup.
Mute substitutes silence without changing capture or publication.

Each built-in camera/microphone reserves one publication attachment. A replayed internal
capture snapshot (availability, closed, run generation) drives one `CaptureTrackBinding`
reconciler together with requested enable state. Only that reconciler creates/destroys the
encoder. `MediaTrackOutput` fences callbacks per encoder run and lazily creates a wire
rendition with initialization data. Releasing the media producer removes that rendition
from the hang catalog. MoQ 0.22 retains explicitly finished tracks until the broadcast ends.
An empty publisher stays announced until it stops or its session ends.

Control transitions use one serial queue on iOS and a coroutine mutex on Android. Frame
and codec callbacks never synchronously wait for control work; errors enqueue notifications.
Android capture owns the GL fanout and CameraX input, and borrows one preview surface and
one encoder surface. Publication owns the encoder surface. GL detach completes before
the surface owner releases it; CameraX input release waits for its SurfaceRequest result
callback. Camera capture only unbinds its own use case. iOS keeps the native capture
session/preview layer integration. Custom, screen, and multi-camera source contracts
remain unchanged; only camera/microphone automatically propagate availability.

Subscription and discovery are centered on `BroadcastSubscription`, `Broadcast`, `Catalog`,
and `TrackSubscription`. A subscription lists announced routes under a prefix and resolves
each present broadcast through the consume origin. MoQKit exposes the path relative to the
subscription prefix. A broadcast exposes catalog updates for media playback and raw track
subscriptions for app-defined data.

Playback is centered on `Player`. A player resolves selected tracks from a catalog,
subscribes to those tracks, decodes incoming frames with native platform media APIs,
buffers toward a target latency, renders audio/video, and exposes playback events and
stats.

The iOS playback internals are under `Subscribe/internal`, split between codec parsing and
playback/rendering helpers. The Android equivalents are under `subscribe/internal`,
especially `playback`. These internals should stay behind the public `Player`, `Broadcast`,
and `TrackSubscription` APIs.

Both playback implementations follow the same ownership model: a typed pipeline event bus,
one timeline authority per track, one bounded compressed-frame buffer before video decode,
central policy values, explicit render/switch/recovery decisions, and statistics derived
from typed events. Platform adapters remain deliberately different. Android owns
`MediaCodec` sessions; iOS feeds AVFoundation and uses `AVSampleBufferVideoRenderer` on
iOS 17+/macOS 14+ with the display-layer API retained for the older deployment baseline.
iOS audio decoding is synchronous through `AVAudioConverter`, and its PCM ring stores
non-interleaved Float32 samples.

On iOS, the main actor owns `Player` and the current `PlaybackController`. Each
`PlaybackReader` suspends outside the controller's serial queue and commits one packet
at a time on it. The shared hub stamps arrival before fan-out. A player's private
`PlaybackPacketBuffer` holds at most 128 compressed packets and 64 MiB per track.
Overflow is reported on the next retained packet and resets downstream admission.
The public low-level stream buffering policy is independent of this handoff.

`PlaybackCore` decides completion, target limits and compatible PCM switches.
`VideoDrainPolicy` decides whether to wait, decode for reference, display or reanchor.
Keep these decisions synchronous and pass in observed times. AVFoundation callbacks,
timers and async reads belong in the adapters. Audio leads while selected. Terminal
audio loss hands the same timebase to video, retaining the native decoder and its
timestamp offset. A temporary underrun leaves audio in charge. The audio callback
reads bounded PCM and anchors presentation against host time. The event bridge
forwards progress and stall transitions outside the render callback. The callback
publishes media and host time together in one atomic snapshot. Audio interruptions
have a five-second recovery window. When automatic resumption is unavailable,
the controller follows the same terminal audio-loss path.

Each track anchors its timestamp domain at the first accepted packet. The video
live-edge estimate adapts to delivery changes independently of that anchor. A
publisher discontinuity or track replacement establishes a new origin. Compressed
video preserves input order for decode dependencies, with presentation timestamps
used to measure buffered duration and schedule display. A scheduled reference
picture can be followed by a picture with an earlier presentation timestamp.

A natural end can be replayed. `stopAll()` keeps the selections and observers,
while `close()` ends the player's lifetime. Session shutdown cancels outstanding
connection setup. Each publication path has one active owner.

On the sender, `AudioPacketEncoder` shares a sample cursor across input buffers for
both AAC and Opus. It corrects accumulated capture-clock skew gradually and resets
on gaps larger than one encoded packet. Format changes rebuild the resampler.
`PublisherClock` commits a common origin on the first successful write.

The demo apps in `examples/ios/demo/MoQDemo` and `examples/android/demo/MoQDemo` are
integration references. They exercise player, publisher, and chat/data-track workflows and
are usually the fastest manual validation path.

`mise.toml` and `mise-tasks` are the local development command surface. Android package
builds resolve `dev.moq:moq` through Gradle from `maven.moq.dev`, and iOS package builds resolve
`moq-swift` through Swift Package Manager.

## Architectural Invariants

Generated UniFFI bindings are build artifacts. Do not manually edit generated Swift or
Kotlin bindings; change Rust `moq-ffi` upstream or the platform wrapper layer. iOS production
code should import the public `Moq` module rather than `MoqFFI`, using its stateful wrappers
and record aliases whenever available. Inspect the resolved `MoqFFI` sources only when an
underlying generated type shape is unclear. Android production code should similarly import
the public `dev.moq` facade, aliases, and Flow helpers instead of `uniffi.moq` whenever the
wrapper exposes the needed shape. The generated sealed `MoqContainer` and `MoqException`
types remain explicit exceptions because Kotlin cannot access their subtypes through an
alias. Inspect `uniffi.moq` from the resolved transitive `dev.moq:moq-ffi` dependency only
when an underlying generated type shape is unclear.

The platform SDKs depend on bindings built from `moq-ffi`, not on `libmoq`. Public Swift
and Kotlin APIs should hide generated UniFFI types unless there is a deliberate API reason
to expose them.

A `Session` represents one relay connection. Publishing and consuming may share that
connection, but their origins are separate.

Catalogs describe media tracks. Raw data tracks do not need to appear in a media catalog and
should remain usable through explicit track subscription APIs.

MoQ 0.22 identifies a group by its start in the track's timescale or by an unscaled key on
an untimed track. `TrackObject.groupSequence` exposes this value. Legacy, LOC, and CMAF
media carry their own timing. Raw and CTS media rely on transport timing, which requires
moq-lite-07 on every relay hop when using MoQ Lite.

Platform capture, codec, decoder, renderer, and lifecycle details belong in Swift/Kotlin
wrappers. Transport, relay, broadcast, track, group, and catalog protocol behavior belongs
below the UniFFI boundary.

The iOS and Android APIs should stay equivalent as much as the platforms allow. This keeps
the SDKs predictable and preserves a clean path toward future React Native bindings.

Public API shape should stay idiomatic per platform: Swift uses async/await, actors,
`AsyncStream`, and AVFoundation; Kotlin uses coroutines, `Flow`, Android media APIs, and
lifecycle-owned scopes.

Every media discard must have one owning stage and one typed `DropReason`. The same
`PipelineEvent` is the source for detailed diagnostics and aggregate drop/stall statistics;
downstream layers must not count the same discard again.

`Player.diagnostics()` uses bounded, non-replayed delivery without backpressure to ingest,
decode, or rendering. On iOS, `frameRendered` means AVFoundation accepted a sample for
visible scheduled output. The iOS playback adapter leaves transport group metadata empty
in frame events.

The public `ConnectionStats` type combines the `MoqSession.stats()` snapshot with the
estimate from a session-owned receive bandwidth consumer. It contains the
transport's smoothed RTT, a send-rate estimate from the local QUIC congestion controller,
a receive-rate estimate learned from the peer through MoQ PROBE, and cumulative transport
byte/packet counters. Every field remains optional because a backend may not report it or
the estimate may not be ready yet; missing and zero are distinct. Callers choose their own
polling cadence. The player demos poll once per second and display RTT plus estimated send
and receive rates in the selected player's collapsible Stats for Nerds transport section.
Both demos discover all matching broadcasts but instantiate playback only for the broadcast
the user selects. These connection snapshots do not produce the track-level
`PipelineEvent.bandwidthSample` event.

## Cross-Cutting Concerns

Latency is a first-class behavior. Playback code should preserve live-position behavior,
target buffering controls, frame skipping, and metrics visibility.

Resource ownership matters across the FFI boundary. Sessions, subscriptions, broadcasts,
players, publishers, encoders, renderers, and capture sources must close or cancel their
native and FFI resources deterministically.

Codec support is platform-dependent. H.264/AAC/Opus are the best-tested paths; newer codecs
may depend on platform decoder support and runtime availability.

Android and iOS have focused unit tests for playback policy, buffering, timeline, selection,
and lifecycle behavior. Run the iOS package suite with `mise run ios:test`. The native demo
apps remain the integration tests for end-to-end relay, publish, playback, and data-track
flows.

Release artifacts are platform-specific. iOS publishes a Swift package that depends on the
published `moq-swift` package for the prebuilt `MoqFFI` XCFramework; moq-kit does not build
or upload its own iOS XCFramework. Android publishes an AAR containing Kotlin wrappers and
declares `dev.moq:moq` as the transitive Kotlin wrapper dependency; that package resolves
`dev.moq:moq-ffi` for the generated UniFFI bindings and JNI libraries.
