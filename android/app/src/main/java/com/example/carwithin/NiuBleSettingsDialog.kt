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
import androidx.compose.material3.OutlinedTextField
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp

private val niuBleConnectionFields = listOf(
    NiuBleField.SCAN_SECONDS,
    NiuBleField.CONNECT_TIMEOUT_SECONDS,
    NiuBleField.DISCOVERY_TIMEOUT_SECONDS,
    NiuBleField.MAX_DEVICES,
)

private val niuBleImageFields = listOf(
    NiuBleField.IMAGE_WIDTH,
    NiuBleField.IMAGE_HEIGHT,
    NiuBleField.FIRST_QUALITY,
    NiuBleField.SUBSEQUENT_QUALITY,
    NiuBleField.MIN_IMAGE_BYTES,
    NiuBleField.SLOW_INTERVAL_MS,
    NiuBleField.FAST_INTERVAL_MS,
    NiuBleField.BUSY_TIMEOUT_MS,
)

private val niuBleTransportFields = listOf(
    NiuBleField.MTU,
    NiuBleField.PAYLOAD_LIMIT,
    NiuBleField.ACK_GROUP_SIZE,
)

@Composable
internal fun NiuBleSettingsDialog(
    initial: NiuBleSettings,
    onDismiss: () -> Unit,
    onSave: (NiuBleSettings) -> Unit,
) {
    var values by remember(initial) { mutableStateOf(niuBleFieldValues(initial)) }
    var errors by remember { mutableStateOf(emptyMap<NiuBleField, String>()) }
    var profile by remember(initial) { mutableStateOf(initial.imageProfile) }

    fun update(field: NiuBleField, value: String) {
        if (value.length <= 6 && value.all { it.isDigit() }) {
            values = values + (field to value)
            errors = errors - field
        }
    }

    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text("蓝牙参数") },
        text = {
            Column(
                Modifier
                    .verticalScroll(rememberScrollState()),
            ) {
                Text(
                    "连接控制在下一次扫描或连接时生效；图片与传输仅用于离线预览，不改变真实射频 MTU、车辆协议或发送行为。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                NiuBleSettingsGroup("连接控制")
                niuBleConnectionFields.forEach { field ->
                    NiuBleNumberField(field, values[field].orEmpty(), errors[field]) {
                        update(field, it)
                    }
                }
                Text(
                    "扫描时长、连接超时和服务发现超时也覆盖特征发现；不会在设置页请求蓝牙权限。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                NiuBleSettingsGroup("蓝牙导航图片 · 仅离线预览")
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    NiuBleImageProfile.entries.forEach { candidate ->
                        FilterChip(
                            selected = profile == candidate,
                            onClick = {
                                profile = candidate
                                if (candidate == NiuBleImageProfile.ADAPTIVE_NAVIGATION) {
                                    values = values + mapOf(
                                        NiuBleField.IMAGE_WIDTH to "345",
                                        NiuBleField.IMAGE_HEIGHT to "255",
                                        NiuBleField.FIRST_QUALITY to "40",
                                        NiuBleField.SUBSEQUENT_QUALITY to "60",
                                        NiuBleField.ACK_GROUP_SIZE to "30",
                                    )
                                }
                            },
                            label = { Text(candidate.title) },
                        )
                    }
                }
                Text(niuUiBleProfileNote(profile),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                niuBleImageFields.forEach { field ->
                    NiuBleNumberField(field, values[field].orEmpty(), errors[field]) {
                        update(field, it)
                    }
                }
                Text(
                    "原有兼容：按保存的宽高生成示例 JPEG；质量、最小长度、低速/高速间隔与忙碌超时仅用于预览和时序估算。导航图片（自适应）：默认 345×255；CarLife 优先按仪表比例生成，比例不同时可拉伸铺满或等比显示并模糊填边，普通导入的导航图片仍居中裁剪填满；单图不超过 9 KiB，首帧/单次从质量 40、后续从 60 起按质量二分收缩，不强制 2048 字节，确认组 30 片并确认尾组。不读取 GPS 或速度。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                NiuBleSettingsGroup("传输估算")
                Text(
                    "协议版本",
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf(0 to "自动", 10 to "10", 20 to "20", 21 to "21").forEach { (version, label) ->
                        FilterChip(
                            selected = values[NiuBleField.PROTOCOL_VERSION] == version.toString(),
                            onClick = { update(NiuBleField.PROTOCOL_VERSION, version.toString()) },
                            label = { Text(label) },
                        )
                    }
                }
                errors[NiuBleField.PROTOCOL_VERSION]?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
                niuBleTransportFields.forEach { field ->
                    NiuBleNumberField(field, values[field].orEmpty(), errors[field]) {
                        update(field, it)
                    }
                }
                Text(
                    NiuLoc.tr("来源区分：Android 观测 ATT MTU 大于 23 时先封顶 512，旧协议 10/20 减 11（满载 501），v2.1 减 18（满载 494）；任务层查询的 mtu_size 旧协议减 16、v2.1 减 20，两种来源不混同。") +
                        NiuLoc.tr("导航图片（自适应）的估算可用字节 = 任务 mtu_size − 16（10/20）或 − 20（21），不叠加旧 8/15/3 扣减；该输入不是系统 maximumWriteValueLength。") +
                        NiuLoc.tr("分片有效载荷上限为 0 时自动取协议预算；手动值不会被切换版本覆盖，实际取手动值与协议预算的较小值。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                TextButton(onClick = {
                    values = niuBleFieldValues(NiuBleSettings())
                    profile = NiuBleImageProfile.LEGACY
                    errors = emptyMap()
                }) {
                    Text("恢复默认（草稿）")
                }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                val parsed = niuBleParseSettings(values)
                val settings = parsed.settings
                if (settings == null) {
                    errors = parsed.errors
                } else {
                    onSave(settings.copy(imageProfile = profile))
                }
            }) {
                Text("保存")
            }
        },
    )
}

@Composable
private fun NiuBleSettingsGroup(title: String) {
    Spacer(Modifier.height(12.dp))
    Text(
        title,
        style = MaterialTheme.typography.titleSmall,
        fontWeight = FontWeight.SemiBold,
    )
    Spacer(Modifier.height(4.dp))
}

@Composable
private fun NiuBleNumberField(
    field: NiuBleField,
    value: String,
    error: String?,
    onChange: (String) -> Unit,
) {
    OutlinedTextField(
        value = value,
        onValueChange = onChange,
        modifier = Modifier.fillMaxWidth(),
        singleLine = true,
        label = { Text(field.label) },
        suffix = { if (field.unit.isNotBlank()) Text(field.unit) },
        isError = error != null,
        supportingText = { Text(error ?: field.errorMessage()) },
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
    )
    Spacer(Modifier.height(4.dp))
}
