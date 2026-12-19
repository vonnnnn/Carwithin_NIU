package com.example.carwithin;

/**
 * Optional 1.5.44 NIU H.264 SPS level strategy. Enabled only for the NX Hyper / U3 Pro
 * dashboard-hotspot compatibility chain; legacy models keep their original SPS handling.
 */
final class NiuEncodingStrategy {
    private NiuEncodingStrategy() {}

    static int spsLevelFor(int width, int height, int fps) {
        long macroblocks = ((width + 15L) / 16L) * ((height + 15L) / 16L);
        long maxFpsForLevel22 = macroblocks > 0L ? 40_500L / macroblocks : 0L;
        return fps > 0 && fps <= maxFpsForLevel22 ? 22 : 30;
    }
}
