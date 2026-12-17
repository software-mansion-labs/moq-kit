package com.swmansion.moqkit.publish

import dev.moq.Frame
import dev.moq.Timestamp
import dev.moq.media.TrackProducer

/** One encoder generation; late callbacks cannot recreate a finished media track. */
internal class MediaTrackOutput(
    private val createProducer: (ByteArray) -> TrackProducer,
    private val onActive: () -> Unit,
    private val onError: (Exception) -> Unit,
) {
    private var closed = false
    private var producer: TrackProducer? = null

    @Synchronized
    fun write(data: ByteArray, initData: ByteArray?, timestampUs: Long) {
        if (closed) return
        try {
            if (producer == null) {
                if (initData == null) return
                producer = createProducer(initData)
                onActive()
            }
            producer?.writeFrame(Frame(payload = data, timestamp = Timestamp(timestampUs.toULong(), 1_000_000uL)))
        } catch (e: Exception) {
            fail(e)
        }
    }

    @Synchronized
    fun fail(error: Exception) {
        if (closed) return
        finish()
        onError(error)
    }

    @Synchronized
    fun finish() {
        closed = true
        // Finishing retains the rendition for late readers. Closing releases it with this encoder run.
        try { producer?.cut() } catch (_: Exception) {}
        try { producer?.close() } catch (_: Exception) {}
        producer = null
    }
}
