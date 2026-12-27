package com.example.carwithin

import android.content.SharedPreferences
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class NiuAspectCompensationTest {
    private val hyper = InstrumentModel.NIU_NXT_HYPER
    private val other = InstrumentModel.NIU_480
    private val phoneWidth = 1220
    private val phoneHeight = 2656

    @Test
    fun nxtHyperCaptureDefaultUsesPlain336AndLegacy260KeepsCompensation() {
        val hyperSettings = NiuSettings.defaultFor(hyper)
        assertFalse(hyperSettings.aspectCompensation.enabled)
        assertEquals(100, hyperSettings.aspectCompensation.horizontalPercent)
        assertEquals(100, hyperSettings.aspectCompensation.verticalPercent)
        assertFalse(hyperSettings.aspectCompensation.hasEffect())
        assertEquals(800, hyperSettings.width)
        assertEquals(336, hyperSettings.height)
        assertEquals(800, hyperSettings.toStreamProfile(hyper).width())
        assertEquals(336, hyperSettings.toStreamProfile(hyper).height())

        // The legacy 800×260 layout still resolves its documented 125×100 compensation.
        val legacy260 = NiuAspectCompensation.defaultFor(hyper, 800, 260)
        assertTrue(legacy260.enabled)
        assertEquals(125, legacy260.horizontalPercent)
        assertEquals(100, legacy260.verticalPercent)
        assertTrue(legacy260.hasEffect())

        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val settings = NiuSettings.defaultFor(model)
            assertFalse(model.name, settings.aspectCompensation.enabled)
            assertEquals(model.name, 100, settings.aspectCompensation.horizontalPercent)
            assertEquals(model.name, 100, settings.aspectCompensation.verticalPercent)
            assertFalse(model.name, settings.aspectCompensation.hasEffect())
        }
    }

    @Test
    fun manualOffAndEditsPersistIndependentlyPerModel() {
        val base = NiuSettings.defaultFor(hyper)
        val off = base.copy(
            aspectCompensation = NiuAspectCompensation(
                enabled = false, horizontalPercent = 130, verticalPercent = 90,
            ),
        )
        val decodedOff = NiuSettingsCodec.decode(NiuSettingsCodec.encode(off), base, hyper)
        assertEquals(off.aspectCompensation, decodedOff.aspectCompensation)
        assertFalse(decodedOff.aspectCompensation.enabled)
        assertEquals(off, decodedOff)

        val edited = base.copy(aspectCompensation = NiuAspectCompensation(true, 150, 50))
        val decodedEdited = NiuSettingsCodec.decode(NiuSettingsCodec.encode(edited), base, hyper)
        assertEquals(edited.aspectCompensation, decodedEdited.aspectCompensation)
        assertEquals(edited, decodedEdited)

        val prefs = MemoryPrefs()
        val otherEdited = NiuSettings.defaultFor(other).copy(
            aspectCompensation = NiuAspectCompensation(true, 80, 120),
        )
        NiuSettingsStore.save(prefs, hyper, off)
        NiuSettingsStore.save(prefs, other, otherEdited)
        assertEquals(off.aspectCompensation, NiuSettingsStore.load(prefs, hyper).aspectCompensation)
        assertEquals(otherEdited.aspectCompensation, NiuSettingsStore.load(prefs, other).aspectCompensation)
        // Loading one model never leaks or resets the other model's persisted choice.
        assertFalse(NiuSettingsStore.load(prefs, hyper).aspectCompensation.enabled)
        assertEquals(otherEdited.aspectCompensation, NiuSettingsStore.load(prefs, other).aspectCompensation)
    }

    @Test
    fun legacySavedJsonMissingAspectFieldsUsesPerModelDefault() {
        val hyperLegacy = """
            {"v":2,"preset":"STANDARD","w":800,"h":260,"fps":60,"auto":false,"mbps":6,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":0,"format":"COUNTDOWN","ip":""}
        """.trimIndent()
        val decodedHyper = NiuSettingsCodec.decode(hyperLegacy, NiuSettings.defaultFor(hyper), hyper)
        assertTrue(decodedHyper.aspectCompensation.enabled)
        assertEquals(125, decodedHyper.aspectCompensation.horizontalPercent)
        assertEquals(100, decodedHyper.aspectCompensation.verticalPercent)

        val hyper800x336 = hyperLegacy.replace("\"h\":260", "\"h\":336")
        val decoded336 = NiuSettingsCodec.decode(hyper800x336, NiuSettings.defaultFor(hyper), hyper)
        assertEquals(NiuPresetKind.STANDARD, decoded336.preset)
        assertEquals(800, decoded336.width)
        assertEquals(336, decoded336.height)
        assertFalse(decoded336.aspectCompensation.enabled)
        assertEquals(100, decoded336.aspectCompensation.horizontalPercent)
        assertEquals(100, decoded336.aspectCompensation.verticalPercent)

        val hyperCustom480 = hyperLegacy.replace("\"preset\":\"STANDARD\",\"w\":800,\"h\":260",
            "\"preset\":\"CUSTOM\",\"w\":800,\"h\":480")
        val decodedCustom = NiuSettingsCodec.decode(hyperCustom480, NiuSettings.defaultFor(hyper), hyper)
        assertEquals(NiuPresetKind.CUSTOM, decodedCustom.preset)
        assertFalse(decodedCustom.aspectCompensation.enabled)
        assertEquals(100, decodedCustom.aspectCompensation.horizontalPercent)
        assertEquals(100, decodedCustom.aspectCompensation.verticalPercent)

        val otherLegacy = """
            {"v":2,"preset":"STANDARD","w":480,"h":192,"fps":60,"auto":false,"mbps":6,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":0,"format":"COUNTDOWN","ip":""}
        """.trimIndent()
        val decodedOther = NiuSettingsCodec.decode(otherLegacy, NiuSettings.defaultFor(other), other)
        assertFalse(decodedOther.aspectCompensation.enabled)
        assertEquals(100, decodedOther.aspectCompensation.horizontalPercent)
        assertEquals(100, decodedOther.aspectCompensation.verticalPercent)

        val explicit = hyperLegacy.replace(
            "\"ip\":\"\"",
            "\"ip\":\"\",\"aspect\":false,\"aspectH\":50,\"aspectV\":150",
        )
        val decodedExplicit = NiuSettingsCodec.decode(explicit, NiuSettings.defaultFor(hyper), hyper)
        assertEquals(NiuAspectCompensation(false, 50, 150), decodedExplicit.aspectCompensation)
    }

    @Test
    fun boundsAcceptFiftyToHundredFiftyAndRejectOutOfRange() {
        val base = NiuSettings.defaultFor(hyper)
        for (horizontal in listOf(50, 100, 125, 150)) {
            for (vertical in listOf(50, 100, 125, 150)) {
                val settings = base.copy(
                    aspectCompensation = NiuAspectCompensation(true, horizontal, vertical),
                )
                assertNull(settings.validationMessage(hyper))
            }
        }
        assertNotNull(base.copy(
            aspectCompensation = NiuAspectCompensation(true, 49, 100),
        ).validationMessage(hyper))
        assertNotNull(base.copy(
            aspectCompensation = NiuAspectCompensation(true, 100, 151),
        ).validationMessage(hyper))

        val sanitized = base.copy(
            aspectCompensation = NiuAspectCompensation(true, 49, 151),
        ).sanitizedFor(hyper)
        assertEquals(100, sanitized.aspectCompensation.horizontalPercent)
        assertEquals(100, sanitized.aspectCompensation.verticalPercent)
        assertTrue(sanitized.aspectCompensation.enabled)

        val manualOff = base.copy(
            aspectCompensation = NiuAspectCompensation(false, 125, 100),
        ).sanitizedFor(hyper)
        assertFalse(manualOff.aspectCompensation.enabled)
    }

    @Test
    fun disabledOrEqualAxesRenderIdenticallyToPlainFit() {
        val profile = StreamProfile(
            800, 260, 60, 6_000_000, 0,
            StreamProfile.Scale.FIT, StreamProfile.Codec.H264, 80, StreamProfile.Transport.NIU_TCP,
        )
        val normal = profile.rect(984, 320, 800, 260)
        val joe = listOf(
            NiuAspectCompensation(false, 125, 100),
            NiuAspectCompensation(true, 100, 100),
            NiuAspectCompensation(true, 125, 125),
            NiuAspectCompensation(true, 150, 150),
            NiuAspectCompensation(true, 50, 50),
        )
        for (compensation in joe) {
            assertFalse(compensation.hasEffect())
            assertEquals(800 to 260, compensation.requestedSourceLayout(800, 260))
            assertArrayEquals(
                normal,
                niuAspectFitRect(984, 320, 800, 260, compensation),
                0.001f,
            )
        }
    }

    @Test
    fun aspectFitRectCentersWideFrameInConfiguredCanvas() {
        val rect = niuAspectFitRect(960, 540, 345, 255, NiuAspectCompensation.NONE)
        assertArrayEquals(
            floatArrayOf(0f, 30.46875f, 345f, 224.53125f),
            rect,
            0.001f,
        )
        // Uniform aspect fit: the 16:9 source keeps its exact ratio inside the 345×255 canvas.
        val drawnRatio = (rect[2] - rect[0]) / (rect[3] - rect[1])
        assertEquals(960f / 540f, drawnRatio, 0.001f)
        // Centered vertically with equal black padding above and below.
        assertEquals(rect[1], 255f - rect[3], 0.001f)
    }

    @Test
    fun aspectFitRectExactRatioPortraitAndIsolationCases() {
        // Matching source and output ratios fill the canvas without padding.
        assertArrayEquals(
            floatArrayOf(0f, 0f, 640f, 360f),
            niuAspectFitRect(960, 540, 640, 360, NiuAspectCompensation.NONE),
            0.001f,
        )

        // Portrait source fits full height and is centered horizontally.
        val portrait = niuAspectFitRect(540, 960, 345, 255, NiuAspectCompensation.NONE)
        assertArrayEquals(
            floatArrayOf(100.78125f, 0f, 244.21875f, 255f),
            portrait,
            0.001f,
        )
        assertEquals(540f / 960f, (portrait[2] - portrait[0]) / (portrait[3] - portrait[1]), 0.001f)
        assertEquals(portrait[0], 345f - portrait[2], 0.001f)

        // NONE matches disabled compensation and equal axes, and repeated calls stay pure.
        val wide = niuAspectFitRect(960, 540, 345, 255, NiuAspectCompensation.NONE)
        for (compensation in listOf(
            NiuAspectCompensation(false, 125, 100),
            NiuAspectCompensation(true, 100, 100),
        )) {
            assertArrayEquals(wide, niuAspectFitRect(960, 540, 345, 255, compensation), 0.001f)
        }
        assertArrayEquals(
            portrait,
            niuAspectFitRect(540, 960, 345, 255, NiuAspectCompensation.NONE),
            0.001f,
        )
        assertArrayEquals(wide, niuAspectFitRect(960, 540, 345, 255, NiuAspectCompensation.NONE), 0.001f)
    }

    @Test
    fun defaultGeometryRequests640x260AndFillsFixedOutput() {
        val compensation = NiuAspectCompensation(true, 125, 100)
        assertEquals(640 to 260, compensation.requestedSourceLayout(800, 260))
        assertEquals(640 to 260, niuAspectRequestedSourceLayout(800, 260, compensation))
        assertArrayEquals(
            floatArrayOf(0f, 0f, 800f, 260f),
            niuAspectFitRect(640, 260, 800, 260, compensation),
            0.001f,
        )
        val summary = compensation.effectiveSummary(800, 260)
        assertTrue(summary.contains("125%"))
        assertTrue(summary.contains("100%"))
        assertTrue(summary.contains("640×260"))
        assertTrue(summary.contains("800×260"))
    }

    @Test
    fun differingActualSourcesFallbackCenteredFitWithoutCropOrDoubleStretch() {
        val compensation = NiuAspectCompensation(true, 125, 100)

        // Old NXT Hyper canvas 984×320: full width, letterboxed vertically.
        val oldCanvas = niuAspectFitRect(984, 320, 800, 260, compensation)
        assertEquals(0f, oldCanvas[0], 0.01f)
        assertEquals(800f, oldCanvas[2], 0.01f)
        assertTrue(oldCanvas[1] > 0f)
        assertEquals(oldCanvas[1], 260f - oldCanvas[3], 0.01f)
        val oldScaleX = (oldCanvas[2] - oldCanvas[0]) / 984f
        val oldScaleY = (oldCanvas[3] - oldCanvas[1]) / 320f
        assertEquals(1.25f, oldScaleX / oldScaleY, 0.001f)

        // Phone aspect 1280×720: full height, letterboxed horizontally, centered.
        val phone = niuAspectFitRect(1280, 720, 800, 260, compensation)
        assertEquals(0f, phone[1], 0.01f)
        assertEquals(260f, phone[3], 0.01f)
        assertTrue(phone[0] > 0f)
        assertEquals(phone[0], 800f - phone[2], 0.01f)
        val phoneScaleX = (phone[2] - phone[0]) / 1280f
        val phoneScaleY = (phone[3] - phone[1]) / 720f
        assertEquals(1.25f, phoneScaleX / phoneScaleY, 0.001f)

        // All four corners stay inside the fixed output; no center crop.
        for (rect in listOf(oldCanvas, phone)) {
            assertTrue(rect[0] >= -0.001f && rect[1] >= -0.001f)
            assertTrue(rect[2] <= 800.001f && rect[3] <= 260.001f)
        }
    }

    @Test
    fun boundaryRatiosAndMarginsStayWithinUsableArea() {
        val cases = listOf(
            NiuAspectCompensation(true, 50, 100) to (1600 to 260),
            NiuAspectCompensation(true, 100, 150) to (1200 to 260),
            NiuAspectCompensation(true, 100, 50) to (400 to 260),
            NiuAspectCompensation(true, 50, 150) to (2400 to 260),
        )
        for ((compensation, layout) in cases) {
            assertEquals(layout, compensation.requestedSourceLayout(800, 260))
            val (sourceWidth, sourceHeight) = layout
            val rect = niuAspectFitRect(sourceWidth, sourceHeight, 800, 260, compensation)
            assertTrue(abs(rect[0]) < 0.001f && abs(rect[1]) < 0.001f)
            assertTrue(abs(rect[2] - 800f) < 0.001f && abs(rect[3] - 260f) < 0.001f)
        }

        // Margins reduce the usable output area; the fallback stays inside it.
        val usableWidth = 800 - 80 - 40
        val usableHeight = 260 - 20 - 16
        val rect = niuAspectFitRect(984, 320, usableWidth, usableHeight, NiuAspectCompensation(true, 125, 100))
        assertTrue(rect[0] >= 0f && rect[1] >= 0f)
        assertTrue(rect[2] <= usableWidth && rect[3] <= usableHeight)
        assertEquals(rect[0], usableWidth - rect[2], 0.01f)
        assertEquals(rect[1], usableHeight - rect[3], 0.01f)
    }

    @Test
    fun sourceCanvasUsesCompensationOnlyForNiuInstrumentAndSmoothModes() {
        val settings = NiuSettings.defaultFor(hyper).copy(
            width = 800, height = 260, preset = NiuPresetKind.CUSTOM,
            aspectCompensation = NiuAspectCompensation(true, 125, 100),
        )
        val profile = settings.toStreamProfile(hyper)
        val enabled = settings.aspectCompensation
        val disabled = enabled.copy(enabled = false)

        assertEquals(
            784 to 320,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, hyper, phoneWidth, phoneHeight,
                profile, enabled,
            ),
        )
        assertEquals(
            984 to 320,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, hyper, phoneWidth, phoneHeight,
                profile, disabled,
            ),
        )
        assertEquals(
            1104 to 448,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_SMOOTH, hyper, phoneWidth, phoneHeight,
                profile, enabled,
            ),
        )
        assertEquals(
            1104 to 360,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_SMOOTH, hyper, phoneWidth, phoneHeight,
                profile, disabled,
            ),
        )

        for (mode in listOf(
            CarLifeResolutionMode.PHONE_PROPORTIONAL,
            CarLifeResolutionMode.HD_1080,
            CarLifeResolutionMode.HD_900,
            CarLifeResolutionMode.HD_720,
            CarLifeResolutionMode.SD_480,
        )) {
            assertEquals(
                mode.name,
                resolveCarLifeCanvas(mode, hyper, phoneWidth, phoneHeight, profile, disabled),
                resolveCarLifeCanvas(mode, hyper, phoneWidth, phoneHeight, profile, enabled),
            )
        }

        val otherSettings = NiuSettings.defaultFor(other)
        assertEquals(
            800 to 320,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, other, phoneWidth, phoneHeight,
                otherSettings.toStreamProfile(other), otherSettings.aspectCompensation,
            ),
        )

        // Disabled smooth mode keeps the original model profile for custom NIU sizes.
        val customProfile = NiuSettings.customFor(hyper, 800, 480, settings).toStreamProfile(hyper)
        assertEquals(
            1104 to 360,
            resolveCarLifeCanvas(
                CarLifeResolutionMode.INSTRUMENT_SMOOTH, hyper, phoneWidth, phoneHeight,
                customProfile, disabled,
            ),
        )

        // Non-NIU models ignore aspect compensation in both proportional and smooth modes.
        val cfmoto = InstrumentModel.CFMOTO_5
        val cfmotoProfile = cfmoto.profile
        for (mode in listOf(
            CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL,
            CarLifeResolutionMode.INSTRUMENT_SMOOTH,
        )) {
            assertEquals(
                mode.name,
                resolveCarLifeCanvas(mode, cfmoto, phoneWidth, phoneHeight, cfmotoProfile, enabled),
                resolveCarLifeCanvas(mode, cfmoto, phoneWidth, phoneHeight, cfmotoProfile, disabled),
            )
        }
    }

    @Test
    fun disabledCanvasGeometryKeepsOriginalNiuScalingAndCompensatedBoundsClamp() {
        assertEquals(2560 to 320, niuCarLifeCanvas(1920, 240))
        assertEquals(800 to 320, niuCarLifeCanvas(480, 192))
        assertEquals(984 to 320, niuCarLifeCanvas(800, 260))
        assertEquals(784 to 320, niuCompensatedCarLifeCanvas(640, 260))
        assertEquals(1920 to 320, niuCompensatedCarLifeCanvas(2400, 260))
    }

    @Test
    fun measuredSnapshotPersistsAspectAndLegacySnapshotUsesModelDefault() {
        val custom = NiuSettings.defaultFor(hyper).copy(
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            aspectCompensation = NiuAspectCompensation(true, 150, 50),
        )
        val snapshot = NiuProfileSnapshotCodec.snapshot(custom)
        val raw = requireNotNull(
            NiuProfileSnapshotCodec.encodeWifi(snapshot, hyper, NiuConnectionMode.DASHBOARD_WIFI),
        )
        val decoded = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(raw, hyper, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertEquals(custom.aspectCompensation, decoded.aspectCompensation)
        val restored = requireNotNull(
            NiuProfileSnapshotCodec.applyWifi(
                decoded,
                NiuSettings.defaultFor(hyper).copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI),
            ),
        )
        assertEquals(custom.aspectCompensation, restored.aspectCompensation)

        val legacy = JSONObject(raw).apply {
            remove("aspect")
            remove("aspectH")
            remove("aspectV")
        }.toString()
        val legacyDecoded = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(legacy, hyper, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertEquals(NiuAspectCompensation.defaultFor(hyper), legacyDecoded.aspectCompensation)

        val custom336 = NiuSettings.defaultFor(hyper).copy(
            width = 800,
            height = 336,
            preset = NiuPresetKind.CUSTOM,
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
        )
        val raw336 = requireNotNull(
            NiuProfileSnapshotCodec.encodeWifi(
                NiuProfileSnapshotCodec.snapshot(custom336),
                hyper,
                NiuConnectionMode.DASHBOARD_WIFI,
            ),
        )
        val legacy336 = JSONObject(raw336).apply {
            remove("aspect")
            remove("aspectH")
            remove("aspectV")
        }.toString()
        val legacy336Decoded = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(legacy336, hyper, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertEquals(800, legacy336Decoded.width)
        assertEquals(336, legacy336Decoded.height)
        assertFalse(legacy336Decoded.aspectCompensation.enabled)
        assertEquals(100, legacy336Decoded.aspectCompensation.horizontalPercent)
        assertEquals(100, legacy336Decoded.aspectCompensation.verticalPercent)
    }

    internal class MemoryPrefs : SharedPreferences {
        private val values = mutableMapOf<String, Any?>()

        override fun getAll(): MutableMap<String, *> = HashMap(values)
        override fun getString(key: String?, defValue: String?): String? =
            values[key] as? String ?: defValue
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            defValues
        override fun getInt(key: String?, defValue: Int): Int =
            values[key] as? Int ?: defValue
        override fun getLong(key: String?, defValue: Long): Long =
            values[key] as? Long ?: defValue
        override fun getFloat(key: String?, defValue: Float): Float =
            values[key] as? Float ?: defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean =
            values[key] as? Boolean ?: defValue
        override fun contains(key: String?): Boolean = values.containsKey(key)
        override fun edit(): SharedPreferences.Editor = object : SharedPreferences.Editor {
            private val pending = mutableMapOf<String, Any?>()
            private val removed = mutableSetOf<String>()
            private var clearAll = false

            override fun putString(key: String?, value: String?): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }
                return this
            }
            override fun putStringSet(
                key: String?, values: MutableSet<String>?,
            ): SharedPreferences.Editor {
                key?.let { pending[it] = values; removed.remove(it) }
                return this
            }
            override fun putInt(key: String?, value: Int): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }
                return this
            }
            override fun putLong(key: String?, value: Long): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }
                return this
            }
            override fun putFloat(key: String?, value: Float): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }
                return this
            }
            override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor {
                key?.let { pending[it] = value; removed.remove(it) }
                return this
            }
            override fun remove(key: String?): SharedPreferences.Editor {
                key?.let { removed.add(it) }
                return this
            }
            override fun clear(): SharedPreferences.Editor {
                clearAll = true
                return this
            }
            override fun commit(): Boolean {
                if (clearAll) values.clear()
                removed.forEach { values.remove(it) }
                values.putAll(pending)
                return true
            }
            override fun apply() {
                commit()
            }
        }
        override fun registerOnSharedPreferenceChangeListener(
            listener: SharedPreferences.OnSharedPreferenceChangeListener?,
        ) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(
            listener: SharedPreferences.OnSharedPreferenceChangeListener?,
        ) = Unit
    }
}
