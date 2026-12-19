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
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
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

internal fun niuDiagnosticExportFileName(nowMillis: Long): String {
    val stamp = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(nowMillis))
    return "carwithin-log-$stamp.txt"
}

private fun writeDiagnosticToTree(context: Context, treeUri: Uri, name: String, text: String) {
    val resolver = context.contentResolver
    val treeDoc = DocumentsContract.buildDocumentUriUsingTree(
        treeUri, DocumentsContract.getTreeDocumentId(treeUri),
    )
    val document = DocumentsContract.createDocument(resolver, treeDoc, "text/plain", name)
        ?: error("无法在所选目录创建文件")
    resolver.openOutputStream(document)?.use { output ->
        writeSnapshot(output, text)
    } ?: error("无法写入所选目录")
}

private fun writeSnapshot(output: java.io.OutputStream, text: String) {
    output.write(text.toByteArray(Charsets.UTF_8))
    output.write("\n\n=== 本地历史（含本次） ===\n".toByteArray())
    NiuDiagnosticArchive.writeTo(output)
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
    var debug by remember { mutableStateOf(NiuDiagnosticArchive.debug) }
    var status by remember { mutableStateOf<String?>(null) }
    var pendingText by remember { mutableStateOf<String?>(null) }
    var exportTree by remember { mutableStateOf(NiuLogExportPrefs.treeUri(context)) }
    val count = minOf(logs.size, NiuDiagnosticLogLimit)

    fun snapshot() = niuCompleteDiagnosticText(logs, appVersion, System.currentTimeMillis(),
        settingsSummary, bluetooth?.snapshot())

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
        pendingText = null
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
                            writeSnapshot(output, text)
                        } ?: error("无法打开目标文件")
                    }
                }
                status = result.fold(
                    onSuccess = { "已导出完整日志（UTF-8）" },
                    onFailure = { "导出失败：${it.message ?: it.javaClass.simpleName}" },
                )
            }
        }
    }

    if (confirmClear) androidx.compose.material3.AlertDialog(
        onDismissRequest = { confirmClear = false },
        title = { Text("清空本机日志？") },
        text = { Text("将清空连接和蓝牙记录，保留已导出文件。") },
        dismissButton = { androidx.compose.material3.TextButton(onClick = { confirmClear = false }) { Text("取消") } },
        confirmButton = { androidx.compose.material3.TextButton(onClick = {
            confirmClear = false
            pendingText = null
            bluetooth.clear()
            clearRecent()
            scope.launch {
                val cleared = withContext(Dispatchers.IO) {
                    runCatching { NiuDiagnosticArchive.clear(java.io.File(context.filesDir, "carwithin.log")) }.isSuccess
                }
                status = if (cleared) "已清空本机日志" else "未能清空全部历史记录"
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
                                clipboard.setPrimaryClip(ClipData.newPlainText("CarWithin 连接日志", text.takeLast(100_000)))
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
            OutlinedButton(
                onClick = {
                    val text = snapshot() ?: "CarWithin $appVersion"
                    run {
                        val fileName = niuDiagnosticExportFileName(System.currentTimeMillis())
                        val tree = exportTree
                        if (tree != null) {
                            scope.launch {
                                status = "正在导出到默认目录…"
                                val result = withContext(Dispatchers.IO) {
                                    runCatching { writeDiagnosticToTree(context, tree, fileName, text) }
                                }
                                if (result.isSuccess) {
                                    status = "已导出到默认目录（UTF-8）"
                                } else {
                                    // Stale/revoked tree falls back to the system file picker.
                                    NiuLogExportPrefs.setTreeUri(context, null)
                                    exportTree = null
                                    pendingText = text
                                    status = "原导出目录已失效，已回退为系统文件选择：${result.exceptionOrNull()?.message ?: "无法写入"}"
                                    exporter.launch(fileName)
                                }
                            }
                        } else {
                            pendingText = text
                            exporter.launch(fileName)
                        }
                    }
                },
                modifier = Modifier.weight(1f),
            ) {
                Text("导出完整日志")
            }
        }
        Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
            Text("调试模式", Modifier.weight(1f))
            androidx.compose.material3.Switch(checked = debug, onCheckedChange = {
                debug = it
                NiuDiagnosticArchive.debug = it
                context.getSharedPreferences("niu_diagnostic_export", Context.MODE_PRIVATE)
                    .edit().putBoolean("debug", it).apply()
            })
        }
        androidx.compose.material3.TextButton(onClick = { confirmClear = true }) { Text("清空本机日志") }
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
            "复制本次连接（最近 $count 条）和蓝牙日志。导出另含本机历史，切后台或重启后保留。普通日志最多 512 KB，调试日志按天存储，最多 4 份、每份 4 MB。分享前请检查。",
            modifier = Modifier.padding(top = 4.dp),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
