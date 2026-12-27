package com.example.carwithin

import android.content.Context

/** User-selectable source for NIU Wi-Fi and Bluetooth. CarLife stays the default path. */
internal enum class NiuWifiSourceMode(val title: String, val summary: String) {
    CARLIFE("CarLife", "沿用现有 CarLife 投屏链路，不改变默认行为"),
    NAVIGATION("地图", "真实 GPS 与路线（高德 Web 服务或 GPX）独立渲染发送，不依赖 CarLife"),
    DASHBOARD("仪表", "原生骑行仪表：真实 GPS 速度、天气与可选电池/BMS 数据，不依赖 CarLife"),
    SCREEN("投屏", "系统录屏授权后，将所选画面发送到仪表"),
}

internal fun niuSourceModes(ble: Boolean): List<NiuWifiSourceMode> =
    if (ble) listOf(NiuWifiSourceMode.CARLIFE, NiuWifiSourceMode.NAVIGATION,
        NiuWifiSourceMode.DASHBOARD, NiuWifiSourceMode.SCREEN)
    else NiuWifiSourceMode.entries

/** Persisted source choice only; never stores secrets or location. */
internal object NiuWifiSourcePrefs {
    private const val PREFS = "niu_wifi_source"
    private const val KEY_MODE = "mode"

    private fun modeKey(ble: Boolean) = if (ble) "ble_mode" else KEY_MODE

    fun selected(context: Context, ble: Boolean = false): NiuWifiSourceMode {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(modeKey(ble), null)
        return niuSourceModes(ble).firstOrNull { it.name == raw } ?: NiuWifiSourceMode.CARLIFE
    }

    fun select(context: Context, mode: NiuWifiSourceMode, ble: Boolean = false) {
        if (mode !in niuSourceModes(ble)) return
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(modeKey(ble), mode.name).apply()
    }
}

/** Persists only the chosen route vehicle mode; never stores keys, plates or location. */
internal object NiuRideModePrefs {
    private const val PREFS = "niu_ride_navigation"
    private const val KEY_VEHICLE_MODE = "vehicle_mode"

    fun selected(context: Context): NiuRideVehicleMode {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_VEHICLE_MODE, null)
        return NiuRideVehicleMode.fromStored(raw)
    }

    fun select(context: Context, mode: NiuRideVehicleMode) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_VEHICLE_MODE, mode.name)
            .apply()
    }
}

internal data class NiuIndependentState(
    val mode: NiuWifiSourceMode = NiuWifiSourceMode.CARLIFE,
    val running: Boolean = false,
    val pending: Boolean = false,
    val connected: Boolean = false,
    val status: String = "未开始",
    val detail: String = "",
    val reconnectGuidance: String = "独立发送不调用、不等待 CarLife。中断后请检查仪表 Wi-Fi/热点与仪表 IP，确认网络正确后手动重新开始。",
)

internal const val NIU_INDEPENDENT_PENDING_TIMEOUT_MS = 30_000L

internal fun niuIndependentModelEligible(model: InstrumentModel): Boolean =
    model != InstrumentModel.NIU_BLE && model.usesNiu

/** Pure binding ticket for a pending Wi-Fi join/route lookup; never contains consent or keys. */
internal data class NiuPendingTicket(
    val token: Long,
    val mode: NiuWifiSourceMode,
    val modelName: String,
    val connectionMode: NiuConnectionMode,
    val startedAtElapsedMs: Long,
) {
    fun matches(
        modelName: String,
        connectionMode: NiuConnectionMode,
        nowElapsedMs: Long,
        timeoutMs: Long = NIU_INDEPENDENT_PENDING_TIMEOUT_MS,
    ): Boolean = this.modelName == modelName && this.connectionMode == connectionMode &&
        nowElapsedMs >= startedAtElapsedMs && nowElapsedMs - startedAtElapsedMs <= timeoutMs
}
