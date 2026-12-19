package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuCurrentWifiTest {
    private val a = NiuJoinProfile("NIU Link+ A", "test-only")
    private val b = NiuJoinProfile("NIU Link+ B", "test-only")

    @Test fun autoCurrentWifiMatchesOnlySavedSameNetworkProfile() {
        val saved = listOf(a, b)
        val match = niuCurrentWifiPresetFor(
            autoEnabled = true, permissionGranted = true,
            mode = NiuConnectionMode.DASHBOARD_WIFI,
            currentSsid = "NIU Link+ B", savedProfiles = saved, currentPrimary = a,
        )
        assertEquals("NIU Link+ B", match?.name)
        assertEquals("test-only", match?.password)

        // No change when the current preset already matches.
        assertNull(niuCurrentWifiPresetFor(
            true, true, NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ A", saved, a,
        ))
        // Configured network uses the same strict matching path.
        assertEquals("NIU Link+ B", niuCurrentWifiPresetFor(
            true, true, NiuConnectionMode.CONFIGURED_NETWORK, "NIU Link+ B", saved, null,
        )?.name)
    }

    @Test fun autoCurrentWifiFailsClosedForDefaultPermissionAndMode() {
        val saved = listOf(a, b)
        assertNull(niuCurrentWifiPresetFor(false, true, NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ B", saved, a))
        assertNull(niuCurrentWifiPresetFor(true, false, NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ B", saved, a))
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.PHONE_HOTSPOT, "NIU Link+ B", saved, a))
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.WIFI_DIRECT_P2P, "NIU Link+ B", saved, a))
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.DASHBOARD_WIFI, "", saved, a))
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.DASHBOARD_WIFI, NIU_SSID_EXAMPLE, saved, a))
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.DASHBOARD_WIFI, "other", saved, a))
        // Invalid/example saved profiles are never selected.
        assertNull(niuCurrentWifiPresetFor(true, true, NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ A",
            listOf(NiuJoinProfile(NIU_SSID_EXAMPLE, "test-only")), null))
    }

    @Test fun currentWifiPresetStoreIsPerModelAndModeKey() {
        val model = InstrumentModel.NIU_NX_HYPER
        val ap = niuJoinKey(model, NiuConnectionMode.DASHBOARD_WIFI)
        val lan = niuJoinKey(model, NiuConnectionMode.CONFIGURED_NETWORK)
        assertNotEquals(ap, lan)
        assertNotEquals(ap, niuJoinKey(InstrumentModel.NIU_U3_2026, NiuConnectionMode.DASHBOARD_WIFI))
        assertNull(niuJoinKey(model, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(niuJoinKey(model, NiuConnectionMode.WIFI_DIRECT_P2P))
    }

    @Test fun globalAutoMatchIsDefaultOffExactSsidAndAnyNormalPresetMode() {
        val saved = listOf(a, b, NiuJoinProfile(NIU_SSID_EXAMPLE, "test-only"))
        // New global switch defaults off and requires already granted permission.
        assertEquals(false, NIU_GLOBAL_CURRENT_WIFI_AUTO_DEFAULT)
        assertNotEquals("auto_use_current_wifi", NIU_GLOBAL_CURRENT_WIFI_AUTO_KEY)
        assertNull(niuGlobalCurrentWifiMatch(false, true, "NIU Link+ B", saved))
        assertNull(niuGlobalCurrentWifiMatch(true, false, "NIU Link+ B", saved))
        val match = niuGlobalCurrentWifiMatch(true, true, "NIU Link+ B", saved)
        assertEquals("NIU Link+ B", match?.name)
        assertEquals("test-only", match?.password)
        // Exact SSID only: no case folding, prefix or fuzzy matching.
        assertNull(niuGlobalCurrentWifiMatch(true, true, "niu link+ b", saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, "NIU Link+", saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, "NIU Link+ B2", saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, "", saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, null, saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, NIU_SSID_EXAMPLE, saved))
        assertNull(niuGlobalCurrentWifiMatch(true, true, "NIU Link+ B", listOf(NiuJoinProfile("NIU Link+ B", "bad"))))
        // Both normal preset modes support it; phone hotspot and P2P do not change mode/bindings.
        assertTrue(niuGlobalCurrentWifiModeSupported(NiuConnectionMode.DASHBOARD_WIFI))
        assertTrue(niuGlobalCurrentWifiModeSupported(NiuConnectionMode.CONFIGURED_NETWORK))
        assertFalse(niuGlobalCurrentWifiModeSupported(NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(niuGlobalCurrentWifiModeSupported(NiuConnectionMode.WIFI_DIRECT_P2P))
    }

    @Test fun manualCurrentWifiSelectsSavedOrReturnsSsidForEditingOnly() {
        val saved = listOf(a, b)
        val hit = niuManualCurrentWifiResolution(true, "NIU Link+ B", saved)
        assertTrue(hit is NiuManualCurrentWifiResolution.Saved)
        assertEquals("NIU Link+ B", (hit as NiuManualCurrentWifiResolution.Saved).profile.name)
        assertEquals("test-only", hit.profile.password)

        val miss = niuManualCurrentWifiResolution(true, "New Network", saved)
        assertTrue(miss is NiuManualCurrentWifiResolution.NotSaved)
        assertEquals("New Network", (miss as NiuManualCurrentWifiResolution.NotSaved).ssid)
        // No password is invented or read for an unsaved SSID; the resolution cannot carry one.
        assertFalse(miss.toString().contains("test-only"))

        assertEquals(
            NiuManualCurrentWifiResolution.Unavailable,
            niuManualCurrentWifiResolution(false, "NIU Link+ B", saved),
        )
        assertEquals(NiuManualCurrentWifiResolution.Unavailable, niuManualCurrentWifiResolution(true, "", saved))
        assertEquals(NiuManualCurrentWifiResolution.Unavailable, niuManualCurrentWifiResolution(true, null, saved))
        assertEquals(
            NiuManualCurrentWifiResolution.Unavailable,
            niuManualCurrentWifiResolution(true, NIU_SSID_EXAMPLE, saved),
        )
        assertFalse(niuManualCurrentWifiResolution(true, "niu link+ b", saved) is NiuManualCurrentWifiResolution.Saved)
    }

    @Test fun asyncGlobalAutoMatchResultIsDiscardedWhenStateChanges() {
        val model = InstrumentModel.NIU_NX_HYPER
        val mode = NiuConnectionMode.DASHBOARD_WIFI
        val snapshot = niuAutoMatchSnapshot(model, mode, a)
        val fingerprint = niuProfileFingerprint(a)
        assertTrue(niuAutoMatchResultValid(
            autoEnabled = true,
            snapshot = snapshot,
            currentModel = model,
            currentMode = mode,
            currentSelectedName = a.name,
            currentSelectedFingerprint = fingerprint,
            editing = false,
            busy = false,
        ))
        assertFalse(niuAutoMatchResultValid(true, snapshot, model, mode, a.name, fingerprint, editing = true, busy = false))
        assertFalse(niuAutoMatchResultValid(true, snapshot, model, mode, a.name, fingerprint, editing = false, busy = true))
        assertFalse(niuAutoMatchResultValid(false, snapshot, model, mode, a.name, fingerprint, false, false))
        assertFalse(niuAutoMatchResultValid(
            true, snapshot, InstrumentModel.NIU_U3_2026, mode, a.name, fingerprint, false, false,
        ))
        assertFalse(niuAutoMatchResultValid(
            true, snapshot, model, NiuConnectionMode.CONFIGURED_NETWORK, a.name, fingerprint, false, false,
        ))
        assertFalse(niuAutoMatchResultValid(
            true, snapshot, model, mode, b.name, fingerprint, false, false,
        ))
        assertFalse(niuAutoMatchResultValid(
            true, snapshot, model, mode, a.name, niuProfileFingerprint(b), false, false,
        ))
        // Already-selected snapshot still validates, so the service can report a no-op match.
        val selectedSnapshot = niuAutoMatchSnapshot(model, mode, null)
        assertTrue(niuAutoMatchResultValid(
            true, selectedSnapshot, model, mode, null, null, false, false,
        ))
    }
}
