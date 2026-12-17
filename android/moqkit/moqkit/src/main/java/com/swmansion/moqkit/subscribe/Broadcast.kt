package com.swmansion.moqkit.subscribe

import android.util.Log
import com.swmansion.moqkit.subscribe.internal.MediaSubscriptionRegistry
import com.swmansion.moqkit.subscribe.internal.UniFFIMediaSubscriptionSource
import com.swmansion.moqkit.subscribe.internal.playback.PlaybackCodecSupport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import dev.moq.AnnounceConsumer
import dev.moq.AnnounceEventPresent
import dev.moq.media.Audio
import dev.moq.BroadcastConsumer
import dev.moq.Delay
import dev.moq.Order
import dev.moq.ProtocolKind
import dev.moq.Range
import dev.moq.Subscription
import dev.moq.media.Catalog as NativeCatalog
import dev.moq.media.CatalogConsumer
import dev.moq.media.Rendition
import uniffi.moq.MoqException
import dev.moq.OriginConsumer
import dev.moq.media.Video
import java.time.Duration

private const val TAG = "Broadcast"

/**
 * A pair of pixel dimensions used to describe video resolution or display ratio.
 *
 * @property width Width in pixels.
 * @property height Height in pixels.
 */
data class VideoSize(
    val width: UInt,
    val height: UInt,
)

/**
 * Codec and format parameters for a video rendition.
 *
 * @property codec Catalog codec string, such as `"avc1"` or `"hev1"`.
 * @property coded Encoded frame size, when announced by the broadcaster.
 * @property displayRatio Display aspect ratio, when announced by the broadcaster.
 * @property bitrate Advertised bitrate in bits per second, when available.
 * @property framerate Advertised frame rate, when available.
 */
data class VideoTrackConfig(
    val codec: String,
    val coded: VideoSize?,
    val displayRatio: VideoSize?,
    val bitrate: ULong?,
    val framerate: Double?,
)

/**
 * Codec and format parameters for an audio rendition.
 *
 * @property codec Catalog codec string, such as `"aac"` or `"opus"`.
 * @property sampleRate Samples per second.
 * @property channelCount Number of audio channels.
 * @property bitrate Advertised bitrate in bits per second, when available.
 */
data class AudioTrackConfig(
    val codec: String,
    val sampleRate: UInt,
    val channelCount: UInt,
    val bitrate: ULong?,
)

/** Base interface for a single media track within a broadcast. */
interface TrackInfo {
    /** Track name as announced in the catalog (e.g. `"video/high"`, `"audio/main"`). */
    val name: String
}

/**
 * A video track discovered from a broadcast catalog.
 *
 * @property name Track name to pass to [Player] when selecting this video track.
 * @property config Catalog metadata announced for this track.
 */
@ConsistentCopyVisibility
data class VideoTrackInfo internal constructor(
    override val name: String,
    val config: VideoTrackConfig,
    internal val rawConfig: Video,
) : TrackInfo {
    /** Whether this track can be decoded on the current device. */
    val isPlayable: Boolean
        get() = PlaybackCodecSupport.video(rawConfig).isSupported

    /** Human-readable reason this track is not playable, or null when playable. */
    val unsupportedReason: String?
        get() = PlaybackCodecSupport.video(rawConfig).reason
}

/**
 * An audio track discovered from a broadcast catalog.
 *
 * @property name Track name to pass to [Player] when selecting this audio track.
 * @property config Catalog metadata announced for this track.
 */
@ConsistentCopyVisibility
data class AudioTrackInfo internal constructor(
    override val name: String,
    val config: AudioTrackConfig,
    internal val rawConfig: Audio,
) : TrackInfo {
    /** Whether this track can be decoded on the current device. */
    val isPlayable: Boolean
        get() = PlaybackCodecSupport.audio(rawConfig).isSupported

    /** Human-readable reason this track is not playable, or null when playable. */
    val unsupportedReason: String?
        get() = PlaybackCodecSupport.audio(rawConfig).reason
}

/**
 * The latest catalog metadata for a single broadcast path.
 *
 * [videoTracks] and [audioTracks] include everything announced in the catalog.
 * Use [playableVideoTracks] and [playableAudioTracks] when choosing tracks for
 * [Player], because codec support can vary by device.
 *
 * @property path Broadcast path that produced this catalog.
 * @property videoTracks Video tracks announced by the broadcaster.
 * @property audioTracks Audio tracks announced by the broadcaster.
 */
class Catalog internal constructor(
    val path: String,
    val videoTracks: List<VideoTrackInfo>,
    val audioTracks: List<AudioTrackInfo>,
    internal val owner: BroadcastOwner,
) {
    /** Video tracks from this catalog that can be decoded on the current device. */
    val playableVideoTracks: List<VideoTrackInfo>
        get() = videoTracks.filter { it.isPlayable }

    /** Audio tracks from this catalog that can be decoded on the current device. */
    val playableAudioTracks: List<AudioTrackInfo>
        get() = audioTracks.filter { it.isPlayable }

    internal constructor(path: String, catalog: NativeCatalog, owner: BroadcastOwner) : this(
        path = path,
        videoTracks = catalog.video.map { (name, rendition) ->
            VideoTrackInfo(name = name, config = rendition.toTrackConfig(), rawConfig = rendition)
        },
        audioTracks = catalog.audio.map { (name, rendition) ->
            AudioTrackInfo(name = name, config = rendition.toTrackConfig(), rawConfig = rendition)
        },
        owner = owner,
    )

    internal fun retainBroadcastOwner(): BroadcastOwner = owner.retain()
}

