package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuAmapRouteLimitTest {
    @Test fun limiterSpacesAdjacentRouteRequests() {
        val limiter = NiuAmapRouteRateLimiter()
        assertEquals(0L, limiter.delayUntilNextStart(10_000L))
        assertEquals(950L, limiter.delayUntilNextStart(10_200L))
        assertEquals(1_900L, limiter.delayUntilNextStart(10_400L))
        assertEquals(0L, limiter.delayUntilNextStart(15_000L))
    }

    @Test fun limiterHonoursDeferredRetryBackoff() {
        val limiter = NiuAmapRouteRateLimiter()
        assertEquals(0L, limiter.delayUntilNextStart(1_000L))
        limiter.deferNextStartUntil(4_000L)
        assertEquals(3_000L, limiter.delayUntilNextStart(1_000L))
        assertEquals(2_150L, limiter.delayUntilNextStart(3_000L))
    }

    @Test fun qpsDetectionOnlyMatchesQpsRejections() {
        assertTrue(
            niuAmapIsQpsRateLimitResponse(
                """{"status":"0","info":"CUQPS_HAS_EXCEEDED_THE_LIMIT","infocode":"10004"}""",
            ),
        )
        assertTrue(
            niuAmapIsQpsRateLimitResponse(
                """{"status":"0","info":"TOO_FREQUENT","infocode":"10004"}""",
            ),
        )
        assertFalse(
            niuAmapIsQpsRateLimitResponse(
                """{"status":"0","info":"DAILY_QUERY_OVER_LIMIT","infocode":"10003"}""",
            ),
        )
        assertFalse(
            niuAmapIsQpsRateLimitResponse(
                """{"status":"1","route":{"paths":[]}}""",
            ),
        )
        assertFalse(niuAmapIsQpsRateLimitResponse("not-json"))
    }
}
