package com.example.carwithin

import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBlePresetMetadataTest {
    private val firstDigest = "a".repeat(64)
    private val secondDigest = "b".repeat(64)

    @Test fun legacyPresetStorageRemainsReadableAndMetadataKeysAreNotPresets() {
        val prefs = MemoryPrefs()
        prefs.edit()
            .putString(firstDigest, "旧仪表")
            .putString("active", firstDigest)
            .putString("meta.note.$firstDigest", "备用")
            .apply()

        val all = NiuBlePresets.all(prefs)
        assertEquals(listOf(NiuBlePreset(firstDigest, "旧仪表")), all)
        assertEquals(NiuBlePreset(firstDigest, "旧仪表"), NiuBlePresets.selected(prefs))
    }

    @Test fun noteEditsTrimClearAndRequireSameSavedDigest() {
        val prefs = MemoryPrefs()
        NiuBlePresets.select(prefs, NiuBlePreset(firstDigest, "仪表一"))

        assertFalse(NiuBlePresets.setNote(prefs, secondDigest, "别的设备"))
        assertNull(NiuBlePresets.note(prefs, secondDigest))

        assertTrue(NiuBlePresets.setNote(prefs, firstDigest, "  备用仪表  "))
        assertEquals("备用仪表", NiuBlePresets.note(prefs, firstDigest))
        assertEquals(1, NiuBlePresets.all(prefs).size)

        assertTrue(NiuBlePresets.setNote(prefs, firstDigest, "   "))
        assertNull(NiuBlePresets.note(prefs, firstDigest))

        assertTrue(NiuBlePresets.setNote(prefs, firstDigest, "备注".repeat(40)))
        assertEquals(60, NiuBlePresets.note(prefs, firstDigest)?.length)
    }

    @Test fun lastGattProtocolOnlyAcceptsObservedLiveValuesForSavedDigest() {
        val prefs = MemoryPrefs()
        NiuBlePresets.select(prefs, NiuBlePreset(firstDigest, "仪表一"))

        assertTrue(NiuBlePresets.recordProtocol(prefs, firstDigest, 20))
        assertEquals(20, NiuBlePresets.lastProtocol(prefs, firstDigest))
        assertTrue(NiuBlePresets.recordProtocol(prefs, firstDigest, 21))
        assertEquals(21, NiuBlePresets.lastProtocol(prefs, firstDigest))

        assertFalse(NiuBlePresets.recordProtocol(prefs, firstDigest, 99))
        assertFalse(NiuBlePresets.recordProtocol(prefs, firstDigest, null))
        assertEquals(21, NiuBlePresets.lastProtocol(prefs, firstDigest))

        assertFalse(NiuBlePresets.recordProtocol(prefs, secondDigest, 20))
        assertNull(NiuBlePresets.lastProtocol(prefs, secondDigest))
        assertEquals(21, NiuBlePresets.lastProtocol(prefs, firstDigest))
    }

    @Test fun forgetClearsPresetActiveNoteAndProtocolWithoutTouchingOtherDevices() {
        val prefs = MemoryPrefs()
        val first = NiuBlePreset(firstDigest, "仪表一")
        val second = NiuBlePreset(secondDigest, "仪表二")
        NiuBlePresets.select(prefs, first)
        NiuBlePresets.recordProtocol(prefs, firstDigest, 20)
        NiuBlePresets.setNote(prefs, firstDigest, "一号备注")
        NiuBlePresets.select(prefs, second)
        NiuBlePresets.recordProtocol(prefs, secondDigest, 21)
        NiuBlePresets.setNote(prefs, secondDigest, "二号备注")
        NiuBlePresets.select(prefs, first)

        NiuBlePresets.forget(prefs, first)

        assertFalse(prefs.contains(firstDigest))
        assertFalse(prefs.contains("active"))
        assertFalse(prefs.contains("meta.note.$firstDigest"))
        assertFalse(prefs.contains("meta.lastGattProtocol.$firstDigest"))
        assertNull(NiuBlePresets.selected(prefs))
        assertNull(NiuBlePresets.note(prefs, firstDigest))
        assertNull(NiuBlePresets.lastProtocol(prefs, firstDigest))

        assertNull(NiuBlePresets.selected(prefs))
        assertTrue(NiuBlePresets.all(prefs).contains(second))
        assertEquals("二号备注", NiuBlePresets.note(prefs, secondDigest))
        assertEquals(21, NiuBlePresets.lastProtocol(prefs, secondDigest))

        // Re-adding the same digest must not inherit stale metadata from an old binding.
        NiuBlePresets.select(prefs, NiuBlePreset(firstDigest, "仪表一"))
        assertNull(NiuBlePresets.note(prefs, firstDigest))
        assertNull(NiuBlePresets.lastProtocol(prefs, firstDigest))
        assertFalse(NiuBlePresets.recordProtocol(prefs, firstDigest, 0))
    }

    @Test fun deletingUnselectedPresetKeepsCurrentSelection() {
        val prefs = MemoryPrefs()
        val first = NiuBlePreset(firstDigest, "仪表一")
        val second = NiuBlePreset(secondDigest, "仪表二")
        NiuBlePresets.select(prefs, first)
        NiuBlePresets.select(prefs, second)
        NiuBlePresets.recordProtocol(prefs, firstDigest, 20)

        NiuBlePresets.forget(prefs, first)

        assertEquals(second, NiuBlePresets.selected(prefs))
        assertNull(NiuBlePresets.lastProtocol(prefs, firstDigest))
        assertEquals(listOf(second), NiuBlePresets.all(prefs))
    }

    @Test fun associatedModelIsStoredByDigestAndClearedOnForget() {
        val prefs = MemoryPrefs()
        val first = NiuBlePreset(firstDigest, "仪表一")
        val second = NiuBlePreset(secondDigest, "仪表二")
        assertFalse(NiuBlePresets.setAssociatedModel(prefs, firstDigest, NiuPhotoModel.WIND))
        assertNull(NiuBlePresets.associatedModel(prefs, firstDigest))

        NiuBlePresets.select(prefs, first)
        NiuBlePresets.select(prefs, second)
        NiuBlePresets.setAssociatedModel(prefs, firstDigest, NiuPhotoModel.WIND)
        NiuBlePresets.setAssociatedModel(prefs, secondDigest, NiuPhotoModel.WIND)
        assertEquals(NiuPhotoModel.WIND, NiuBlePresets.associatedModel(prefs, firstDigest))
        assertEquals(
            listOf(first, second).sortedBy { it.name },
            NiuBlePresets.associatedPresets(prefs, NiuPhotoModel.WIND),
        )
        assertEquals(emptyList<NiuBlePreset>(), NiuBlePresets.associatedPresets(prefs, NiuPhotoModel.PLAY))

        prefs.edit().putString("meta.photoModel.$firstDigest", "NOT_A_MODEL").apply()
        assertNull(NiuBlePresets.associatedModel(prefs, firstDigest))
        assertTrue(NiuBlePresets.setAssociatedModel(prefs, firstDigest, NiuPhotoModel.WIND))
        assertTrue(NiuBlePresets.setAssociatedModel(prefs, firstDigest, null))
        assertNull(NiuBlePresets.associatedModel(prefs, firstDigest))
        assertEquals(NiuPhotoModel.WIND, NiuBlePresets.associatedModel(prefs, secondDigest))

        NiuBlePresets.setAssociatedModel(prefs, firstDigest, NiuPhotoModel.PLAY)
        NiuBlePresets.forget(prefs, first)
        assertNull(NiuBlePresets.associatedModel(prefs, firstDigest))
        assertFalse(prefs.contains("meta.photoModel.$firstDigest"))
        assertEquals(NiuPhotoModel.WIND, NiuBlePresets.associatedModel(prefs, secondDigest))

        NiuBlePresets.select(prefs, NiuBlePreset(firstDigest, "仪表一"))
        assertNull(NiuBlePresets.associatedModel(prefs, firstDigest))
    }

    @Test fun modelReferenceProtocolsAreExplicitAndNeverUsedForSending() {
        for (model in listOf(
            NiuPhotoModel.PLAY, NiuPhotoModel.NLT_CITI_2025, NiuPhotoModel.NST_SPORT_2025,
            NiuPhotoModel.WIND, NiuPhotoModel.FX_WIND, NiuPhotoModel.FS_CITI_2026,
            NiuPhotoModel.NX_WIND_PLUS, NiuPhotoModel.FX_WIND_PLUS,
        )) {
            assertEquals("20", niuPhotoModelReferenceProtocol(model))
            assertEquals(20, niuPhotoModelDefaultBleVersion(model))
        }
        for (model in listOf(
            NiuPhotoModel.MT_SPORT_2026, NiuPhotoModel.NST_CITI_2026,
            NiuPhotoModel.NL_CITI_2025,
            NiuPhotoModel.NXT2_CITI_2026, NiuPhotoModel.NXT2_SPORT_2026,
            NiuPhotoModel.NX_MARATHON_2026,
        )) {
            assertEquals("21", niuPhotoModelReferenceProtocol(model))
            assertEquals(21, niuPhotoModelDefaultBleVersion(model))
        }
        assertEquals(20, niuPhotoModelDefaultBleVersion(NiuPhotoModel.FXT_SPORT))
        assertEquals(21, niuPhotoModelDefaultBleVersion(NiuPhotoModel.FXT_SPORT, observedProtocol = 21))
        assertEquals(20, niuPhotoModelDefaultBleVersion(NiuPhotoModel.NXT_SPORT, observedProtocol = 99))
        assertEquals("20/21", niuPhotoModelReferenceProtocol(NiuPhotoModel.FXT_SPORT))
        assertEquals("20/21", niuPhotoModelReferenceProtocol(NiuPhotoModel.NXT_SPORT))
    }

    @Test fun customBleVehicleRoundTripsSeparatelyAndOnlyRealEditsCreateOne() {
        val prefs = MemoryPrefs()
        val base = NiuPhotoModel.WIND
        fun currentMode(protocol: Int): NiuBleTransferMode =
            if (protocol == 20) NiuBleTransferMode.AUTO else NiuBleTransferMode.AUTO
        assertNull(
            niuBleEditedCustomPreset(
                existing = null, baseModel = base,
                currentVersion = 20, currentModeFor = ::currentMode,
            ),
        )
        assertNull(
            niuBleEditedCustomPreset(
                existing = null, baseModel = base,
                currentVersion = 20, currentModeFor = ::currentMode,
                nextVersion = 20, nextMode = NiuBleTransferMode.AUTO, protocolVersion = 20,
            ),
        )
        assertNull(
            niuBleEditedCustomPreset(
                existing = null, baseModel = base,
                currentVersion = 20, currentModeFor = ::currentMode,
                nextVersion = 10,
            ),
        )
        val created = niuBleEditedCustomPreset(
            existing = null, baseModel = base,
            currentVersion = 20, currentModeFor = ::currentMode,
            nextVersion = 21,
        )!!
        assertEquals(21, created.version)
        assertNull(created.modeFor(20))
        assertNull(created.modeFor(21))
        assertEquals("${base.title} 自定义", created.name)

        // Strategy edits are stored per protocol; protocol 20 never leaks into protocol 21.
        val mode20 = niuBleEditedCustomPreset(
            existing = created, baseModel = base,
            currentVersion = created.version, currentModeFor = ::currentMode,
            nextMode = NiuBleTransferMode.STANDARD, protocolVersion = 20,
        )!!
        assertEquals(21, mode20.version)
        assertEquals(NiuBleTransferMode.STANDARD, mode20.modeFor(20))
        assertNull(mode20.modeFor(21))
        val mode21 = niuBleEditedCustomPreset(
            existing = mode20, baseModel = base,
            currentVersion = mode20.version, currentModeFor = ::currentMode,
            nextMode = NiuBleTransferMode.COMPATIBLE, protocolVersion = 21,
        )!!
        assertEquals(mode20.baseModel, mode21.baseModel)
        assertEquals(NiuBleTransferMode.STANDARD, mode21.modeFor(20))
        assertEquals(NiuBleTransferMode.COMPATIBLE, mode21.modeFor(21))
        val switched = niuBleEditedCustomPreset(
            existing = mode21, baseModel = base,
            currentVersion = mode21.version, currentModeFor = ::currentMode,
            nextVersion = 20, protocolVersion = 21,
        )!!
        assertEquals(20, switched.version)
        assertEquals(NiuBleTransferMode.STANDARD, switched.modeFor(20))
        assertEquals(NiuBleTransferMode.COMPATIBLE, switched.modeFor(21))

        assertNull(NiuBleCustomPresetStore.active(prefs))
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, switched))
        assertEquals(switched, NiuBleCustomPresetStore.active(prefs))
        assertEquals(switched, NiuBleCustomPresetStore.activeForModel(prefs, base))
        assertNull(NiuBleCustomPresetStore.activeForModel(prefs, NiuPhotoModel.FX_WIND))
        assertEquals(switched, NiuBleCustomPresetStore.load(prefs)[base])
        assertTrue(NiuBleCustomPresetStore.saveActive(prefs, NiuBleCustomPreset(base, 99)) == null)
        assertEquals(switched, NiuBleCustomPresetStore.active(prefs))

        // Legacy v1 records apply their single mode only to their recorded version.
        val legacyPrefs = MemoryPrefs()
        legacyPrefs.edit()
            .putString("preset.${NiuPhotoModel.WIND.name}", "21|COMPATIBLE")
            .putString("preset.${NiuPhotoModel.FX_WIND.name}", "20|STANDARD")
            .apply()
        val legacy = NiuBleCustomPresetStore.load(legacyPrefs)
        val legacyWind = legacy[NiuPhotoModel.WIND]!!
        assertEquals(21, legacyWind.version)
        assertNull(legacyWind.modeFor(20))
        assertEquals(NiuBleTransferMode.COMPATIBLE, legacyWind.modeFor(21))
        val legacyFx = legacy[NiuPhotoModel.FX_WIND]!!
        assertEquals(20, legacyFx.version)
        assertEquals(NiuBleTransferMode.STANDARD, legacyFx.modeFor(20))
        assertNull(legacyFx.modeFor(21))

        // Built-in selection clears only the active flag; the custom copy stays reselectable.
        NiuBleCustomPresetStore.clearActive(prefs)
        assertNull(NiuBleCustomPresetStore.active(prefs))
        assertTrue(NiuBleCustomPresetStore.activate(prefs, base))
        assertEquals(switched, NiuBleCustomPresetStore.active(prefs))
        NiuBleCustomPresetStore.clearActive(prefs)
        assertNull(NiuBleCustomPresetStore.active(prefs))
        assertTrue(NiuBleCustomPresetStore.remove(prefs, base))
        assertNull(NiuBleCustomPresetStore.load(prefs)[base])
    }

    @Test fun removingInactiveBleCustomPresetKeepsActiveSelectionAndAssociatedDevice() {
        val prefs = MemoryPrefs()
        val blePrefs = MemoryPrefs()
        val nxWind = NiuPhotoModel.WIND
        val other = NiuPhotoModel.FX_WIND
        val active = NiuBleCustomPreset(nxWind, 21, mode21 = NiuBleTransferMode.STANDARD)
        val inactive = NiuBleCustomPreset(other, 20, mode20 = NiuBleTransferMode.COMPATIBLE)
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, active))
        assertTrue(NiuBleCustomPresetStore.save(prefs, inactive))
        val device = NiuBlePreset(firstDigest, "小牛仪表")
        NiuBlePresets.select(blePrefs, device)
        assertTrue(NiuBlePresets.setAssociatedModel(blePrefs, firstDigest, other))

        assertTrue(NiuBleCustomPresetStore.remove(prefs, other))

        assertEquals(active, NiuBleCustomPresetStore.active(prefs))
        assertEquals(active, NiuBleCustomPresetStore.activeForModel(prefs, nxWind))
        assertEquals(mapOf(nxWind to active), NiuBleCustomPresetStore.load(prefs))
        assertNull(NiuBleCustomPresetStore.load(prefs)[other])
        assertFalse(prefs.contains("preset.${other.name}"))
        assertEquals(device, NiuBlePresets.selected(blePrefs))
        assertEquals(other, NiuBlePresets.associatedModel(blePrefs, firstDigest))
        assertEquals(listOf(device), NiuBlePresets.all(blePrefs))
        assertNull(NiuBleCustomPresetStore.load(prefs)[other])
    }

    @Test fun removingActiveBleCustomPresetFallsBackToSameModelAndKeepsOtherPresets() {
        val prefs = MemoryPrefs()
        val blePrefs = MemoryPrefs()
        val nxWind = NiuPhotoModel.WIND
        val other = NiuPhotoModel.FX_WIND
        val active = NiuBleCustomPreset(nxWind, 21, mode21 = NiuBleTransferMode.STANDARD)
        val otherCustom = NiuBleCustomPreset(other, 20, mode20 = NiuBleTransferMode.COMPATIBLE)
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, active))
        assertTrue(NiuBleCustomPresetStore.save(prefs, otherCustom))
        val device = NiuBlePreset(firstDigest, "小牛仪表")
        NiuBlePresets.select(blePrefs, device)
        assertTrue(NiuBlePresets.setAssociatedModel(blePrefs, firstDigest, nxWind))

        assertTrue(NiuBleCustomPresetStore.remove(prefs, nxWind))

        assertNull(NiuBleCustomPresetStore.active(prefs))
        assertNull(NiuBleCustomPresetStore.activeForModel(prefs, nxWind))
        assertEquals(mapOf(other to otherCustom), NiuBleCustomPresetStore.load(prefs))
        assertNull(prefs.getString("active_model", null))
        assertFalse(prefs.contains("preset.${nxWind.name}"))
        assertEquals(device, NiuBlePresets.selected(blePrefs))
        assertEquals(nxWind, NiuBlePresets.associatedModel(blePrefs, firstDigest))
        assertEquals(listOf(device), NiuBlePresets.all(blePrefs))
        assertTrue(NiuBleCustomPresetStore.activate(prefs, other))
        assertEquals(otherCustom, NiuBleCustomPresetStore.active(prefs))
        val replacement = NiuBleCustomPreset(nxWind, 20)
        assertTrue(NiuBleCustomPresetStore.save(prefs, replacement))
        assertFalse(NiuBleCustomPresetStore.load(prefs)[nxWind] == active)
    }

    @Test fun presetAndModelProtocolHintsPreferActualGattThenAssociationReference() {
        val prefs = MemoryPrefs()
        val first = NiuBlePreset(firstDigest, "仪表一")
        val second = NiuBlePreset(secondDigest, "仪表二")
        NiuBlePresets.select(prefs, first)
        NiuBlePresets.select(prefs, second)
        NiuBlePresets.select(prefs, first)

        assertEquals(NiuLoc.tr("待识别"), NiuBlePresets.displayProtocolLabel(prefs, firstDigest))
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "20"),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.WIND),
        )

        NiuBlePresets.setAssociatedModel(prefs, firstDigest, NiuPhotoModel.WIND)
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "20") + " · " + NiuLoc.tr("待识别"),
            NiuBlePresets.displayProtocolLabel(prefs, firstDigest),
        )
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "20"),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.WIND),
        )

        NiuBlePresets.recordProtocol(prefs, firstDigest, 21)
        assertEquals(
            NiuLoc.template("蓝牙 {1}", 21),
            NiuBlePresets.displayProtocolLabel(prefs, firstDigest),
        )
        assertEquals(
            NiuLoc.template("蓝牙 {1}", 21),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.WIND),
        )
        // A selected device associated with another model never lends its actual protocol.
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "21"),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.MT_SPORT_2026),
        )
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "20/21"),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.NXT_SPORT),
        )

        NiuBlePresets.setAssociatedModel(prefs, secondDigest, NiuPhotoModel.NXT_SPORT)
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "20/21") + " · " + NiuLoc.tr("待识别"),
            NiuBlePresets.displayProtocolLabel(prefs, secondDigest),
        )
        assertEquals(
            NiuLoc.template("蓝牙 {1}", "21"),
            NiuBlePresets.modelProtocolLabel(prefs, NiuPhotoModel.MT_SPORT_2026),
        )
    }

    private class MemoryPrefs : SharedPreferences {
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
