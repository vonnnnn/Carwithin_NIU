package com.example.carwithin

import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class NiuDiagnosticExportTest {
    @Test fun exportFileNameUsesTimestampAndTxtExtension() {
        val millis = 1_700_000_000_000L
        val name = niuDiagnosticExportFileName(millis)
        val full = niuDiagnosticExportFileName(millis, full = true)
        val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(millis))
        assertTrue(name == "carwithin-log-$stamp.txt")
        assertTrue(full == "carwithin-full-log-$stamp.txt")
        assertNotEquals(name, niuDiagnosticExportFileName(millis + 1000L))
        assertNotEquals(name, full)
    }
}
