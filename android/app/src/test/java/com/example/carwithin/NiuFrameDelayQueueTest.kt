package com.example.carwithin

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuFrameDelayQueueTest {
    private fun bytes(value: Int) = byteArrayOf(value.toByte())

    @Test fun newSessionWaitsForFirstKeyframe() {
        val queue = NiuFrameDelayQueue(500)
        assertTrue(queue.awaitingKeyframe())
        assertEquals(NiuFrameDelayQueue.AddResult.DROPPED_AWAITING_KEYFRAME,
            queue.add(bytes(9), false, 0L))
        assertTrue(queue.resyncRequested())
        assertEquals(0, queue.size())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED,
            queue.add(bytes(1), true, 10L))
        assertFalse(queue.awaitingKeyframe())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED,
            queue.add(bytes(2), false, 20L))
        val due = queue.drainDue(510_000_000L)
        assertEquals(2, due.size)
        assertArrayEquals(bytes(1), due[0].data)
        assertArrayEquals(bytes(2), due[1].data)
    }

    @Test fun releasesFramesInStrictOrderOnlyWhenDue() {
        val queue = NiuFrameDelayQueue(500)
        val key = bytes(1)
        val p1 = bytes(2)
        val p2 = bytes(3)
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(key, true, 0L))
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(p1, false, 100_000_000L))
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(p2, false, 200_000_000L))
        assertEquals(3, queue.size())

        assertTrue(queue.drainDue(499_999_999L).isEmpty())
        val first = queue.drainDue(500_000_000L)
        assertEquals(1, first.size)
        assertArrayEquals(key, first[0].data)
        assertTrue(first[0].keyframe)
        assertTrue(queue.drainDue(599_999_999L).isEmpty())
        val rest = queue.drainDue(700_000_000L)
        assertEquals(2, rest.size)
        assertArrayEquals(p1, rest[0].data)
        assertArrayEquals(p2, rest[1].data)
        assertFalse(rest[0].keyframe)
        assertFalse(rest[1].keyframe)
        assertEquals(0, queue.size())
        assertEquals(0L, queue.bytes())
    }

    @Test fun awaitingKeyframeDropsDependentsUntilNextIdr() {
        val queue = NiuFrameDelayQueue(1000)
        val key = bytes(10)
        val p = bytes(11)
        // maxFrames for 1000 ms is 90; overflow with a single GOP abandons it and waits for IDR.
        for (i in 0 until 90) {
            assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(if (i == 0) key else p, i == 0, i.toLong()))
        }
        assertEquals(NiuFrameDelayQueue.AddResult.RESYNC_REQUESTED, queue.add(p, false, 100L))
        assertTrue(queue.awaitingKeyframe())
        assertEquals(0, queue.size())
        assertEquals(0L, queue.bytes())
        assertTrue(queue.resyncRequested())
        assertFalse(queue.resyncRequested())

        assertEquals(NiuFrameDelayQueue.AddResult.DROPPED_AWAITING_KEYFRAME, queue.add(p, false, 200L))
        assertTrue(queue.awaitingKeyframe())
        assertTrue(queue.resyncRequested())
        assertFalse(queue.resyncRequested())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(key, true, 300L))
        assertFalse(queue.awaitingKeyframe())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(p, false, 400L))
        assertEquals(2, queue.size())
    }

    @Test fun overflowKeepsNewestCompleteGroupAndRequestsResync() {
        val queue = NiuFrameDelayQueue(1000)
        val key1 = bytes(1)
        val key2 = bytes(2)
        val p = bytes(3)
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(key1, true, 0L))
        for (i in 1 until 90) {
            assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(p, false, i.toLong()))
        }
        assertEquals(90, queue.size())
        assertEquals(NiuFrameDelayQueue.AddResult.RESYNC_REQUESTED, queue.add(key2, true, 1_000_000L))
        assertFalse(queue.awaitingKeyframe())
        assertEquals(1, queue.size())
        assertTrue(queue.resyncRequested())
        val due = queue.drainDue(1_001_000_000L)
        assertEquals(1, due.size)
        assertArrayEquals(key2, due[0].data)
        assertTrue(due[0].keyframe)
    }

    @Test fun byteCapStaysBoundedAndClearResetsState() {
        val queue = NiuFrameDelayQueue(500)
        val chunk = ByteArray(1024 * 1024)
        for (i in 0 until 8) {
            assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED,
                queue.add(if (i == 0) chunk else ByteArray(chunk.size), i == 0, i.toLong()))
        }
        assertEquals(NiuFrameDelayQueue.MAX_BYTES, queue.bytes())
        assertEquals(NiuFrameDelayQueue.AddResult.RESYNC_REQUESTED,
            queue.add(ByteArray(1024), false, 8L))
        assertTrue(queue.awaitingKeyframe())
        assertEquals(0, queue.size())
        assertEquals(0L, queue.bytes())
        assertTrue(queue.resyncRequested())

        queue.add(ByteArray(4), true, 100L)
        queue.clear()
        assertEquals(0, queue.size())
        assertEquals(0L, queue.bytes())
        assertFalse(queue.awaitingKeyframe())
        assertFalse(queue.resyncRequested())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, queue.add(ByteArray(4), false, 200L))
        assertEquals(1, queue.size())
    }

    @Test fun manualRefreshClearsAndWaitsForFreshKeyframe() {
        val queue = NiuFrameDelayQueue(500)
        queue.add(bytes(1), true, 0L)
        queue.add(bytes(2), false, 10L)
        queue.clearAndAwaitKeyframe()
        assertEquals(0, queue.size())
        assertEquals(0L, queue.bytes())
        assertTrue(queue.awaitingKeyframe())
        assertTrue(queue.resyncRequested())
        assertEquals(NiuFrameDelayQueue.AddResult.DROPPED_AWAITING_KEYFRAME,
            queue.add(bytes(3), false, 20L))
        assertTrue(queue.awaitingKeyframe())
        assertTrue(queue.resyncRequested())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED,
            queue.add(bytes(4), true, 30L))
        assertFalse(queue.awaitingKeyframe())
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED,
            queue.add(bytes(5), false, 40L))
        val due = queue.drainDue(1_000_000_000L)
        assertEquals(2, due.size)
        assertArrayEquals(bytes(4), due[0].data)
        assertArrayEquals(bytes(5), due[1].data)
    }

    @Test fun delayInputsAreClamped() {
        val zero = NiuFrameDelayQueue(0)
        // 0 ms delay releases immediately as soon as the frame is added.
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, zero.add(bytes(1), true, 1_000L))
        assertEquals(1, zero.drainDue(1_000L).size)
        val negative = NiuFrameDelayQueue(-10)
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, negative.add(bytes(1), true, 1_000L))
        assertEquals(1, negative.drainDue(1_000L).size)
        val large = NiuFrameDelayQueue(99_999)
        assertEquals(NiuFrameDelayQueue.AddResult.ACCEPTED, large.add(bytes(1), true, 1_000L))
        assertTrue(large.drainDue(1_000L).isEmpty())
        assertEquals(1, large.drainDue(1_000L + 2_000_000_000L).size)
    }
}
