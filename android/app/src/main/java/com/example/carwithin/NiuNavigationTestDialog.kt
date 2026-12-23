package com.example.carwithin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import android.os.Handler
import android.os.Looper

/**
 * Local interactive tester for the semantic navigation fields. Everything here is a
 * local preview/fixture unless an in-process authorized adapter is bound; even then only
 * an explicit button press submits, and no vehicle success is inferred.
 */
@Composable
internal fun NiuNavigationTestDialog(
    onDismiss: () -> Unit,
    onLog: (String) -> Unit = {},
    onLiveLog: (String) -> Unit = onLog,
) {
    var family by remember { mutableStateOf(NiuNavigationFamily.DB_PNG_V3) }
    var compact by remember { mutableStateOf(true) }
    var turnText by remember { mutableStateOf("2") }
    var metresText by remember { mutableStateOf("180") }
    var totalText by remember { mutableStateOf("2400") }
    var hourText by remember { mutableStateOf("9") }
    var minuteText by remember { mutableStateOf("35") }
    var roadText by remember { mutableStateOf("中山路") }
    var result by remember { mutableStateOf<String?>(null) }

    val availability = NiuAuthorizedIntegration.navigationAvailability()
    val main = remember { Handler(Looper.getMainLooper()) }
    val input = NiuNavigationInput(
        turnCode = turnText.toIntOrNull() ?: -1,
        remainingMetres = metresText.toIntOrNull() ?: -1,
        totalMetres = totalText.toIntOrNull() ?: -1,
        etaHour = hourText.toIntOrNull() ?: -1,
        etaMinute = minuteText.toIntOrNull() ?: -1,
        nextRoad = roadText,
    )

    fun assemble(): NiuNavigationAssembly = niuNavigationAssemble(family, input, compact)

    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text("蓝牙导航测试") },
        text = {
            Column(
                Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "以下仅为本地语义组装与诊断；不编码原始报文、不伪造车辆授权、不声称已发送到仪表。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text("字段族（仅本地预览）", style = MaterialTheme.typography.titleSmall)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    NiuNavigationFamily.entries.forEach { candidate ->
                        FilterChip(
                            selected = family == candidate,
                            onClick = { family = candidate },
                            label = { Text(candidate.title) },
                        )
                    }
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("精简两字段（转向 + 剩余米）", Modifier.weight(1f))
                    Switch(checked = compact, onCheckedChange = { compact = it })
                }
                val names = niuNavigationFields(family)
                Text(names.turn, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(
                        value = turnText,
                        onValueChange = { turnText = it.filter(Char::isDigit).take(2) },
                        label = { Text("转向码 1/2/3") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.weight(1f),
                    )
                    OutlinedTextField(
                        value = metresText,
                        onValueChange = { metresText = it.filter(Char::isDigit).take(7) },
                        label = { Text("剩余米") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.weight(1f),
                    )
                }
                if (!compact) {
                    Text(names.distance + " / " + names.rate, style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace)
                    OutlinedTextField(
                        value = totalText,
                        onValueChange = { totalText = it.filter(Char::isDigit).take(7) },
                        label = { Text("全程米（0 表示未知，进度为 0）") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(
                            value = hourText,
                            onValueChange = { hourText = it.filter(Char::isDigit).take(2) },
                            label = { Text("ETA 时") },
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                            modifier = Modifier.weight(1f),
                        )
                        OutlinedTextField(
                            value = minuteText,
                            onValueChange = { minuteText = it.filter(Char::isDigit).take(2) },
                            label = { Text("ETA 分") },
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                            modifier = Modifier.weight(1f),
                        )
                    }
                    OutlinedTextField(
                        value = roadText,
                        onValueChange = { roadText = it.take(64) },
                        label = { Text("下一道路（UTF-8 最多 32 字节，不拆分字符）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Text("${names.remainMileage} / ${names.remainMin} 由剩余米与 ETA 推导。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                OutlinedButton(
                    modifier = Modifier.fillMaxWidth(),
                    onClick = {
                        result = when (val assembled = assemble()) {
                            is NiuNavigationAssembly.Success -> {
                                onLog(
                                    "蓝牙导航本地预览：已生成，未发送至仪表 · ${assembled.preview.family.title} · " +
                                        NiuLoc.tr("${assembled.preview.fieldCount} 字段 · ") +
                                        NiuLoc.tr("道路 ${assembled.preview.nextRoadBytes} B"),
                                )
                                NiuLoc.tr("仅手机预览，未发送至仪表\n") + assembled.preview.summary()
                            }
                            is NiuNavigationAssembly.Failure -> {
                                onLog("蓝牙导航本地预览：失败 · ${assembled.reason}")
                                "输入无效：${assembled.reason}"
                            }
                        }
                    },
                ) { Text("本地组装预览") }
                Text("本地诊断夹具（真实经过组装/校验）", style = MaterialTheme.typography.titleSmall)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    OutlinedButton(onClick = {
                        val diagnostic = niuNavigationDiagnostic(
                            family, input, compact, NiuNavigationFixture.SUCCESS,
                        )
                        result = diagnosticText(diagnostic)
                        onLog("蓝牙导航诊断：成功夹具 · ${family.title} · ${if (compact) 2 else 6} 字段")
                    }) { Text("成功") }
                    OutlinedButton(onClick = {
                        val diagnostic = niuNavigationDiagnostic(
                            family, input, compact, NiuNavigationFixture.FAILURE,
                        )
                        result = diagnosticText(diagnostic)
                        onLog("蓝牙导航诊断：失败夹具 · ${family.title}")
                    }) { Text("失败") }
                    OutlinedButton(onClick = {
                        val diagnostic = niuNavigationDiagnostic(
                            family, input, compact, NiuNavigationFixture.TIMEOUT,
                        )
                        result = diagnosticText(diagnostic)
                        onLog("蓝牙导航诊断：超时夹具 · ${family.title}")
                    }) { Text("超时") }
                }
                Spacer(Modifier.height(4.dp))
                Text("已授权适配器", style = MaterialTheme.typography.titleSmall)
                Text(availability.reason, style = MaterialTheme.typography.bodySmall,
                    color = if (availability.available) MaterialTheme.colorScheme.primary
                    else MaterialTheme.colorScheme.onSurfaceVariant)
                OutlinedButton(
                    modifier = Modifier.fillMaxWidth(),
                    enabled = availability.available,
                    onClick = {
                        val live = NiuAuthorizedIntegration.navigationAvailability()
                        val liveFamily = live.family
                        if (!live.available || liveFamily == null) {
                            result = "真实发送不可用：${live.reason}"
                        } else {
                            val liveCompact = !live.extended
                            val assembled = niuNavigationAssemble(liveFamily, input, liveCompact)
                            result = when (assembled) {
                                is NiuNavigationAssembly.Failure -> "输入无效：${assembled.reason}"
                                is NiuNavigationAssembly.Success -> {
                                    val accepted = NiuAuthorizedIntegration.submitNavigation(assembled.preview) { ack ->
                                        main.post {
                                            result = if (ack) {
                                                "车辆已显式确认该导航测试。"
                                            } else {
                                                "未收到有效确认（拒绝、超时或会话已变化）；不计为成功。"
                                            }
                                            onLiveLog(
                                                "蓝牙导航授权测试：${if (ack) "车辆显式确认" else "未确认"}",
                                            )
                                        }
                                    }
                                    if (accepted) {
                                        onLiveLog(
                                            "蓝牙导航授权测试：已接受 · ${liveFamily.title} · " +
                                                (if (liveCompact) NiuLoc.tr("精简") else NiuLoc.tr("完整")),
                                        )
                                        NiuLoc.tr("适配器已接受（${liveFamily.title} · ") +
                                            (if (liveCompact) NiuLoc.tr("精简") else NiuLoc.tr("完整")) +
                                            NiuLoc.tr("）；等待其显式回调，本地不声称车辆已执行。")
                                    } else {
                                        onLiveLog("蓝牙导航授权测试：未发送 · 适配器拒绝或会话失效")
                                        "适配器拒绝、未就绪或会话已失效，未发送。"
                                    }
                                }
                            }
                        }
                    },
                ) { Text("通过已授权会话测试发送") }
                Text(
                    "真实会话使用适配器自己的字段族与精简/完整能力；上方选择器只影响本地预览。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                result?.let {
                    Text(it, style = MaterialTheme.typography.bodyMedium,
                        fontFamily = FontFamily.Monospace)
                }
            }
        },
    )
}

private fun diagnosticText(result: NiuNavigationDiagnostic): String = when (result) {
    is NiuNavigationDiagnostic.Success -> NiuLoc.tr("本地诊断：成功（夹具）\n") + result.preview.summary()
    is NiuNavigationDiagnostic.Failure -> "本地诊断：失败（夹具）\n${result.reason}"
    NiuNavigationDiagnostic.Timeout -> "本地诊断：超时（夹具）\n未收到模拟确认。"
}
