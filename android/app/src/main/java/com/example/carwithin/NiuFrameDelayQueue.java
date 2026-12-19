package com.example.carwithin;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;

/**
 * Bounded monotonic-clock delay queue for encoded NIU access units. Frames stay in strict
 * order, preserve keyframe dependencies and are released only when their due time arrives.
 * Overflow drops whole old groups and asks the caller to request a fresh keyframe; memory
 * stays bounded by frame and byte caps. No source/stop thread is ever blocked.
 */
final class NiuFrameDelayQueue {
    enum AddResult {
        ACCEPTED,
        DROPPED_AWAITING_KEYFRAME,
        RESYNC_REQUESTED,
    }

    static final class Frame {
        final byte[] data;
        final boolean keyframe;
        final long dueNanos;

        Frame(byte[] data, boolean keyframe, long dueNanos) {
            this.data = data;
            this.keyframe = keyframe;
            this.dueNanos = dueNanos;
        }
    }

    static final long MAX_BYTES = 8L * 1024L * 1024L;
    static final int ABSOLUTE_MAX_FRAMES = 150;

    private final long delayNanos;
    private final int maxFrames;
    private final long maxBytes;
    private final ArrayDeque<Frame> queue = new ArrayDeque<>();
    private long bytes;
    // Every new session must begin with a self-contained IDR, never an orphaned P frame.
    private boolean awaitingKeyframe = true;
    private boolean resyncRequested;

    NiuFrameDelayQueue(int delayMillis) {
        int clamped = Math.max(0, Math.min(2000, delayMillis));
        delayNanos = clamped * 1_000_000L;
        maxFrames = Math.min(ABSOLUTE_MAX_FRAMES, (int) Math.ceil(clamped / 1000.0 * 60.0) + 30);
        maxBytes = MAX_BYTES;
    }

    synchronized AddResult add(byte[] data, boolean keyframe, long nowNanos) {
        if (data == null || data.length == 0) return AddResult.DROPPED_AWAITING_KEYFRAME;
        if (awaitingKeyframe) {
            if (!keyframe) {
                resyncRequested = true;
                return AddResult.DROPPED_AWAITING_KEYFRAME;
            }
            awaitingKeyframe = false;
        }
        queue.addLast(new Frame(data, keyframe, nowNanos + delayNanos));
        bytes += data.length;
        if (queue.size() > maxFrames || bytes > maxBytes) {
            trimOverflow();
            return AddResult.RESYNC_REQUESTED;
        }
        return AddResult.ACCEPTED;
    }

    private void trimOverflow() {
        // Keep the newest complete group. Drop frames before the last keyframe if one exists.
        Frame lastKey = null;
        for (Frame frame : queue) {
            if (frame.keyframe) lastKey = frame;
        }
        if (lastKey == null) {
            queue.clear();
            bytes = 0L;
            awaitingKeyframe = true;
            resyncRequested = true;
            return;
        }
        boolean hasEarlier = false;
        for (Frame frame : queue) {
            if (frame == lastKey) break;
            hasEarlier = true;
            break;
        }
        if (hasEarlier) {
            while (!queue.isEmpty() && queue.peekFirst() != lastKey) {
                bytes -= queue.removeFirst().data.length;
            }
        }
        // If the single remaining group still exceeds a cap, abandon it and wait for a new IDR.
        if (queue.size() > maxFrames || bytes > maxBytes) {
            queue.clear();
            bytes = 0L;
            awaitingKeyframe = true;
            resyncRequested = true;
        } else {
            resyncRequested = true;
        }
    }

    synchronized List<Frame> drainDue(long nowNanos) {
        List<Frame> result = new ArrayList<>();
        while (!queue.isEmpty() && queue.peekFirst().dueNanos <= nowNanos) {
            Frame frame = queue.removeFirst();
            bytes -= frame.data.length;
            result.add(frame);
        }
        return result;
    }

    synchronized boolean resyncRequested() {
        boolean value = resyncRequested;
        resyncRequested = false;
        return value;
    }

    synchronized void clear() {
        queue.clear();
        bytes = 0L;
        awaitingKeyframe = false;
        resyncRequested = false;
    }

    /**
     * Manual refresh: discard queued frames and discard dependents until a fresh IDR arrives,
     * so frames from the abandoned GOP can never reach the dashboard out of order.
     */
    synchronized void clearAndAwaitKeyframe() {
        queue.clear();
        bytes = 0L;
        awaitingKeyframe = true;
        resyncRequested = true;
    }

    synchronized int size() {
        return queue.size();
    }

    synchronized long bytes() {
        return bytes;
    }

    synchronized boolean awaitingKeyframe() {
        return awaitingKeyframe;
    }
}
