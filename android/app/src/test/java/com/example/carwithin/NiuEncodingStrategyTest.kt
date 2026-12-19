package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Test

class NiuEncodingStrategyTest {
    @Test fun spsLevelMatchesMacroblocksAndFrameRate() {
        // 800×480 = 50×30 = 1500 macroblocks; 40500 / 1500 = 27 FPS for level 2.2.
        assertEquals(22, NiuEncodingStrategy.spsLevelFor(800, 480, 10))
        assertEquals(22, NiuEncodingStrategy.spsLevelFor(800, 480, 27))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(800, 480, 28))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(800, 480, 60))

        // 480×192 = 30×12 = 360 macroblocks; up to 112 FPS fits level 2.2.
        assertEquals(22, NiuEncodingStrategy.spsLevelFor(480, 192, 60))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(480, 192, 113))

        // 800×336 = 50×21 = 1050 macroblocks; 40500 / 1050 = 38 FPS.
        assertEquals(22, NiuEncodingStrategy.spsLevelFor(800, 336, 38))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(800, 336, 39))

        // 1024×600 = 64×38 = 2432 macroblocks; 40500 / 2432 = 16 FPS.
        assertEquals(22, NiuEncodingStrategy.spsLevelFor(1024, 600, 16))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(1024, 600, 17))
    }

    @Test fun degenerateDimensionsAndFrameRatesFailToLevel30() {
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(0, 0, 60))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(800, 480, 0))
        assertEquals(30, NiuEncodingStrategy.spsLevelFor(-16, 480, 60))
    }
}
