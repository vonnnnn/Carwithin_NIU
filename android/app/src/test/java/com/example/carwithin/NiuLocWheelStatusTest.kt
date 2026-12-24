package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuLocWheelStatusTest {
    private lateinit var previousLocale: Locale

    @Before
    fun setUp() {
        previousLocale = Locale.getDefault()
        NiuWheelCapture.resetForTest()
    }

    @After
    fun tearDown() {
        NiuWheelCapture.resetForTest()
        Locale.setDefault(previousLocale)
    }

    @Test
    fun englishWheelStatusLocalizesExportHeaderWhileEntryTextStaysStable() {
        Locale.setDefault(Locale.US)
        NiuWheelCapture.updateStatus(true, "监听中", 21, false, sourceId = 1)
        val snapshot = NiuWheelCapture.snapshot()
        assertEquals("Connected · Notification Listening · GATT v21 · Bus Normal", snapshot.liveStatusDisplay.displayText())
        assertEquals("已连接 · 通知 监听中 · GATT v21 · 总线 普通", snapshot.liveStatus)
        NiuWheelCapture.start()
        NiuWheelCapture.stop()
        val exported = NiuWheelCapture.exportText()
        assertTrue(exported.startsWith("CarWithin Magic Wheel Capture"))
        assertTrue(exported.contains("Note: records real Bluetooth notifications and system media-key events actually delivered to this app only during manual capture (not proof of a physical double-click). Local test buttons are excluded. Export includes every notification in this manual capture with its complete raw bytes (HEX) plus redacted media events without raw bytes, which may include sensitive information. View and share only in private."))
        assertTrue(exported.contains("Status: Stopped"))
        assertTrue(exported.contains("Connection state: 已连接 · 通知 监听中 · GATT v21 · 总线 普通"))
        assertTrue(exported.contains("Counts: zoom in 0"))
        assertTrue(exported.contains("Entries (complete session export):"))
        assertFalse(exported.contains("Entries (up to"))
        assertTrue(exported.contains("停止抓取"))
        assertTrue(exported.lines().last() == "EOF · 0 notifications · 0 raw bytes")
        assertFalse(exported.contains("连接状态："))
        assertFalse(exported.contains("Connected · Notification"))
        assertFalse(exported.contains("exported"))
        NiuWheelCapture.start()
        val liveExport = NiuWheelCapture.exportText()
        assertTrue(liveExport.contains("Status: Capturing (snapshot at export tap)"))
        assertTrue(liveExport.lines().last() == "EOF · 0 notifications · 0 raw bytes")
    }

    @Test
    fun englishWheelPanelLabelsCountersAndChooserTitle() {
        Locale.setDefault(Locale.UK)
        assertEquals("Magic Wheel capture", NiuLoc.tr("魔术轮抓取"))
        assertEquals("Export Magic Wheel capture text", NiuLoc.tr("导出魔术轮抓取文本"))
        assertEquals(
            "Warning: the exported file contains complete raw bytes (HEX) and may include sensitive information. View and share only in private.",
            NiuLoc.tr("注意：导出文件包含完整原始字节（HEX），可能含敏感信息，请仅在私密环境查看和分享。"),
        )
        assertEquals("Export failed. Check the save location and try again.", NiuLoc.tr("导出失败，请检查保存位置后重试。"))
        assertEquals("Export cancelled.", NiuLoc.tr("已取消导出。"))
        assertEquals("Export file saved.", NiuLoc.tr("已保存导出文件。"))
        assertEquals("Export snapshot expired. Export again.", NiuLoc.tr("导出快照已失效，请重新导出。"))
        assertEquals("Capturing (snapshot at export tap)", NiuLoc.tr("抓取中（截至点击导出的快照）"))
        assertEquals("Entries (complete session export):", NiuLoc.tr("条目（完整会话导出）："))
        assertEquals("EOF · 12 notifications · 345 raw bytes", NiuLoc.template("EOF · 通知 {1} 条 · 原始字节 {2} 字节", 12, 345))
        assertEquals(
            "Records real Bluetooth notifications and system media-key events delivered to this app (not proof of a physical double-click). Local tests are excluded. The UI previews only the latest 200 entries. Manual export includes every notification and media event in this session up to the tap. Bluetooth notifications include complete raw bytes (HEX).",
            NiuLoc.template("仅记录真实蓝牙通知和系统交给本应用的媒体键事件（不证明物理双击），本地测试不计入。界面仅预览最近 {1} 条，手动导出包含截至点击时本次会话的全部通知和媒体事件，蓝牙通知附完整原始字节（HEX）。", 200),
        )
        assertEquals(
            "Magic Wheel capture is preparing to export notifications and media events",
            NiuLoc.tr("魔术轮抓取正在准备导出通知和媒体事件"),
        )
        assertEquals(
            "The UI previews only the latest 200 entries. Export includes every notification and media event in this session up to the tap.",
            NiuLoc.template("界面仅预览最近 {1} 条，导出包含截至点击时本次会话的全部通知和媒体事件。", 200),
        )
        assertEquals(
            " · zoom in 2 · zoom out 1 · unknown notification 3",
            NiuLoc.template(" · 放大 {1} · 缩小 {2} · 未知通知 {3}", 2, 1, 3),
        )
        assertEquals("Status: Capturing · zoom in 2 · zoom out 1 · unknown notification 3",
            NiuLoc.tr("状态：") + NiuLoc.tr("抓取中") +
                NiuLoc.template(" · 放大 {1} · 缩小 {2} · 未知通知 {3}", 2, 1, 3))
        assertEquals("Bluetooth: ", NiuLoc.pick("蓝牙：", "Bluetooth: "))
    }

    @Test
    fun englishMapsAllWheelConnectionNotificationAndBusStates() {
        Locale.setDefault(Locale.US)
        assertEquals(
            "Not connected · Notification Not connected · GATT Unknown · Bus Unknown",
            NiuWheelLiveStatusDisplay(
                connection = NiuWheelConnectionDisplay.DISCONNECTED,
                notification = NiuWheelNotificationDisplay.NOT_CONNECTED,
            ).displayText(),
        )
        assertEquals(
            "Connecting · Notification Not enabled · GATT Unknown · Bus CAN",
            NiuWheelLiveStatusDisplay(
                connection = NiuWheelConnectionDisplay.CONNECTING,
                notification = NiuWheelNotificationDisplay.OFF,
                bus = NiuWheelBusDisplay.CAN,
            ).displayText(),
        )
        assertEquals(
            "Unknown · Notification Subscribing · GATT v20 · Bus Unknown",
            NiuWheelLiveStatusDisplay(
                connection = NiuWheelConnectionDisplay.UNKNOWN,
                notification = NiuWheelNotificationDisplay.SUBSCRIBING,
                protocolVersion = 20,
            ).displayText(),
        )
        val expected = mapOf(
            NiuWheelNotificationDisplay.STOPPING to "Stopping",
            NiuWheelNotificationDisplay.ERROR to "Error",
            NiuWheelNotificationDisplay.TIMEOUT to "Timed out",
        )
        for ((state, text) in expected) {
            assertEquals(
                "Unknown · Notification $text · GATT Unknown · Bus Unknown",
                NiuWheelLiveStatusDisplay(notification = state).displayText(),
            )
        }
        NiuWheelCapture.updateStatus(false, "未连接", null, null, sourceId = 2)
        assertEquals(
            "Not connected · Notification Not connected · GATT Unknown · Bus Unknown",
            NiuWheelCapture.snapshot().liveStatusDisplay.displayText(),
        )
        NiuWheelCapture.updateStatus(null, "未知", null, null, connectionLabel = "连接中", sourceId = 3)
        assertEquals(
            "Connecting · Notification Unknown · GATT Unknown · Bus Unknown",
            NiuWheelCapture.snapshot().liveStatusDisplay.displayText(),
        )
    }

    @Test
    fun englishNxtHyperCompatibilityLabelsAndExplanation() {
        Locale.setDefault(Locale.US)
        assertEquals("Compatibility Mode", NiuLoc.tr("兼容模式"))
        assertEquals("Compatibility Mode (NXT 2024)", NiuLoc.tr("兼容模式（NXT 2024）"))
        assertEquals("NXT Hyper v20 compatibility frame", NiuLoc.tr("NXT Hyper v20 兼容帧"))
        val note = NiuLoc.tr(
            "兼容模式（NXT 2024）仅处理 NXT Hyper 仪表 Wi-Fi 辅助连接在 v20 下的两种实验性魔术轮通知，默认开启且需同时开启小牛魔术轮；未验证双击，不学习或校准。",
        )
        assertTrue(note.contains("Compatibility Mode (NXT 2024) only handles"))
        assertTrue(note.contains("NXT Hyper instrument Wi-Fi auxiliary connection"))
        assertTrue(note.contains("on by default"))
        assertFalse(note.contains("off by default"))
        assertTrue(note.contains("double-click is not verified"))
        assertTrue(note.contains("no learning or calibration"))
    }

    @Test
    fun chineseKeepsOriginalWheelDisplayAndPanelText() {
        Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
        NiuWheelCapture.updateStatus(true, "监听中", 21, false, sourceId = 1)
        val snapshot = NiuWheelCapture.snapshot()
        assertEquals("已连接 · 通知 监听中 · GATT v21 · 总线 普通", snapshot.liveStatusDisplay.displayText())
        assertEquals(snapshot.liveStatus, snapshot.liveStatusDisplay.displayText())
        assertEquals("蓝牙：", NiuLoc.pick("蓝牙：", "Bluetooth: "))
        assertEquals("魔术轮抓取", NiuLoc.tr("魔术轮抓取"))
        assertEquals(
            " · 放大 2 · 缩小 1 · 未知通知 3",
            NiuLoc.template(" · 放大 {1} · 缩小 {2} · 未知通知 {3}", 2, 1, 3),
        )
    }
}
