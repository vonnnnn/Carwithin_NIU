package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuLocTemplateSafetyTest {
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
    fun capturedValuesContainingPlaceholderSyntaxAreInsertedLiterally() {
        assertEquals(
            "Frame {2} · 10 ms · locally generated",
            NiuLoc.template("帧 {1} · {2} ms · 本地生成", "{2}", 10),
        )
        assertEquals(
            "Current mode: {2} · route: user {1}",
            NiuLoc.template("当前模式：{1} · 路线：{2}", "{2}", "user {1}"),
        )
        assertEquals(
            "Output 800×480 · {2} FPS",
            NiuLoc.tr("输出 800×480 · {2} FPS"),
        )
    }

    @Test
    fun unknownChineseTextIsNeverPartiallyRewritten() {
        assertEquals("取消私有名称", NiuLoc.tr("取消私有名称"))
        assertEquals("原始用户文本 123", NiuLoc.tr("原始用户文本 123"))
        assertEquals("私有名称", NiuLoc.tr("私有名称"))
    }

    @Test
    fun knownPrefixTemplateTranslatesFixedLabelAndPreservesArbitraryCapture() {
        assertEquals("Status: 私有名称", NiuLoc.tr("状态：私有名称"))
        assertEquals("Current mode: 私有名称 · route: 私有路线", NiuLoc.tr("当前模式：私有名称 · 路线：私有路线"))
        assertEquals("Version 私有版本 (12345)", NiuLoc.tr("版本 私有版本（12345）"))
    }

    @Test
    fun stateTemplatesTranslateFixedTextAndPreserveCapturedUserData() {
        assertEquals(
            "Connected to dashboard hotspot · 我的私有热点 (192.168.1.9)",
            NiuLoc.tr("已连接仪表热点 · 我的私有热点 (192.168.1.9)"),
        )
        assertEquals(
            "Selected dashboard hotspot · 私有热点",
            NiuLoc.tr("已选择仪表热点 · 私有热点"),
        )
        assertEquals(
            "P2P connected · 私有设备",
            NiuLoc.tr("P2P 已连接 · 私有设备"),
        )
        assertEquals(
            "Connected to NIU dashboard; sending H.264 video (keyframe merge=on)",
            NiuLoc.tr("已连接小牛仪表，正在发送 H.264 画面（关键帧合并=开启）"),
        )
        assertEquals(
            "Sent 12 frames · first IDR includes SPS/PPS · keyframe merge=off",
            NiuLoc.tr("已发送 12 帧 · 首帧 IDR 含 SPS/PPS · 关键帧合并=关闭"),
        )
    }

    @Test
    fun explicitTemplatesCoverNewUiFormatting() {
        assertEquals("1m 5s", NiuLoc.template("{1}分{2}秒", 1, 5))
        assertEquals("Data coverage 80%", NiuLoc.template("数据覆盖 {1}%", 80))
        assertEquals("Battery  10% → 90%", NiuLoc.template("电量  {1}% → {2}%", 10, 90))
        assertEquals("Device · Alarm", NiuLoc.template("{1} · 告警", "Device"))
        assertEquals("Device · Alarm", NiuLoc.tr("Device · 告警"))
        assertEquals(
            "Vehicle authorized, but current adapter did not provide projection capabilities; ",
            NiuLoc.tr("车辆已通过授权，但当前适配器未提供投影能力；"),
        )
        assertEquals(
            "Connected Bluetooth device: My Bike (12:34)",
            NiuLoc.template("已连接蓝牙设备：{1}（{2}）", "My Bike", "12:34"),
        )
    }

    @Test
    fun multilineOrLongOwnedTextIsReturnedUnchangedAndNotRequiredForTranslation() {
        val log = "私有日志内容\n" + "第二条日志".repeat(200)
        assertEquals(log, NiuLoc.tr(log))
        val unknownTemplate = NiuLoc.template("未登记模板 {1} 内容", "保留")
        assertEquals("未登记模板 保留 内容", unknownTemplate)
    }

    @Test
    fun otherChineseLocalesKeepChinese() {
        Locale.setDefault(Locale.TRADITIONAL_CHINESE)
        assertEquals("取消", NiuLoc.tr("取消"))
        Locale.setDefault(Locale.JAPAN)
        assertEquals("取消", NiuLoc.tr("取消"))
        Locale.setDefault(Locale("en", "GB"))
        assertEquals("Cancel", NiuLoc.tr("取消"))
    }

    @Test
    fun repeatedUnknownAndLongTextsStayResponsiveWithoutGrowingCache() {
        val start = System.nanoTime()
        repeat(4000) { index ->
            assertEquals("私有状态 $index", NiuLoc.tr("私有状态 $index"))
        }
        val long = "私有长文本".repeat(10_000)
        assertEquals(long, NiuLoc.tr(long))
        val elapsedMs = (System.nanoTime() - start) / 1_000_000L
        assertTrue("NiuLoc took ${elapsedMs}ms", elapsedMs < 3000L)
    }
}
