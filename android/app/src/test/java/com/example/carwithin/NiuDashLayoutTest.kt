package com.example.carwithin

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuDashLayoutTest {
    @Test fun optionsDefaultsAndSanitize() {
        val defaults = NiuDashOptions()
        assertEquals(NIU_DASH_MODE_AUTO, defaults.mode)
        assertEquals(NIU_DASH_SCENE_SNOW, defaults.scene)
        assertTrue(defaults.cloudSoc)
        assertEquals(3, defaults.effectiveMask)
        assertFalse(niuDashSanitize(defaults.copy(cloudSoc = false)).cloudSoc)
        assertTrue(defaults.cloudRange)
        assertFalse(niuDashSanitize(defaults.copy(cloudRange = false)).cloudRange)
        assertEquals(NIU_DASH_MASK_ALL, defaults.mask)

        val sanitized = niuDashSanitize(
            NiuDashOptions(mode = 99, scene = -4, cloudSoc = true, cloudRange = true, mask = 64 or 5 or 8),
        )
        assertEquals(NIU_DASH_MODE_AUTO, sanitized.mode)
        assertEquals(NIU_DASH_SCENE_SNOW, sanitized.scene)
        assertTrue(sanitized.cloudSoc)
        assertTrue(sanitized.cloudRange)
        assertEquals(13, sanitized.mask)
    }

    @Test fun photoOverlayDefaultsClampAndDayNightSelection() {
        val defaults = NiuDashOptions()
        assertEquals(20, defaults.photoOverlayDayPercent)
        assertEquals(20, defaults.photoOverlayNightPercent)
        val zeroAndUpper = niuDashSanitize(
            NiuDashOptions(photoOverlayDayPercent = 0, photoOverlayNightPercent = 100),
        )
        assertEquals(0, zeroAndUpper.photoOverlayDayPercent)
        assertEquals(100, zeroAndUpper.photoOverlayNightPercent)
        val clamped = niuDashSanitize(
            NiuDashOptions(photoOverlayDayPercent = -5, photoOverlayNightPercent = 150),
        )
        assertEquals(0, clamped.photoOverlayDayPercent)
        assertEquals(100, clamped.photoOverlayNightPercent)
        assertEquals(0, NiuDashPhotoOverlay.clamped(-1))
        assertEquals(100, NiuDashPhotoOverlay.clamped(101))
        assertEquals(0, NiuDashPhotoOverlay.percent(day = 0, night = 100, isNight = false))
        assertEquals(100, NiuDashPhotoOverlay.percent(day = 0, night = 100, isNight = true))
        for ((mode, systemDark, night) in listOf(
            Triple(NIU_DASH_MODE_AUTO, false, false),
            Triple(NIU_DASH_MODE_AUTO, true, true),
            Triple(NIU_DASH_MODE_DAY, true, false),
            Triple(NIU_DASH_MODE_NIGHT, false, true),
        )) {
            val options = NiuDashOptions(mode = mode, photoOverlayDayPercent = 35, photoOverlayNightPercent = 65)
            assertEquals(night, niuDashIsNight(options, systemDark))
            assertEquals(
                if (night) 65 else 35,
                NiuDashPhotoOverlay.percent(
                    options.photoOverlayDayPercent, options.photoOverlayNightPercent, night,
                ),
            )
        }
    }

    @Test fun photoOverlayUpdatesOnlyActiveSlotAndComputesMatchingAlpha() {
        val base = NiuDashOptions(photoOverlayDayPercent = 20, photoOverlayNightPercent = 20)
        val day = NiuDashPhotoOverlay.updated(base, isNight = false, percent = 0)
        assertEquals(0, day.photoOverlayDayPercent)
        assertEquals(20, day.photoOverlayNightPercent)
        val night = NiuDashPhotoOverlay.updated(day, isNight = true, percent = 100)
        assertEquals(0, night.photoOverlayDayPercent)
        assertEquals(100, night.photoOverlayNightPercent)
        assertTrue(night === NiuDashPhotoOverlay.updated(night, isNight = true, percent = 100))
        assertEquals(0, NiuDashPhotoOverlay.alphaByte(0))
        assertEquals(51, NiuDashPhotoOverlay.alphaByte(20))
        assertEquals(77, NiuDashPhotoOverlay.alphaByte(30))
        assertEquals(255, NiuDashPhotoOverlay.alphaByte(100))
        assertEquals(255, NiuDashPhotoOverlay.alphaByte(150))
        assertEquals(0x33FFFFFF, NiuDashPhotoOverlay.argb(20, dark = false))
        assertEquals(0x33000000, NiuDashPhotoOverlay.argb(20, dark = true))
    }

    @Test fun photoOverlayPrefsDefaultZeroClampAndIndependentReload() {
        val prefs = OverlayMemoryPrefs()
        val fresh = NiuDashPrefs.loadPersisted(prefs)
        assertEquals(20, fresh.first.photoOverlayDayPercent)
        assertEquals(20, fresh.first.photoOverlayNightPercent)

        // Previous install: existing keys remain while missing overlay keys default to 20%.
        prefs.edit().putInt("mode", 2).putInt("scene", 1).putBoolean("cloud_soc", false).apply()
        val migrated = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(20, migrated.photoOverlayDayPercent)
        assertEquals(20, migrated.photoOverlayNightPercent)
        assertEquals(2, migrated.mode)
        assertEquals(1, migrated.scene)
        assertFalse(migrated.cloudSoc)

        val zeroAndUpper = migrated.copy(photoOverlayDayPercent = 0, photoOverlayNightPercent = 100)
        NiuDashPrefs.persist(prefs, zeroAndUpper, 63)
        val reloaded = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(0, reloaded.photoOverlayDayPercent)
        assertEquals(100, reloaded.photoOverlayNightPercent)
        assertEquals(2, reloaded.mode)
        assertEquals(1, reloaded.scene)
        assertFalse(reloaded.cloudSoc)

        val dayEdited = NiuDashPhotoOverlay.updated(reloaded, isNight = false, percent = 55)
        NiuDashPrefs.persist(prefs, dayEdited, 63)
        val afterDay = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(55, afterDay.photoOverlayDayPercent)
        assertEquals(100, afterDay.photoOverlayNightPercent)
        val nightEdited = NiuDashPhotoOverlay.updated(afterDay, isNight = true, percent = 0)
        NiuDashPrefs.persist(prefs, nightEdited, 63)
        val afterNight = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(55, afterNight.photoOverlayDayPercent)
        assertEquals(0, afterNight.photoOverlayNightPercent)

        prefs.edit().putInt("photo_overlay_day", 150).putInt("photo_overlay_night", -10).apply()
        val clamped = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(100, clamped.photoOverlayDayPercent)
        assertEquals(0, clamped.photoOverlayNightPercent)
        NiuDashPrefs.persist(
            prefs,
            clamped.copy(photoOverlayDayPercent = 200, photoOverlayNightPercent = -3),
            63,
        )
        val storedClamped = NiuDashPrefs.loadPersisted(prefs).first
        assertEquals(100, storedClamped.photoOverlayDayPercent)
        assertEquals(0, storedClamped.photoOverlayNightPercent)
    }

    @Test fun photoOverlayStringsHaveEnglishTranslations() {
        val previous = java.util.Locale.getDefault()
        try {
            java.util.Locale.setDefault(java.util.Locale.US)
            assertEquals("Full-image overlay", NiuLoc.tr("整图遮罩"))
            assertEquals("Day · White 20%", NiuLoc.template("日间 · 白色 {1}%", 20))
            assertEquals("Night · Black 20%", NiuLoc.template("夜间 · 黑色 {1}%", 20))
        } finally {
            java.util.Locale.setDefault(previous)
        }
    }

    @Test fun customBackgroundSlotsPreserveSelectionAndFallBackWhenRemoved() {
        val full = NIU_DASH_CUSTOM_SCENES.toSet()
        assertEquals(setOf(3, 4, 5), full)
        assertEquals(3, niuDashNextPhotoSlot(emptySet()))
        assertEquals(null, niuDashNextPhotoSlot(full))
        assertEquals(4, niuDashNextPhotoSlot(full - 4))
        assertEquals(5, niuDashAvailableScene(5, full - 4))
        assertEquals(4, niuDashAvailableScene(4, (full - 4) + 4))
        for (slot in full) {
            assertEquals(slot, niuDashSanitize(NiuDashOptions(scene = slot)).scene)
            assertEquals(slot, niuDashAvailableScene(slot, setOf(slot)))
            assertEquals(0, niuDashAvailableScene(slot, full - slot))
        }
        assertEquals(2, niuDashAvailableScene(2, emptySet()))
        assertEquals(0, niuDashSanitize(NiuDashOptions(scene = 6)).scene)
    }

    @Test fun masterSwitchPreservesIndividualBits() {
        val selected = NiuDashOptions(mask = 1 or 4 or 8)
        val (off, saved) = niuDashWithMaster(selected, selected.mask, enabled = false)
        assertEquals(0, off.mask)
        assertEquals(13, saved)
        assertFalse(niuDashMaskEnabled(off))
        assertFalse(niuDashBitVisible(off, NIU_DASH_BIT_SOC))

        val (backOn, restored) = niuDashWithMaster(off, saved, enabled = true)
        assertEquals(13, backOn.mask)
        assertEquals(13, restored)
        assertTrue(niuDashBitVisible(backOn, NIU_DASH_BIT_SOC))
        assertTrue(niuDashBitVisible(backOn, NIU_DASH_BIT_ENERGY))
        assertTrue(niuDashBitVisible(backOn, NIU_DASH_BIT_CURRENT))
        assertFalse(niuDashBitVisible(backOn, NIU_DASH_BIT_RANGE))
    }

    @Test fun individualTogglesAndLastBitOff() {
        val start = NiuDashOptions(mask = 3)
        val (rangeOff, saved1) = niuDashWithBit(start, 3, NIU_DASH_BIT_RANGE, checked = false)
        assertEquals(1, rangeOff.mask)
        assertEquals(1, saved1)
        val (lastOff, saved2) = niuDashWithBit(rangeOff, saved1, NIU_DASH_BIT_SOC, checked = false)
        assertEquals(0, lastOff.mask)
        assertEquals(NIU_DASH_MASK_ALL, saved2)
    }

    @Test fun modeAndSceneHelpers() {
        assertTrue(niuDashIsNight(NiuDashOptions(mode = NIU_DASH_MODE_AUTO), systemDark = true))
        assertFalse(niuDashIsNight(NiuDashOptions(mode = NIU_DASH_MODE_AUTO), systemDark = false))
        assertFalse(niuDashIsNight(NiuDashOptions(mode = NIU_DASH_MODE_DAY), systemDark = true))
        assertTrue(niuDashIsNight(NiuDashOptions(mode = NIU_DASH_MODE_NIGHT), systemDark = false))
        assertTrue(niuDashHasLightSky(NiuDashOptions(mode = NIU_DASH_MODE_DAY, scene = NIU_DASH_SCENE_SUNSET), true))
        assertFalse(niuDashHasLightSky(NiuDashOptions(mode = NIU_DASH_MODE_DAY, scene = NIU_DASH_SCENE_BLACK), false))
        assertFalse(niuDashHasLightSky(NiuDashOptions(mode = NIU_DASH_MODE_NIGHT, scene = NIU_DASH_SCENE_SNOW), false))
    }

    @Test fun logicalSizeAndPreviewAspectUseCompensationOnce() {
        val compensation = NiuAspectCompensation(
            enabled = true,
            horizontalPercent = NIU_ASPECT_NXT_HYPER_HORIZONTAL_PERCENT,
            verticalPercent = NIU_ASPECT_DEFAULT_PERCENT,
        )
        val (w, h) = niuDashLogicalSize(800, 260, compensation)
        assertEquals(640f, w, 0.001f)
        assertEquals(260f, h, 0.001f)
        assertEquals(640f / 260f, niuDashPreviewAspectRatio(800, 260, compensation), 0.001f)

        val (plainW, plainH) = niuDashLogicalSize(800, 260, NiuAspectCompensation.NONE)
        assertEquals(800f, plainW, 0.001f)
        assertEquals(260f, plainH, 0.001f)
        val (bleW, bleH) = niuDashLogicalSize(345, 255, NiuAspectCompensation.NONE)
        assertEquals(345f, bleW, 0.001f)
        assertEquals(255f, bleH, 0.001f)
    }

    @Test fun layoutThresholdsAndCompactWide() {
        assertEquals(NiuDashLayout.WIDE, niuDashLayoutFor(800f / 260f))
        assertEquals(NiuDashLayout.WIDE, niuDashLayoutFor(640f / 260f))
        assertEquals(NiuDashLayout.WIDE, niuDashLayoutFor(2.25f))
        assertEquals(NiuDashLayout.STANDARD, niuDashLayoutFor(2.24f))
        assertEquals(NiuDashLayout.STANDARD, niuDashLayoutFor(1.5f))
        assertEquals(NiuDashLayout.SMALL, niuDashLayoutFor(1.49f))
        assertEquals(NiuDashLayout.SMALL, niuDashLayoutFor(345f / 255f))
        assertEquals(NiuDashLayout.SMALL, niuDashLayoutFor(1.2f))
        assertEquals(NiuDashLayout.SQUARE, niuDashLayoutFor(1.19f))
        assertEquals(NiuDashLayout.SQUARE, niuDashLayoutFor(1f))

        assertTrue(niuDashCompactWide(640f / 260f, 260f))
        assertFalse(niuDashCompactWide(800f / 260f, 260f))
        assertTrue(niuDashCompactWide(3.2f, 200f))
        assertFalse(niuDashCompactWide(1.7f, 420f))
    }

    @Test fun speedRequiresFreshFixAndKeepsRealZero() {
        assertEquals("0", niuDashFormatSpeed(NiuRideStats()))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = 12.0, hasRecentFix = false)))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = null, hasRecentFix = true)))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = -1.0, hasRecentFix = true)))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = Double.NaN, hasRecentFix = true)))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = 0.0, hasRecentFix = true)))
        assertEquals("42", niuDashFormatSpeed(NiuRideStats(speedKmh = 42.4, hasRecentFix = true)))
        assertEquals("120", niuDashFormatSpeed(NiuRideStats(speedKmh = 120.0, hasRecentFix = true)))
    }

    @Test fun valueFormattingUsesUnitsAndPlaceholders() {
        assertEquals("—", niuDashFormatInt(null))
        assertEquals("0", niuDashFormatInt(0))
        assertEquals("128", niuDashFormatInt(128))
        assertEquals("—", niuDashFormatDecimal(null))
        assertEquals("—", niuDashFormatDecimal(Double.POSITIVE_INFINITY))
        assertEquals("0.0", niuDashFormatDecimal(0.0))
        assertEquals("24.6", niuDashFormatDecimal(24.56))
        assertEquals("-12.3", niuDashFormatDecimal(-12.34))
        assertEquals("—", niuDashFormatMv(null))
        assertEquals("0", niuDashFormatMv(0.0))
        assertEquals("12", niuDashFormatMv(12.0))
        assertEquals("12.4", niuDashFormatMv(12.36))
        assertEquals("12.8", niuDashFormatTripKm(12_800.0))
        assertEquals("0.0", niuDashFormatTripKm(0.0))
        assertEquals("00:00:00", niuDashFormatElapsed(0L))
        assertEquals("00:26:18", niuDashFormatElapsed(26L * 60_000L + 18_000L))
        assertEquals("01:02:03", niuDashFormatElapsed(3_723_000L))
    }

    @Test fun weatherPlaceholdersAndFormatting() {
        assertEquals("—", niuDashWeatherTemperature(null))
        assertEquals("—", niuDashWeatherCondition(null))
        assertEquals("24°C", niuDashWeatherTemperature(NiuWeather("x", "多云", "24")))
        assertEquals("24°C", niuDashWeatherTemperature(NiuWeather("x", "多云", "24°C")))
        assertEquals("-5℃", niuDashWeatherTemperature(NiuWeather("x", "晴", "-5℃")))
        assertEquals("多云", niuDashWeatherCondition(NiuWeather("x", " 多云 ", "24")))
        assertEquals("—", niuDashWeatherCondition(NiuWeather("x", " ", "24")))
    }

    @Test fun dashboardFixFreshnessAndWeatherGlyphs() {
        assertTrue(niuDashFixFresh(NiuRideStats(hasRecentFix = true)))
        assertTrue(niuDashFixFresh(NiuRideStats(hasRecentFix = true, fixAgeMs = 5_000L)))
        assertFalse(niuDashFixFresh(NiuRideStats(hasRecentFix = true, fixAgeMs = 5_001L)))
        assertFalse(niuDashFixFresh(NiuRideStats(hasRecentFix = true, fixAgeMs = -1L)))
        assertFalse(niuDashFixFresh(NiuRideStats(hasRecentFix = false, fixAgeMs = 0L)))
        assertEquals("0", niuDashFormatSpeed(NiuRideStats(speedKmh = 25.0, hasRecentFix = true, fixAgeMs = 5_001L)))
        assertEquals("25", niuDashFormatSpeed(NiuRideStats(speedKmh = 25.0, hasRecentFix = true, fixAgeMs = 5_000L)))

        assertEquals(NiuDashWeatherGlyph.CLEAR, niuDashWeatherGlyph("晴"))
        assertEquals(NiuDashWeatherGlyph.PARTLY_CLOUDY, niuDashWeatherGlyph("晴间多云"))
        assertEquals(NiuDashWeatherGlyph.PARTLY_CLOUDY, niuDashWeatherGlyph("多云"))
        assertEquals(NiuDashWeatherGlyph.CLOUDY, niuDashWeatherGlyph("阴"))
        assertEquals(NiuDashWeatherGlyph.RAIN, niuDashWeatherGlyph("中雨"))
        assertEquals(NiuDashWeatherGlyph.THUNDER, niuDashWeatherGlyph("雷阵雨"))
        assertEquals(NiuDashWeatherGlyph.SNOW, niuDashWeatherGlyph("雨夹雪"))
        assertEquals(NiuDashWeatherGlyph.SNOW, niuDashWeatherGlyph("小雪"))
        assertEquals(NiuDashWeatherGlyph.FOG, niuDashWeatherGlyph("雾"))
        assertEquals(NiuDashWeatherGlyph.CLOUDY, niuDashWeatherGlyph(""))
        assertTrue(niuDashWeatherUsesMoon("晴", night = true))
        assertFalse(niuDashWeatherUsesMoon("晴", night = false))
        assertFalse(niuDashWeatherUsesMoon("中雨", night = true))

        assertTrue(niuWeatherCacheExpired(1_000L, 0L))
        assertFalse(niuWeatherCacheExpired(1_000L + NIU_WEATHER_CACHE_MS - 1L, 1_000L))
        assertTrue(niuWeatherCacheExpired(1_000L + NIU_WEATHER_CACHE_MS, 1_000L))
    }

    private class OverlayMemoryPrefs : SharedPreferences {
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