/**
 * A live broadcast announcement surfaced by a [BroadcastSubscription].
 *
 * Keep this broadcast open for as long as you need to create players or observe catalog updates.
 * A [Player] created from one of this broadcast's catalogs retains the underlying broadcast handle
 * until the player is closed.
 * A [MediaTrack] or [AudioDataStream] created from this broadcast does the same.
 *
 * @property path Announced broadcast path.
 */
class Broadcast internal constructor(
    val path: String,
    private val owner: BroadcastOwner,
) : AutoCloseable {
    private val lock = Any()
    private var closed = false

    /**
     * Subscribes to a raw MoQ track by name.
     *
     * This does not require the track to appear in the broadcast catalog. The returned
     * subscription emits every object from each received group as a [TrackObject].
     *
     * Raw tracks are useful for app-defined data such as chat messages, telemetry, or
     * control events.
     */
    fun subscribeTrack(
        name: String,
        delivery: TrackDelivery = TrackDelivery.Monotonic,
    ): TrackSubscription {
        val retainedOwner = owner.retain()
        return TrackSubscription(
            name = name,
            owner = retainedOwner,
            subscribe = {
                val subscription = when (delivery) {
                    TrackDelivery.Monotonic -> null
                    TrackDelivery.Arrival -> Subscription(
                        delay = Delay(min = Duration.ZERO, max = null),
                        ranges = listOf(Range(order = Order.ASCENDING)),
                    )
                }
                retainedOwner.consumer().subscribeTrack(name, subscription)
            },
            delivery = delivery,
        )
    }

    /**
     * Subscribes to a compressed MoQ media track by name and container.
     *
     * This does not require the track to appear in the broadcast catalog. Use this when your
     * app already knows the media track parameters. For catalog-advertised playback, prefer
     * [Player].
     */
    fun subscribeMedia(
        request: MediaTrackRequest,
        options: MediaTrackOptions = MediaTrackOptions(),
    ): MediaTrack {
        val retainedOwner = owner.retain()
        return try {
            retainedOwner.subscribeMedia(
                request = request,
                options = options,
                onClose = { retainedOwner.release() },
            )
        } catch (t: Throwable) {
            retainedOwner.release()
            throw t
        }
    }

    /**
     * Streams catalog updates for this broadcast until the catalog track ends.
     *
     * Collect this flow to discover playable audio and video tracks. The flow may emit more
     * than once if the broadcaster updates its catalog.
     */
    fun catalogs(): Flow<Catalog> = flow {
        val broadcast = owner.consumer()
        var catalogConsumer: CatalogConsumer? = null
        try {
            catalogConsumer = CatalogConsumer.subscribe(broadcast, Duration.ZERO)
            while (true) {
                val catalog = catalogConsumer.next() ?: break
                emit(Catalog(path = path, catalog = catalog, owner = owner))
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e.isCatalogNotFoundError()) {
                Log.w(TAG, "Catalog not found for broadcast '$path'; ending catalog stream")
            } else if (!owner.isClosed()) {
                throw e
            }
        } finally {
            try {
                catalogConsumer?.cancel()
            } catch (_: Exception) {
            }
            try {
                catalogConsumer?.close()
            } catch (_: Exception) {
            }
        }
    }

    override fun close() {
        val shouldRelease = synchronized(lock) {
            if (closed) {
                false
            } else {
                closed = true
                true
            }
        }
        if (shouldRelease) {
            owner.release()
        }
    }

    internal fun retainBroadcastOwner(): BroadcastOwner = owner.retain()

    internal fun broadcastOwner(): BroadcastOwner = owner
}

/**
 * A prefix-based subscription created by [com.swmansion.moqkit.Session.subscribe].
 *
 * Collect [broadcasts] to receive matching announcements. A subscription owns one native
 * announcement stream, so it supports only a single active collector.
 *
 * @property prefix Prefix passed to [com.swmansion.moqkit.Session.subscribe].
 */
