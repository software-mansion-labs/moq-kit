# Playback — iOS (Swift)

## Session

```swift
let session = Session(url: relayURL)            // actor — all calls await
Task { for await state in session.state { … } } // .idle → .connecting → .connected; .error / .closed
try await session.connect()
// later: await session.close()                 // idempotent and terminal
```

- Use one `connect()` per session. A second call while connecting or connected throws `SessionError.alreadyConnected`. Once closed, it throws `SessionError.alreadyClosed`. Use a fresh session to reconnect.
- Closing during a pending dial cancels the dial and prevents a late result from reopening the session. Cancelling an in-flight `connect()` closes the session and throws `CancellationError`. Concurrent `close()` calls await the same cleanup.
- A failed handshake throws and emits `.error(SessionError)`. Observe `state` for later transport failures and closure. Guard app-owned state across reconnects with a token for the current session.

## Broadcast discovery

```swift
let subscription = try await session.subscribe(prefix: "live") // "" = all; throws .alreadySubscribed per duplicate prefix
for await broadcast in subscription.broadcasts { … }     // keep subscription alive; cancel() frees the prefix
```

Requires a connected session; one active subscription per exact prefix. Hold the `Task` driving the `for await` loop — cancelling it stops discovery.

## Catalog track selection

```swift
for await catalog in broadcast.catalogs() {
    let video = catalog.playableVideoTracks
        .max { ($0.config.coded?.height ?? 0) < ($1.config.coded?.height ?? 0) }?.name
    let audio = catalog.playableAudioTracks.first?.name
}
```

Catalog semantics (updates replace, stream end = offline, playable lists) are in SKILL.md. Video-track playability on iOS is based on codec families the renderer recognizes; actual decode support is still decided by AVFoundation at runtime.

## Player

```swift
// @MainActor — construct and drive on the main actor
let player = try Player(catalog: catalog, videoTrackName: video, audioTrackName: audio,
                        targetBuffering: .milliseconds(100), volume: 1.0)
try await player.play()
```

- Select at least one valid track name. `play()` returns after local setup. Observe events for first playback and asynchronous media errors.
- `await player.pause()` releases subscriptions and the next `play()` resumes at live. `await player.stopAll()` releases playback resources while keeping selections and observers for another `play()`. `await player.close()` is terminal and idempotent. It finishes diagnostics and future `play()` or track switches throw `.alreadyClosed`.
- `targetBuffering` defaults to 100 ms. Initialization and live changes via `updateTargetLatency(_:)` clamp the target to 1 ms through 5 s. A change can briefly refill audio. Consumers sharing a track still use the first subscriber's upstream buffering.
- Audio drives the playhead during temporary audio starvation. If audio setup fails or the audio subscription ends while video can continue, the player clears the audio selection and uses the video clock. The video layer stays attached.
- Opus packet duration can vary. If the native decoder withholds exactly 2.5 ms on the first packet, MoQKit prepends that duration of silence to the first PCM buffer. This also applies to `AudioDataStream` after decoder creation.
- During an audio interruption, automatic playback resumes if iOS supplies the resume hint within five seconds. Otherwise the player reports audio loss. Video continues if available. Retain the selected audio track name so a user action can restore it via `try await player.switchAudioTrack(to: name)`. For audio-only playback, wait for `playbackEnd` and call `try await player.play()` on user request.
- `switchTrack(to:)` keeps the current video rendition until the new rendition starts rendering. A timed-out switch leaves the current rendition selected. `switchAudioTrack(to:)` switches in place when sample rate and channel count match. Buffered PCM remains available until the first replacement packet arrives. Switching to or from `nil`, or switching to a different audio format, can restart playback. At least one track must stay selected.
- `setVolume(_:)` and `audioVolume` accept values clamped to 0 through 1. Audio plays through `AVAudioEngine`. Configure and activate an appropriate `AVAudioSession` in the app.

## Rendering video

`player.videoLayer` is an `AVSampleBufferDisplayLayer`; add it to a layer hierarchy and size it yourself. Nothing renders until it's in the tree and `play()` has run.

```swift
final class VideoContainerView: UIView {
    private var displayLayer: AVSampleBufferDisplayLayer?
    func setDisplayLayer(_ layer: AVSampleBufferDisplayLayer?) {
        guard layer !== displayLayer else { return }
        displayLayer?.removeFromSuperlayer()
        displayLayer = layer
        if let layer { self.layer.addSublayer(layer) }
        setNeedsLayout()
    }
    override func layoutSubviews() { super.layoutSubviews(); displayLayer?.frame = bounds }
}

struct VideoLayerView: UIViewRepresentable {
    let videoLayer: AVSampleBufferDisplayLayer?
    func makeUIView(context: Context) -> VideoContainerView { VideoContainerView() }
    func updateUIView(_ view: VideoContainerView, context: Context) { view.setDisplayLayer(videoLayer) }
    static func dismantleUIView(_ view: VideoContainerView, coordinator: ()) { view.setDisplayLayer(nil) }
}
```

Moving playback to another screen (e.g. fullscreen) reuses the **same** layer — force the representable to re-add it (the demo bumps an `.id(generation)`).

## Events, stats, diagnostics

Channel semantics are in SKILL.md; the iOS wiring:

```swift
let events = player.subscribeEvents { event in … }   // BEFORE play(); RETAIN the subscription
let stats  = player.subscribeStats { stats in … }    // first push deferred until real data
Task { for await event in player.diagnostics() { … } } // bounded (256) per call, non-replayed
```

Both `subscribeEvents` and `subscribeStats` return a `PlayerEventSubscription` that cancels itself on deinit — store it or events silently stop. Listeners are `@MainActor`. A synchronous `player.stats` snapshot property also exists.

## Lifecycle checklist

1. Create `Session` → observe state → `connect()`.
2. `subscribe(prefix)` → per broadcast, observe `catalogs()`; catalog stream ending = broadcast offline.
3. On the main actor: create `Player` → subscribe events → attach `videoLayer` → `play()`.
4. Teardown in order: cancel observation tasks → `await player.close()` → cancel the broadcast subscription → `await session.close()`.

Keep strong references throughout: `Session`, `BroadcastSubscription`, `Player`, and every `PlayerEventSubscription`; the `Task` handles driving `for await` loops are the lifetime of those streams.
