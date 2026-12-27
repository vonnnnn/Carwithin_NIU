package com.example.carwithin;

/**
 * Sparse visual-change detector matching the iOS NIU sender: sample an approximately
 * 40x30 grid, compare luma against the previously sampled picture and treat more than
 * 8% of samples changing by more than 12 levels as motion.
 */
public final class NiuMotionDetector {
    static final int COLUMNS = 40;
    static final int ROWS = 30;
    static final int LUMA_DELTA = 12;
    static final double CHANGE_RATIO = 0.08;

    private byte[] previous;
    private double changedRatio;

    /** Local changes may trigger a settled refresh without interrupting the static timer. */
    double changedFraction() { return changedRatio; }

    boolean resetsStillTimer() {
        return changedRatio > 0.18;
    }

    boolean observe(int[] argbSamples) {
        changedRatio = 0;
        if (argbSamples == null || argbSamples.length < 2) {
            previous = null;
            return false;
        }
        byte[] sample = new byte[argbSamples.length];
        for (int index = 0; index < argbSamples.length; index++) {
            sample[index] = (byte) luma(argbSamples[index]);
        }
        byte[] prior = previous;
        previous = sample;
        if (prior == null || prior.length != sample.length) return false;
        int changed = 0;
        for (int index = 0; index < sample.length; index++) {
            if (Math.abs((sample[index] & 0xff) - (prior[index] & 0xff)) > LUMA_DELTA) changed++;
        }
        changedRatio = (double) changed / sample.length;
        return changedRatio > CHANGE_RATIO;
    }

    byte[] edgeOffsets(int width, int height, boolean enabled) {
        int cols = (width + 15) / 16, rows = (height + 15) / 16;
        byte[] offsets = new byte[cols * rows];
        if (!enabled || previous == null || previous.length != COLUMNS * ROWS) return offsets;
        for (int y = 0; y < rows; y++) {
            int row = Math.min(ROWS - 1, (y * 16 + 8) * ROWS / height);
            for (int x = 0; x < cols; x++) {
                int col = Math.min(COLUMNS - 1, (x * 16 + 8) * COLUMNS / width);
                int i = row * COLUMNS + col, luma = previous[i] & 255;
                if ((col > 0 && Math.abs(luma - (previous[i - 1] & 255)) >= 48) ||
                    (row > 0 && Math.abs(luma - (previous[i - COLUMNS] & 255)) >= 48))
                    offsets[y * cols + x] = -2;
            }
        }
        return offsets;
    }

    void reset() {
        changedRatio = 0;
        previous = null;
    }

    static int luma(int argb) {
        int red = (argb >>> 16) & 0xff;
        int green = (argb >>> 8) & 0xff;
        int blue = argb & 0xff;
        return (66 * red + 129 * green + 25 * blue + 128) >>> 8;
    }
}
