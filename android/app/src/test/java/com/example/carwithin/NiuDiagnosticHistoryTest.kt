package com.example.carwithin

import java.io.ByteArrayOutputStream
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class NiuDiagnosticHistoryTest {
    @get:Rule val temp = TemporaryFolder()

    @Test fun survivesRestartAndOnlyExportsOwnedRedactedFiles() {
        val dir = temp.newFolder()
        val legacy = java.io.File(dir, "carwithin.log").apply { writeText("raw-secret") }
        val store = NiuDiagnosticHistory(dir)
        store.append(0, "启动 192.168.2.1 token=token-secret", false)
        store.append(2, "蓝牙 SSID=private-name", true)
        val reopened = NiuDiagnosticHistory(dir)
        val log = ByteArrayOutputStream().also { reopened.writeTo(it) }.toString("UTF-8")
        assertTrue(log.contains("启动") && log.contains("蓝牙"))
        assertFalse(log.contains("secret") || log.contains("private-name") || log.contains("192.168"))
        reopened.clear()
        assertEquals(listOf(legacy), dir.listFiles()!!.toList())
    }

    @Test fun rotationRetainsLatestWholeLinesAndFourDays() {
        val dir = temp.newFolder()
        val store = NiuDiagnosticHistory(dir, 140, 200)
        repeat(120) {
            store.append(it.toLong(), "中文记录$it", false)
            store.append((it / 20) * 86_400_000L, "日志$it", true)
        }
        assertEquals(5, dir.listFiles()!!.size)
        assertEquals(5, store.sizes().size)
        assertTrue(store.preview("current.log").contains("中文记录119"))
        assertEquals("日志文件已清理", store.preview("../current.log"))
        assertTrue(dir.listFiles()!!.all { it.length() <= 200 })
        val history = ByteArrayOutputStream().also { store.writeTo(it) }.toString("UTF-8")
        assertTrue(history.contains("中文记录119") && history.contains("日志119"))
        assertFalse(history.contains("�"))
    }

    @Test fun hotspotTagIsCreatedOnlyOnCreationAndFollowsRename() {
        val tagged = niuUpdatedHotspotNames(emptySet(), null, "a", true)
        assertEquals(setOf("b"), niuUpdatedHotspotNames(tagged, "a", "b", false))
        assertTrue(niuUpdatedHotspotNames(tagged, "a", null, false).isEmpty())
        assertTrue(niuUpdatedHotspotNames(emptySet(), "x", "a", true).isEmpty())
    }

    @Test fun fileExtension() {
        assertTrue(NiuPresetShareFiles.supportsFileName("test.cwprofile"))
        assertFalse(NiuPresetShareFiles.supportsFileName("test.json"))
        assertFalse(NiuPresetShareFiles.supportsFileName("test.cwprofile.json"))
    }
}
