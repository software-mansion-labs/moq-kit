package com.swmansion.moqkit.subscribe

import dev.moq.ErrorScope
import dev.moq.ProtocolError
import dev.moq.ProtocolKind
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.moq.MoqException

class BroadcastTest {
    @Test
    fun catalogNotFoundClassifierMatchesLocalAndRemoteNotFound() {
        assertTrue(MoqException.NotFound().isCatalogNotFoundError())
        assertTrue(
            protocolError(ProtocolKind.NOT_FOUND).isCatalogNotFoundError(),
        )
    }

    @Test
    fun catalogNotFoundClassifierRejectsUnroutableBroadcasts() {
        assertFalse(protocolError(ProtocolKind.UNROUTABLE).isCatalogNotFoundError())
    }

    @Test
    fun catalogNotFoundClassifierRejectsUnstructuredErrors() {
        assertFalse(IllegalStateException("remote error: code=13").isCatalogNotFoundError())
    }

    private fun protocolError(kind: ProtocolKind) = MoqException.Protocol(
        ProtocolError(ErrorScope.STREAM, 13u, kind, "remote error"),
    )
}
