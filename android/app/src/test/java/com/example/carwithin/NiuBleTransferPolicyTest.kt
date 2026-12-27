package com.example.carwithin

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleTransferPolicyTest {
    private val firstDigest = "a".repeat(64)
    private val secondDigest = "b".repeat(64)

    @Test fun defaultsAreProtocolSpecificAndCompatibilityTimingIsEditable() {
        val p20 = niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20)
        assertEquals(NiuBleTransferMode.AUTO, p20.mode)
        assertTrue(p20.autoFallbackOnAckTimeout)
        assertFalse(p20.autoNavigationEntryExit)
        assertFalse(p20.staticKeepAlive)
        assertEquals(2_000, p20.staticKeepAliveIntervalMs)
        assertFalse(p20.overlayCleanupEnabled)
        assertEquals(5_000, p20.overlayCleanupIntervalMs)
        assertEquals(3_500, p20.compatImageLimitBytes)
        assertEquals(1_300, p20.firstImageWaitMs)
        assertEquals(150, p20.infoOffsetMs)
        assertEquals(240, p20.firstChunkOffsetMs)
        assertEquals(16, p20.chunkIntervalMs)
        assertEquals(450, p20.refreshIntervalMs)
        assertEquals(1_000, p20.receiptTimeoutMs)
        assertNull(p20.validationMessage())

        val p21 = niuBleDefaultTransferConfig(NiuPhotoModel.NXT2_CITI_2026, 21)
        assertTrue(p21.autoFallbackOnAckTimeout)
        assertEquals(1_000, p21.firstImageWaitMs)
        assertEquals(160, p21.infoOffsetMs)
        assertEquals(260, p21.firstChunkOffsetMs)
        assertEquals(18, p21.chunkIntervalMs)
        assertEquals(2_000, p21.refreshIntervalMs)
        assertEquals(3_000, p21.receiptTimeoutMs)
        assertEquals(3_500, p21.compatImageLimitBytes)
        assertFalse(p21.overlayCleanupEnabled)
        assertNull(p21.validationMessage())
    }

    @Test fun autoResolverDefaultsFollowAllElevenModelsAndIgnoreLegacyConfirmedStrategy() {
        // All built-in models default to AUTO with same-version fallback enabled.
        for (model in NiuPhotoModel.entries) {
            for (protocol in listOf(20, 21)) {
                val config = niuBleDefaultTransferConfig(model, protocol)
                assertEquals(model.name, NiuBleTransferMode.AUTO, config.mode)
                assertTrue(model.name, config.autoFallbackOnAckTimeout)
            }
        }
        // Bluetooth 20 standard-first models.
        for (model in listOf(NiuPhotoModel.WIND, NiuPhotoModel.FX_WIND, NiuPhotoModel.FS_CITI_2026, NiuPhotoModel.NLT_CITI_2025, NiuPhotoModel.NST_SPORT_2025)) {
            val decision = niuBleResolveTransferStrategy(niuBleDefaultTransferConfig(model, 20), model, 20)
            assertEquals(model.name, NiuBleTransferStrategy.STANDARD, decision.strategy)
            assertFalse(decision.manual)
            assertFalse(decision.confirmed)
            assertTrue(decision.autoFallbackAvailable)
        }
        // Bluetooth 21 standard-first models.
        for (model in listOf(
            NiuPhotoModel.MT_SPORT_2026,
            NiuPhotoModel.NST_CITI_2026,
            NiuPhotoModel.NL_CITI_2025,
            NiuPhotoModel.NXT2_CITI_2026,
            NiuPhotoModel.NXT2_SPORT_2026,
            NiuPhotoModel.NX_MARATHON_2026,
        )) {
            val decision = niuBleResolveTransferStrategy(niuBleDefaultTransferConfig(model, 21), model, 21)
            assertEquals(model.name, NiuBleTransferStrategy.STANDARD, decision.strategy)
            assertFalse(decision.manual)
            assertTrue(decision.autoFallbackAvailable)
        }
        val marathon = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.NX_MARATHON_2026, 21),
            NiuPhotoModel.NX_MARATHON_2026,
            21,
        )
        assertTrue(marathon.reason.contains("NX 马拉松"))
        assertTrue(marathon.reason.contains("标准优先"))
        val nxt2 = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.NXT2_CITI_2026, 21),
            NiuPhotoModel.NXT2_CITI_2026,
            21,
        )
        assertTrue(nxt2.reason.contains("NXT2"))
        // Dual-version models are standard-first on both live protocols.
        for (model in listOf(NiuPhotoModel.FXT_SPORT, NiuPhotoModel.NXT_SPORT)) {
            for (protocol in listOf(20, 21)) {
                val decision = niuBleResolveTransferStrategy(
                    niuBleDefaultTransferConfig(model, protocol), model, protocol,
                )
                assertEquals("${model.name} v$protocol", NiuBleTransferStrategy.STANDARD, decision.strategy)
                assertTrue(decision.reason.contains("双版本"))
            }
        }
        // Bluetooth 20 compatible-first models.
        for (model in listOf(NiuPhotoModel.NX_WIND_PLUS, NiuPhotoModel.FX_WIND_PLUS, NiuPhotoModel.PLAY)) {
            val decision = niuBleResolveTransferStrategy(niuBleDefaultTransferConfig(model, 20), model, 20)
            assertEquals(model.name, NiuBleTransferStrategy.COMPATIBLE, decision.strategy)
            assertFalse(decision.manual)
            assertFalse(decision.confirmed)
            assertTrue(decision.autoFallbackAvailable)
            assertTrue(decision.reason.contains("兼容优先"))
            if (model == NiuPhotoModel.PLAY) assertTrue(decision.reason.contains("NXT Play"))
            if (model.isUnverifiedNew) assertTrue(decision.reason.contains("未验证"))
        }
        val wind20 = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20), NiuPhotoModel.WIND, 20,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, wind20.strategy)

        // Legacy remembered strategy is never authoritative for AUTO.
        val legacyConfirmedCompat = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                confirmedStrategy = NiuBleTransferStrategy.COMPATIBLE,
            ),
            NiuPhotoModel.WIND,
            20,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, legacyConfirmedCompat.strategy)
        assertFalse(legacyConfirmedCompat.confirmed)
        val legacyConfirmedStandard = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(
                confirmedStrategy = NiuBleTransferStrategy.STANDARD,
            ),
            NiuPhotoModel.PLAY,
            20,
        )
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, legacyConfirmedStandard.strategy)
        assertFalse(legacyConfirmedStandard.confirmed)

        // Manual modes override the auto table and keep editable behavior.
        val manualPlay = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(mode = NiuBleTransferMode.STANDARD),
            NiuPhotoModel.PLAY,
            20,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, manualPlay.strategy)
        assertTrue(manualPlay.manual)
        assertFalse(manualPlay.autoFallbackAvailable)
        val manualWind = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(mode = NiuBleTransferMode.COMPATIBLE),
            NiuPhotoModel.WIND,
            20,
        )
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, manualWind.strategy)
        assertTrue(manualWind.manual)

        // A real same-version switch overrides the table in either direction and disables more fallback.
        val switchedToStandard = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(mode = NiuBleTransferMode.AUTO),
            NiuPhotoModel.PLAY,
            20,
            autoSwitchedStrategy = NiuBleTransferStrategy.STANDARD,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, switchedToStandard.strategy)
        assertFalse(switchedToStandard.autoFallbackAvailable)
        val switchedToCompat = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20),
            NiuPhotoModel.WIND,
            20,
            autoSwitchedStrategy = NiuBleTransferStrategy.COMPATIBLE,
        )
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, switchedToCompat.strategy)
        assertFalse(switchedToCompat.autoFallbackAvailable)
        assertEquals(
            NiuBleTransferStrategy.STANDARD,
            niuBleResolveTransferStrategy(
                niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20),
                NiuPhotoModel.PLAY,
                20,
                autoSwitchedToStandard = true,
            ).strategy,
        )
        assertEquals(
            NiuBleTransferStrategy.COMPATIBLE,
            niuBleResolveTransferStrategy(
                niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20),
                NiuPhotoModel.WIND,
                20,
                autoSwitchedToCompat = true,
            ).strategy,
        )
    }

    @Test fun manualModesOverrideModelDefaultsAndOtherProtocolsStayUnaffected() {
        val playStandard = niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(
            mode = NiuBleTransferMode.STANDARD,
        )
        val standard = niuBleResolveTransferStrategy(playStandard, NiuPhotoModel.PLAY, 20)
        assertEquals(NiuBleTransferStrategy.STANDARD, standard.strategy)
        assertTrue(standard.manual)
        assertFalse(standard.autoFallbackAvailable)

        val windCompat = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
            mode = NiuBleTransferMode.COMPATIBLE,
        )
        val compat = niuBleResolveTransferStrategy(windCompat, NiuPhotoModel.WIND, 20)
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, compat.strategy)
        assertTrue(compat.manual)

        val legacy = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 10).copy(autoFallbackOnAckTimeout = true),
            NiuPhotoModel.WIND,
            10,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, legacy.strategy)
        assertFalse(legacy.autoFallbackAvailable)
    }

    @Test fun autoFallbackIsOfferedOnlyForAutoModeWithFlagAndLiveVersion() {
        val base = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20)
        assertTrue(niuBleResolveTransferStrategy(base, NiuPhotoModel.WIND, 20).autoFallbackAvailable)
        assertTrue(
            niuBleResolveTransferStrategy(
                base.copy(autoFallbackOnAckTimeout = false),
                NiuPhotoModel.WIND,
                20,
            ).autoFallbackAvailable == false,
        )
        assertTrue(
            niuBleResolveTransferStrategy(
                base.copy(mode = NiuBleTransferMode.STANDARD),
                NiuPhotoModel.WIND,
                20,
            ).autoFallbackAvailable == false,
        )
        assertTrue(
            niuBleResolveTransferStrategy(
                base.copy(mode = NiuBleTransferMode.COMPATIBLE),
                NiuPhotoModel.WIND,
                20,
            ).autoFallbackAvailable == false,
        )
        // PLAY is compatible-first now and still supports same-version fallback in AUTO.
        val play = niuBleResolveTransferStrategy(
            niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20),
            NiuPhotoModel.PLAY,
            20,
        )
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, play.strategy)
        assertTrue(play.autoFallbackAvailable)
        assertFalse(
            niuBleResolveTransferStrategy(
                niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(autoFallbackOnAckTimeout = false),
                NiuPhotoModel.PLAY,
                20,
            ).autoFallbackAvailable,
        )
        assertFalse(
            niuBleResolveTransferStrategy(
                base.copy(autoFallbackOnAckTimeout = true),
                NiuPhotoModel.WIND,
                10,
            ).autoFallbackAvailable,
        )
    }

    @Test fun versionMismatchAndSwitchHelpersGuardBothDirections() {
        val digest = firstDigest
        // Explicit built-in versions mismatch either direction; matching or dual-version models do not.
        assertEquals(
            NiuBleVersionMismatch(NiuPhotoModel.WIND, 20, 21),
            niuBleVersionMismatch(NiuPhotoModel.WIND, null, 21),
        )
        assertNull(niuBleVersionMismatch(NiuPhotoModel.WIND, null, 20))
        assertNull(niuBleVersionMismatch(NiuPhotoModel.NXT2_CITI_2026, null, 21))
        assertEquals(
            NiuBleVersionMismatch(NiuPhotoModel.NX_MARATHON_2026, 21, 20),
            niuBleVersionMismatch(NiuPhotoModel.NX_MARATHON_2026, null, 20),
        )
        assertNull(niuBleVersionMismatch(NiuPhotoModel.NX_MARATHON_2026, null, 21))
        assertNull(niuBleVersionMismatch(NiuPhotoModel.FXT_SPORT, null, 21))
        assertNull(niuBleVersionMismatch(NiuPhotoModel.NXT_SPORT, null, 20))
        assertNull(niuBleVersionMismatch(null, null, 21))
        assertNull(niuBleVersionMismatch(NiuPhotoModel.WIND, null, 10))

        // A custom preset's selected version controls both mismatch directions.
        val custom21 = NiuBleCustomPreset(
            baseModel = NiuPhotoModel.WIND,
            version = 21,
            mode20 = NiuBleTransferMode.STANDARD,
            mode21 = NiuBleTransferMode.AUTO,
        )
        assertEquals(
            NiuBleVersionMismatch(NiuPhotoModel.WIND, 21, 20),
            niuBleVersionMismatch(NiuPhotoModel.WIND, custom21, 20),
        )
        assertNull(niuBleVersionMismatch(NiuPhotoModel.WIND, custom21, 21))
        assertEquals(
            NiuBleVersionMismatch(NiuPhotoModel.FXT_SPORT, 21, 20),
            niuBleVersionMismatch(NiuPhotoModel.FXT_SPORT, custom21.copy(baseModel = NiuPhotoModel.FXT_SPORT), 20),
        )
        // A custom for another model or invalid version falls back to explicit built-in evidence only.
        assertNull(niuBleVersionMismatch(NiuPhotoModel.FXT_SPORT, custom21, 20))

        // Confirmation is bound to same authorized vehicle/device/generation/version.
        assertTrue(
            niuBleVersionSwitchStillValid(
                expectedPeerDigest = digest, currentPeerDigest = digest,
                expectedGeneration = 7L, currentGeneration = 7L,
                expectedLiveVersion = 21, currentLiveVersion = 21,
                authorized = true, sameVehicle = true, sameLiveConnection = true,
            ),
        )
        for (bad in listOf(
            niuBleVersionSwitchStillValid(digest, secondDigest, 7L, 7L, 21, 21, true, true, true),
            niuBleVersionSwitchStillValid(digest, digest, 7L, 8L, 21, 21, true, true, true),
            niuBleVersionSwitchStillValid(digest, digest, 0L, 0L, 21, 20, true, true, true),
            niuBleVersionSwitchStillValid(digest, digest, 7L, 7L, 21, 20, true, true, true),
            niuBleVersionSwitchStillValid(digest, digest, 7L, 7L, 21, 21, false, true, true),
            niuBleVersionSwitchStillValid(digest, digest, 7L, 7L, 21, 21, true, false, true),
            niuBleVersionSwitchStillValid(digest, digest, 7L, 7L, 21, 21, true, true, false),
            niuBleVersionSwitchStillValid("raw-mac", "raw-mac", 7L, 7L, 21, 21, true, true, true),
        )) assertFalse(bad)

        // Confirmed switch keeps the built-in base model but moves custom version + live version mode to AUTO.
        val fresh = niuBleCustomPresetForLiveVersion(null, NiuPhotoModel.WIND, 21)!!
        assertEquals(NiuPhotoModel.WIND, fresh.baseModel)
        assertEquals(21, fresh.version)
        assertEquals(NiuBleTransferMode.AUTO, fresh.modeFor(21))
        val edited = niuBleCustomPresetForLiveVersion(
            NiuBleCustomPreset(
                baseModel = NiuPhotoModel.WIND,
                version = 20,
                mode20 = NiuBleTransferMode.COMPATIBLE,
                mode21 = NiuBleTransferMode.STANDARD,
            ),
            NiuPhotoModel.WIND,
            21,
        )!!
        assertEquals(21, edited.version)
        assertEquals(NiuBleTransferMode.COMPATIBLE, edited.modeFor(20))
        assertEquals(NiuBleTransferMode.AUTO, edited.modeFor(21))
        assertNull(niuBleCustomPresetForLiveVersion(null, NiuPhotoModel.WIND, 10))
    }

    @Test fun selectionVersionConfirmationRequiresLiveGattAndUnchangedSelection() {
        val digest = firstDigest
        val mismatch = niuBleVersionMismatch(NiuPhotoModel.WIND, null, 21)!!
        val custom = NiuBleCustomPreset(
            baseModel = NiuPhotoModel.WIND,
            version = 20,
            mode20 = NiuBleTransferMode.STANDARD,
        )
        val customMismatch = niuBleVersionMismatch(NiuPhotoModel.WIND, custom, 21)!!
        assertTrue(
            niuBleSelectionVersionSwitchStillValid(
                expectedPeerDigest = digest, currentPeerDigest = digest,
                expectedGeneration = 7L, currentGeneration = 7L,
                expectedLiveVersion = 21, currentLiveVersion = 21,
                sameVehicle = true, sameLiveConnection = true,
                currentModelMatches = true, currentSelectionMatches = true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, secondDigest, 7L, 7L, 21, 21, true, true, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 8L, 21, 21, true, true, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 0L, 0L, 21, 21, true, true, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 7L, 21, 20, true, true, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 7L, 21, 21, false, true, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 7L, 21, 21, true, false, true, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 7L, 21, 21, true, true, false, true,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                digest, digest, 7L, 7L, 21, 21, true, true, true, false,
            ),
        )
        assertFalse(
            niuBleSelectionVersionSwitchStillValid(
                "raw-mac", "raw-mac", 7L, 7L, 21, 21, true, true, true, true,
            ),
        )

        assertTrue(niuBleVersionSelectionStillMatches(mismatch, null, NiuPhotoModel.WIND, null))
        assertFalse(niuBleVersionSelectionStillMatches(mismatch, null, NiuPhotoModel.MT_SPORT_2026, null))
        assertFalse(niuBleVersionSelectionStillMatches(mismatch, null, NiuPhotoModel.WIND, custom))
        assertTrue(niuBleVersionSelectionStillMatches(customMismatch, custom, NiuPhotoModel.WIND, custom))
        assertFalse(
            niuBleVersionSelectionStillMatches(
                customMismatch,
                custom,
                NiuPhotoModel.WIND,
                custom.copy(version = 21),
            ),
        )
        assertFalse(
            niuBleVersionSelectionStillMatches(
                customMismatch,
                custom,
                NiuPhotoModel.WIND,
                custom.copy(mode20 = NiuBleTransferMode.AUTO),
            ),
        )
    }

    @Test fun selectionPromptRequiresMatchingCurrentVehicleSelectedDeviceAndLiveGatt() {
        val mac = "AA:BB:CC:DD:EE:FF"
        val credentials = NiuKqiCredentials(mac, "synthetic-secret", protocolVersion = 20)
        val vehicleDigest = niuCurrentVehicleDigest(credentials)!!
        val live = NiuLiveConnectionContext(peer = mac, generation = 3L, protocolVersion = 21)
        assertEquals(
            live,
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.WIND, null, vehicleDigest, credentials, listOf(live),
            ),
        )
        assertEquals(
            live,
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.FXT_SPORT,
                NiuBleCustomPreset(NiuPhotoModel.FXT_SPORT, 20),
                vehicleDigest,
                credentials,
                listOf(live),
            ),
        )
        assertNull(
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.WIND, null, secondDigest, credentials, listOf(live),
            ),
        )
        assertNull(
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.WIND, null, vehicleDigest, credentials,
                listOf(live.copy(protocolVersion = 20)),
            ),
        )
        assertNull(
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.WIND, null, vehicleDigest, credentials,
                listOf(live.copy(protocolVersion = 10)),
            ),
        )
        assertNull(
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.FXT_SPORT, null, vehicleDigest, credentials, listOf(live),
            ),
        )
        val otherVehicle = NiuKqiCredentials(
            "11:22:33:44:55:66", "synthetic-secret", protocolVersion = 20,
        )
        assertNull(
            niuBleSelectionVersionMismatchContext(
                NiuPhotoModel.WIND, null, niuCurrentVehicleDigest(otherVehicle), otherVehicle, listOf(live),
            ),
        )
        val mismatch = niuBleVersionMismatch(NiuPhotoModel.WIND, null, 21)!!
        val identity = niuBleVersionGateIdentity(mismatch, vehicleDigest, null)
        assertEquals(identity, niuBleVersionGateIdentity(mismatch, vehicleDigest, null))
        assertTrue(
            niuBleVersionGateKey(mismatch, live, vehicleDigest, null)
                .contains("builtin"),
        )
        assertTrue(
            niuBleVersionGateKey(
                niuBleVersionMismatch(NiuPhotoModel.WIND, NiuBleCustomPreset(NiuPhotoModel.WIND, 20), 21)!!,
                live,
                vehicleDigest,
                NiuBleCustomPreset(NiuPhotoModel.WIND, 20),
            ).contains("custom"),
        )
    }

    @Test fun validationAndSanitizeEnforceRangesAndTimingOrder() {
        val badRange = NiuBleTransferConfig(
            staticKeepAliveIntervalMs = 10,
            overlayCleanupIntervalMs = 100,
            compatImageLimitBytes = 9_999,
            firstImageWaitMs = 20_000,
            infoOffsetMs = 6_000,
            firstChunkOffsetMs = 6_000,
            chunkIntervalMs = 0,
            refreshIntervalMs = -1,
            receiptTimeoutMs = 10,
        )
        assertNotNull(badRange.validationMessage())
        val safe = badRange.sanitized(21)
        assertNull(safe.validationMessage())
        assertEquals(2_000, safe.staticKeepAliveIntervalMs)
        assertEquals(5_000, safe.overlayCleanupIntervalMs)
        assertEquals(3_500, safe.compatImageLimitBytes)
        assertEquals(1_000, safe.firstImageWaitMs)
        assertEquals(160, safe.infoOffsetMs)
        assertEquals(260, safe.firstChunkOffsetMs)
        assertEquals(18, safe.chunkIntervalMs)
        assertEquals(2_000, safe.refreshIntervalMs)
        assertEquals(3_000, safe.receiptTimeoutMs)

        val badOrder = niuBleDefaultTransferConfig(null, 21).copy(infoOffsetMs = 300, firstChunkOffsetMs = 300)
        assertTrue(badOrder.validationMessage()!!.contains("小于"))
        val ordered = badOrder.sanitized(21)
        assertTrue(ordered.infoOffsetMs < ordered.firstChunkOffsetMs)
        assertNull(ordered.validationMessage())

        val lowRefresh = niuBleDefaultTransferConfig(null, 20).copy(refreshIntervalMs = 99)
        assertNotNull(lowRefresh.validationMessage())
        assertNull(niuBleDefaultTransferConfig(null, 20).copy(refreshIntervalMs = 100).validationMessage())
        val zeroFirstChunk = niuBleDefaultTransferConfig(null, 21).copy(infoOffsetMs = 0, firstChunkOffsetMs = 0)
        assertNotNull(zeroFirstChunk.validationMessage())
    }

    @Test fun codecRoundTripsAndRejectsCorruptOrInapplicableFields() {
            val config = NiuBleTransferConfig(
            mode = NiuBleTransferMode.COMPATIBLE,
            autoFallbackOnAckTimeout = true,
            autoNavigationEntryExit = true,
            staticKeepAlive = true,
            staticKeepAliveIntervalMs = 2_500,
            overlayCleanupEnabled = true,
            overlayCleanupIntervalMs = 6_000,
            compatImageLimitBytes = 6_144,
            firstImageWaitMs = 1_200,
            infoOffsetMs = 170,
            firstChunkOffsetMs = 280,
            chunkIntervalMs = 20,
            refreshIntervalMs = 2_200,
            receiptTimeoutMs = 3_500,
            confirmedStrategy = NiuBleTransferStrategy.COMPATIBLE,
        )
        val raw = NiuBleTransferConfigCodec.encode(config)
        assertEquals(config, NiuBleTransferConfigCodec.decode(raw, 21))

        val decoded20 = NiuBleTransferConfigCodec.decode(raw, 20)
        assertFalse(decoded20.autoNavigationEntryExit)
        assertFalse(decoded20.overlayCleanupEnabled)
        assertEquals(1_200, decoded20.firstImageWaitMs)

        assertEquals(niuBleDefaultTransferConfig(null, 21), NiuBleTransferConfigCodec.decode("bad", 21))
        val corrupt = raw.replace("compatLimit=6144", "compatLimit=1")
        val safe = NiuBleTransferConfigCodec.decode(corrupt, 21)
        assertEquals(3_500, safe.compatImageLimitBytes)
    }

    @Test fun storeIsolatesDigestModelAndProtocolAndForgetClearsOnlyThatDevice() {
        val prefs = MemoryPrefs()
        val first = NiuBlePreset(firstDigest, "仪表一")
        val second = NiuBlePreset(secondDigest, "仪表二")
        NiuBlePresets.select(prefs, first)
        NiuBlePresets.select(prefs, second)
        val wind20 = NiuBleTransferConfig(mode = NiuBleTransferMode.STANDARD, firstImageWaitMs = 1_400)
        val wind21 = NiuBleTransferConfig(mode = NiuBleTransferMode.COMPATIBLE, firstImageWaitMs = 1_100)
        val play20 = NiuBleTransferConfig(mode = NiuBleTransferMode.COMPATIBLE, firstImageWaitMs = 1_350)
        val other20 = NiuBleTransferConfig(mode = NiuBleTransferMode.STANDARD, firstImageWaitMs = 1_450)
        val nxPlus20 = NiuBleTransferConfig(mode = NiuBleTransferMode.COMPATIBLE, firstImageWaitMs = 1_250)
        val fxPlus20 = NiuBleTransferConfig(mode = NiuBleTransferMode.COMPATIBLE, firstImageWaitMs = 1_260)
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.WIND, 20, wind20))
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.WIND, 21, wind21))
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.PLAY, 20, play20))
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.NX_WIND_PLUS, 20, nxPlus20))
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.FX_WIND_PLUS, 20, fxPlus20))
        assertTrue(NiuBleTransferConfigStore.save(prefs, secondDigest, NiuPhotoModel.WIND, 20, other20))

        assertEquals(wind20, NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.WIND, 20))
        assertEquals(wind21, NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.WIND, 21))
        assertEquals(play20, NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.PLAY, 20))
        assertEquals(nxPlus20, NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.NX_WIND_PLUS, 20))
        assertEquals(fxPlus20, NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.FX_WIND_PLUS, 20))
        assertEquals(other20, NiuBleTransferConfigStore.load(prefs, secondDigest, NiuPhotoModel.WIND, 20))
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.NXT_SPORT, 20),
        )
        assertFalse(NiuBleTransferConfigStore.save(prefs, firstDigest, NiuPhotoModel.WIND, 10, wind20))

        NiuBlePresets.forget(prefs, first)
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.WIND, 20),
        )
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.PLAY, 20),
        )
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.NX_WIND_PLUS, 20),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.NX_WIND_PLUS, 20),
        )
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.FX_WIND_PLUS, 20),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.FX_WIND_PLUS, 20),
        )
        assertEquals(other20, NiuBleTransferConfigStore.load(prefs, secondDigest, NiuPhotoModel.WIND, 20))
        assertTrue(prefs.all.keys.none { it.startsWith("meta.transferConfig.$firstDigest.") })
    }

    @Test fun modelAdvancedDefaultsApplyAcrossDevicesAndDeviceOverrideWins() {
        val prefs = MemoryPrefs()
        val model = NiuPhotoModel.NST_CITI_2026
        val modelDefault = NiuBleTransferConfig(
            mode = NiuBleTransferMode.COMPATIBLE,
            autoFallbackOnAckTimeout = false,
            autoNavigationEntryExit = true,
            staticKeepAlive = true,
            staticKeepAliveIntervalMs = 3_200,
            overlayCleanupEnabled = true,
            overlayCleanupIntervalMs = 7_000,
            compatImageLimitBytes = 4_096,
            firstImageWaitMs = 888,
            infoOffsetMs = 111,
            firstChunkOffsetMs = 222,
            chunkIntervalMs = 20,
            refreshIntervalMs = 1_700,
            receiptTimeoutMs = 2_500,
        ).sanitized(21)
        assertTrue(NiuBleTransferConfigStore.saveModel(prefs, model, 21, modelDefault))
        assertEquals(modelDefault, NiuBleTransferConfigStore.modelProfile(prefs, model, 21))
        assertEquals(modelDefault, NiuBleTransferConfigStore.loadModelOrDefault(prefs, model, 21))
        assertEquals(modelDefault, NiuBleTransferConfigStore.load(prefs, "", model, 21))
        assertEquals(modelDefault, NiuBleTransferConfigStore.load(prefs, firstDigest, model, 21))
        assertEquals(
            niuBleDefaultTransferConfig(NiuPhotoModel.FS_CITI_2026, 21),
            NiuBleTransferConfigStore.load(prefs, firstDigest, NiuPhotoModel.FS_CITI_2026, 21),
        )

        val deviceOverride = modelDefault.copy(
            mode = NiuBleTransferMode.STANDARD,
            receiptTimeoutMs = 1_500,
        ).sanitized(21)
        assertTrue(NiuBleTransferConfigStore.save(prefs, firstDigest, model, 21, deviceOverride))
        assertEquals(deviceOverride, NiuBleTransferConfigStore.deviceOverride(prefs, firstDigest, model, 21))
        assertEquals(deviceOverride, NiuBleTransferConfigStore.load(prefs, firstDigest, model, 21))
        assertEquals(modelDefault, NiuBleTransferConfigStore.load(prefs, secondDigest, model, 21))
        assertEquals(modelDefault, NiuBleTransferConfigStore.modelProfile(prefs, model, 21))

        NiuBleTransferConfigStore.clearDeviceOverride(prefs, firstDigest, model, 21)
        assertEquals(modelDefault, NiuBleTransferConfigStore.load(prefs, firstDigest, model, 21))

        assertFalse(NiuBleTransferConfigStore.saveModel(prefs, model, 10, modelDefault))
        val invalidModel = modelDefault.copy(infoOffsetMs = 300, firstChunkOffsetMs = 200)
        assertTrue(NiuBleTransferConfigStore.saveModel(prefs, model, 21, invalidModel))
        // The codec sanitizes invalid offset pairs back to protocol defaults before saving.
        assertEquals(
            modelDefault.copy(infoOffsetMs = 160, firstChunkOffsetMs = 260),
            NiuBleTransferConfigStore.loadModelOrDefault(prefs, model, 21),
        )
        NiuBleTransferConfigStore.clearModel(prefs, model, 21)
        assertEquals(
            niuBleDefaultTransferConfig(model, 21),
            NiuBleTransferConfigStore.load(prefs, firstDigest, model, 21),
        )
    }

    @Test fun entryAndExitReplyTimeoutsAre1500Millis() {
        assertEquals(1_500L, NiuPhotoEntryFrame.ENTRY_REPLY_TIMEOUT_MILLIS)
        assertEquals(1_500L, NiuPhotoEntryFrame.EXIT_REPLY_TIMEOUT_MILLIS)
    }

    @Test fun customVehiclePerProtocolStrategyDoesNotLeakAcrossNegotiatedVersions() {
        val base20 = niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 20).copy(
            staticKeepAlive = true,
            firstImageWaitMs = 1_400,
        )
        val base21 = niuBleDefaultTransferConfig(NiuPhotoModel.PLAY, 21).copy(
            staticKeepAlive = true,
            firstImageWaitMs = 1_400,
        )
        val custom20 = NiuBleCustomPreset(
            baseModel = NiuPhotoModel.PLAY,
            version = 20,
            mode20 = NiuBleTransferMode.STANDARD,
        )
        val applied20 = niuBleApplyCustomPresetStrategy(base20, NiuPhotoModel.PLAY, custom20, 20)
        assertEquals(NiuBleTransferMode.STANDARD, applied20.mode)
        assertTrue(applied20.staticKeepAlive)
        assertEquals(1_400, applied20.firstImageWaitMs)
        val manual20 = niuBleResolveTransferStrategy(applied20, NiuPhotoModel.PLAY, 20)
        assertEquals(NiuBleTransferStrategy.STANDARD, manual20.strategy)
        assertTrue(manual20.manual)

        // Protocol 20 custom strategy is unset for protocol 21: keep original stored/default path.
        assertEquals(base21, niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.PLAY, custom20, 21))
        val default21 = niuBleResolveTransferStrategy(
            niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.PLAY, custom20, 21),
            NiuPhotoModel.PLAY,
            21,
        )
        assertEquals(NiuBleTransferStrategy.STANDARD, default21.strategy)
        assertFalse(default21.manual)

        val both = custom20.withMode(21, NiuBleTransferMode.COMPATIBLE)
        val applied21 = niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.PLAY, both, 21)
        assertEquals(NiuBleTransferMode.COMPATIBLE, applied21.mode)
        val manual21 = niuBleResolveTransferStrategy(applied21, NiuPhotoModel.PLAY, 21)
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, manual21.strategy)
        assertTrue(manual21.manual)
        assertEquals(
            NiuBleTransferMode.STANDARD,
            niuBleApplyCustomPresetStrategy(base20, NiuPhotoModel.PLAY, both, 20).mode,
        )

        // Existing manual strategy for a protocol remains authoritative when custom unset it.
        val manualBase21 = base21.copy(mode = NiuBleTransferMode.STANDARD)
        assertEquals(
            manualBase21,
            niuBleApplyCustomPresetStrategy(manualBase21, NiuPhotoModel.PLAY, custom20, 21),
        )

        // Other models, unsupported protocols and absent custom copies keep the existing path.
        assertEquals(base21, niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.WIND, both, 21))
        assertEquals(base21, niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.PLAY, both, 10))
        assertEquals(base21, niuBleApplyCustomPresetStrategy(base21, NiuPhotoModel.PLAY, null, 21))
    }

    @Test fun keepAliveRequiresEnabledLatestFrameAndConfiguredInterval() {
        assertFalse(niuBleKeepAliveDue(false, true, 10_000, 2_000))
        assertFalse(niuBleKeepAliveDue(true, false, 10_000, 2_000))
        assertFalse(niuBleKeepAliveDue(true, true, 1_999, 2_000))
        assertTrue(niuBleKeepAliveDue(true, true, 2_000, 2_000))
        assertFalse(niuBleKeepAliveDue(true, true, 499, 10))
        assertTrue(niuBleKeepAliveDue(true, true, 500, 10))
    }

    private class MemoryPrefs : SharedPreferences {
        private val values = mutableMapOf<String, Any?>()
        override fun getAll(): MutableMap<String, *> = HashMap(values)
        override fun getString(key: String?, defValue: String?): String? = values[key] as? String ?: defValue
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? = defValues
        override fun getInt(key: String?, defValue: Int): Int = values[key] as? Int ?: defValue
        override fun getLong(key: String?, defValue: Long): Long = values[key] as? Long ?: defValue
        override fun getFloat(key: String?, defValue: Float): Float = values[key] as? Float ?: defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean = values[key] as? Boolean ?: defValue
        override fun contains(key: String?): Boolean = values.containsKey(key)
        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            private val pending = mutableMapOf<String, Any?>()
            private val removed = mutableSetOf<String>()
            private var clearAll = false
            override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }; return this
            }
            override fun putStringSet(key: String?, values: MutableSet<String>?): SharedPreferences.Editor = this
            override fun putInt(key: String?, value: Int): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }; return this
            }
            override fun putLong(key: String?, value: Long): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }; return this
            }
            override fun putFloat(key: String?, value: Float): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }; return this
            }
            override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }; return this
            }
            override fun remove(key: String?): SharedPreferences.Editor {
                key?.let { removed.add(it) }; return this
            }
            override fun clear(): SharedPreferences.Editor { clearAll = true; return this }
            override fun commit(): Boolean {
                if (clearAll) values.clear()
                removed.forEach { values.remove(it) }
                values.putAll(pending)
                return true
            }
            override fun apply() { commit() }
        }
        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
    }
}
