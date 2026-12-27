package com.example.carwithin

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Optional user-selected SAF tree for manual redacted log exports; default disabled. */
internal object NiuLogExportPrefs {
    private const val PREFS = "niu_diagnostic_export"
    private const val KEY_TREE = "tree_uri"

    fun treeUri(context: Context): Uri? {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_TREE, null)
            ?: return null
        return runCatching { Uri.parse(raw) }.getOrNull()?.takeIf { it.scheme == "content" }
    }

    fun setTreeUri(context: Context, uri: Uri?) {
        val edit = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        if (uri == null) edit.remove(KEY_TREE) else edit.putString(KEY_TREE, uri.toString())
        edit.apply()
    }
}

internal fun niuDiagnosticExportFileName(nowMillis: Long, full: Boolean = false): String {
    val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(nowMillis))
    return if (full) "carwithin-full-log-$stamp.txt" else "carwithin-log-$stamp.txt"
}

private fun writeDiagnosticToTree(context: Context, treeUri: Uri, name: String, text: String, fullTrace: String? = null) {
    val resolver = context.contentResolver
    val treeDoc = DocumentsContract.buildDocumentUriUsingTree(
        treeUri, DocumentsContract.getTreeDocumentId(treeUri),
    )
    val document = DocumentsContract.createDocument(resolver, treeDoc, "text/plain", name)
        ?: error("无法在所选目录创建文件")
    resolver.openOutputStream(document)?.use { output ->
        writeSnapshot(output, text, fullTrace)
    } ?: error("无法写入所选目录")
}

private fun writeSnapshot(output: java.io.OutputStream, text: String, fullTrace: String? = null) {
    output.write(text.toByteArray(Charsets.UTF_8))
    output.write("\n\n=== 本地历史（含本次） ===\n".toByteArray())
    NiuDiagnosticArchive.writeTo(output)
    if (fullTrace != null) {
        output.write("\n\n".toByteArray())
        output.write(fullTrace.toByteArray(Charsets.UTF_8))
    }
}

