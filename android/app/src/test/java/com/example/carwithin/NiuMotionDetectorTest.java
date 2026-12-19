package com.example.carwithin;

import org.junit.Test;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class NiuMotionDetectorTest {
    private static final int COUNT = NiuMotionDetector.COLUMNS * NiuMotionDetector.ROWS;

    @Test public void firstSampleIsBaseline() {
        NiuMotionDetector detector = new NiuMotionDetector();
        assertFalse(detector.observe(sample(0xff404040)));
        assertFalse(detector.observe(sample(0xff404040)));
    }

    @Test public void moreThanEightPercentLumaChangeIsMotion() {
        NiuMotionDetector detector = new NiuMotionDetector();
        assertFalse(detector.observe(sample(0xff404040)));
        int[] changed = sample(0xff404040);
        for (int index = 0; index < 97; index++) changed[index] = 0xff606060;
        assertTrue(detector.observe(changed));
    }

    @Test public void exactlyEightPercentIsNotEnough() {
        NiuMotionDetector detector = new NiuMotionDetector();
        assertFalse(detector.observe(sample(0xff404040)));
        int[] changed = sample(0xff404040);
        for (int index = 0; index < 96; index++) changed[index] = 0xff606060;
        assertFalse(detector.observe(changed));
    }

    @Test public void onlyAboveEighteenPercentRestartsStillTimer() {
        for (int count : new int[]{96, 97, 216, 217}) {
            NiuMotionDetector detector = new NiuMotionDetector();
            detector.observe(sample(0xff404040));
            int[] frame = sample(0xff404040);
            java.util.Arrays.fill(frame, 0, count, 0xff606060);
            assertEquals(count > 96, detector.observe(frame));
            assertEquals(count > 216, detector.resetsStillTimer());
            assertFalse(detector.observe(frame));
            assertFalse(detector.resetsStillTimer());
        }
    }

    @Test public void perSampleThresholdIgnoresSmallNoise() {
        NiuMotionDetector detector = new NiuMotionDetector();
        assertFalse(detector.observe(sample(0xff404040)));
        assertFalse(detector.observe(sample(0xff484848)));
    }

    @Test public void sampleSizeChangeResetsComparison() {
        NiuMotionDetector detector = new NiuMotionDetector();
        assertFalse(detector.observe(sample(0xff404040)));
        assertFalse(detector.observe(new int[]{0xff606060, 0xff606060}));
    }

    @Test public void lumaMatchesRec601Weights() {
        assertEquals(66, NiuMotionDetector.luma(0xffff0000));
        assertEquals(128, NiuMotionDetector.luma(0xff00ff00));
        assertEquals(25, NiuMotionDetector.luma(0xff0000ff));
    }

    private static int[] sample(int color) {
        int[] values = new int[COUNT];
        java.util.Arrays.fill(values, color);
        return values;
    }
}
