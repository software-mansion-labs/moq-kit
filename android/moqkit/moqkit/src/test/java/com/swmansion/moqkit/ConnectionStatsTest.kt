package com.swmansion.moqkit

import dev.moq.ConnectionStats as NativeConnectionStats
import java.time.Duration
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ConnectionStatsTest {
    @Test
    fun mapsNativeConnectionStats() {
        val native = NativeConnectionStats(
            rtt = Duration.ofNanos(12_345_000),
            estimatedSendRateBps = 8_000_000u,
            bytesSent = 101u,
            bytesReceived = 202u,
            bytesLost = 3u,
            packetsSent = 11u,
            packetsReceived = 22u,
            packetsLost = 1u,
        )

        val stats = native.toConnectionStats(receiveRateBps = 6_000_000u)

        assertEquals(Duration.ofNanos(12_345_000), stats.roundTripTime)
        assertEquals(8_000_000uL, stats.estimatedSendRateBps)
        assertEquals(6_000_000uL, stats.estimatedReceiveRateBps)
        assertEquals(101uL, stats.bytesSent)
        assertEquals(202uL, stats.bytesReceived)
        assertEquals(3uL, stats.bytesLost)
        assertEquals(11uL, stats.packetsSent)
        assertEquals(22uL, stats.packetsReceived)
        assertEquals(1uL, stats.packetsLost)
    }

    @Test
    fun preservesUnavailableNativeMetrics() {
        val native = NativeConnectionStats(
            rtt = null,
            estimatedSendRateBps = null,
            bytesSent = null,
            bytesReceived = null,
            bytesLost = null,
            packetsSent = null,
            packetsReceived = null,
            packetsLost = null,
        )

        val stats = native.toConnectionStats(receiveRateBps = null)

        assertNull(stats.roundTripTime)
        assertNull(stats.estimatedSendRateBps)
        assertNull(stats.estimatedReceiveRateBps)
        assertNull(stats.bytesSent)
        assertNull(stats.bytesReceived)
        assertNull(stats.bytesLost)
        assertNull(stats.packetsSent)
        assertNull(stats.packetsReceived)
        assertNull(stats.packetsLost)
    }

    @Test
    fun preservesNativeRoundTripTimePrecision() {
        val expected = Duration.ofSeconds(18_446_744_073_709, 551_615_003)
        val native = NativeConnectionStats(
            rtt = expected,
            estimatedSendRateBps = null,
            bytesSent = null,
            bytesReceived = null,
            bytesLost = null,
            packetsSent = null,
            packetsReceived = null,
            packetsLost = null,
        )

        val stats = native.toConnectionStats(receiveRateBps = null)

        assertEquals(expected, stats.roundTripTime)
    }
}
