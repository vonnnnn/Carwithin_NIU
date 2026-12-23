package com.example.carwithin

import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText

import android.content.ClipData
import android.content.ClipboardManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

@Composable
internal fun NiuBleDiagnosticPanel(log: NiuBleDiagnosticLog) {
    var expanded by remember { mutableStateOf(false) }
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var snapshot by remember(log) { mutableStateOf(log.snapshot()) }
    var offline by remember { mutableStateOf(snapshot.vehicle.isEmpty() && snapshot.simulation.isNotEmpty()) }
    var status by remember { mutableStateOf<String?>(null) }
    var pending by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    LaunchedEffect(log) {
        while (true) {
            delay(1000)
            snapshot = log.snapshot()
        }
    }

    fun exportText() = log.snapshot().export(BuildConfig.VERSION_NAME, System.currentTimeMillis())
    val exporter = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("text/plain")) { uri ->
        val text = pending
        pending = null
        if (uri == null || text == null) {
            status = if (uri == null) "已取消导出" else "日志快照已失效，请重新导出"
        } else {
            saving = true
            scope.launch {
                val saved = withContext(Dispatchers.IO) {
                    runCatching {
                        checkNotNull(context.contentResolver.openOutputStream(uri, "wt")).use {
                            it.write(text.toByteArray(Charsets.UTF_8))
                        }
                    }.isSuccess
                }
                saving = false
                status = if (saved) "蓝牙日志已保存" else "导出失败，请换一个保存位置"
            }
        }
    }
    val content: @Composable () -> Unit = {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            RawText(snapshot.summary, style = MaterialTheme.typography.bodySmall)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(!offline, { offline = false }, { Text("实车通信") })
                FilterChip(offline, { offline = true }, { Text("本地测试") })
            }
            val entries = if (offline) snapshot.simulation else snapshot.vehicle
            key(offline) {
                LazyColumn(if (expanded) Modifier.weight(1f).fillMaxWidth() else Modifier.fillMaxWidth().height(148.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (entries.isEmpty()) item { Text("暂无日志") }
                    items(entries.asReversed()) { RawText(it, style = MaterialTheme.typography.bodySmall) }
                }
            }
            Text("复制与导出包含两类记录。打开系统文件选择器可能中断蓝牙连接，建议测试结束后导出。",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            status?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
            val enabled = !snapshot.empty && pending == null && !saving
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                TextButton(enabled = enabled, onClick = {
                    status = if (runCatching {
                        checkNotNull(context.getSystemService(ClipboardManager::class.java))
                            .setPrimaryClip(ClipData.newPlainText("CarWithin BLE", exportText()))
                    }.isSuccess) "已复制蓝牙日志" else "复制失败"
                }) { Text("复制日志") }
                TextButton(enabled = enabled, onClick = {
                    log.clear()
                    snapshot = log.snapshot()
                    status = "已清空两类蓝牙日志，连接日志不受影响"
                }) { Text("清空日志") }
            }
        }
    }
    val exportButton: @Composable () -> Unit = {
        Button(modifier = Modifier.fillMaxWidth(), enabled = !snapshot.empty && pending == null && !saving, onClick = {
            pending = exportText()
            runCatching { exporter.launch("CarWithin-BLE-log-${UUID.randomUUID()}.txt") }.onFailure {
                pending = null
                status = "无法打开文件选择器，请使用复制日志"
            }
        }) { Text(if (saving) "正在保存…" else "导出蓝牙日志") }
    }
    if (expanded) {
        NiuSettingsScreen(
            onDismissRequest = { if (!saving) expanded = false },
            title = { Text("BLE 诊断日志") },
            text = content,
            confirmButton = exportButton,
        )
    } else {
        content()
        exportButton()
        TextButton(onClick = { expanded = true }, modifier = Modifier.fillMaxWidth()) {
            Text("查看全部日志")
        }
    }
}
