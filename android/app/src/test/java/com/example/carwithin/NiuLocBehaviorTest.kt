package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuLocBehaviorTest {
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
    fun englishExactAndUnknownText() {
        assertEquals("HD images", NiuLoc.tr("高清图片"))
        assertEquals("Efficient video compression", NiuLoc.tr("高效视频压缩"))
        assertEquals("Cancel", NiuLoc.tr("取消"))
        assertEquals("用户自定内容 {2}", NiuLoc.tr("用户自定内容 {2}"))
        assertEquals("MyDevice 123", NiuLoc.tr("MyDevice 123"))
        assertEquals("用户自定内容 {2}", NiuLoc.tr("用户自定内容 {2}"))
    }

    @Test
    fun placeholderValuesAreExpandedOnceWithoutReplacementOrderBugs() {
        assertEquals(
            "Output 800×480 · {2} FPS",
            NiuLoc.tr("输出 800×480 · {2} FPS"),
        )
        assertEquals(
            "Output {2}×{3} · {4} FPS",
            NiuLoc.tr("输出 {2}×{3} · {4} FPS"),
        )
        assertEquals(
            "Frame 10 · 20 ms · locally generated",
            NiuLoc.tr("帧 10 · 20 ms · 本地生成"),
        )
    }

    @Test
    fun capturesAreNeverRecursivelyTranslated() {
        assertEquals(
            "Current mode: 取消 · route: 网络",
            NiuLoc.tr("当前模式：取消 · 路线：网络"),
        )
        assertEquals("Status: 取消", NiuLoc.tr("状态：取消"))
        assertEquals(
            "Current mode: 用户车辆 · route: 用户路线",
            NiuLoc.template("当前模式：{1} · 路线：{2}", "用户车辆", "用户路线"),
        )
    }

    @Test
    fun ambiguousOrMeaninglessTemplatesDoNotRewriteArbitraryText() {
        assertEquals("123 条", NiuLoc.tr("123 条"))
        assertEquals("取消（设置）", NiuLoc.tr("取消（设置）"))
        assertEquals("123号", NiuLoc.tr("123号"))
    }

    @Test
    fun explicitTemplateFormattingWorksForNumbersAndStrings() {
        assertEquals(
            "Output 800×480 · 30 FPS",
            NiuLoc.template("输出 {1}×{2} · {3} FPS", 800, 480, 30),
        )
        assertEquals("Version 1.2.3 (42)", NiuLoc.template("版本 {1}（{2}）", "1.2.3", 42))
    }

    @Test
    fun chineseLocaleKeepsSourceTextAndTemplates() {
        Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
        assertEquals("取消", NiuLoc.tr("取消"))
        assertEquals("用户自定内容 {2}", NiuLoc.tr("用户自定内容 {2}"))
        assertEquals("输出 800×480 · 30 FPS", NiuLoc.template("输出 {1}×{2} · {3} FPS", 800, 480, 30))
        assertEquals("取消", NiuLoc.pick("取消", "Cancel"))
    }

    @Test
    fun regionalEnglishAndOtherLocales() {
        Locale.setDefault(Locale.UK)
        assertEquals("Cancel", NiuLoc.tr("取消"))
        Locale.setDefault(Locale.JAPAN)
        assertEquals("取消", NiuLoc.tr("取消"))
    }

    @Test
    fun bluetoothPresetPageDynamicNamesAndNoticesTranslateToEnglish() {
        assertEquals("Current Model", NiuLoc.tr("当前车型"))
        assertEquals(
            "Changing the Bluetooth version or projection protocol saves a custom model.",
            NiuLoc.tr("修改蓝牙版本或投屏协议将保存为自定义车型。"),
        )
        assertEquals("Bluetooth 20 (Older)", NiuLoc.tr("蓝牙 20（老款）"))
        assertEquals("Bluetooth 21 (Newer)", NiuLoc.tr("蓝牙 21（新款）"))
        assertEquals("Projection Protocol", NiuLoc.tr("投屏协议"))
        assertEquals("Auto", NiuLoc.tr("自动"))
        assertEquals("Standard", NiuLoc.tr("标准"))
        assertEquals("Compatible", NiuLoc.tr("兼容"))
        assertEquals("Bluetooth 20", NiuLoc.template("蓝牙 {1}", 20))
        assertEquals(
            "Current preset: 原始设备名",
            NiuLoc.template("当前预设：{1}", "原始设备名"),
        )
        val custom = NiuBleCustomPreset(NiuPhotoModel.WIND, 20, mode20 = NiuBleTransferMode.STANDARD)
        val customName = niuBleCustomPresetDisplayName(custom)
        assertEquals("NIU NX Wind Speed 2026 4.3-inch custom", customName)
        assertEquals(
            "Bluetooth 20 · Standard · JPEG 345×255 · 300 ms",
            NiuLoc.template(
                "蓝牙 {1} · {2} · JPEG {3}×{4} · {5} ms{6}",
                20, NiuLoc.tr("标准"), 345, 255, 300, "",
            ),
        )
        assertEquals(
            "Bluetooth 20 · Standard · JPEG 345×255",
            NiuLoc.template("蓝牙 {1} · {2} · JPEG {3}×{4}", 20, NiuLoc.tr("标准"), 345, 255),
        )
        assertEquals(
            "$customName · Bluetooth 20 · Standard",
            NiuLoc.template("{1} · 蓝牙 {2} · {3}", customName, 20, NiuLoc.tr("标准")),
        )
        assertEquals(
            "Saves only local notes, associated models, and per-device/model/protocol projection modes; does not change the current model preset, auto-connect selection, or vehicle binding.",
            NiuLoc.tr("仅在本机保存备注、关联机型和按设备/机型/协议区分的投屏方式；不会改变当前车型预设、自动连接选择或车辆绑定。"),
        )
        assertEquals(
            "Associated model (saved locally only; does not switch the current model preset)",
            NiuLoc.tr("关联机型（仅保存于本机，不切换当前车型预设）"),
        )
        assertEquals(
            "Magic Wheel only reuses real notifications from the current Bluetooth image connection; it does not create another Bluetooth connection or write to the vehicle. Independent maps zoom by direction; CarLife video sends the mappings below. Knob double-click is fixed to Next Track and is not configurable.",
            NiuLoc.tr("魔术轮只复用当前蓝牙图片连接的真实通知，不新建蓝牙连接、不写入车辆。独立地图按方向缩放；CarLife 画面按下方映射发送。双击旋钮固定为下一首，不提供映射。"),
        )
        assertEquals(
            "Knob double-click is fixed to Next Track and is not configurable. Screen buttons can still zoom after disabling independent map zoom controls.",
            NiuLoc.tr("双击旋钮固定为下一首，不提供映射。关闭独立地图缩放控制后，仍可用屏幕按钮缩放。"),
        )
        assertEquals("Knob double-click", NiuLoc.tr("双击旋钮"))
        assertEquals("Next Track", NiuLoc.tr("下一首"))
        assertEquals("Previous Track", NiuLoc.tr("上一曲"))
        assertEquals("Next Track", NiuLoc.tr("下一曲"))
        assertEquals("Unassigned", NiuLoc.tr("不映射"))
        assertEquals("Select", NiuLoc.tr("选择"))
        assertEquals("Voice assistant", NiuLoc.tr("语音助手"))
        assertTrue(
            NiuLoc.tr("回首页开始投屏，App 会连接并授权所选仪表。蓝牙传图无需开启手机热点；魔术轮可在「设置 → 车把按键」开关、反转或抓取。")
                .startsWith("Start projection from Home"),
        )
        assertTrue(
            NiuLoc.tr("核对账号里的车辆和蓝牙预设，允许附近设备访问。打开「蓝牙预设 → 编辑蓝牙」扫描并选择自己的仪表，断开其他手机连接后重试。")
                .startsWith("Verify the vehicle and Bluetooth preset"),
        )
        assertTrue(
            NiuLoc.tr("打开仪表和手机蓝牙，在「蓝牙预设」点「编辑蓝牙」打开蓝牙管理，扫描、保存并选择自己的仪表。")
                .startsWith("Turn on Bluetooth on the dashboard"),
        )
    }

    @Test
    fun manyDynamicStatusChangesAndLongTextStayFast() {
        val start = System.nanoTime()
        for (i in 0 until 3000) {
            val text = "私有动态状态$i 未匹配 {2}"
            assertEquals(text, NiuLoc.tr(text))
        }
        val long = "未知文本".repeat(20_000)
        assertEquals(long, NiuLoc.tr(long))
        val elapsedMs = (System.nanoTime() - start) / 1_000_000L
        assertTrue("localization took ${elapsedMs}ms", elapsedMs < 3000L)
    }
}