@Composable
internal fun NiuDiagnosticLogActions(
    logs: List<String>,
    clearRecent: () -> Unit,
    appVersion: String,
    settingsSummary: String?,
    bluetooth: NiuBleDiagnosticLog = NiuBleDiagnosticLog.shared(),
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var confirmClear by remember { mutableStateOf(false) }
    var confirmFullExport by remember { mutableStateOf(false) }
    var files by remember { mutableStateOf(emptyMap<String, Long>()) }
    var viewing by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<String?>(null) }
    var revision by remember { mutableStateOf(0) }
    androidx.compose.runtime.LaunchedEffect(revision, viewing) {
        files = withContext(Dispatchers.IO) { runCatching { NiuDiagnosticArchive.sizes() }.getOrDefault(emptyMap()) }
    }
    if (viewing) {
        val file = selected
        var content by remember(file) { mutableStateOf("读取中…") }
        androidx.compose.runtime.LaunchedEffect(file) {
            if (file != null) content = withContext(Dispatchers.IO) {
                runCatching { NiuDiagnosticArchive.preview(file) }.getOrDefault("日志读取失败")
            }
        }
        val close = { if (file == null) viewing = false else selected = null }
        androidx.compose.material3.AlertDialog(
            onDismissRequest = close,
            title = { if (file != null) RawText(file) else Text("查看日志") },
            text = {
                androidx.compose.runtime.key(file) {
                    Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState())) {
                        if (file != null) RawText(content, style = MaterialTheme.typography.bodySmall)
                        else if (files.isEmpty()) Text("暂无文件")
                        else files.keys.forEach { name ->
                            androidx.compose.material3.TextButton(onClick = { selected = name }) { RawText(name) }
                        }
                    }
                }
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = close) {
                Text(if (file == null) NiuLoc.pick("关闭", "Close") else "返回")
            } },
        )
    }
    var status by remember { mutableStateOf<String?>(null) }
    var pendingText by remember { mutableStateOf<String?>(null) }
    var pendingTrace by remember { mutableStateOf<String?>(null) }
    var exportTree by remember { mutableStateOf(NiuLogExportPrefs.treeUri(context)) }
    val count = minOf(logs.size, NiuDiagnosticLogLimit)

    fun snapshot(full: Boolean = false): String? {
        val base = niuCompleteDiagnosticText(logs, appVersion, System.currentTimeMillis(),
            settingsSummary, bluetooth?.snapshot())
        if (!full) return base
        return base ?: buildString {
            appendLine("CarWithin 普通日志")
            appendLine("应用版本：$appVersion")
            niuDiagnosticDeviceLines().forEach { appendLine(it) }
            appendLine("导出时间：${niuDiagnosticTimestamp(System.currentTimeMillis())}")
        }.trimEnd()
    }

    val treePicker = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenDocumentTree(),
    ) { uri ->
        if (uri == null) {
            status = "已取消选择导出目录"
        } else {
            runCatching {
                context.contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
            NiuLogExportPrefs.setTreeUri(context, uri)
            exportTree = uri
            status = "已设置默认导出目录；仅在手动导出时写入，不会自动导出"
        }
    }

    val exporter = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/plain"),
    ) { uri ->
        val text = pendingText
        val fullTrace = pendingTrace
        pendingText = null
        pendingTrace = null
        if (uri == null) {
            status = "已取消导出"
        } else if (text == null) {
            status = "导出内容已失效，请重试"
        } else {
            scope.launch {
                status = "正在导出…"
                val result = withContext(Dispatchers.IO) {
                    runCatching {
                        context.contentResolver.openOutputStream(uri)?.use { output ->
                            writeSnapshot(output, text, fullTrace)
                        } ?: error("无法打开目标文件")
                    }
                }
                status = result.fold(
                    onSuccess = { if (fullTrace != null) "已导出完整日志（UTF-8）" else "已导出普通日志（UTF-8）" },
                    onFailure = { "导出失败：${it.message ?: it.javaClass.simpleName}" },
                )
            }
        }
    }

    fun startExport(full: Boolean) {
        val text = snapshot(full) ?: buildString {
            appendLine("CarWithin 普通日志")
            appendLine("应用版本：$appVersion")
            niuDiagnosticDeviceLines().forEach { appendLine(it) }
            appendLine("导出时间：${niuDiagnosticTimestamp(System.currentTimeMillis())}")
        }.trimEnd()
        val fullTrace = if (full) NiuPacketTrace.export() else null
        val fileName = niuDiagnosticExportFileName(System.currentTimeMillis(), full)
        val tree = exportTree
        if (tree != null) {
            scope.launch {
                status = "正在导出到默认目录…"
                val result = withContext(Dispatchers.IO) {
                    runCatching { writeDiagnosticToTree(context, tree, fileName, text, fullTrace) }
                }
                if (result.isSuccess) {
                    status = if (full) "已导出到默认目录（完整日志，UTF-8）" else "已导出到默认目录（普通日志，UTF-8）"
                } else {
                    // Stale/revoked tree falls back to the system file picker.
                    NiuLogExportPrefs.setTreeUri(context, null)
                    exportTree = null
                    pendingText = text
                    pendingTrace = fullTrace
                    status = "原导出目录已失效，已回退为系统文件选择：${result.exceptionOrNull()?.message ?: "无法写入"}"
                    exporter.launch(fileName)
                }
            }
        } else {
            pendingText = text
            pendingTrace = fullTrace
            exporter.launch(fileName)
        }
    }

    if (confirmFullExport) androidx.compose.material3.AlertDialog(
        onDismissRequest = { confirmFullExport = false },
        title = { Text("导出完整日志") },
        text = {
            Text("请注意！完整日志可能包含但不限于账号、密码、令牌、热点名称等敏感信息，请不要将其发布在公开频道。否则有信息泄露风险。常规问题请使用普通日志。")
        },
        dismissButton = {
            androidx.compose.material3.TextButton(onClick = { confirmFullExport = false }) { Text("取消") }
        },
        confirmButton = {
            androidx.compose.material3.TextButton(onClick = {
                confirmFullExport = false
                startExport(full = true)
            }) { Text("确认导出") }
        },
    )
    if (confirmClear) androidx.compose.material3.AlertDialog(
        onDismissRequest = { confirmClear = false },
        title = { Text("清空本机日志？") },
        text = { Text("将清空连接记录、蓝牙记录以及原始收发记录，保留已导出文件。") },
        dismissButton = { androidx.compose.material3.TextButton(onClick = { confirmClear = false }) { Text("取消") } },
        confirmButton = { androidx.compose.material3.TextButton(onClick = {
            confirmClear = false
            pendingText = null
            pendingTrace = null
            bluetooth.clear()
            NiuPacketTrace.clear()
            clearRecent()
            scope.launch {
                val cleared = withContext(Dispatchers.IO) {
                    runCatching { NiuDiagnosticArchive.clear(java.io.File(context.filesDir, "carwithin.log")) }.isSuccess
                }
                status = if (cleared) "已清空本机日志和收发记录" else "未能清空全部历史记录"
                revision++
            }
        }) { Text("清空") } },
    )

    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = {
                    val text = snapshot()
                    if (text == null) {
                        status = "暂无日志可复制"
                    } else {
                        val clipboard = context.getSystemService(ClipboardManager::class.java)
                        if (clipboard == null) {
                            status = "剪贴板不可用"
                        } else {
                            runCatching {
                                clipboard.setPrimaryClip(ClipData.newPlainText(NiuLoc.tr("CarWithin 连接日志"), text.takeLast(100_000)))
                            }.onSuccess {
                                status = if (text.length > 100_000) "已复制末尾 10 万字符，完整记录请导出" else "已复制本次日志"
                            }.onFailure { status = "复制失败，请使用导出" }
                        }
                    }
                },
                modifier = Modifier.weight(1f),
            ) {
                Text("复制日志")
            }
        }
        Row(Modifier.padding(top = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(onClick = { startExport(full = false) }, modifier = Modifier.weight(1f)) {
                Text("导出普通日志")
            }
            OutlinedButton(onClick = { confirmFullExport = true }, modifier = Modifier.weight(1f)) {
                Text("导出完整日志")
            }
        }
        Text("日志存储", Modifier.padding(top = 16.dp), style = MaterialTheme.typography.titleSmall)
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Text("日志存储占用")
            Text(android.text.format.Formatter.formatFileSize(context, files.values.sum()))
        }
        androidx.compose.material3.TextButton(onClick = { viewing = true }) {
            Text("查看日志 · ${files.size} 个文件")
        }
        androidx.compose.material3.TextButton(onClick = { confirmClear = true }) {
            Text("一键清理日志", color = MaterialTheme.colorScheme.error)
        }
        Text("默认导出目录", style = MaterialTheme.typography.titleSmall)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { treePicker.launch(null) },
                modifier = Modifier.weight(1f),
            ) {
                Text(if (exportTree == null) "选择导出目录" else "更改导出目录")
            }
            if (exportTree != null) {
                OutlinedButton(
                    onClick = {
                        NiuLogExportPrefs.setTreeUri(context, null)
                        exportTree = null
                        status = "已清除默认导出目录；下次导出使用系统文件选择"
                    },
                    modifier = Modifier.weight(1f),
                ) {
                    Text("停用默认目录")
                }
            }
        }
        Text(
            if (exportTree == null) "未设置（默认关闭，仅手动导出时选择位置）"
            else "已设置（仅手动导出时写入脱敏日志；不自动导出、不上传）",
            modifier = Modifier.padding(top = 4.dp),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        status?.let {
            Text(
                it,
                modifier = Modifier.padding(top = 6.dp),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(
            "复制本次连接（最近 $count 条）和蓝牙日志。导出普通日志另含本机历史，切后台或重启后保留；普通日志最多 512 KB，调试日志按天存储，最多 4 份、每份 4 MB。导出完整日志额外保存原始蓝牙与网络收发数据（HEX，最多约 4 MB），可能包含账号、密码、令牌、热点名称等敏感信息，请仅在私密环境查看和分享。",
            modifier = Modifier.padding(top = 4.dp),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
