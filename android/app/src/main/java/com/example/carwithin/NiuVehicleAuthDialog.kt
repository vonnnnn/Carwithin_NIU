package com.example.carwithin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/**
 * Offline-only authorization lifecycle tester. It never scans, connects, authorizes or
 * writes to a vehicle; every scenario is local deterministic playback of the shared engine.
 */
internal data class NiuVehicleAuthViewState(
    val selected: NiuVehicleAuthScenario,
    val snapshot: NiuVehicleAuthSnapshot,
)

/** Switching scenarios clears the prior local result so it cannot be shown under a new label. */
internal fun niuVehicleAuthSelectScenario(
    engine: NiuVehicleAuthEngine,
    current: NiuVehicleAuthViewState,
    scenario: NiuVehicleAuthScenario,
): NiuVehicleAuthViewState {
    if (current.selected == scenario) return current
    if (!engine.resetSimulation()) return current
    return current.copy(selected = scenario, snapshot = engine.snapshot())
}

@Composable
internal fun NiuVehicleAuthDialog(onDismiss: () -> Unit, onLog: (String) -> Unit = {}) {
    val engine = remember { NiuVehicleAuthEngine() }
    val availability = remember { engine.availability() }
    var view by remember {
        mutableStateOf(
            NiuVehicleAuthViewState(
                selected = NiuVehicleAuthScenario.SIMULATED_SUCCESS,
                snapshot = engine.snapshot(),
            ),
        )
    }
    val selected = view.selected
    val snapshot = view.snapshot

    fun publish(result: NiuVehicleAuthSnapshot) {
        view = view.copy(snapshot = result)
        result.trace.forEach { onLog(it.toLogLine()) }
    }

    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text("车辆认证（离线测试）") },
        text = {
            Column(
                Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "仅本地模拟，不会连接或授权车辆",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.error,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    "不扫描蓝牙、不读取设备、不写入车辆，也不调用任何真实授权或业务会话。所有场景只检查本地状态机。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    "真实授权路径：${availability.reason}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text("选择离线场景", style = MaterialTheme.typography.titleSmall)
                NiuVehicleAuthScenario.entries.forEach { scenario ->
                    FilterChip(
                        selected = selected == scenario,
                        onClick = {
                            view = niuVehicleAuthSelectScenario(engine, view, scenario)
                        },
                        label = { Text(scenario.title) },
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        modifier = Modifier.weight(1f),
                        onClick = {
                            publish(NiuVehicleAuthSimulator.play(selected, engine))
                        },
                    ) {
                        Text("运行所选场景")
                    }
                    TextButton(
                        onClick = {
                            if (engine.resetSimulation()) {
                                view = view.copy(snapshot = engine.snapshot())
                                onLog(
                                    "车辆认证（离线模拟）：state=已重置 · attempt=0 · " +
                                        "reason=本地模拟状态已清除",
                                )
                            }
                        },
                    ) {
                        Text("重置模拟")
                    }
                }
                RawText(
                    NiuLoc.template("状态：{1} · 尝试 {2}/{3} · ",
                        NiuLoc.tr(snapshot.phase.text), snapshot.attempt, snapshot.maxAttempts) +
                        NiuLoc.template("连接代次 {1}", snapshot.generation),
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                RawText(
                    NiuLoc.tr("结果：") + NiuLoc.tr(snapshot.resultText()),
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (snapshot.outcome is NiuVehicleAuthOutcome.SimulatedAccepted) {
                        MaterialTheme.colorScheme.primary
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                )
                if (snapshot.trace.isNotEmpty()) {
                    Text(
                        "步骤记录（${snapshot.trace.size}）",
                        style = MaterialTheme.typography.titleSmall,
                    )
                    snapshot.trace.takeLast(20).forEachIndexed { index, step ->
                        RawText(
                            "${index + 1}. [${step.elapsedMillis} ms] ${NiuLoc.tr(step.phase.text)} · " +
                                NiuLoc.template("第 {1} 次 · {2}", step.attempt, NiuLoc.tr(step.reason)),
                            style = MaterialTheme.typography.bodySmall,
                            fontFamily = FontFamily.Monospace,
                        )
                    }
                }
                Text(
                    "上述步骤已用离线前缀写入现有日志并脱敏；不包含报文、标识或提供方错误文本。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
    )
}
