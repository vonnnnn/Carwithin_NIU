package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuWifiJoinTest {
    @Test fun sharedEditorPrefillsOnlyNewDashboardNetworks() {
        val dashboard = NiuConnectionMode.DASHBOARD_WIFI
        assertEquals("NIU Link+ XXXXXX", niuNewNetworkSsid(dashboard))
        assertFalse(NiuJoinProfile(niuNewNetworkSsid(dashboard), "12345678").valid())
        for (mode in NiuConnectionMode.entries) {
            assertEquals("my network", niuNewNetworkSsid(mode, "my network"))
            if (mode != dashboard) assertEquals("", niuNewNetworkSsid(mode))
        }
    }

    @Test fun manualDashboardIpMustStayStableAndNeverOverrideKnownMismatch() {
        val ip = "192.168.1.2"
        assertTrue(niuConfirmedDashboardWifi("AP", null, ip, ip))
        assertTrue(niuConfirmedDashboardWifi("AP", "AP", ip, ip))
        assertFalse(niuConfirmedDashboardWifi("AP", "other", ip, ip))
        assertFalse(niuConfirmedDashboardWifi("AP", null, ip, "192.168.1.3"))
        assertFalse(niuConfirmedDashboardWifi("AP", null, ip, null))
        assertFalse(niuConfirmedDashboardWifi("AP", null, "169.254.1.1", "169.254.1.1"))
    }

    @Test fun onlyHiddenNetworksWithValidAddressesCanOfferConfirmation() {
        assertTrue(niuHiddenDashboardWifi(null, "192.168.1.2"))
        assertTrue(niuHiddenDashboardWifi("<unknown ssid>", "192.168.1.2"))
        assertFalse(niuHiddenDashboardWifi("other", "192.168.1.2"))
        assertFalse(niuHiddenDashboardWifi(null, "169.254.1.2"))
        assertFalse(niuHiddenDashboardWifi(null, null))
    }

    @Test fun dashboardRequiresAnExactVisibleSsid() {
        assertTrue(niuMatchesDashboardWifi("NIU Link+ 319913", "\"NIU Link+ 319913\""))
        assertFalse(niuMatchesDashboardWifi("dashboard", "dashboard "))
        assertFalse(niuMatchesDashboardWifi("dashboard", null))
        assertFalse(niuMatchesDashboardWifi("<unknown ssid>", "<unknown ssid>"))
        assertFalse(niuMatchesDashboardWifi("dashboard", "other"))
    }

    @Test fun exampleIsEditableButNeverAnActualNetwork() {
        val ap = niuJoinKey(InstrumentModel.NIU_NXT_HYPER, NiuConnectionMode.DASHBOARD_WIFI)!!
        val lan = niuJoinKey(InstrumentModel.NIU_NXT_HYPER, NiuConnectionMode.CONFIGURED_NETWORK)!!
        assertEquals("NIU Link+ XXXXXX", niuSuggestedSsid(ap, null, false))
        assertEquals("", niuSuggestedSsid(ap, null, true))
        assertEquals("", niuSuggestedSsid(lan, null, false))
        assertEquals("existing", niuSuggestedSsid(ap, "existing", false))
        assertEquals("NIU Link+ 123ABC", niuSuggestedSsid(ap, null, false, "\"NIU Link+ 123ABC\""))
        assertEquals(NIU_SSID_EXAMPLE, niuSuggestedSsid(ap, null, false, "home"))
        assertEquals("saved", niuSuggestedSsid(ap, "saved", false, "NIU Link+ 123ABC"))
        assertEquals("", niuSuggestedSsid(ap, null, true, "NIU Link+ 123ABC"))
        assertEquals("", niuSuggestedSsid(lan, null, false, "NIU Link+ 123ABC"))
        assertFalse(NiuJoinProfile(NIU_SSID_EXAMPLE, "").valid())
        assertTrue(NiuJoinProfile("NIU Link+ 123ABC", "").valid())
    }

    @Test fun profilesStaySeparate() {
        val model = InstrumentModel.NIU_NXT_HYPER
        val ap = niuJoinKey(model, NiuConnectionMode.DASHBOARD_WIFI)
        assertNotNull(ap)
        assertNotEquals(ap, niuJoinKey(model, NiuConnectionMode.CONFIGURED_NETWORK))
        assertNotEquals(ap, niuJoinKey(InstrumentModel.NIU_NXT_MASTER_2025, NiuConnectionMode.DASHBOARD_WIFI))
        assertNull(niuJoinKey(model, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(niuJoinKey(model, NiuConnectionMode.WIFI_DIRECT_P2P))
    }

    @Test fun networkInputLimits() {
        assertFalse(NiuJoinProfile("", "").valid())
        assertFalse(NiuJoinProfile("车".repeat(11), "").valid())
        assertTrue(NiuJoinProfile("车".repeat(10), "").valid())
        assertTrue(NiuJoinProfile("a".repeat(32), "x".repeat(63)).valid())
        assertFalse(NiuJoinProfile("ap", "x".repeat(64)).valid())
        assertFalse(NiuJoinProfile("ap", "x".repeat(7)).valid())
        assertFalse(NiuJoinProfile("ap", "x".repeat(8) + "\n").valid())
        assertFalse(NiuJoinProfile("ap", "do-not-log").toString().contains("do-not-log"))
    }

    @Test fun dashboardPresetSourceAndAutoJoinFailClosed() {
        val bound = NiuJoinProfile("NIU Link+ 123456", "test-only")
        assertEquals(NiuDashboardJoinStatus.NONE, niuDashboardJoinInfo(null).status)
        assertEquals(NiuDashboardJoinStatus.NONE, niuDashboardJoinInfo(NiuJoinProfile(NIU_SSID_EXAMPLE, "test-only")).status)
        val open = niuDashboardJoinInfo(NiuJoinProfile("NIU Link+ 123456", ""))
        assertEquals(NiuDashboardJoinStatus.MISSING_PASSWORD, open.status)
        assertEquals("NIU Link+ 123456", open.ssid)
        val ready = niuDashboardJoinInfo(bound)
        assertEquals(NiuDashboardJoinStatus.READY, ready.status)
        assertEquals("NIU Link+ 123456", ready.ssid)
        assertFalse(ready.toString().contains("test-only"))
        assertSame(bound, niuDashboardJoinProfileForAutoJoin("NIU Link+ 123456", bound))
        assertNull(niuDashboardJoinProfileForAutoJoin("other", bound))
        assertNull(niuDashboardJoinProfileForAutoJoin("NIU Link+ 123456", NiuJoinProfile("NIU Link+ 123456", "")))
        assertNull(niuDashboardJoinProfileForAutoJoin(NIU_SSID_EXAMPLE, NiuJoinProfile(NIU_SSID_EXAMPLE, "test-only")))
        fun allowed(
            requested: Boolean = true, current: String = bound.name, boundSsid: String = bound.name,
            preset: NiuJoinProfile? = bound, requestConfirmed: Boolean = true, tcpReady: Boolean = true,
            live: Boolean = true,
        ) = niuDashboardAutoJoinAllowed(
            requested, bound.name, current, boundSsid, preset, requestConfirmed, tcpReady, live,
        )
        assertTrue(allowed())
        assertFalse(allowed(requested = false))
        assertFalse(allowed(requestConfirmed = false))
        assertFalse(allowed(tcpReady = false))
        assertFalse(allowed(live = false))
        assertFalse(allowed(current = "other"))
        assertFalse(allowed(boundSsid = "other"))
        assertFalse(allowed(preset = null))
        assertFalse(allowed(preset = NiuJoinProfile(bound.name, "")))
        assertFalse(allowed(preset = NiuJoinProfile(NIU_SSID_EXAMPLE, "test-only")))
    }

    @Test fun joinLocalIpv4RejectsUnusableAddresses() {
        for (valid in listOf("192.168.1.20", "10.0.0.2", "172.20.10.2")) assertTrue(valid, niuJoinLocalIpv4Valid(valid))
        for (bad in listOf(null, "", "192.168.1", "192.168.1.256", "192.168.01.2", "abc", "0.0.0.0", "0.1.2.3",
            "127.0.0.1", "169.254.1.1", "224.0.0.1", "255.255.255.255")) {
            assertFalse(bad.toString(), niuJoinLocalIpv4Valid(bad))
        }
    }

    @Test fun modelTitlesIncludeVerifiedScreens() {
        assertEquals("小牛 FX Pro 2025 5 寸（实验）", InstrumentModel.NIU_FX_PRO_2025.title)
        assertEquals("小牛 NX 风速 2026 4.3 寸", NiuPhotoModel.WIND.title)
        assertEquals("小牛 NXT Play 2024 5 寸", NiuPhotoModel.PLAY.title)
    }

    @Test fun fxWindSharesNxDefaultsWithIndependentSettings() {
        val fx = NiuPhotoOptions(NiuPhotoModel.FX_WIND)
        val nx = NiuPhotoOptions(NiuPhotoModel.WIND)
        assertEquals("小牛 FX 风速 2026 4.3 寸", fx.model.title)
        assertEquals(nx.copy(model = fx.model), fx)
        for (field in NiuPhotoField.entries) assertEquals(nx[field], fx[field])
        assertEquals(false, NiuProfileSnapshotCodec.keyPhoto(nx.model) == NiuProfileSnapshotCodec.keyPhoto(fx.model))
    }

    @Test fun nxtSportMatchesFxtSportWithIndependentSettings() {
        val nxt = NiuPhotoOptions(NiuPhotoModel.NXT_SPORT)
        val fxt = NiuPhotoOptions(NiuPhotoModel.FXT_SPORT)
        assertEquals("小牛 NXT Sport 2025 5 寸", nxt.model.title)
        assertEquals(fxt.copy(model = nxt.model), nxt)
        for (field in NiuPhotoField.entries) assertEquals(fxt[field], nxt[field])
        assertEquals(50, nxt[NiuPhotoField.FIRST])
        assertEquals(30, nxt[NiuPhotoField.NEXT])
        assertEquals(9216, nxt[NiuPhotoField.LIMIT])
        assertFalse(nxt.skipSame)
        assertFalse(NiuProfileSnapshotCodec.keyPhoto(nxt.model) == NiuProfileSnapshotCodec.keyPhoto(fxt.model))
    }

    @Test fun mtSportPhotoDefaults() {
        assertEquals(
            listOf(
                NiuPhotoModel.WIND,
                NiuPhotoModel.FX_WIND,
                NiuPhotoModel.NX_WIND_PLUS,
                NiuPhotoModel.FX_WIND_PLUS,
                NiuPhotoModel.MT_SPORT_2026,
                NiuPhotoModel.NL_CITI_2025,
                NiuPhotoModel.NLT_CITI_2025,
                NiuPhotoModel.NST_SPORT_2025,
                NiuPhotoModel.NST_CITI_2026,
                NiuPhotoModel.FS_CITI_2026,
                NiuPhotoModel.FXT_SPORT,
                NiuPhotoModel.NXT_SPORT,
                NiuPhotoModel.PLAY,
                NiuPhotoModel.NXT2_CITI_2026,
                NiuPhotoModel.NXT2_SPORT_2026,
                NiuPhotoModel.NX_MARATHON_2026,
            ),
            NiuPhotoModel.entries,
        )
        assertEquals(
            listOf(
                NiuPhotoModel.FX_WIND,
                NiuPhotoModel.NX_WIND_PLUS,
                NiuPhotoModel.FX_WIND_PLUS,
                NiuPhotoModel.NL_CITI_2025,
                NiuPhotoModel.NST_CITI_2026,
                NiuPhotoModel.FS_CITI_2026,
                NiuPhotoModel.NXT_SPORT,
                NiuPhotoModel.NXT2_CITI_2026,
                NiuPhotoModel.NXT2_SPORT_2026,
                NiuPhotoModel.NX_MARATHON_2026,
            ),
            NiuPhotoModel.entries.filter { it.needsVerification },
        )
        assertEquals("小牛 FXT Sport 2025 5 寸", NiuPhotoModel.FXT_SPORT.title)
        val options = NiuPhotoOptions(NiuPhotoModel.MT_SPORT_2026)
        assertEquals("小牛 MT Sport 2026 4.3 寸", options.model.title)
        assertEquals(345, options[NiuPhotoField.WIDTH])
        assertEquals(255, options[NiuPhotoField.HEIGHT])
        assertEquals(50, options[NiuPhotoField.FIRST])
        assertEquals(70, options[NiuPhotoField.NEXT])
        assertEquals(300, options[NiuPhotoField.INTERVAL])
        assertEquals(501, options[NiuPhotoField.PAYLOAD])
        assertEquals(9216, options[NiuPhotoField.LIMIT])
        assertEquals(false, options.skipSame)
    }

    @Test fun nstCitiSharesMtSportDefaultsWithIndependentStorage() {
        val nst = NiuPhotoOptions(NiuPhotoModel.NST_CITI_2026)
        val mt = NiuPhotoOptions(NiuPhotoModel.MT_SPORT_2026)
        val nlt = NiuPhotoOptions(NiuPhotoModel.NLT_CITI_2025)
        assertEquals("小牛 NST Citi 2026 4.3 寸", nst.model.title)
        assertEquals(mt.copy(model = nst.model), nst)
        for (field in NiuPhotoField.entries) assertEquals(mt[field], nst[field])
        assertEquals(345, nst[NiuPhotoField.WIDTH])
        assertEquals(255, nst[NiuPhotoField.HEIGHT])
        assertEquals(50, nst[NiuPhotoField.FIRST])
        assertEquals(70, nst[NiuPhotoField.NEXT])
        assertEquals(300, nst[NiuPhotoField.INTERVAL])
        assertEquals(501, nst[NiuPhotoField.PAYLOAD])
        assertEquals(30, nst[NiuPhotoField.GROUP])
        assertEquals(9216, nst[NiuPhotoField.LIMIT])
        assertFalse(nst.skipSame)
        assertTrue(nst.model.needsVerification)
        assertTrue(nst.model.showsVerificationBadge)
        assertTrue(nst.model.isExplicitlyUnverified)
        assertEquals("未验证", nst.model.listVerificationText)
        assertEquals("未验证", nst.model.detailVerificationText)
        assertFalse(NiuBlePlayCompat.supports(nst.model, 20))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(mt.model), NiuProfileSnapshotCodec.keyPhoto(nst.model))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(nlt.model), NiuProfileSnapshotCodec.keyPhoto(nst.model))

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("MT_SPORT_2026." + NiuPhotoField.NEXT.name, 55)
            .putInt("MT_SPORT_2026." + NiuPhotoField.INTERVAL.name, 1200)
            .putInt("NLT_CITI_2025." + NiuPhotoField.NEXT.name, 66)
            .putInt("NST_CITI_2026." + NiuPhotoField.NEXT.name, 88)
            .putInt("NST_CITI_2026." + NiuPhotoField.INTERVAL.name, 1500)
            .apply()
        val sport = loadPhotoOptions(prefs, NiuPhotoModel.NST_SPORT_2025)
        assertEquals(70, sport[NiuPhotoField.NEXT])
        assertTrue(sport.hdNavigation)
        assertFalse(sport.skipSame)
        NiuPhotoField.entries.forEach { assertEquals(nlt[it], sport[it]) }
        val loadedNst = loadPhotoOptions(prefs, NiuPhotoModel.NST_CITI_2026)
        assertEquals(88, loadedNst[NiuPhotoField.NEXT])
        assertEquals(1500, loadedNst[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.MT_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(66, loadPhotoOptions(prefs, NiuPhotoModel.NLT_CITI_2025)[NiuPhotoField.NEXT])
        prefs.edit()
            .remove("NST_CITI_2026." + NiuPhotoField.NEXT.name)
            .remove("NST_CITI_2026." + NiuPhotoField.INTERVAL.name)
            .apply()
        assertEquals(70, loadPhotoOptions(prefs, NiuPhotoModel.NST_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.NST_CITI_2026)[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.MT_SPORT_2026)[NiuPhotoField.NEXT])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NLT_CITI_2025, nlt))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NST_CITI_2026))
        val customNst = nst.copy(values = mapOf(NiuPhotoField.NEXT to 77, NiuPhotoField.INTERVAL to 1400))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NST_CITI_2026, customNst))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NST_CITI_2026)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(customNst[field], loaded!![field])
    }

    @Test fun nlCitiSharesMtSportDefaultsWithIndependentStorage() {
        val nl = NiuPhotoModel.NL_CITI_2025
        val mt = NiuPhotoModel.MT_SPORT_2026
        assertEquals("小牛 NL Citi 2025 4.3 寸", nl.title)
        assertEquals(NiuPhotoOptions(mt).copy(model = nl), NiuPhotoOptions(nl))
        for (field in NiuPhotoField.entries) assertEquals(mt.initial(field), nl.initial(field))
        assertEquals("未验证", nl.listVerificationText)
        assertEquals("未验证", nl.detailVerificationText)
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(mt), NiuProfileSnapshotCodec.keyPhoto(nl))
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit().putInt("MT_SPORT_2026.NEXT", 55).putInt("NLT_CITI_2025.NEXT", 66).apply()
        assertEquals(70, loadPhotoOptions(prefs, nl)[NiuPhotoField.NEXT])
        prefs.edit().putInt("NL_CITI_2025.NEXT", 83).apply()
        assertEquals(83, loadPhotoOptions(prefs, nl)[NiuPhotoField.NEXT])
        assertEquals(55, loadPhotoOptions(prefs, mt)[NiuPhotoField.NEXT])
    }

    @Test fun fsCitiSharesNxWindDefaultsWithIndependentStorage() {
        val fs = NiuPhotoOptions(NiuPhotoModel.FS_CITI_2026)
        val wind = NiuPhotoOptions(NiuPhotoModel.WIND)
        val nlt = NiuPhotoOptions(NiuPhotoModel.NLT_CITI_2025)
        assertEquals("小牛 FS Citi 2026 4.3 寸", fs.model.title)
        assertEquals(wind.copy(model = fs.model), fs)
        for (field in NiuPhotoField.entries) assertEquals(wind[field], fs[field])
        assertEquals(345, fs[NiuPhotoField.WIDTH])
        assertEquals(255, fs[NiuPhotoField.HEIGHT])
        assertEquals(40, fs[NiuPhotoField.FIRST])
        assertEquals(30, fs[NiuPhotoField.NEXT])
        assertEquals(300, fs[NiuPhotoField.INTERVAL])
        assertEquals(501, fs[NiuPhotoField.PAYLOAD])
        assertEquals(30, fs[NiuPhotoField.GROUP])
        assertEquals(9216, fs[NiuPhotoField.LIMIT])
        assertTrue(fs.skipSame)
        assertTrue(fs.model.needsVerification)
        assertTrue(fs.model.showsVerificationBadge)
        assertTrue(fs.model.isExplicitlyUnverified)
        assertEquals("未验证", fs.model.listVerificationText)
        assertEquals("未验证", fs.model.detailVerificationText)
        assertEquals("20", niuPhotoModelReferenceProtocol(fs.model))
        assertEquals(20, niuPhotoModelDefaultBleVersion(fs.model))
        assertFalse(NiuBlePlayCompat.supports(fs.model, 20))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(wind.model), NiuProfileSnapshotCodec.keyPhoto(fs.model))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(nlt.model), NiuProfileSnapshotCodec.keyPhoto(fs.model))

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("WIND." + NiuPhotoField.NEXT.name, 55)
            .putInt("WIND." + NiuPhotoField.INTERVAL.name, 1200)
            .putInt("NLT_CITI_2025." + NiuPhotoField.NEXT.name, 66)
            .putInt("FS_CITI_2026." + NiuPhotoField.NEXT.name, 88)
            .putInt("FS_CITI_2026." + NiuPhotoField.INTERVAL.name, 1500)
            .apply()
        val loadedFs = loadPhotoOptions(prefs, NiuPhotoModel.FS_CITI_2026)
        assertEquals(88, loadedFs[NiuPhotoField.NEXT])
        assertEquals(1500, loadedFs[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.WIND)[NiuPhotoField.NEXT])
        assertEquals(66, loadPhotoOptions(prefs, NiuPhotoModel.NLT_CITI_2025)[NiuPhotoField.NEXT])
        prefs.edit()
            .remove("FS_CITI_2026." + NiuPhotoField.NEXT.name)
            .remove("FS_CITI_2026." + NiuPhotoField.INTERVAL.name)
            .apply()
        assertEquals(30, loadPhotoOptions(prefs, NiuPhotoModel.FS_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.FS_CITI_2026)[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.WIND)[NiuPhotoField.NEXT])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NLT_CITI_2025, nlt))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.FS_CITI_2026))
        val customFs = fs.copy(values = mapOf(NiuPhotoField.NEXT to 77, NiuPhotoField.INTERVAL to 1400))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.FS_CITI_2026, customFs))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.FS_CITI_2026)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(customFs[field], loaded!![field])
    }

    @Test fun nltCitiSharesMtSportDefaultsWithIndependentStorage() {
        val nlt = NiuPhotoOptions(NiuPhotoModel.NLT_CITI_2025)
        val mt = NiuPhotoOptions(NiuPhotoModel.MT_SPORT_2026)
        assertEquals("小牛 NLT Citi 2025 4.3 寸", nlt.model.title)
        assertEquals(mt.copy(model = nlt.model), nlt)
        for (field in NiuPhotoField.entries) assertEquals(mt[field], nlt[field])
        assertEquals(345, nlt[NiuPhotoField.WIDTH])
        assertEquals(255, nlt[NiuPhotoField.HEIGHT])
        assertEquals(50, nlt[NiuPhotoField.FIRST])
        assertEquals(70, nlt[NiuPhotoField.NEXT])
        assertEquals(300, nlt[NiuPhotoField.INTERVAL])
        assertEquals(501, nlt[NiuPhotoField.PAYLOAD])
        assertEquals(30, nlt[NiuPhotoField.GROUP])
        assertEquals(9216, nlt[NiuPhotoField.LIMIT])
        assertFalse(nlt.skipSame)
        assertFalse(nlt.model.needsVerification)
        assertFalse(nlt.model.showsVerificationBadge)
        assertFalse(NiuBlePlayCompat.supports(nlt.model, 20))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(mt.model), NiuProfileSnapshotCodec.keyPhoto(nlt.model))

        val customMt = NiuPhotoOptions(
            NiuPhotoModel.MT_SPORT_2026,
            mapOf(NiuPhotoField.NEXT to 55, NiuPhotoField.INTERVAL to 1200),
        )
        assertEquals(55, customMt[NiuPhotoField.NEXT])
        assertEquals(1200, customMt[NiuPhotoField.INTERVAL])
        assertEquals(70, nlt[NiuPhotoField.NEXT])
        assertEquals(300, nlt[NiuPhotoField.INTERVAL])

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("MT_SPORT_2026." + NiuPhotoField.NEXT.name, 55)
            .putInt("MT_SPORT_2026." + NiuPhotoField.INTERVAL.name, 1200)
            .putInt("NLT_CITI_2025." + NiuPhotoField.NEXT.name, 88)
            .apply()
        assertEquals(88, loadPhotoOptions(prefs, NiuPhotoModel.NLT_CITI_2025)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.NLT_CITI_2025)[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.MT_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(1200, loadPhotoOptions(prefs, NiuPhotoModel.MT_SPORT_2026)[NiuPhotoField.INTERVAL])
        prefs.edit().remove("NLT_CITI_2025." + NiuPhotoField.NEXT.name).apply()
        assertEquals(70, loadPhotoOptions(prefs, NiuPhotoModel.NLT_CITI_2025)[NiuPhotoField.NEXT])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.MT_SPORT_2026)[NiuPhotoField.NEXT])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.MT_SPORT_2026, customMt))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NLT_CITI_2025))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NLT_CITI_2025, nlt))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NLT_CITI_2025)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(nlt[field], loaded!![field])
    }

    @Test fun nxt2CitiDefaultsAndIndependentStorage() {
        val nxt2 = NiuPhotoOptions(NiuPhotoModel.NXT2_CITI_2026)
        val nxt = NiuPhotoOptions(NiuPhotoModel.NXT_SPORT)
        assertEquals("小牛 NXT2 Citi 2026 5 寸", nxt2.model.title)
        assertEquals(345, nxt2[NiuPhotoField.WIDTH])
        assertEquals(255, nxt2[NiuPhotoField.HEIGHT])
        assertEquals(50, nxt2[NiuPhotoField.FIRST])
        assertEquals(70, nxt2[NiuPhotoField.NEXT])
        assertEquals(300, nxt2[NiuPhotoField.INTERVAL])
        assertEquals(494, nxt2[NiuPhotoField.PAYLOAD])
        assertEquals(30, nxt2[NiuPhotoField.GROUP])
        assertEquals(9216, nxt2[NiuPhotoField.LIMIT])
        assertFalse(nxt2.skipSame)
        assertTrue(nxt2.model.needsVerification)
        assertTrue(nxt2.model.showsVerificationBadge)
        assertFalse(NiuBlePlayCompat.supports(nxt2.model, 20))
        assertFalse(NiuBlePlayCompat.supports(nxt2.model, 21))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(nxt.model), NiuProfileSnapshotCodec.keyPhoto(nxt2.model))

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("NXT_SPORT." + NiuPhotoField.NEXT.name, 55)
            .putInt("NXT_SPORT." + NiuPhotoField.INTERVAL.name, 300)
            .putInt("NXT2_CITI_2026." + NiuPhotoField.NEXT.name, 88)
            .putInt("NXT2_CITI_2026." + NiuPhotoField.INTERVAL.name, 1500)
            .apply()
        assertEquals(88, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(1500, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.NXT_SPORT)[NiuPhotoField.NEXT])
        prefs.edit()
            .remove("NXT2_CITI_2026." + NiuPhotoField.NEXT.name)
            .remove("NXT2_CITI_2026." + NiuPhotoField.INTERVAL.name)
            .apply()
        assertEquals(70, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.INTERVAL])
        assertEquals(55, loadPhotoOptions(prefs, NiuPhotoModel.NXT_SPORT)[NiuPhotoField.NEXT])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        val custom = nxt2.copy(values = mapOf(NiuPhotoField.NEXT to 66, NiuPhotoField.INTERVAL to 1800))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NXT_SPORT, nxt))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NXT2_CITI_2026))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NXT2_CITI_2026, custom))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NXT2_CITI_2026)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(custom[field], loaded!![field])
    }

    @Test fun nxt2SportDefaultsAndIndependentStorage() {
        val citi = NiuPhotoOptions(NiuPhotoModel.NXT2_CITI_2026)
        val sport = NiuPhotoOptions(NiuPhotoModel.NXT2_SPORT_2026)
        assertEquals("小牛 NXT2 Sport 2026 5 寸", sport.model.title)
        assertEquals(citi.copy(model = sport.model), sport)
        for (field in NiuPhotoField.entries) assertEquals(citi[field], sport[field])
        assertEquals(345, sport[NiuPhotoField.WIDTH])
        assertEquals(255, sport[NiuPhotoField.HEIGHT])
        assertEquals(50, sport[NiuPhotoField.FIRST])
        assertEquals(70, sport[NiuPhotoField.NEXT])
        assertEquals(300, sport[NiuPhotoField.INTERVAL])
        assertEquals(494, sport[NiuPhotoField.PAYLOAD])
        assertEquals(30, sport[NiuPhotoField.GROUP])
        assertEquals(9216, sport[NiuPhotoField.LIMIT])
        assertFalse(sport.skipSame)
        assertTrue(sport.model.needsVerification)
        assertTrue(sport.model.showsVerificationBadge)
        assertFalse(NiuBlePlayCompat.supports(sport.model, 20))
        assertFalse(NiuBlePlayCompat.supports(sport.model, 21))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(citi.model), NiuProfileSnapshotCodec.keyPhoto(sport.model))

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("NXT2_CITI_2026." + NiuPhotoField.NEXT.name, 90)
            .putInt("NXT2_CITI_2026." + NiuPhotoField.INTERVAL.name, 1500)
            .putInt("NXT2_SPORT_2026." + NiuPhotoField.NEXT.name, 85)
            .putInt("NXT2_SPORT_2026." + NiuPhotoField.INTERVAL.name, 1800)
            .apply()
        assertEquals(85, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(1800, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.INTERVAL])
        assertEquals(90, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(1500, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.INTERVAL])
        prefs.edit()
            .remove("NXT2_SPORT_2026." + NiuPhotoField.NEXT.name)
            .remove("NXT2_SPORT_2026." + NiuPhotoField.INTERVAL.name)
            .apply()
        assertEquals(70, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.INTERVAL])
        assertEquals(90, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.NEXT])
        assertEquals(1500, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_CITI_2026)[NiuPhotoField.INTERVAL])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        val custom = sport.copy(values = mapOf(NiuPhotoField.NEXT to 66, NiuPhotoField.INTERVAL to 1800))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NXT2_CITI_2026, citi))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NXT2_SPORT_2026))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NXT2_SPORT_2026, custom))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NXT2_SPORT_2026)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(custom[field], loaded!![field])
    }

    @Test fun nxMarathon2026DefaultsAndIndependentStorage() {
        val citi = NiuPhotoOptions(NiuPhotoModel.NXT2_CITI_2026)
        val sport = NiuPhotoOptions(NiuPhotoModel.NXT2_SPORT_2026)
        val marathon = NiuPhotoOptions(NiuPhotoModel.NX_MARATHON_2026)
        assertEquals("小牛 NX 马拉松 2026 5 寸", marathon.model.title)
        assertEquals(sport.copy(model = marathon.model), marathon)
        for (field in NiuPhotoField.entries) assertEquals(sport[field], marathon[field])
        for (field in NiuPhotoField.entries) assertEquals(citi[field], marathon[field])
        assertEquals(345, marathon[NiuPhotoField.WIDTH])
        assertEquals(255, marathon[NiuPhotoField.HEIGHT])
        assertEquals(50, marathon[NiuPhotoField.FIRST])
        assertEquals(70, marathon[NiuPhotoField.NEXT])
        assertEquals(300, marathon[NiuPhotoField.INTERVAL])
        assertEquals(494, marathon[NiuPhotoField.PAYLOAD])
        assertEquals(30, marathon[NiuPhotoField.GROUP])
        assertEquals(9216, marathon[NiuPhotoField.LIMIT])
        assertFalse(marathon.skipSame)
        assertTrue(marathon.model.needsVerification)
        assertTrue(marathon.model.showsVerificationBadge)
        assertTrue(marathon.model.isExplicitlyUnverified)
        assertEquals("未验证", marathon.model.listVerificationText)
        assertEquals("未验证", marathon.model.detailVerificationText)
        assertEquals("21", niuPhotoModelReferenceProtocol(marathon.model))
        assertFalse(NiuBlePlayCompat.supports(marathon.model, 20))
        assertFalse(NiuBlePlayCompat.supports(marathon.model, 21))
        assertTrue(NiuBleNxt2PhotoPacing.supports(marathon.model, 21))
        assertFalse(NiuBleNxt2PhotoPacing.supports(marathon.model, 20))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(citi.model), NiuProfileSnapshotCodec.keyPhoto(marathon.model))
        assertNotEquals(NiuProfileSnapshotCodec.keyPhoto(sport.model), NiuProfileSnapshotCodec.keyPhoto(marathon.model))

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        prefs.edit()
            .putInt("NXT2_SPORT_2026." + NiuPhotoField.NEXT.name, 85)
            .putInt("NXT2_SPORT_2026." + NiuPhotoField.INTERVAL.name, 1800)
            .putInt("NX_MARATHON_2026." + NiuPhotoField.NEXT.name, 75)
            .putInt("NX_MARATHON_2026." + NiuPhotoField.INTERVAL.name, 1600)
            .apply()
        assertEquals(75, loadPhotoOptions(prefs, NiuPhotoModel.NX_MARATHON_2026)[NiuPhotoField.NEXT])
        assertEquals(1600, loadPhotoOptions(prefs, NiuPhotoModel.NX_MARATHON_2026)[NiuPhotoField.INTERVAL])
        assertEquals(85, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(1800, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.INTERVAL])
        prefs.edit()
            .remove("NX_MARATHON_2026." + NiuPhotoField.NEXT.name)
            .remove("NX_MARATHON_2026." + NiuPhotoField.INTERVAL.name)
            .apply()
        assertEquals(70, loadPhotoOptions(prefs, NiuPhotoModel.NX_MARATHON_2026)[NiuPhotoField.NEXT])
        assertEquals(300, loadPhotoOptions(prefs, NiuPhotoModel.NX_MARATHON_2026)[NiuPhotoField.INTERVAL])
        assertEquals(85, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.NEXT])
        assertEquals(1800, loadPhotoOptions(prefs, NiuPhotoModel.NXT2_SPORT_2026)[NiuPhotoField.INTERVAL])

        val snapshots = NiuAspectCompensationTest.MemoryPrefs()
        val custom = marathon.copy(values = mapOf(NiuPhotoField.NEXT to 66, NiuPhotoField.INTERVAL to 1800))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NXT2_SPORT_2026, sport))
        assertNull(NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NX_MARATHON_2026))
        assertTrue(NiuProfileSnapshotCodec.savePhoto(snapshots, NiuPhotoModel.NX_MARATHON_2026, custom))
        val loaded = NiuProfileSnapshotCodec.loadPhoto(snapshots, NiuPhotoModel.NX_MARATHON_2026)
        assertNotNull(loaded)
        for (field in NiuPhotoField.entries) assertEquals(custom[field], loaded!![field])
    }

    @Test fun allBleModelsUseSameDefaultImageSize() {
        for (model in NiuPhotoModel.entries) {
            val options = NiuPhotoOptions(model)
            val actual = options.applyTo(NiuBleSettings())
            assertEquals(345, actual.imageWidth)
            assertEquals(255, actual.imageHeight)
            assertEquals(300, options[NiuPhotoField.INTERVAL])
        }
    }

    private class Vehicle : NiuAuthorizedVehicleProjectionSession, NiuAuthorizedNetworkSetup {
        var id = 42L
        var ready = true
        override val setupVehicleName = "test"
        override fun generation() = id
        override fun isReady() = ready
        override fun supportsSetup(mode: NiuConnectionMode) = true
        var reads = 0
        var duringRead: () -> NiuVehicleProjectionInfo? = { null }
        override fun queryProjectionInfo(timeoutMillis: Long): NiuVehicleProjectionInfo? {
            reads++
            return duringRead()
        }
        override fun stop() { ready = false }
        override fun submitNetwork(request: NiuNetworkRequest, generation: Long, timeoutMillis: Long) =
            NiuNetworkReply.Rejected
        fun attempt(mode: NiuConnectionMode) = NiuNetworkSetupAttempt(
            this, mode, InstrumentModel.NIU_NXT_HYPER, this)
    }

    private val profile = NiuJoinProfile("lab", "test-only")

    private class Business(override val supportsVehicleNetwork: Boolean?) : NiuHotspotBusiness {
        override val vehicleName = "fixture"
        override val canPrepareDashboard = true
        override var generation = 42L
        var idle = true
        var onWrite = {}
        var statusJson =
            """{"db_wifi_projection_info":{"tcpServreIP":"10.1.2.3","tcpServerStatus":2,"hotspotConnectionStatus":3}}"""
        val events = mutableListOf<String>()
        override fun authorized() = true
        override fun navigationIdle() = idle
        override fun startHotConfig(profile: NiuJoinProfile, type: Int, generation: Long, timeoutMs: Long): NiuNetworkReply {
            events.add("phone$type")
            onWrite()
            return NiuNetworkReply.Accepted
        }
        override fun startVehicleNetwork(profile: NiuJoinProfile, generation: Long, timeoutMs: Long): NiuNetworkReply {
            events.add("vehicle")
            onWrite()
            return NiuNetworkReply.Accepted
        }
        private fun status() = NiuAuthorizedProjectionStatusReply(generation, NiuProjectionNavigationReply.ALLOWED_IDLE,
            statusJson.encodeToByteArray())
        override fun readHotspotStatus(generation: Long, timeoutMs: Long) = status().also { events.add("readHotspot") }
        override fun readTcpStatus(type: Int, generation: Long, timeoutMs: Long) = status().also { events.add("readTcp$type") }
    }

    @Test fun dashboardTcpPollsTcpOnceAndNeverHotspotEvenWhenVehicleSupportsNetworks() {
        val json = Business(true)
        val adapter = NiuHotspotAdapter(json)
        assertTrue(adapter.dashboardTcpReady(1000))
        assertEquals(listOf("readTcp1"), json.events)
        // TCP-only JSON without hotspot/IP fields is valid AP readiness; explicit hotspot 2 is not.
        json.statusJson = """{"db_wifi_projection_info":{"tcpServerStatus":2}}"""
        assertTrue(adapter.dashboardTcpReady(1000))
        assertEquals(listOf("readTcp1", "readTcp1"), json.events)
        json.statusJson = """{"db_wifi_projection_info":{"tcpServerStatus":2,"hotspotConnectionStatus":2}}"""
        assertFalse(adapter.dashboardTcpReady(1000))
        assertEquals(listOf("readTcp1", "readTcp1", "readTcp1"), json.events)
        // Observe/reuse/unknown/timeout-style outcomes and other modes never mark confirmation.
        for (notAccepted in listOf(
            NiuReplyClass.REUSED, NiuReplyClass.PREFLIGHT_ONLY, NiuReplyClass.UNKNOWN,
            NiuReplyClass.BUSY, NiuReplyClass.ABNORMAL, NiuReplyClass.REJECTED,
        )) {
            assertFalse(niuSetupConfirmationEligible(
                NiuConnectionMode.CONFIGURED_NETWORK, notAccepted, submittedProfilePresent = true,
                statusVerified = true,
            ))
        }
        assertFalse(niuSetupConfirmationEligible(
            NiuConnectionMode.CONFIGURED_NETWORK, NiuReplyClass.ACCEPTED, submittedProfilePresent = true,
            statusVerified = false,
        ))
        assertFalse(niuSetupConfirmationEligible(
            NiuConnectionMode.CONFIGURED_NETWORK, NiuReplyClass.ACCEPTED, submittedProfilePresent = false,
            statusVerified = true,
        ))
        for (mode in listOf(
            NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.DASHBOARD_WIFI,
            NiuConnectionMode.WIFI_DIRECT_P2P,
        )) {
            assertFalse(niuSetupConfirmationEligible(
                mode, NiuReplyClass.ACCEPTED, submittedProfilePresent = true, statusVerified = true,
            ))
        }
        assertTrue(niuSetupConfirmationEligible(
            NiuConnectionMode.CONFIGURED_NETWORK, NiuReplyClass.ACCEPTED,
            submittedProfilePresent = true, statusVerified = true,
        ))
    }

    @Test fun confirmedMetadataIsVehicleScopedFingerprintOnlyAndPrunesUnsavedOrChangedSecrets() {
        val home = NiuJoinProfile("Home", "test-only-a")
        val homeNewPassword = NiuJoinProfile("Home", "test-only-b")
        val manual = NiuJoinProfile("Temporary", "test-only-c")
        val vehicleA = "a".repeat(64)
        val vehicleB = "b".repeat(64)
        assertTrue(niuConfirmedVehicleDigestValid(vehicleA))
        for (bad in listOf(null, "", "abc", "A".repeat(64), "g".repeat(64), "a".repeat(63), "a".repeat(65))) {
            assertFalse(bad.toString(), niuConfirmedVehicleDigestValid(bad))
        }
        // Manual/QR-only input never matches saved profiles; passwords are fingerprinted, not stored.
        assertFalse(niuConfirmedProfileSaved(emptyList(), manual))
        assertFalse(niuConfirmedProfileSaved(listOf(home), homeNewPassword))
        assertTrue(niuConfirmedProfileSaved(listOf(home), NiuJoinProfile("Home", "test-only-a")))
        val fingerprint = niuProfileFingerprint(home)
        assertEquals(64, fingerprint.length)
        assertFalse(fingerprint.contains("test-only"))
        assertFalse(niuProfileFingerprint(homeNewPassword) == fingerprint)

        val entriesA = listOf(NiuConfirmedEntry(vehicleA, fingerprint))
        val entriesB = listOf(NiuConfirmedEntry(vehicleB, fingerprint))
        assertEquals(entriesA, niuConfirmedEntriesPruned(entriesA, listOf(home)))
        // Changing the saved password invalidates the old confirmation marker.
        assertTrue(niuConfirmedEntriesPruned(entriesA, listOf(homeNewPassword)).isEmpty())
        // Same SSID on another vehicle never matches this vehicle's digest.
        assertFalse(entriesB.any { it.vehicleDigest == vehicleA && it.profileFingerprint == fingerprint })
        // Removing the profile from saved history/preset prunes its confirmation.
        assertTrue(niuConfirmedEntriesPruned(entriesA, emptyList()).isEmpty())
        // Encrypted payload format contains only digests/fingerprints and fails closed on corruption.
        val encoded = niuEncodeConfirmedEntries(entriesA + entriesB)
        val text = encoded.decodeToString()
        assertFalse(text.contains("Home"))
        assertFalse(text.contains("test-only"))
        assertEquals(entriesA + entriesB, niuDecodeConfirmedEntries(encoded))
        assertTrue(niuDecodeConfirmedEntries("corrupted".toByteArray()).isEmpty())
        val mixed = "bad\n" + text
        assertTrue(niuDecodeConfirmedEntries(mixed.toByteArray()).isEmpty())
    }

    @Test fun eachHotspotRouteWritesOnceThenOnlyReads() {
        for (flag in listOf(false, true)) {
            val link = Business(flag)
            val adapter = NiuHotspotAdapter(link)
            val session = NiuProjectionSessionCoordinator(adapter, 42)
            val attempt = NiuNetworkSetupAttempt(session, NiuConnectionMode.PHONE_HOTSPOT,
                InstrumentModel.NIU_FX_PRO_2025, requireNotNull(session.networkSetup))
            val request = requireNotNull(attempt.request(session, profile))
            assertTrue(attempt.accept(session, adapter.submitNetwork(request, 42, 5000)))
            assertNull(attempt.request(session, profile))
            repeat(2) { assertTrue(session.queryProjectionInfo(1500)?.tcpReady == true) }
            assertEquals(if (flag) listOf("phone1", "readHotspot", "readHotspot")
                else listOf("phone1", "readTcp1", "readTcp1"), link.events)
            adapter.stop()
            assertNull(session.queryProjectionInfo(1500))
        }
    }

    @Test fun staleBusyAndUnknownSessionsNeverGrantSetup() {
        val link = Business(false)
        val adapter = NiuHotspotAdapter(link)
        val request = NiuNetworkRequest.JoinPhoneHotspot(profile)
        assertFalse(NiuHotspotAdapter(Business(null)).supportsSetup(NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(adapter.supportsSetup(NiuConnectionMode.CONFIGURED_NETWORK))
        assertEquals(NiuNetworkReply.Rejected, adapter.submitNetwork(request, 41, 5000))
        link.idle = false
        assertEquals(NiuNetworkReply.Rejected, adapter.submitNetwork(request, 42, 5000))
        assertTrue(link.events.isEmpty())
        link.idle = true
        link.onWrite = { link.generation = 43L }
        assertEquals(NiuNetworkReply.Rejected, adapter.submitNetwork(request, 42, 5000))
        assertNull(adapter.requestProjectionStatus(1500))
        assertEquals(listOf("phone1"), link.events)
    }

    @Test fun setupIsSingleUseAndModeSpecific() {
        val vehicle = Vehicle()
        for (mode in NiuConnectionMode.entries) {
            val attempt = vehicle.attempt(mode)
            assertFalse(attempt.accept(vehicle, NiuNetworkReply.Accepted))
            assertNull(attempt.request(Vehicle(), profile))
            when (mode) {
                NiuConnectionMode.DASHBOARD_WIFI -> {
                    assertNull(attempt.request(vehicle, profile))
                    assertSame(NiuNetworkRequest.PrepareDashboard, attempt.request(vehicle, null))
                    assertTrue(attempt.accept(vehicle, NiuNetworkReply.DashboardReady(profile)))
                }
                NiuConnectionMode.WIFI_DIRECT_P2P -> {
                    assertNull(attempt.request(vehicle, null))
                    assertNull(attempt.request(vehicle, profile))
                    continue
                }
                else -> {
                    assertNull(attempt.request(vehicle, NiuJoinProfile("ap", "")))
                    val request = attempt.request(vehicle, profile)
                    if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                        assertTrue(request is NiuNetworkRequest.JoinPhoneHotspot)
                    else assertTrue(request is NiuNetworkRequest.JoinConfiguredNetwork)
                    assertTrue(attempt.accept(vehicle, NiuNetworkReply.Accepted))
                }
            }
            assertTrue(attempt.accepted)
            assertNull(attempt.request(vehicle, profile))
            assertFalse(attempt.accept(vehicle, NiuNetworkReply.Accepted))
        }
    }

    @Test fun readOnlyPreflightIsSingleUseAndOnlyForTheCurrentSession() {
        for (reply in listOf(NiuNetworkReply.Observing, NiuNetworkReply.Reusing)) {
            val vehicle = Vehicle()
            for (mode in listOf(NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK)) {
                val attempt = vehicle.attempt(mode)
                assertNotNull(attempt.request(vehicle, profile))
                assertTrue(attempt.accept(vehicle, reply))
                assertFalse(attempt.accept(vehicle, reply))
                assertNull(attempt.request(vehicle, profile))
            }
            val stale = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
            assertNotNull(stale.request(vehicle, profile))
            vehicle.id++
            assertFalse(stale.accept(vehicle, reply))
        }
    }

    @Test fun staleOrRejectedSetupCannotSucceed() {
        val vehicle = Vehicle()
        val stale = vehicle.attempt(NiuConnectionMode.CONFIGURED_NETWORK)
        assertNotNull(stale.request(vehicle, profile))
        vehicle.id++
        assertFalse(stale.accept(vehicle, NiuNetworkReply.Accepted))
        assertFalse(stale.accepted)
        val refused = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
        assertNotNull(refused.request(vehicle, profile))
        assertFalse(refused.accept(vehicle, NiuNetworkReply.Rejected))
        assertFalse(refused.accept(vehicle, NiuNetworkReply.Accepted))
        val ap = vehicle.attempt(NiuConnectionMode.DASHBOARD_WIFI)
        assertNotNull(ap.request(vehicle, null))
        assertFalse(ap.accept(vehicle, NiuNetworkReply.DashboardReady(NiuJoinProfile("open", ""))))
        val stopped = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
        vehicle.stop()
        assertNull(stopped.request(vehicle, profile))
    }

    @Test fun identityCheckFailureBlocksRequestAndAcceptBeforeWrite() {
        val vehicle = Vehicle()
        var valid = true
        val attempt = NiuNetworkSetupAttempt(
            vehicle, NiuConnectionMode.PHONE_HOTSPOT, InstrumentModel.NIU_NXT_HYPER, vehicle,
        ) { valid }
        assertNotNull(attempt.request(vehicle, profile))
        valid = false
        assertFalse(attempt.live(vehicle))
        assertFalse(attempt.accept(vehicle, NiuNetworkReply.Accepted))
        assertFalse(attempt.accepted)

        val blocked = NiuNetworkSetupAttempt(
            vehicle, NiuConnectionMode.PHONE_HOTSPOT, InstrumentModel.NIU_NXT_HYPER, vehicle,
        ) { false }
        assertNull(blocked.request(vehicle, profile))
    }

    @Test fun wifiSessionDiagnosticsAreStagedRedactedTimedAndIsolatedPerSession() {
        val now = longArrayOf(0L)
        val log = NiuBleDiagnosticLog(capacity = 32, clock = { 1_000L })
        val first = NiuWifiSessionDiagnostics(
            log, NiuConnectionMode.PHONE_HOTSPOT, sessionId = 1, clock = { now[0] },
        )
        first.stage(NiuWifiDiagnosticStage.BLUETOOTH, "开始连接绑定设备")
        now[0] = 120L
        first.stage(NiuWifiDiagnosticStage.AUTHORIZATION, "授权已验证")
        now[0] = 150L
        first.fail("授权被拒绝")
        val firstCount = log.snapshot().vehicle.size
        // Late callback from a finished session is ignored and cannot pollute a later session.
        first.stage(NiuWifiDiagnosticStage.CONFIG_SUBMIT, "晚到回调")
        assertEquals(firstCount, log.snapshot().vehicle.size)

        val second = NiuWifiSessionDiagnostics(
            log, NiuConnectionMode.CONFIGURED_NETWORK, sessionId = 2, clock = { now[0] },
        )
        now[0] = 200L
        second.stage(NiuWifiDiagnosticStage.CONFIG_SUBMIT, "密码=do-not-log")
        now[0] = 240L
        second.once(NiuWifiDiagnosticStage.INBOUND, "等待入网")
        second.once(NiuWifiDiagnosticStage.INBOUND, "不应重复")
        now[0] = 300L
        second.finish("流程走完")

        val lines = log.snapshot().vehicle
        assertTrue(lines.any {
            it.contains("PHONE_HOTSPOT") && it.contains("会话#1") &&
                it.contains("蓝牙准备") && it.contains("阶段完成") && it.contains("阶段耗时 120 ms")
        })
        assertTrue(lines.any {
            it.contains("会话#1") && it.contains("车辆授权") && it.contains("阶段开始") &&
                it.contains("总耗时 120 ms")
        })
        assertTrue(lines.any {
            it.contains("会话#1") && it.contains("失败位置：车辆授权") &&
                it.contains("阶段耗时 30 ms") && it.contains("总耗时 150 ms")
        })
        assertTrue(lines.any {
            it.contains("CONFIGURED_NETWORK") && it.contains("会话#2") &&
                it.contains("配置提交") && it.contains("阶段开始") && it.contains("总耗时 50 ms")
        })
        assertTrue(lines.any {
            it.contains("会话#2") && it.contains("配置提交") && it.contains("阶段完成") &&
                it.contains("阶段耗时 40 ms")
        })
        assertTrue(lines.any { it.contains("会话#2") && it.contains("仪表入网") && it.contains("等待入网") })
        assertEquals(1, lines.count {
            it.contains("会话#2") && it.contains("仪表入网") && it.contains("阶段开始")
        })
        assertTrue(lines.none { it.contains("不应重复") })
        assertTrue(lines.none { it.contains("do-not-log") })
        assertTrue(lines.none { it.contains("晚到回调") })
    }

    @Test fun automaticLookupWaitsForTcpAndDropsStaleReplies() {
        val vehicle = Vehicle()
        var elapsed = 0L
        val ready = NiuVehicleProjectionInfo(NiuIpv4.parse("192.168.11.9"), NiuVehicleHotspotState.CONNECTED, true)
        fun lookup(automatic: Boolean) = pollNiuProjectionStatus(vehicle, 42L, automatic, 10_000,
            active = { true }, elapsed = { elapsed }, pause = { elapsed += it })
        vehicle.duringRead = { if (vehicle.reads == 3) ready else ready.copy(tcpReady = false) }
        assertEquals(ready, lookup(true))
        assertEquals(3, vehicle.reads)
        vehicle.duringRead = { null }
        assertNull(lookup(false))
        assertEquals(4, vehicle.reads)
        vehicle.duringRead = { vehicle.id++; ready }
        assertNull(lookup(true))
        assertEquals(5, vehicle.reads)
    }

    @Test fun setupBlockReasonsDistinguishCapabilityNavigationVehicleAndAuthorization() {
        val phoneBusiness = Business(false)
        val adapter = NiuHotspotAdapter(phoneBusiness)
        assertNull(adapter.setupBlockReason(NiuConnectionMode.PHONE_HOTSPOT))
        assertTrue(adapter.setupBlockReason(NiuConnectionMode.CONFIGURED_NETWORK)!!.contains("未声明支持已配置网络"))
        val noDashboard = object : NiuHotspotBusiness by Business(false) {
            override val canPrepareDashboard = false
        }
        assertTrue(NiuHotspotAdapter(noDashboard).setupBlockReason(NiuConnectionMode.DASHBOARD_WIFI)!!
            .contains("不支持请求仪表热点"))
        assertNull(NiuHotspotAdapter(Business(true)).setupBlockReason(NiuConnectionMode.CONFIGURED_NETWORK))
        assertTrue(NiuHotspotAdapter(Business(null)).setupBlockReason(NiuConnectionMode.PHONE_HOTSPOT)!!
            .contains("能力未知"))
        phoneBusiness.idle = false
        assertTrue(adapter.setupBlockReason(NiuConnectionMode.PHONE_HOTSPOT)!!.contains("导航"))
        phoneBusiness.idle = true
        phoneBusiness.generation = 99L
        assertTrue(adapter.setupBlockReason(NiuConnectionMode.PHONE_HOTSPOT)!!.contains("授权"))
        // Blank vehicle identity is reported separately from capability and navigation.
        val blankVehicle = object : NiuHotspotBusiness by Business(false) {
            override val vehicleName = " "
            override val generation = 42L
        }
        assertTrue(NiuHotspotAdapter(blankVehicle).setupBlockReason(NiuConnectionMode.PHONE_HOTSPOT)!!
            .contains("不匹配"))
        assertEquals("已确认成功", niuHistoryConfirmLabel(true))
        assertEquals("仅保存", niuHistoryConfirmLabel(false))
    }

    @Test fun waitRouteIsBoundToAttemptModeAndUsesUnifiedCadence() {
        val vehicle = Vehicle()
        val dashboard = vehicle.attempt(NiuConnectionMode.DASHBOARD_WIFI)
        val phone = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
        val configured = vehicle.attempt(NiuConnectionMode.CONFIGURED_NETWORK)
        assertSame(NiuNetworkWaitRoute.TCP, dashboard.waitRoute)
        assertSame(NiuNetworkWaitRoute.HOTSPOT, phone.waitRoute)
        assertSame(NiuNetworkWaitRoute.HOTSPOT, configured.waitRoute)
        assertEquals(20_000L, NiuNetworkWaitRoute.HOTSPOT.budgetMs)
        assertEquals(15_000L, NiuNetworkWaitRoute.TCP.budgetMs)
        assertEquals(1_000L, NiuNetworkWaitRoute.HOTSPOT.delayMs(true))
        assertEquals(1_000L, NiuNetworkWaitRoute.HOTSPOT.delayMs(false))
        assertEquals(2_000L, NiuNetworkWaitRoute.TCP.delayMs(true))
        assertEquals(500L, NiuNetworkWaitRoute.TCP.delayMs(false))
    }

    @Test fun phoneHotspotStartupDiagnosisIsSpecificAndNeverRejectsValidRoutes() {
        fun diagnose(
            target: Boolean = false,
            matching: Boolean = true,
            bt: NiuHotspotBluetoothState = NiuHotspotBluetoothState.UNKNOWN,
            vehicle: NiuHotspotVehicleState = NiuHotspotVehicleState.UNKNOWN,
            temp: NiuHotspotTempHotspotState = NiuHotspotTempHotspotState.None,
        ) = niuPhoneHotspotStartupProblem(target, matching, bt, vehicle, temp)

        // Manual/fresh target plus matching hotspot route works without BLE.
        assertNull(diagnose(target = true, matching = true, bt = NiuHotspotBluetoothState.DISCONNECTED,
            vehicle = NiuHotspotVehicleState.NETWORK_FAILED))
        // Missing local hotspot interface is not a missing-BLE diagnosis.
        assertEquals(NiuHotspotStartupProblem.NoHotspotNetwork,
            diagnose(target = true, matching = false, bt = NiuHotspotBluetoothState.DISCONNECTED))
        assertEquals(NiuHotspotStartupProblem.NoHotspotNetwork, diagnose(matching = false))
        assertEquals(NiuHotspotStartupProblem.TempHotspotFailed("无法创建"),
            diagnose(matching = false, temp = NiuHotspotTempHotspotState.Failed("无法创建")))
        assertEquals(NiuHotspotStartupProblem.TempHotspotLost("热点已关闭"),
            diagnose(matching = false, temp = NiuHotspotTempHotspotState.Lost("热点已关闭")))
        // Actionable Bluetooth/authorization/vehicle distinctions.
        assertEquals(NiuHotspotStartupProblem.BluetoothDisconnected,
            diagnose(bt = NiuHotspotBluetoothState.DISCONNECTED))
        assertEquals(NiuHotspotStartupProblem.BluetoothAuthorizationUnavailable,
            diagnose(bt = NiuHotspotBluetoothState.CONNECTED_UNAUTHORIZED))
        assertEquals(NiuHotspotStartupProblem.MissingAuthorizedBluetooth,
            diagnose(bt = NiuHotspotBluetoothState.UNKNOWN))
        assertEquals(NiuHotspotStartupProblem.MissingVehicleAddressOrPairing,
            diagnose(bt = NiuHotspotBluetoothState.AUTHORIZED,
                vehicle = NiuHotspotVehicleState.MISSING_ADDRESS_OR_PAIRING))
        assertEquals(NiuHotspotStartupProblem.VehicleNetworkFailed,
            diagnose(bt = NiuHotspotBluetoothState.AUTHORIZED, vehicle = NiuHotspotVehicleState.NETWORK_FAILED))
        assertEquals(NiuHotspotStartupProblem.TcpNotReady,
            diagnose(bt = NiuHotspotBluetoothState.AUTHORIZED, vehicle = NiuHotspotVehicleState.TCP_NOT_READY))
        assertEquals(NiuHotspotStartupProblem.TcpNotReady,
            diagnose(vehicle = NiuHotspotVehicleState.TCP_NOT_READY))

        val messages = listOf(
            NiuHotspotStartupProblem.BluetoothDisconnected.message,
            NiuHotspotStartupProblem.BluetoothAuthorizationUnavailable.message,
            NiuHotspotStartupProblem.MissingAuthorizedBluetooth.message,
            NiuHotspotStartupProblem.MissingVehicleAddressOrPairing.message,
            NiuHotspotStartupProblem.VehicleNetworkFailed.message,
            NiuHotspotStartupProblem.TcpNotReady.message,
            NiuHotspotStartupProblem.NoHotspotNetwork.message,
            NiuHotspotStartupProblem.TempHotspotFailed("无法创建").message,
            NiuHotspotStartupProblem.TempHotspotLost("热点已关闭").message,
        )
        assertTrue(messages[0].contains("未连接仪表蓝牙") && messages[0].contains("小牛蓝牙连接"))
        assertTrue(messages[1].contains("已连接仪表蓝牙") && messages[1].contains("授权不可用"))
        assertTrue(messages[2].contains("未检测到已授权的仪表蓝牙连接"))
        assertTrue(messages[3].contains("车辆仪表 IP") && messages[3].contains("Wi-Fi 预设"))
        assertTrue(messages[4].contains("车辆加入手机热点失败"))
        assertTrue(messages[5].contains("TCP 11119"))
        assertTrue(messages[6].contains("未检测到手机热点网络") && messages[6].contains("临时热点"))
        assertTrue(messages[7].contains("无法创建") && messages[7].contains("创建临时热点"))
        assertTrue(messages[8].contains("热点已关闭") && messages[8].contains("重新开启热点"))
        assertTrue(messages.none { it.contains("test-only") || it.contains("password") })
    }
}
