package com.example.carwithin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.example.carwithin.LocalizedText as Text

internal const val NIU_COMPAT_LIMIT_DEFAULT = 3_500

private val niuCompatLimitQuick = listOf(3_500, 4_096, 6_144, 9_216)

@Composable
internal fun NiuBleTransferPolicyModeEditor(
    digest: String,
    model: NiuPhotoModel?,
    protocol: Int,
    config: NiuBleTransferConfig,
    liveProtocol: Int?,
    connected: Boolean,
    onConfigChange: (NiuBleTransferConfig) -> Unit,
    onOpenAdvanced: () -> Unit,
) {
    val liveConfig = if (connected && liveProtocol != null && liveProtocol != protocol) {
        NiuBleTransferConfigStore.load(
            androidx.compose.ui.platform.LocalContext.current,
            digest,
            model,
            liveProtocol,
        )
    } else config
    val displayProtocol = if (connected && liveProtocol != null) liveProtocol else protocol
    val displayConfig = if (displayProtocol == protocol) config else liveConfig
    val displayDecision = niuBleResolveTransferStrategy(displayConfig, model, displayProtocol)

    Spacer(Modifier.height(8.dp))
    Text("投屏方式", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
    if (model == null) {
        Text(
            "请先关联机型，再按设备、机型和实连协议保存投屏方式。",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        return
    }
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        NiuBleTransferMode.entries.forEach { candidate ->
            FilterChip(
                selected = config.mode == candidate,
                onClick = { onConfigChange(config.copy(mode = candidate)) },
                label = { Text(candidate.title) },
            )
        }
    }
    val connectionScope = if (connected) {
        NiuLoc.tr("当前实连")
    } else {
        NiuLoc.tr("未连接实车，按当前/上次协议预览，实连以 GATT 为准")
    }
    Text(
        NiuLoc.template(
            "实际策略：{1} · 协议 v{2}（{3}）",
            NiuLoc.tr(displayDecision.strategy.title),
            displayProtocol,
            connectionScope,
        ),
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    Text(
        "自动按车型与版本表优先；手动选择标准或兼容会覆盖自动表。",
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    OutlinedButtonRow(onClick = onOpenAdvanced, label = "高级设置")
}

@Composable
private fun OutlinedButtonRow(onClick: () -> Unit, label: String) {
    TextButton(onClick = onClick) { Text(label) }
}

@Composable
internal fun NiuBleAdvancedTransferDialog(
    digest: String,
    model: NiuPhotoModel?,
    protocol: Int,
    initial: NiuBleTransferConfig,
    liveProtocol: Int?,
    connected: Boolean,
    onDismiss: () -> Unit,
    onSave: (NiuBleTransferConfig) -> Unit,
) {
    var draft by remember(initial, protocol, model) { mutableStateOf(initial.sanitized(protocol)) }
    var values by remember(initial, protocol, model) {
        mutableStateOf(niuBleTransferNumericValues(initial.sanitized(protocol)))
    }
    var errors by remember { mutableStateOf(emptyMap<NiuBleTransferNumericField, String>()) }
    var generalError by remember { mutableStateOf<String?>(null) }

    fun updateField(field: NiuBleTransferNumericField, value: String) {
        if (value.length <= 6 && value.all { it.isDigit() }) {
            values = values + (field to value)
            errors = errors - field
            generalError = null
        }
    }

    fun setNumeric(field: NiuBleTransferNumericField, value: Int) {
        values = values + (field to value.toString())
        errors = errors - field
        generalError = null
    }

    fun buildConfig(): NiuBleTransferConfig? {
        val newErrors = linkedMapOf<NiuBleTransferNumericField, String>()
        var result = draft
        for (field in NiuBleTransferNumericField.entries) {
            val raw = values[field] ?: field.read(draft).toString()
            val parsed = raw.trim().toIntOrNull()
            when {
                parsed == null -> newErrors[field] = "请输入整数"
                !field.accepts(parsed) -> newErrors[field] = field.errorMessage()
                else -> result = field.with(result, parsed)
            }
        }
        if (newErrors.isEmpty() && result.infoOffsetMs >= result.firstChunkOffsetMs) {
            val message = "兼容信息偏移必须小于首片偏移"
            newErrors[NiuBleTransferNumericField.INFO_OFFSET_MS] = message
            newErrors[NiuBleTransferNumericField.FIRST_CHUNK_OFFSET_MS] = message
            generalError = message
        }
        errors = newErrors
        if (newErrors.isNotEmpty()) return null
        return result.sanitized(protocol)
    }

    val compatFieldsApplicable = draft.mode != NiuBleTransferMode.STANDARD

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(NiuLoc.template("高级设置 · 蓝牙 {1}", protocol)) },
        text = {
            Column(
                Modifier.heightIn(max = 560.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    "按设备摘要、关联机型和协议 v$protocol 分别保存；保存后下一次启动连续投屏生效。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    "宽高、JPEG 质量、图片上限、分片载荷、每组片数、最短间隔、自适应、自动重连、跳过相同画面和车型默认值请在「蓝牙输出设置」中修改；此处仅保存当前设备、机型和协议的高级参数。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                if (draft.mode == NiuBleTransferMode.AUTO) {
                    NiuBleSwitchRow(
                        title = "失败时自动同版本切换（默认开启）",
                        subtitle = "仅连续投屏自动模式生效：标准优先遇真实业务回执超时切换一次兼容；兼容优先遇可靠系统写入失败或仪表明确拒绝切换一次标准。兼容不等待业务回执，不把未收到回执当作失败；单张测试、取消、断连、权限、格式错误、车辆/设备/协议变化不切换。",
                        checked = draft.autoFallbackOnAckTimeout,
                        enabled = true,
                        onChange = { draft = draft.copy(autoFallbackOnAckTimeout = it) },
                    )
                }

                Text("静止画面保活", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                NiuBleSwitchRow(
                    title = "静止画面保活",
                    subtitle = "连续投屏画面静止时重复实际最近有效帧，不绕过失去画面、授权或会话失效限制。",
                    checked = draft.staticKeepAlive,
                    onChange = { draft = draft.copy(staticKeepAlive = it) },
                )
                if (draft.staticKeepAlive) {
                    NiuBleTransferNumberField(
                        NiuBleTransferNumericField.STATIC_KEEPALIVE_INTERVAL_MS,
                        values,
                        errors,
                        ::updateField,
                    )
                }

                if (protocol == 21) {
                    Text("协议 21 导航（默认关闭）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    NiuBleSwitchRow(
                        title = "自动进出图片导航",
                        subtitle = "按车辆总线类型发送一次入场；未知总线或写入成功但 1500 ms 未确认回执时回退提示手动，仪表拒绝则停止；仅本会话确认进入后正常停止时允许退出。",
                        checked = draft.autoNavigationEntryExit,
                        onChange = { draft = draft.copy(autoNavigationEntryExit = it) },
                    )
                    if (draft.autoNavigationEntryExit) {
                        NiuBleSwitchRow(
                            title = "导航覆盖层清理",
                            subtitle = "仅在本会话已确认进入导航时启用；首次 900 ms 后按周期在图片批次之间发送，复用 Play 清理字段并以 21 普通导航字段格式发送，不伪造回执。",
                            checked = draft.overlayCleanupEnabled,
                            onChange = { draft = draft.copy(overlayCleanupEnabled = it) },
                        )
                        if (draft.overlayCleanupEnabled) {
                            NiuBleTransferNumberField(
                                NiuBleTransferNumericField.OVERLAY_CLEANUP_INTERVAL_MS,
                                values,
                                errors,
                                ::updateField,
                            )
                        }
                    }
                }

                if (compatFieldsApplicable) {
                    Text("兼容时序与上限", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    Text(
                        if (protocol == 21) {
                            "协议 21 默认：首图等待 1000 ms、信息偏移 160 ms、首片偏移 260 ms、片间隔 18 ms、刷新间隔 2000 ms；已有更慢刷新设置不会提速；载荷不超过 494 字节并按 MTU 缩小。"
                        } else {
                            "协议 20 默认：首图等待 1300 ms、信息偏移 150 ms、首片偏移 240 ms、片间隔 16 ms、刷新间隔 450 ms（已有更慢刷新设置不会提速）；按片数使用 450/550/650 ms 起始间隔。"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text("兼容 JPEG 上限快捷值", style = MaterialTheme.typography.bodySmall)
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        niuCompatLimitQuick.forEach { limit ->
                            FilterChip(
                                selected = values[NiuBleTransferNumericField.COMPAT_IMAGE_LIMIT_BYTES] == limit.toString(),
                                onClick = {
                                    setNumeric(NiuBleTransferNumericField.COMPAT_IMAGE_LIMIT_BYTES, limit)
                                },
                                label = { Text(limit.toString()) },
                            )
                        }
                    }
                    listOf(
                        NiuBleTransferNumericField.COMPAT_IMAGE_LIMIT_BYTES,
                        NiuBleTransferNumericField.FIRST_IMAGE_WAIT_MS,
                        NiuBleTransferNumericField.INFO_OFFSET_MS,
                        NiuBleTransferNumericField.FIRST_CHUNK_OFFSET_MS,
                        NiuBleTransferNumericField.CHUNK_INTERVAL_MS,
                        NiuBleTransferNumericField.REFRESH_INTERVAL_MS,
                    ).forEach { field ->
                        NiuBleTransferNumberField(field, values, errors, ::updateField)
                    }
                }
                Text("业务回执", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                NiuBleTransferNumberField(
                    NiuBleTransferNumericField.RECEIPT_TIMEOUT_MS,
                    values,
                    errors,
                    ::updateField,
                )
                generalError?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
                Text(
                    "自动回退或手动兼容时按兼容上限生成图片；已发送未确认只如实显示，不记录为已确认。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
        dismissButton = {
            Row {
                TextButton(onClick = {
                    val defaults = niuBleDefaultTransferConfig(model, protocol).sanitized(protocol)
                    draft = defaults
                    values = niuBleTransferNumericValues(defaults)
                    errors = emptyMap()
                    generalError = null
                }) { Text("恢复当前配置默认") }
                TextButton(onClick = onDismiss) { Text("取消") }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                val parsed = buildConfig()
                if (parsed != null) onSave(parsed)
            }) { Text("保存") }
        },
    )
}

@Composable
private fun NiuBleSwitchRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    enabled: Boolean = true,
    onChange: (Boolean) -> Unit,
) {
    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold)
            Text(
                subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Switch(checked = checked, enabled = enabled, onCheckedChange = onChange)
    }
}

@Composable
private fun NiuBleTransferNumberField(
    field: NiuBleTransferNumericField,
    values: Map<NiuBleTransferNumericField, String>,
    errors: Map<NiuBleTransferNumericField, String>,
    onChange: (NiuBleTransferNumericField, String) -> Unit,
) {
    OutlinedTextField(
        value = values[field].orEmpty(),
        onValueChange = { onChange(field, it) },
        modifier = Modifier.fillMaxWidth(),
        singleLine = true,
        label = { Text(field.label) },
        suffix = { if (field.unit.isNotBlank()) Text(field.unit) },
        isError = errors[field] != null,
        supportingText = { Text(errors[field] ?: field.errorMessage()) },
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
    )
}
