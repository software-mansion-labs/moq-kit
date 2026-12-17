package com.swmansion.moqkit.publish

import android.os.SystemClock
import dev.moq.Frame
import dev.moq.Timestamp
import dev.moq.TrackProducer

/**
 * Sends raw binary payloads on a data track.
 *
 * Create an emitter, pass it to [Publisher.addDataTrack], publish and start the
 * [Publisher], then call [send] whenever the app has a payload to deliver.
 */
class DataTrackEmitter {
    private var producer: TrackProducer? = null
    private var clock: Clock? = null
    private var lastTimestampUs = -1L

    @Synchronized
    internal fun attach(producer: TrackProducer, clock: Clock) {
        this.clock = clock
        this.producer = producer
        lastTimestampUs = -1L
    }

    @Synchronized
    internal fun detach() {
        producer = null
        clock = null
    }

    /**
     * Sends one binary payload.
     *
     * If the publisher has not started yet, or if the data track has already stopped, this
     * call is ignored.
     */
    @Synchronized
    fun send(data: ByteArray) {
        val producer = producer ?: return
        // Stamp against the publisher clock so data frames share the epoch of the
        // broadcast's media tracks.
        val nowUs = SystemClock.elapsedRealtimeNanos() / 1_000
        val timestampUs = maxOf(clock?.timestampUs(nowUs) ?: 0L, lastTimestampUs + 1)
        producer.writeFrame(Frame(payload = data, timestamp = Timestamp(timestampUs.toULong(), 1_000_000uL)))
        lastTimestampUs = timestampUs
    }
}
