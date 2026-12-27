package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuLaunchDiagnosticsLocTest {
    private lateinit var previousLocale: Locale

    @Before
    fun setUp() {
        previousLocale = Locale.getDefault()
        Locale.setDefault(Locale.US)
    }

    @After
    fun tearDown() {
        Locale.setDefault(previousLocale)
    }

    @Test
    fun launchSkipAndHotspotRouteDiagnosticsAreTranslated() {
        assertEquals(
            "Projection not started: no CarLife video source available",
            NiuLoc.tr("未启动投屏：当前没有 CarLife 画面源"),
        )
        assertEquals(
            "Projection not started: no dashboard route available (Phone Wi-Fi)",
            NiuLoc.tr("未启动投屏：没有可用的仪表路由（Phone Wi-Fi）"),
        )
        assertEquals(
            "Phone hotspot route re-confirmed (interface wlan2)",
            NiuLoc.tr("手机热点路由已重新确认（接口 wlan2）"),
        )
        assertEquals(
            "NIU projection not started: phone hotspot route re-resolution failed (no local interface)",
            NiuLoc.tr("未启动小牛投屏：手机热点路由重解析失败（no local interface）"),
        )
        assertEquals(
            "Projection not started: private dynamic reason",
            NiuLoc.tr("未启动投屏：private dynamic reason"),
        )
    }
}
