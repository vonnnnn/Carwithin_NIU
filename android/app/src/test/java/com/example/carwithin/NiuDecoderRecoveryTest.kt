package com.example.carwithin

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuDecoderRecoveryTest {
    @Test fun transientTimeoutsAreBoundedPerOutput() {
        val recovery = NiuDecoderRecovery()
        assertTrue(recovery.tryRestart(0))
        assertTrue(recovery.tryRestart(20_000))
        assertFalse(recovery.tryRestart(29_999))
        assertTrue(recovery.tryRestart(30_000))
        assertFalse(recovery.tryRestart(30_001))
        assertTrue(NiuDecoderRecovery().tryRestart(30_001))
    }
}
