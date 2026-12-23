package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class NiuBasemapContinuityTest {
    private val base = NiuGeoPoint(39.9000, 116.4000)
    private val zoom = 17
    private val halfSide = NIU_BASEMAP_FOLLOW_SIZE / 2.0

    private fun tileAt(
        positionWgs84: NiuGeoPoint,
        tileZoom: Int = zoom,
        width: Int = NIU_BASEMAP_FOLLOW_SIZE,
        height: Int = NIU_BASEMAP_FOLLOW_SIZE,
        following: Boolean = true,
    ) = NiuBasemapGeometry(niuWgs84ToGcj02(positionWgs84), tileZoom, width, height, following)

    /** Moves in world pixels at zoom 17, expressed as a fraction of the 1024 tile half-side. */
    private fun movedFromBase(eastFraction: Double, northFraction: Double): NiuGeoPoint {
        val world = niuProjectMercator(niuWgs84ToGcj02(base), zoom)
        val movedGcj = niuUnprojectMercator(
            NiuWorldPoint(world.x + eastFraction * halfSide, world.y - northFraction * halfSide),
            zoom,
        )
        return niuGcj02ToWgs84(movedGcj)
    }

    private fun cameraFor(position: NiuGeoPoint, speedKmh: Double? = 0.0): NiuBasemapCamera =
        niuBasemapFollowCamera(position, speedKmh)

    @Test fun cacheSwitchDefaultsOnAndDescriptionMatchesRequirement() {
        assertTrue(NIU_BASEMAP_CACHE_DEFAULT_ENABLED)
        assertTrue(NiuNavigationState().basemapCacheEnabled)
        assertEquals("底图缓存与预加载", NIU_BASEMAP_CACHE_TITLE)
        assertEquals(
            "优先使用当前画面覆盖的周边底图，接近边缘时提前刷新。超出范围后保留路线示意。",
            NIU_BASEMAP_CACHE_DESCRIPTION,
        )
        assertFalse(NIU_BASEMAP_CACHE_DESCRIPTION.contains("离线"))
        assertFalse(NIU_BASEMAP_CACHE_DESCRIPTION.contains("下载"))
    }

    @Test fun preloadRefreshesEarlierThanLegacyAndDisabledKeepsLegacyThreshold() {
        val tile = tileAt(base)
        val camera = cameraFor(base, 0.0)

        assertEquals(
            NiuBasemapRefreshReason.NONE,
            niuBasemapFollowRefreshReason(tile, camera, base, 0.0, 0.0, 0.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.NONE,
            niuBasemapFollowRefreshReason(tile, camera, base, 0.0, 0.0, 0.0, preloadEnabled = false),
        )

        // Offset 0.35 of the half tile: the original 28% check still passes, but at 60 km/h the
        // speed-aware preload threshold refreshes before entering the legacy edge band.
        val early = movedFromBase(0.35, 0.0)
        assertEquals(
            NiuBasemapRefreshReason.EDGE_MARGIN,
            niuBasemapFollowRefreshReason(tile, camera, early, 60.0, 90.0, 90.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.NONE,
            niuBasemapFollowRefreshReason(tile, camera, early, 60.0, 90.0, 90.0, preloadEnabled = false),
        )

        // Offset 0.46: outside the original 28% band, still covered but near the edge.
        val legacyEdge = movedFromBase(0.46, 0.0)
        assertTrue(niuBasemapCovers(tile, legacyEdge, NIU_BASEMAP_FOLLOW_MARGIN))
        assertEquals(
            NiuBasemapRefreshReason.EDGE_MARGIN,
            niuBasemapFollowRefreshReason(tile, camera, legacyEdge, 0.0, 90.0, 90.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.OUT_OF_COVERAGE,
            niuBasemapFollowRefreshReason(tile, camera, legacyEdge, 0.0, 90.0, 90.0, preloadEnabled = false),
        )

        // Beyond visible coverage: both modes refresh and the renderer keeps the route sketch.
        val outside = movedFromBase(0.98, 0.0)
        assertFalse(niuBasemapCovers(tile, outside, NIU_BASEMAP_FOLLOW_MARGIN))
        assertEquals(
            NiuBasemapRefreshReason.OUT_OF_COVERAGE,
            niuBasemapFollowRefreshReason(tile, camera, outside, 0.0, 90.0, 90.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.OUT_OF_COVERAGE,
            niuBasemapFollowRefreshReason(tile, camera, outside, 0.0, 90.0, 90.0, preloadEnabled = false),
        )
    }

    @Test fun eightDirectionBoundariesRefreshEarlyOnlyWhenPreloadEnabled() {
        val tile = tileAt(base)
        val camera = cameraFor(base, 0.0)
        val centeredMargins = niuBasemapDirectionMarginsPx(tile, base, 0.0)
        assertEquals(8, centeredMargins.size)
        for ((index, margin) in centeredMargins.withIndex()) {
            if (index % 2 == 0) assertEquals(halfSide, margin, 0.5)
            else assertEquals(halfSide * Math.sqrt(2.0), margin, 0.5)
        }
        assertEquals(1.0, niuBasemapMinCoverageFraction(tile, base, 0.0), 0.002)

        val earlyDirections = listOf(
            0.42 to 0.0, 0.42 to 0.42, 0.0 to 0.42, -0.42 to 0.42,
            -0.42 to 0.0, -0.42 to -0.42, 0.0 to -0.42, 0.42 to -0.42,
        )
        for ((east, north) in earlyDirections) {
            val position = movedFromBase(east, north)
            val fraction = niuBasemapMinCoverageFraction(tile, position, 0.0)
            assertEquals(1.0 - maxOf(abs(east), abs(north)), fraction, 0.01)
            assertTrue(niuBasemapCovers(tile, position, NIU_BASEMAP_LEGACY_REFRESH_MARGIN))
            assertEquals(
                NiuBasemapRefreshReason.EDGE_MARGIN,
                niuBasemapFollowRefreshReason(tile, camera, position, 0.0, 0.0, 0.0, preloadEnabled = true),
            )
            assertEquals(
                NiuBasemapRefreshReason.NONE,
                niuBasemapFollowRefreshReason(tile, camera, position, 0.0, 0.0, 0.0, preloadEnabled = false),
            )
        }

        // Past the legacy band but still covered: enabled preloads, disabled follows the old rule.
        for ((east, north) in listOf(0.47 to 0.0, 0.47 to 0.47, 0.0 to -0.47, -0.47 to 0.47)) {
            val position = movedFromBase(east, north)
            assertTrue(niuBasemapCovers(tile, position, NIU_BASEMAP_FOLLOW_MARGIN))
            assertEquals(
                NiuBasemapRefreshReason.EDGE_MARGIN,
                niuBasemapFollowRefreshReason(tile, camera, position, 0.0, 0.0, 0.0, preloadEnabled = true),
            )
            assertEquals(
                NiuBasemapRefreshReason.OUT_OF_COVERAGE,
                niuBasemapFollowRefreshReason(tile, camera, position, 0.0, 0.0, 0.0, preloadEnabled = false),
            )
        }

        val eastPosition = movedFromBase(0.42, 0.0)
        val headingNorth = niuBasemapDirectionMarginsPx(tile, eastPosition, 0.0)
        val headingRotated = niuBasemapDirectionMarginsPx(tile, eastPosition, 22.5)
        assertEquals(0.58, headingNorth[2] / halfSide, 0.01)
        assertTrue(headingRotated.minOrNull()!! > headingNorth.minOrNull()!!)
        assertTrue(
            niuBasemapMinCoverageFraction(tile, eastPosition, 22.5) >
                niuBasemapMinCoverageFraction(tile, eastPosition, 0.0),
        )
    }

    @Test fun headingChangeAndSpeedRaisePreloadThreshold() {
        val tile = tileAt(base)
        val camera = cameraFor(base, 0.0)
        val offset = movedFromBase(0.18, 0.0)
        assertEquals(0.82, niuBasemapMinCoverageFraction(tile, offset, 90.0), 0.01)
        assertEquals(
            NiuBasemapRefreshReason.NONE,
            niuBasemapFollowRefreshReason(tile, camera, offset, 0.0, 90.0, 90.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.HEADING_TURN,
            niuBasemapFollowRefreshReason(tile, camera, offset, 0.0, 130.0, 90.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.NONE,
            niuBasemapFollowRefreshReason(tile, camera, offset, 0.0, 130.0, 90.0, preloadEnabled = false),
        )
        assertEquals(40.0, niuBasemapHeadingDeltaDeg(130.0, 90.0), 1e-6)
        assertEquals(20.0, niuBasemapHeadingDeltaDeg(350.0, 10.0), 1e-6)
        assertEquals(20.0, niuBasemapHeadingDeltaDeg(10.0, 350.0), 1e-6)
        assertEquals(180.0, niuBasemapHeadingDeltaDeg(0.0, 180.0), 1e-6)
        assertEquals(0.0, niuBasemapHeadingDeltaDeg(null, 10.0), 1e-6)

        val slow = niuBasemapPreloadEdgeFraction(0.0, base.latitude, zoom, 1024, 1024)
        val city = niuBasemapPreloadEdgeFraction(25.0, base.latitude, zoom, 1024, 1024)
        val fast = niuBasemapPreloadEdgeFraction(60.0, base.latitude, zoom, 1024, 1024)
        val capped = niuBasemapPreloadEdgeFraction(500.0, base.latitude, zoom, 1024, 1024)
        assertEquals(NIU_BASEMAP_PRELOAD_BASE_FRACTION, slow, 1e-9)
        assertTrue(city > slow && fast > city)
        assertTrue(capped <= NIU_BASEMAP_PRELOAD_MAX_FRACTION + 1e-9)
        assertEquals(slow, niuBasemapPreloadEdgeFraction(null, base.latitude, zoom, 1024, 1024), 1e-9)
        assertEquals(slow, niuBasemapPreloadEdgeFraction(Double.NaN, base.latitude, zoom, 1024, 1024), 1e-9)
        assertEquals(slow, niuBasemapPreloadEdgeFraction(-10.0, base.latitude, zoom, 1024, 1024), 1e-9)
    }

    @Test fun lateResultGuardsRejectMismatchedOutOfRangeAndFartherTiles() {
        val currentPos = movedFromBase(0.20, 0.0)
        val current = tileAt(currentPos)
        val oldCenteredResult = tileAt(base)
        val freshResult = tileAt(currentPos)

        assertEquals(
            NiuBasemapResultDecision.ACCEPT,
            niuBasemapResultDecision(freshResult, current, currentPos, expectedFollowing = true),
        )
        assertEquals(
            NiuBasemapResultDecision.REJECT_FARTHER_THAN_CURRENT,
            niuBasemapResultDecision(oldCenteredResult, current, currentPos, expectedFollowing = true),
        )
        assertEquals(
            NiuBasemapResultDecision.REJECT_MISMATCH,
            niuBasemapResultDecision(
                tileAt(currentPos, following = false), current, currentPos, expectedFollowing = true,
            ),
        )
        assertEquals(
            NiuBasemapResultDecision.REJECT_MISMATCH,
            niuBasemapResultDecision(freshResult, null, currentPos, expectedFollowing = false),
        )

        val farPosition = movedFromBase(0.98, 0.0)
        assertEquals(
            NiuBasemapResultDecision.REJECT_OUT_OF_COVERAGE,
            niuBasemapResultDecision(oldCenteredResult, null, farPosition, expectedFollowing = true),
        )
        val tooFarPosition = movedFromBase(0.80, 0.0)
        assertEquals(
            NiuBasemapResultDecision.REJECT_TOO_FAR,
            niuBasemapResultDecision(oldCenteredResult, null, tooFarPosition, expectedFollowing = true),
        )
        val overview = NiuBasemapGeometry(niuWgs84ToGcj02(base), 13, 1024, 760, isFollowing = false)
        assertEquals(
            NiuBasemapResultDecision.ACCEPT,
            niuBasemapResultDecision(overview, null, null, expectedFollowing = false),
        )
        assertEquals(
            NiuBasemapResultDecision.REJECT_OUT_OF_COVERAGE,
            niuBasemapResultDecision(freshResult, null, null, expectedFollowing = true),
        )
    }

    @Test fun geometryMismatchAndMissingTileAlwaysRequestRefresh() {
        val camera = cameraFor(base, 0.0)
        val tile = tileAt(base)
        assertEquals(
            NiuBasemapRefreshReason.TILE_MISMATCH,
            niuBasemapFollowRefreshReason(tile, camera.copy(zoom = 16), base, 0.0, 0.0, 0.0, preloadEnabled = true),
        )
        assertEquals(
            NiuBasemapRefreshReason.TILE_MISMATCH,
            niuBasemapFollowRefreshReason(
                tile.copy(widthPx = 760, heightPx = 760), camera, base, 0.0, 0.0, 0.0, preloadEnabled = false,
            ),
        )
        assertEquals(
            NiuBasemapRefreshReason.TILE_MISMATCH,
            niuBasemapFollowRefreshReason(
                tileAt(base, following = false), camera, base, 0.0, 0.0, 0.0, preloadEnabled = true,
            ),
        )
        assertEquals(
            NiuBasemapRefreshReason.NO_TILE,
            niuBasemapFollowRefreshReason(null, camera, base, 0.0, 0.0, 0.0, preloadEnabled = true),
        )
    }

    @Test fun xOffsetJustPastLegacyThresholdRefreshesForAllSpeedsAndHeadings() {
        val tile = tileAt(base)
        assertEquals(1024, tile.widthPx)
        assertEquals(1024, tile.heightPx)
        val moved = movedFromBase(240.0 / halfSide, 0.0)
        val movedWorld = niuProjectMercator(niuWgs84ToGcj02(moved), zoom)
        val centerWorld = niuProjectMercator(tile.centerGcj, zoom)
        assertEquals(240.0, movedWorld.x - centerWorld.x, 0.05)
        assertEquals(0.0, movedWorld.y - centerWorld.y, 0.05)
        assertTrue(niuBasemapCovers(tile, moved, NIU_BASEMAP_FOLLOW_MARGIN))
        assertFalse(niuBasemapCovers(tile, moved, NIU_BASEMAP_LEGACY_REFRESH_MARGIN))

        for (speed in listOf(0.0, 15.0)) {
            val camera = niuBasemapFollowCamera(base, speed)
            assertEquals(1024, camera.widthPx)
            assertEquals(1024, camera.heightPx)
            for (heading in listOf(0.0, 22.5, 90.0)) {
                assertEquals(
                    NiuBasemapRefreshReason.EDGE_MARGIN,
                    niuBasemapFollowRefreshReason(
                        tile, camera, moved, speed, heading, heading, preloadEnabled = true,
                    ),
                )
                assertEquals(
                    NiuBasemapRefreshReason.OUT_OF_COVERAGE,
                    niuBasemapFollowRefreshReason(
                        tile, camera, moved, speed, heading, heading, preloadEnabled = false,
                    ),
                )
                assertEquals(
                    NiuBasemapRefreshReason.NONE,
                    niuBasemapFollowRefreshReason(
                        tile, camera, base, speed, heading, heading, preloadEnabled = true,
                    ),
                )
                assertEquals(
                    NiuBasemapRefreshReason.NONE,
                    niuBasemapFollowRefreshReason(
                        tile, camera, base, speed, heading, heading, preloadEnabled = false,
                    ),
                )
            }
        }
    }

    @Test fun weakNetworkBackoffStartsAtFourSecondsCapsAtSixtyAndHonorsGlobalThrottle() {
        assertEquals(0L, niuBasemapFailureBackoffMs(0))
        assertEquals(0L, niuBasemapFailureBackoffMs(-2))
        val waits = (1..8).map { niuBasemapFailureBackoffMs(it) }
        assertEquals(
            listOf(4_000L, 8_000L, 16_000L, 32_000L, 60_000L, 60_000L, 60_000L, 60_000L),
            waits,
        )
        for (index in 1 until waits.size) assertTrue(waits[index] >= waits[index - 1])
        assertTrue(waits.all { it in NIU_BASEMAP_PRELOAD_RETRY_BASE_MS..NIU_BASEMAP_MAX_ERROR_BACKOFF_MS })
        assertEquals(NIU_BASEMAP_PRELOAD_RETRY_BASE_MS, waits.first())

        // Disabled preload keeps the original fixed 15s failure wait.
        assertEquals(15_000L, NIU_BASEMAP_ERROR_BACKOFF_MS)
        assertTrue(NIU_BASEMAP_ERROR_BACKOFF_MS > waits.first())

        // The first 4s backoff still lands inside the global 6s request throttle.
        val firstAttemptAt = 100_000L + niuBasemapFailureBackoffMs(1)
        assertEquals(2_000L, niuBasemapThrottleWaitMs(100_000L, firstAttemptAt))
        assertEquals(
            NIU_BASEMAP_MIN_INTERVAL_MS,
            maxOf(niuBasemapFailureBackoffMs(1), NIU_BASEMAP_MIN_INTERVAL_MS),
        )

        assertEquals(NIU_BASEMAP_MIN_INTERVAL_MS, niuBasemapThrottleWaitMs(100_000L, 100_000L))
        assertEquals(3_000L, niuBasemapThrottleWaitMs(100_000L, 103_000L))
        assertEquals(0L, niuBasemapThrottleWaitMs(100_000L, 106_000L))
        assertEquals(0L, niuBasemapThrottleWaitMs(100_000L, 160_000L))
        assertEquals(500L, niuBasemapThrottleWaitMs(100_000L, 100_500L, minIntervalMs = 1_000L))
        assertEquals(0L, niuBasemapThrottleWaitMs(0L, 10_000L))
    }

    @Test fun failureStatusKeepsCurrentTileAndAvoidsFalseRouteFallbackHint() {
        val withTile = niuBasemapFailureStatus(existingTileUsable = true, preRoute = false)
        assertFalse(withTile.contains("路线示意"))
        assertTrue(withTile.contains("保留当前底图"))
        val preRouteWithTile = niuBasemapFailureStatus(existingTileUsable = true, preRoute = true)
        assertFalse(preRouteWithTile.contains("路线示意"))
        assertTrue(preRouteWithTile.contains("保留当前底图"))
        val noTileRoute = niuBasemapFailureStatus(existingTileUsable = false, preRoute = false)
        assertTrue(noTileRoute.contains("已显示路线示意"))
        val noTilePreRoute = niuBasemapFailureStatus(existingTileUsable = false, preRoute = true)
        assertTrue(noTilePreRoute.contains("网络"))
    }
}