class BroadcastSubscription internal constructor(
    val prefix: String,
    private var originConsumer: OriginConsumer?,
    private var announced: AnnounceConsumer?,
    private val onClosed: () -> Unit,
) : AutoCloseable {
    private val lock = Any()
    private var closed = false
    private var collectionStarted = false

    /**
     * Emits broadcasts announced under [prefix].
     *
     * A subscription supports a single active collector because it is backed by one UniFFI
     * announcement stream.
     */
    val broadcasts: Flow<Broadcast> = flow {
        markCollectionStarted()

        val (currentAnnounced, currentOrigin) = synchronized(lock) {
            checkNotNull(announced) to checkNotNull(originConsumer)
        }
        val relativeTo = prefix.trim('/')

        try {
            while (true) {
                val announcement = try {
                    currentAnnounced.next()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (isClosed) {
                        break
                    }
                    throw e
                } ?: break
                val path: String
                val consumer: BroadcastConsumer
                try {
                    if (announcement !is AnnounceEventPresent) continue
                    val present = announcement.announce
                    val fullPath = present.prefix.trim('/')
                    path = when {
                        relativeTo.isEmpty() -> fullPath
                        fullPath == relativeTo -> ""
                        fullPath.startsWith("$relativeTo/") -> fullPath.removePrefix("$relativeTo/")
                        else -> continue
                    }
                    consumer = currentOrigin.request(fullPath, present.route.identity)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (isClosed) break
                    if (e.isCatalogNotFoundError() || (e is MoqException.Protocol && e.details.kind == ProtocolKind.UNROUTABLE)) {
                        continue
                    }
                    throw e
                } finally {
                    announcement.destroy()
                }

                val owner = BroadcastOwner(path = path, consumer = consumer)
                val broadcast = Broadcast(path = path, owner = owner)
                try {
                    emit(broadcast)
                } catch (t: Throwable) {
                    owner.release()
                    throw t
                }
            }
        } finally {
            finish()
        }
    }

    /**
     * Whether this subscription has been closed.
     */
    val isClosed: Boolean
        get() = synchronized(lock) { closed }

    /**
     * Stops receiving broadcast announcements and releases subscription resources.
     */
    override fun close() {
        finish()
    }

    private fun markCollectionStarted() {
        synchronized(lock) {
            check(!closed) { "Broadcast subscription for prefix '$prefix' is closed" }
            check(!collectionStarted) {
                "Broadcast subscription for prefix '$prefix' supports only a single collector"
            }
            collectionStarted = true
        }
    }

    private fun finish() {
        val resources = synchronized(lock) {
            if (closed) {
                null
            } else {
                closed = true
                val currentAnnounced = announced
                announced = null
                val currentOriginConsumer = originConsumer
                originConsumer = null
                currentAnnounced to currentOriginConsumer
            }
        } ?: return

        try {
            resources.first?.cancel()
        } catch (_: Exception) {
        }

        try {
            resources.first?.close()
        } catch (_: Exception) {
        }

        try {
            resources.second?.close()
        } catch (_: Exception) {
        }

        onClosed()
    }
}

internal class BroadcastOwner(
    private val path: String,
    consumer: BroadcastConsumer,
) {
    private val lock = Any()
    private var refCount = 1
    private var consumer: BroadcastConsumer? = consumer
    private val mediaSubscriptions = MediaSubscriptionRegistry(
        UniFFIMediaSubscriptionSource { consumer() },
    )

    fun retain(): BroadcastOwner = synchronized(lock) {
        check(refCount > 0 && consumer != null) { "Broadcast '$path' is already closed" }
        refCount += 1
        this
    }

    fun consumer(): BroadcastConsumer = synchronized(lock) {
        consumer ?: throw IllegalStateException("Broadcast '$path' is already closed")
    }

    fun isClosed(): Boolean = synchronized(lock) { consumer == null }

    fun subscribeMedia(
        request: MediaTrackRequest,
        options: MediaTrackOptions = MediaTrackOptions(),
        onClose: (() -> Unit)? = null,
        rendition: Rendition? = null,
    ): MediaTrack {
        val media = mediaSubscriptions.subscribeMedia(
            request = request,
            bufferingPolicy = options.bufferingPolicy,
            rendition = rendition,
        )
        return MediaTrack(media = media, onClose = onClose)
    }

    fun release() {
        val consumerToClose = synchronized(lock) {
            check(refCount > 0) { "Broadcast '$path' has already been released" }
            refCount -= 1
            if (refCount == 0) {
                consumer.also { consumer = null }
            } else {
                null
            }
        }

        if (consumerToClose != null) {
            Log.d(TAG, "Closing broadcast '$path'")
            mediaSubscriptions.close()
            try {
                consumerToClose.close()
            } catch (e: Exception) {
                Log.w(TAG, "Failed to close broadcast '$path'", e)
            }
        }
    }
}

internal fun Throwable.isCatalogNotFoundError(): Boolean {
    return this is MoqException.NotFound ||
        (this is MoqException.Protocol && details.kind == ProtocolKind.NOT_FOUND)
}

private fun Video.toTrackConfig(): VideoTrackConfig = VideoTrackConfig(
    codec = codec,
    coded = coded?.let { VideoSize(width = it.width, height = it.height) },
    displayRatio = displayAspect?.let { VideoSize(width = it.width, height = it.height) },
    bitrate = bitrate,
    framerate = framerate,
)

private fun Audio.toTrackConfig(): AudioTrackConfig = AudioTrackConfig(
    codec = codec,
    sampleRate = sampleRate,
    channelCount = channelCount,
    bitrate = bitrate,
)
