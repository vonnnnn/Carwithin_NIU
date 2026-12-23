package com.example.carwithin

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.path
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.UUID

internal enum class NiuQuickSetupStep(val number: Int) {
    VEHICLE(1),
    MODE(2),
    CONNECT(3),
    SAVE(4),
    ;

    companion object {
        fun fromNumber(value: Int): NiuQuickSetupStep =
            entries.firstOrNull { it.number == value } ?: VEHICLE
    }
}

internal enum class NiuQuickSetupChoice(val title: String, val clue: String) {
    COMPATIBLE_WIFI(
        "兼容 Wi-Fi（蓝牙唤醒）",
        "投屏时才出现 NIU Link+ XXXXXX（蓝牙唤醒）",
    ),
    PHONE_HOTSPOT(
        "手机热点",
        "投屏时仪表连接手机热点",
    ),
    INSTRUMENT_WIFI(
        "仪表 Wi-Fi（常亮热点）",
        "上电可见 NIU Link+ XXXXXX（手机直连）",
    ),
    WIFI_DIRECT_P2P(
        "Wi-Fi Direct（直连）",
        "上电可见 DIRECT-NIU-XXXXXX（手机直连）",
    ),
    BLE_IMAGE(
        "蓝牙图片投屏",
        "无 Wi-Fi 投屏，仅用蓝牙",
    ),
    ;

    val isBluetooth: Boolean get() = this == BLE_IMAGE
    val isWifi: Boolean get() = !isBluetooth
    val isDirectP2p: Boolean get() = this == WIFI_DIRECT_P2P
    val wifiUsesBluetooth: Boolean get() = this == COMPATIBLE_WIFI || this == PHONE_HOTSPOT
}

/** Android native connection menu order: Dashboard Wi-Fi, Phone Hotspot, Wi-Fi Direct, Compatible Wi-Fi, then BLE. */
internal val niuQuickSetupChoiceOrder: List<NiuQuickSetupChoice> = listOf(
    NiuQuickSetupChoice.INSTRUMENT_WIFI,
    NiuQuickSetupChoice.PHONE_HOTSPOT,
    NiuQuickSetupChoice.WIFI_DIRECT_P2P,
    NiuQuickSetupChoice.COMPATIBLE_WIFI,
    NiuQuickSetupChoice.BLE_IMAGE,
)

/** Only an explicit raw account wifi_navigation=true hides Bluetooth image. */
internal fun niuQuickSetupAccountWifiNavigation(flags: Map<String, Boolean>): Boolean =
    flags["wifi_navigation"] == true

internal fun niuQuickSetupVisibleChoices(flags: Map<String, Boolean>): List<NiuQuickSetupChoice> {
    val hideBluetoothImage = niuQuickSetupAccountWifiNavigation(flags)
    return niuQuickSetupChoiceOrder.filter { !(hideBluetoothImage && it == NiuQuickSetupChoice.BLE_IMAGE) }
}

internal fun niuQuickSetupChoiceAllowed(choice: NiuQuickSetupChoice, flags: Map<String, Boolean>): Boolean =
    !(niuQuickSetupAccountWifiNavigation(flags) && choice == NiuQuickSetupChoice.BLE_IMAGE)

internal data class NiuQuickSetupRecommendation(
    val choice: NiuQuickSetupChoice?,
    val wifiFallbackHint: Boolean = false,
)

/**
 * A reliable current-vehicle match wins. Otherwise explicit account wifi_navigation=true
 * only hints at Dashboard Wi-Fi; the caller never auto-selects it. Local Bluetooth hints
 * are used only when passed for this vehicle and are never allowed with wifi_navigation=true.
 */
internal fun niuQuickSetupRecommendation(
    accountWifiNavigation: Boolean,
    reliableChoice: NiuQuickSetupChoice?,
    localCapability: NiuBleLocalCapability? = null,
): NiuQuickSetupRecommendation {
    val reliable = reliableChoice?.takeIf {
        !(accountWifiNavigation && it == NiuQuickSetupChoice.BLE_IMAGE)
    }
    if (reliable != null) return NiuQuickSetupRecommendation(reliable)
    if (accountWifiNavigation) {
        return NiuQuickSetupRecommendation(
            NiuQuickSetupChoice.INSTRUMENT_WIFI,
            wifiFallbackHint = true,
        )
    }
    if (localCapability == NiuBleLocalCapability.BLE_IMAGE ||
        localCapability == NiuBleLocalCapability.BLE_DIRECTION
    ) {
        return NiuQuickSetupRecommendation(NiuQuickSetupChoice.BLE_IMAGE)
    }
    return NiuQuickSetupRecommendation(null)
}

internal enum class NiuQuickSetupConfirmAction {
    NEEDS_VEHICLE,
    LOCKED,
    APPLY_LINK,
    CHOOSE_MODE,
}

internal enum class NiuQuickSetupConfigKind { WIFI, BLUETOOTH }

internal enum class NiuQuickSetupInvalidReason(val message: String) {
    VEHICLE_UNKNOWN("车辆身份无效"),
    CONFIG_MISSING("关联配置已失效或不存在"),
    CONFIG_CONFLICT("关联配置与当前车辆不一致"),
    DEVICE_MISMATCH("关联设备与当前车辆不一致"),
    PROTOCOL_MISSING("蓝牙协议尚未实测识别"),
    MULTIPLE("存在多个不一致的关联配置"),
}

internal enum class NiuQuickSetupGuard {
    OK,
    VEHICLE_CHANGED,
    LOCKED,
    DEVICE_MISMATCH,
    PROTOCOL_MISSING,
}

internal fun niuQuickSetupGuardMessage(guard: NiuQuickSetupGuard): String? = when (guard) {
    NiuQuickSetupGuard.OK -> null
    NiuQuickSetupGuard.VEHICLE_CHANGED -> "当前车辆已变化，未保存；请重新确认车辆。"
    NiuQuickSetupGuard.LOCKED -> "当前正在投屏或连接，停止后才能保存。"
    NiuQuickSetupGuard.DEVICE_MISMATCH -> "蓝牙设备与当前车辆不一致，未保存；请回到第 3 步重新确认。"
    NiuQuickSetupGuard.PROTOCOL_MISSING -> "蓝牙协议需要重新实测确认，未保存；请回到第 3 步连接本车仪表。"
}

/** Instrument Wi-Fi and compatible Wi-Fi are both DASHBOARD_WIFI, separated only by dashboardApRequested. */
internal fun niuQuickSetupConnectionMode(choice: NiuQuickSetupChoice): NiuConnectionMode? = when (choice) {
    NiuQuickSetupChoice.COMPATIBLE_WIFI -> NiuConnectionMode.DASHBOARD_WIFI
    NiuQuickSetupChoice.PHONE_HOTSPOT -> NiuConnectionMode.PHONE_HOTSPOT
    NiuQuickSetupChoice.INSTRUMENT_WIFI -> NiuConnectionMode.DASHBOARD_WIFI
    NiuQuickSetupChoice.WIFI_DIRECT_P2P -> NiuConnectionMode.WIFI_DIRECT_P2P
    NiuQuickSetupChoice.BLE_IMAGE -> null
}

internal val niuQuickSetupWifiModels: List<InstrumentModel> =
    InstrumentModel.entries.filter { it.usesNiu && it != InstrumentModel.NIU_BLE && it.profile != null }

internal fun niuQuickSetupWifiModeMatches(choice: NiuQuickSetupChoice, settings: NiuSettings): Boolean =
    when (choice) {
        NiuQuickSetupChoice.COMPATIBLE_WIFI ->
            settings.connectionMode == NiuConnectionMode.DASHBOARD_WIFI && settings.dashboardCompatibility
        NiuQuickSetupChoice.PHONE_HOTSPOT ->
            settings.connectionMode == NiuConnectionMode.PHONE_HOTSPOT && !settings.dashboardCompatibility
        NiuQuickSetupChoice.INSTRUMENT_WIFI ->
            settings.connectionMode == NiuConnectionMode.DASHBOARD_WIFI && !settings.dashboardCompatibility
        NiuQuickSetupChoice.WIFI_DIRECT_P2P ->
            settings.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P && !settings.dashboardCompatibility
        NiuQuickSetupChoice.BLE_IMAGE -> false
    }

/** Confirmation is an explicit user action; entering the page or resuming never applies a link by itself. */
internal fun niuQuickSetupConfirmAction(
    editable: Boolean,
    vehicleDigest: String?,
    hasUniqueMatch: Boolean,
): NiuQuickSetupConfirmAction = when {
    !niuConfirmedVehicleDigestValid(vehicleDigest) -> NiuQuickSetupConfirmAction.NEEDS_VEHICLE
    !editable -> NiuQuickSetupConfirmAction.LOCKED
    hasUniqueMatch -> NiuQuickSetupConfirmAction.APPLY_LINK
    else -> NiuQuickSetupConfirmAction.CHOOSE_MODE
}

internal fun niuQuickSetupPresetName(model: InstrumentModel): String =
    NiuLoc.template("一键配置 · {1}", NiuLoc.tr(model.title))

internal fun niuQuickSetupWifiSettings(
    model: InstrumentModel,
    base: NiuSettings,
    choice: NiuQuickSetupChoice,
): NiuSettings {
    require(model.usesNiu && model != InstrumentModel.NIU_BLE) { "需要小牛 Wi-Fi 车型" }
    require(choice.isWifi) { "需要 Wi-Fi 配置方式" }
    val mode = niuQuickSetupConnectionMode(choice)!!
    return NiuProjectionRecommendation.settingsFor(model, base, mode)
        .copy(
            connectionMode = mode,
            dashboardApRequested = choice == NiuQuickSetupChoice.COMPATIBLE_WIFI,
            preset = NiuPresetKind.CUSTOM,
        )
        .sanitizedFor(model, preserveAdvanced = true)
        .copy(preset = NiuPresetKind.CUSTOM)
}

internal fun niuQuickSetupWifiModeNote(choice: NiuQuickSetupChoice): String = when (choice) {
    NiuQuickSetupChoice.COMPATIBLE_WIFI -> "已保存为兼容 Wi-Fi（蓝牙唤醒）；沿用现有兼容连接流程。"
    NiuQuickSetupChoice.PHONE_HOTSPOT -> "Android 已保存为手机热点；实际连接由现有系统确认。"
    NiuQuickSetupChoice.INSTRUMENT_WIFI -> "已保存为普通仪表 Wi-Fi；无需先连接蓝牙。"
    NiuQuickSetupChoice.WIFI_DIRECT_P2P -> "已保存为 Wi-Fi Direct（P2P）；沿用现有直连扫描与系统确认。"
    NiuQuickSetupChoice.BLE_IMAGE -> "蓝牙图片投屏：自动策略（沿用现有兼容参数，保留真实协商）；半屏不是必要条件。"
}

internal fun niuQuickSetupWifiStrategySummary(choice: NiuQuickSetupChoice): String = when (choice) {
    NiuQuickSetupChoice.COMPATIBLE_WIFI -> "兼容 Wi-Fi（蓝牙唤醒）· 沿用现有兼容流程与默认参数"
    NiuQuickSetupChoice.PHONE_HOTSPOT -> "手机热点 · 沿用现有配网流程与默认参数"
    NiuQuickSetupChoice.INSTRUMENT_WIFI -> "普通仪表 Wi-Fi · 沿用该车型默认参数，无蓝牙前置"
    NiuQuickSetupChoice.WIFI_DIRECT_P2P -> "Wi-Fi Direct（P2P）· 沿用现有直连扫描与默认参数"
    NiuQuickSetupChoice.BLE_IMAGE -> "蓝牙图片投屏 · 自动（沿用现有兼容参数，保留真实协商）"
}

internal fun niuQuickSetupNewWifiCustom(
    existing: List<NiuCustomPreset>,
    model: InstrumentModel,
    settings: NiuSettings,
): NiuCustomPreset? {
    if (!model.usesNiu || model == InstrumentModel.NIU_BLE || model.profile == null) return null
    if (settings.validationMessage(model) != null) return null
    val name = niuUniqueCustomPresetName(niuQuickSetupPresetName(model), existing) ?: return null
    val safe = settings.copy(preset = NiuPresetKind.CUSTOM)
        .sanitizedFor(model, preserveAdvanced = true)
        .copy(preset = NiuPresetKind.CUSTOM)
    return NiuCustomPreset(NiuCustomPresetStore.newId(), name, model, safe)
}

/** Bluetooth version comes only from an observed live GATT result; the strategy is always AUTO. */
internal fun niuQuickSetupBleConfig(
    existing: NiuBleCustomPreset?,
    photoModel: NiuPhotoModel,
    protocol: Int?,
): NiuBleCustomPreset? {
    if (protocol == null || protocol !in setOf(20, 21)) return null
    val base = existing?.takeIf { it.baseModel == photoModel } ?: NiuBleCustomPreset(photoModel, protocol)
    return base.copy(version = protocol)
        .withMode(protocol, NiuBleTransferMode.AUTO)
        .sanitized()
}

internal fun niuQuickSetupTransferConfig(
    existing: NiuBleTransferConfig,
    protocol: Int?,
): NiuBleTransferConfig? {
    if (protocol == null || protocol !in setOf(20, 21)) return null
    return existing.copy(mode = NiuBleTransferMode.AUTO, confirmedStrategy = null)
        .sanitized(protocol)
}

internal data class NiuQuickSetupLink(
    val vehicleDigest: String,
    val kind: NiuQuickSetupConfigKind,
    val wifiCustomId: String? = null,
    val wifiModel: InstrumentModel? = null,
    val wifiChoice: NiuQuickSetupChoice? = null,
    val blePhotoModel: NiuPhotoModel? = null,
    val bleDeviceDigest: String? = null,
    val bleProtocol: Int? = null,
) {
    fun normalized(): NiuQuickSetupLink? {
        if (!niuConfirmedVehicleDigestValid(vehicleDigest)) return null
        return when (kind) {
            NiuQuickSetupConfigKind.WIFI -> {
                val id = wifiCustomId?.takeIf { runCatching { UUID.fromString(it) }.isSuccess } ?: return null
                val model = wifiModel?.takeIf { it.usesNiu && it != InstrumentModel.NIU_BLE } ?: return null
                val choice = wifiChoice?.takeIf { it.isWifi } ?: return null
                if (blePhotoModel != null || bleDeviceDigest != null || bleProtocol != null) return null
                copy(wifiCustomId = id, wifiModel = model, wifiChoice = choice)
            }
            NiuQuickSetupConfigKind.BLUETOOTH -> {
                val photo = blePhotoModel ?: return null
                val device = bleDeviceDigest ?: return null
                val protocol = bleProtocol ?: return null
                if (device != vehicleDigest || protocol !in setOf(20, 21)) return null
                if (wifiCustomId != null || wifiModel != null || wifiChoice != null) return null
                copy(blePhotoModel = photo, bleDeviceDigest = device, bleProtocol = protocol)
            }
        }
    }
}

internal sealed interface NiuQuickSetupMatch {
    data object None : NiuQuickSetupMatch
    data class Matched(val link: NiuQuickSetupLink, val derived: Boolean = false) : NiuQuickSetupMatch
    data class Invalid(val reason: NiuQuickSetupInvalidReason) : NiuQuickSetupMatch
}

internal object NiuQuickSetupLinkStore {
    internal const val PREFERENCES = "niu_quick_setup_v1"
    private const val PREFIX = "link."

    fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    internal fun key(digest: String): String = PREFIX + digest

    internal fun encode(link: NiuQuickSetupLink): String {
        val safe = link.normalized() ?: error("无效的一键配置关联")
        return JSONObject().apply {
            put("v", 1)
            put("vehicle", safe.vehicleDigest)
            put("kind", safe.kind.name)
            when (safe.kind) {
                NiuQuickSetupConfigKind.WIFI -> {
                    put("wifiCustomId", safe.wifiCustomId)
                    put("wifiModel", safe.wifiModel?.name)
                    put("wifiChoice", safe.wifiChoice?.name)
                }
                NiuQuickSetupConfigKind.BLUETOOTH -> {
                    put("blePhotoModel", safe.blePhotoModel?.name)
                    put("bleDeviceDigest", safe.bleDeviceDigest)
                    put("bleProtocol", safe.bleProtocol)
                }
            }
        }.toString()
    }

    internal fun decode(raw: String?): NiuQuickSetupLink? {
        if (raw.isNullOrBlank()) return null
        val json = runCatching { JSONObject(raw) }.getOrNull() ?: return null
        if (json.optInt("v", 0) != 1) return null
        val kind = NiuQuickSetupConfigKind.entries.firstOrNull { it.name == json.optString("kind") }
            ?: return null
        fun optionalString(key: String): String? =
            if (json.has(key) && !json.isNull(key)) json.optString(key).takeIf { it.isNotBlank() } else null
        val link = NiuQuickSetupLink(
            vehicleDigest = json.optString("vehicle", ""),
            kind = kind,
            wifiCustomId = optionalString("wifiCustomId"),
            wifiModel = optionalString("wifiModel")?.let { value ->
                InstrumentModel.entries.firstOrNull { it.name == value }
            },
            wifiChoice = optionalString("wifiChoice")?.let { value ->
                NiuQuickSetupChoice.entries.firstOrNull { it.name == value }
            },
            blePhotoModel = optionalString("blePhotoModel")?.let { value ->
                NiuPhotoModel.entries.firstOrNull { it.name == value }
            },
            bleDeviceDigest = optionalString("bleDeviceDigest"),
            bleProtocol = if (json.has("bleProtocol") && !json.isNull("bleProtocol")) json.optInt("bleProtocol", 0) else null,
        )
        return link.normalized()
    }

    internal fun load(prefs: SharedPreferences, vehicleDigest: String?): NiuQuickSetupLink? {
        if (!niuConfirmedVehicleDigestValid(vehicleDigest)) return null
        val raw = runCatching { prefs.getString(key(vehicleDigest!!), null) }.getOrNull()
        return decode(raw)?.takeIf { it.vehicleDigest == vehicleDigest }
    }

    fun load(context: Context, vehicleDigest: String?): NiuQuickSetupLink? = load(prefs(context), vehicleDigest)

    internal fun save(prefs: SharedPreferences, link: NiuQuickSetupLink): Boolean {
        val safe = link.normalized() ?: return false
        return runCatching {
            prefs.edit().putString(key(safe.vehicleDigest), encode(safe)).apply()
            true
        }.getOrDefault(false)
    }

    fun save(context: Context, link: NiuQuickSetupLink): Boolean = save(prefs(context), link)

    internal fun remove(prefs: SharedPreferences, vehicleDigest: String?) {
        if (!niuConfirmedVehicleDigestValid(vehicleDigest)) return
        prefs.edit().remove(key(vehicleDigest!!)).apply()
    }
}

private fun niuQuickSetupBleLinkFailure(
    link: NiuQuickSetupLink,
    bleCustoms: Map<NiuPhotoModel, NiuBleCustomPreset>,
    blePresets: List<NiuBlePreset>,
    lastProtocol: (String) -> Int?,
    associatedModel: (String) -> NiuPhotoModel?,
): NiuQuickSetupInvalidReason? {
    val device = link.bleDeviceDigest ?: return NiuQuickSetupInvalidReason.DEVICE_MISMATCH
    if (device != link.vehicleDigest) return NiuQuickSetupInvalidReason.DEVICE_MISMATCH
    if (blePresets.none { it.digest == device }) return NiuQuickSetupInvalidReason.DEVICE_MISMATCH
    val photo = link.blePhotoModel ?: return NiuQuickSetupInvalidReason.CONFIG_MISSING
    val custom = bleCustoms[photo] ?: return NiuQuickSetupInvalidReason.CONFIG_MISSING
    val protocol = link.bleProtocol ?: return NiuQuickSetupInvalidReason.PROTOCOL_MISSING
    if (protocol !in setOf(20, 21)) return NiuQuickSetupInvalidReason.PROTOCOL_MISSING
    val observed = lastProtocol(device) ?: return NiuQuickSetupInvalidReason.PROTOCOL_MISSING
    if (observed != protocol || custom.version != protocol) {
        return NiuQuickSetupInvalidReason.PROTOCOL_MISSING
    }
    val associated = associatedModel(device)
    if (associated != photo) return NiuQuickSetupInvalidReason.CONFIG_CONFLICT
    return null
}

internal fun niuQuickSetupResolveMatch(
    vehicleDigest: String?,
    storedLink: NiuQuickSetupLink?,
    derivedBleLink: NiuQuickSetupLink?,
    wifiCustoms: List<NiuCustomPreset>,
    bleCustoms: Map<NiuPhotoModel, NiuBleCustomPreset>,
    blePresets: List<NiuBlePreset>,
    lastProtocol: (String) -> Int?,
    associatedModel: (String) -> NiuPhotoModel?,
): NiuQuickSetupMatch {
    if (!niuConfirmedVehicleDigestValid(vehicleDigest)) {
        return if (storedLink != null) NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.VEHICLE_UNKNOWN)
        else NiuQuickSetupMatch.None
    }
    val derived = derivedBleLink?.normalized()
    val derivedFailure = derived?.let {
        niuQuickSetupBleLinkFailure(it, bleCustoms, blePresets, lastProtocol, associatedModel)
    }
    if (storedLink != null && storedLink.vehicleDigest != vehicleDigest) {
        return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
    }
    val stored = storedLink
    if (stored != null) {
        val safe = stored.normalized()
            ?: return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
        if (safe.kind != stored.kind || safe.wifiCustomId != stored.wifiCustomId ||
            safe.wifiModel != stored.wifiModel || safe.wifiChoice != stored.wifiChoice ||
            safe.blePhotoModel != stored.blePhotoModel || safe.bleDeviceDigest != stored.bleDeviceDigest ||
            safe.bleProtocol != stored.bleProtocol
        ) return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
        if (safe.vehicleDigest != vehicleDigest) {
            return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
        }
        return when (safe.kind) {
            NiuQuickSetupConfigKind.WIFI -> {
                val item = wifiCustoms.firstOrNull { it.id == safe.wifiCustomId }
                    ?: return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_MISSING)
                if (item.model != safe.wifiModel || !item.model.usesNiu) {
                    return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
                }
                val choice = safe.wifiChoice
                    ?: return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
                if (!niuQuickSetupWifiModeMatches(choice, item.settings)) {
                    return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT)
                }
                if (derived != null && derivedFailure == null) {
                    return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.MULTIPLE)
                }
                NiuQuickSetupMatch.Matched(safe)
            }
            NiuQuickSetupConfigKind.BLUETOOTH -> {
                niuQuickSetupBleLinkFailure(safe, bleCustoms, blePresets, lastProtocol, associatedModel)
                    ?.let { return NiuQuickSetupMatch.Invalid(it) }
                if (derived != null) {
                    if (derivedFailure != null) return NiuQuickSetupMatch.Invalid(derivedFailure)
                    if (derived != safe) return NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.MULTIPLE)
                }
                NiuQuickSetupMatch.Matched(safe)
            }
        }
    }
    val derivedOnly = derived ?: return NiuQuickSetupMatch.None
    derivedFailure?.let { return NiuQuickSetupMatch.Invalid(it) }
    return NiuQuickSetupMatch.Matched(derivedOnly, derived = true)
}

internal fun niuQuickSetupSaveGuard(
    expectedVehicleDigest: String?,
    currentVehicleDigest: String?,
    editable: Boolean,
    expectedDeviceDigest: String? = null,
    selectedDeviceDigest: String? = null,
    allowUnselectedDevice: Boolean = true,
    expectedProtocol: Int? = null,
    observedProtocol: Int? = null,
): NiuQuickSetupGuard {
    if (!niuConfirmedVehicleDigestValid(expectedVehicleDigest) ||
        currentVehicleDigest != expectedVehicleDigest
    ) return NiuQuickSetupGuard.VEHICLE_CHANGED
    if (!editable) return NiuQuickSetupGuard.LOCKED
    if (expectedDeviceDigest != null) {
        if (expectedDeviceDigest != expectedVehicleDigest) return NiuQuickSetupGuard.DEVICE_MISMATCH
        if (selectedDeviceDigest != null && selectedDeviceDigest != expectedVehicleDigest) {
            return NiuQuickSetupGuard.DEVICE_MISMATCH
        }
        if (!allowUnselectedDevice && selectedDeviceDigest != expectedDeviceDigest) {
            return NiuQuickSetupGuard.DEVICE_MISMATCH
        }
    }
    if (expectedProtocol != null) {
        if (expectedProtocol !in setOf(20, 21) || observedProtocol != expectedProtocol) {
            return NiuQuickSetupGuard.PROTOCOL_MISSING
        }
    }
    return NiuQuickSetupGuard.OK
}

internal val NiuQuickSetupWand: ImageVector = ImageVector.Builder(
    name = "NiuQuickSetupWand",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    path(
        fill = null,
        stroke = SolidColor(Color.White),
        strokeLineWidth = 1.8f,
        strokeLineCap = StrokeCap.Round,
        strokeLineJoin = StrokeJoin.Round,
        pathBuilder = {
            moveTo(4f, 20f)
            lineTo(14.5f, 9.5f)
            moveTo(12.5f, 7.5f)
            lineTo(16.5f, 11.5f)
            moveTo(18f, 3f)
            lineTo(18f, 7f)
            moveTo(16f, 5f)
            lineTo(20f, 5f)
            moveTo(6f, 4f)
            lineTo(6f, 7f)
            moveTo(4.5f, 5.5f)
            lineTo(7.5f, 5.5f)
            moveTo(20f, 14f)
            lineTo(20f, 17f)
            moveTo(18.5f, 15.5f)
            lineTo(21.5f, 15.5f)
            moveTo(5f, 15f)
            lineTo(5f, 17f)
            moveTo(4f, 16f)
            lineTo(6f, 16f)
        },
    )
}.build()

internal val NiuQuickSetupCompatWifiIcon: ImageVector = ImageVector.Builder(
    name = "NiuQuickSetupCompatWifi",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    path(
        fill = null,
        stroke = SolidColor(Color.White),
        strokeLineWidth = 1.8f,
        strokeLineCap = StrokeCap.Round,
        strokeLineJoin = StrokeJoin.Round,
        pathBuilder = {
            moveTo(3.5f, 10f); curveTo(6.8f, 7f, 11.5f, 6.2f, 15.2f, 7.2f)
            moveTo(6f, 13.5f); curveTo(8f, 11.5f, 10.8f, 10.7f, 13.3f, 11.1f)
            moveTo(9f, 17f); curveTo(10f, 16.1f, 11f, 15.7f, 12.2f, 15.6f)
            moveTo(9.3f, 20f); lineTo(9.5f, 20f)
            moveTo(18.5f, 3f); lineTo(15.2f, 9.2f); lineTo(18.5f, 9.2f); lineTo(16.8f, 14.5f)
        },
    )
}.build()

internal val NiuQuickSetupBluetoothIcon: ImageVector = ImageVector.Builder(
    name = "NiuQuickSetupBluetooth",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    path(
        fill = null,
        stroke = SolidColor(Color.White),
        strokeLineWidth = 1.8f,
        strokeLineCap = StrokeCap.Round,
        strokeLineJoin = StrokeJoin.Round,
        pathBuilder = {
            moveTo(7f, 7f); lineTo(17f, 17f); lineTo(12f, 21f); lineTo(12f, 3f)
            lineTo(17f, 7f); lineTo(7f, 17f)
        },
    )
}.build()

internal val NiuQuickSetupDirectIcon: ImageVector = ImageVector.Builder(
    name = "NiuQuickSetupDirect",
    defaultWidth = 24.dp,
    defaultHeight = 24.dp,
    viewportWidth = 24f,
    viewportHeight = 24f,
).apply {
    path(
        fill = null,
        stroke = SolidColor(Color.White),
        strokeLineWidth = 1.8f,
        strokeLineCap = StrokeCap.Round,
        strokeLineJoin = StrokeJoin.Round,
        pathBuilder = {
            moveTo(3f, 6f); lineTo(9f, 6f); lineTo(9f, 12f); lineTo(3f, 12f); close()
            moveTo(15f, 12f); lineTo(21f, 12f); lineTo(21f, 18f); lineTo(15f, 18f); close()
            moveTo(9f, 9f); lineTo(15f, 15f)
            moveTo(12.5f, 15f); lineTo(15f, 15f); lineTo(15f, 12.5f)
        },
    )
}.build()

@Composable
private fun QuickSetupProgress(
    current: Int,
    completed: Boolean,
    onStepClick: (Int) -> Unit,
) {
    val titles = listOf("账号与车辆", "确认方式", "连接仪表", "保存")
    val currentIndex = current.coerceIn(1, titles.size)
    val colors = MaterialTheme.colorScheme
    val passedLineColor = colors.primary.copy(alpha = 0.35f)
    val pendingLineColor = colors.onSurfaceVariant.copy(alpha = 0.25f)
    Row(Modifier.fillMaxWidth()) {
        titles.forEachIndexed { offset, title ->
            val index = offset + 1
            val done = completed || currentIndex > index
            val active = !completed && currentIndex == index
            val clickable = !completed && index < currentIndex
            val nodeColor = when {
                done -> colors.primaryContainer
                active -> colors.primary
                else -> colors.surfaceVariant
            }
            val nodeContentColor = when {
                done -> colors.primary
                active -> colors.onPrimary
                else -> colors.onSurfaceVariant
            }
            val labelColor = if (active) colors.primary else colors.onSurfaceVariant
            Surface(
                onClick = { onStepClick(index) },
                enabled = clickable,
                color = Color.Transparent,
                modifier = Modifier.weight(1f),
            ) {
                Column(
                    Modifier.fillMaxWidth().padding(vertical = 8.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    Box(
                        Modifier.fillMaxWidth().height(24.dp).drawBehind {
                            val centerX = size.width / 2f
                            val centerY = size.height / 2f
                            val stroke = 1.5.dp.toPx()
                            val edge = 12.dp.toPx() + 4.dp.toPx() + stroke / 2f
                            if (offset > 0) {
                                val passed = completed || currentIndex > offset
                                drawLine(
                                    color = if (passed) passedLineColor else pendingLineColor,
                                    start = Offset(0f, centerY),
                                    end = Offset((centerX - edge).coerceAtLeast(0f), centerY),
                                    strokeWidth = stroke,
                                    cap = StrokeCap.Round,
                                )
                            }
                            if (offset < titles.lastIndex) {
                                val passed = completed || currentIndex > offset + 1
                                drawLine(
                                    color = if (passed) passedLineColor else pendingLineColor,
                                    start = Offset((centerX + edge).coerceAtMost(size.width), centerY),
                                    end = Offset(size.width, centerY),
                                    strokeWidth = stroke,
                                    cap = StrokeCap.Round,
                                )
                            }
                        },
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            Modifier.size(24.dp)
                                .background(nodeColor, CircleShape)
                                .clearAndSetSemantics {},
                            contentAlignment = Alignment.Center,
                        ) {
                            if (done) {
                                Icon(
                                    Icons.Outlined.Check,
                                    contentDescription = null,
                                    tint = nodeContentColor,
                                    modifier = Modifier.size(15.dp),
                                )
                            } else {
                                Text(
                                    index.toString(),
                                    style = MaterialTheme.typography.labelMedium,
                                    fontWeight = FontWeight.SemiBold,
                                    color = nodeContentColor,
                                    maxLines = 1,
                                )
                            }
                        }
                    }
                    Text(
                        title,
                        style = MaterialTheme.typography.labelSmall,
                        color = labelColor,
                        textAlign = TextAlign.Center,
                        maxLines = 2,
                        fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                    )
                }
            }
        }
    }
}

@Composable
private fun QuickChoiceRow(
    icon: ImageVector,
    accent: Color,
    title: String,
    clue: String,
    selected: Boolean,
    enabled: Boolean,
    recommended: Boolean = false,
    onClick: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(18.dp),
        color = if (selected) colors.primaryContainer.copy(alpha = 0.55f) else colors.surface,
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(
                Modifier.size(34.dp).background(
                    if (enabled) accent else colors.surfaceVariant,
                    RoundedCornerShape(9.dp),
                ),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    icon,
                    contentDescription = null,
                    tint = if (enabled) Color.White else colors.onSurfaceVariant,
                    modifier = Modifier.size(20.dp),
                )
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        title,
                        style = MaterialTheme.typography.bodyLarge,
                        fontWeight = FontWeight.SemiBold,
                        color = if (enabled) colors.onSurface else colors.onSurfaceVariant,
                    )
                    if (recommended) {
                        Surface(
                            color = colors.primaryContainer,
                            shape = RoundedCornerShape(6.dp),
                        ) {
                            Text(
                                "推荐",
                                Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                                style = MaterialTheme.typography.labelSmall,
                                color = colors.onPrimaryContainer,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }
                }
                Text(clue, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
            if (selected) {
                Icon(
                    Icons.Outlined.Check,
                    contentDescription = "已选",
                    tint = colors.primary,
                    modifier = Modifier.size(22.dp),
                )
            } else {
                Box(Modifier.size(22.dp).border(1.5.dp, colors.outline, CircleShape))
            }
        }
    }
}

@Composable
private fun QuickSummaryRow(
    label: String,
    value: String,
    rawValue: Boolean = false,
    note: String? = null,
) {
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Text(
            label,
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (rawValue) {
            RawText(value, style = MaterialTheme.typography.bodyLarge)
        } else {
            Text(value, style = MaterialTheme.typography.bodyLarge)
        }
        if (note != null) {
            Text(
                note,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

/**
 * Four-step one-tap configuration. It never performs protocol writes itself: live Bluetooth
 * connection and network setup are delegated to the existing pages/overlays, and this screen
 * only saves/applies presets after re-validating vehicle identity, device and running state.
 */
@Composable
internal fun NiuQuickSetupScreen(
    service: ProjectionService,
    state: ProjectionState,
    step: Int,
    session: Int,
    onStepChange: (Int) -> Unit,
    refreshToken: Int,
    onOpenAccount: () -> Unit,
    onOpenBluetoothManager: () -> Unit,
    onOpenBluetoothConnection: () -> Unit,
    onOpenWifiPreset: () -> Unit,
    onOpenPresets: () -> Unit,
    onScanDirect: () -> Unit,
    wifiPermissionDenied: Boolean = false,
    onSelectPhotoModel: (NiuPhotoModel) -> Unit,
    onBleRevisionBump: () -> Unit,
    onDone: () -> Unit,
) {
    val context = LocalContext.current.applicationContext
    val lifecycleOwner = LocalLifecycleOwner.current
    val independent by service.niuIndependentState.collectAsState()
    var resumeTick by remember { mutableStateOf(0) }
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) resumeTick++
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    var vaultReady by remember { mutableStateOf(false) }
    LaunchedEffect(context) {
        withContext(Dispatchers.IO) {
            runCatching { NiuKqiCredentialVault.install(context) }
        }
        vaultReady = true
        resumeTick++
    }

    val editable = service.canEditNiuPresets() &&
        !state.carLifeRunning && !state.outputRunning &&
        !state.connected && !state.connecting &&
        !independent.running && !independent.pending

    val quickPrefs = remember(service) { NiuQuickSetupLinkStore.prefs(service) }
    val blePrefs = remember(service) { service.getSharedPreferences("niu_ble_presets", Context.MODE_PRIVATE) }
    val photoPrefs = remember(service) { service.getSharedPreferences("niu_photo", Context.MODE_PRIVATE) }
    val customPrefs = remember(service) { service.getSharedPreferences(NIU_CUSTOM_PRESET_PREFS, Context.MODE_PRIVATE) }
    val bleCustomPrefs = remember(service) { NiuBleCustomPresetStore.prefs(service) }

    val credentials = if (vaultReady) NiuKqiCredentialVault.current() else null
    val currentDigest = niuCurrentVehicleDigest(credentials)
    val accountFlags = credentials?.projectionFeatures.orEmpty()
    val accountWifiNavigation = niuQuickSetupAccountWifiNavigation(accountFlags)
    val visibleChoices = niuQuickSetupVisibleChoices(accountFlags)
    val vehicleLabel = credentials?.vehicleLabel ?: credentials?.bleName ?: credentials?.maskedMac()
    val vehicleDisplay = vehicleLabel ?: NiuLoc.tr("未命名车辆")

    var choiceId by rememberSaveable { mutableStateOf<String?>(null) }
    var wifiModelId by rememberSaveable { mutableStateOf<String?>(null) }
    var photoModelId by rememberSaveable { mutableStateOf<String?>(null) }
    var confirmedDigest by rememberSaveable { mutableStateOf<String?>(null) }
    var protocolSnapshot by rememberSaveable { mutableStateOf<Int?>(null) }
    var completionActive by rememberSaveable { mutableStateOf(false) }
    var completedLink by remember { mutableStateOf<NiuQuickSetupLink?>(null) }
    var handledSession by rememberSaveable { mutableStateOf(session) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    var showUncertain by remember { mutableStateOf(false) }
    var modelPicker by remember { mutableStateOf<String?>(null) }
    var pendingBleReplace by remember { mutableStateOf<Triple<NiuPhotoModel, Int, Int>?>(null) }
    var directSelectionTick by remember { mutableStateOf(0) }

    fun resetDraft() {
        confirmedDigest = null
        choiceId = null
        wifiModelId = null
        photoModelId = null
        protocolSnapshot = null
        completionActive = false
        completedLink = null
        error = null
        notice = null
    }

    LaunchedEffect(session) {
        if (handledSession != session) {
            handledSession = session
            resetDraft()
            if (step != 1) onStepChange(1)
        }
    }

    val selectedChoice = choiceId?.let { id ->
        NiuQuickSetupChoice.entries.firstOrNull { it.name == id }
    }?.takeIf { it in visibleChoices }
    val selectedWifiModel = wifiModelId?.let { id -> niuQuickSetupWifiModels.firstOrNull { it.name == id } }
    val selectedPhotoModel = photoModelId?.let { id -> NiuPhotoModel.entries.firstOrNull { it.name == id } }

    LaunchedEffect(choiceId, accountWifiNavigation) {
        if (accountWifiNavigation && choiceId == NiuQuickSetupChoice.BLE_IMAGE.name) {
            choiceId = null
            photoModelId = null
            protocolSnapshot = null
        }
    }

    val storedLink = currentDigest?.let { NiuQuickSetupLinkStore.load(quickPrefs, it) }
    val wifiCustoms = NiuCustomPresetStore.load(customPrefs)
    val bleCustoms = NiuBleCustomPresetStore.load(bleCustomPrefs)
    val blePresets = NiuBlePresets.all(blePrefs)
    val selectedBlePreset = NiuBlePresets.selected(blePrefs)
    val selectedBleDigest = selectedBlePreset?.digest
    val derivedBleLink = currentDigest?.let { digest ->
        val associated = NiuBlePresets.associatedModel(blePrefs, digest)
        val protocol = NiuBlePresets.lastProtocol(blePrefs, digest)?.takeIf { it in setOf(20, 21) }
        if (selectedBleDigest == digest && associated != null && protocol != null &&
            bleCustoms[associated]?.version == protocol &&
            blePresets.any { it.digest == digest }
        ) {
            NiuQuickSetupLink(
                vehicleDigest = digest,
                kind = NiuQuickSetupConfigKind.BLUETOOTH,
                blePhotoModel = associated,
                bleDeviceDigest = digest,
                bleProtocol = protocol,
            )
        } else null
    }
    val lastProtocol: (String) -> Int? = { digest -> NiuBlePresets.lastProtocol(blePrefs, digest) }
    val associatedModel: (String) -> NiuPhotoModel? = { digest ->
        NiuBlePresets.associatedModel(blePrefs, digest)
    }
    val resolvedMatch = niuQuickSetupResolveMatch(
        vehicleDigest = currentDigest,
        storedLink = storedLink,
        derivedBleLink = derivedBleLink,
        wifiCustoms = wifiCustoms,
        bleCustoms = bleCustoms,
        blePresets = blePresets,
        lastProtocol = lastProtocol,
        associatedModel = associatedModel,
    )
    val completionLink = if (completionActive && currentDigest != null) {
        completedLink?.takeIf { it.vehicleDigest == currentDigest }
            ?: storedLink?.takeIf { it.vehicleDigest == currentDigest }
    } else null

    var lastDigest by remember { mutableStateOf(currentDigest) }
    LaunchedEffect(currentDigest) {
        if (lastDigest != null && lastDigest != currentDigest) {
            resetDraft()
            if (NiuQuickSetupStep.fromNumber(step) != NiuQuickSetupStep.VEHICLE) onStepChange(1)
        }
        lastDigest = currentDigest
    }
    LaunchedEffect(currentDigest, confirmedDigest) {
        if (confirmedDigest != null && confirmedDigest != currentDigest) {
            resetDraft()
            if (NiuQuickSetupStep.fromNumber(step) != NiuQuickSetupStep.VEHICLE) onStepChange(1)
        }
    }

    val currentStep = NiuQuickSetupStep.fromNumber(step)
    val refreshKey = refreshToken + resumeTick
    val reliableChoice = (resolvedMatch as? NiuQuickSetupMatch.Matched)?.let { match ->
        when (match.link.kind) {
            NiuQuickSetupConfigKind.WIFI -> match.link.wifiChoice
            NiuQuickSetupConfigKind.BLUETOOTH -> NiuQuickSetupChoice.BLE_IMAGE
        }
    }
    val localCapability = remember(context, currentDigest, refreshKey) {
        NiuBleLocalProfileStore.load(context)
            ?.takeIf { currentDigest != null && it.digest == currentDigest }
            ?.capability
    }
    val recommendation = niuQuickSetupRecommendation(
        accountWifiNavigation = accountWifiNavigation,
        reliableChoice = reliableChoice,
        localCapability = localCapability,
    )

    LaunchedEffect(currentStep, currentDigest, choiceId, refreshKey) {
        if (currentStep != NiuQuickSetupStep.MODE) return@LaunchedEffect
        val choice = choiceId?.let { id -> NiuQuickSetupChoice.entries.firstOrNull { it.name == id } }
        if (choice != null && niuQuickSetupChoiceAllowed(choice, accountFlags) &&
            choice.isBluetooth && photoModelId == null && currentDigest != null
        ) {
            NiuBlePresets.associatedModel(blePrefs, currentDigest)?.let { photoModelId = it.name }
        }
    }

    fun populateFromLink(link: NiuQuickSetupLink) {
        confirmedDigest = link.vehicleDigest
        when (link.kind) {
            NiuQuickSetupConfigKind.WIFI -> {
                choiceId = (link.wifiChoice ?: NiuQuickSetupChoice.PHONE_HOTSPOT).name
                wifiModelId = link.wifiModel?.name
                photoModelId = null
                protocolSnapshot = null
            }
            NiuQuickSetupConfigKind.BLUETOOTH -> {
                choiceId = NiuQuickSetupChoice.BLE_IMAGE.name
                wifiModelId = null
                photoModelId = link.blePhotoModel?.name
                protocolSnapshot = link.bleProtocol
            }
        }
    }

    fun applyLink(link: NiuQuickSetupLink): Boolean {
        if (!service.canEditNiuPresets()) return false
        val nowDigest = niuCurrentVehicleDigest(NiuKqiCredentialVault.current()) ?: return false
        if (nowDigest != link.vehicleDigest) return false
        return when (link.kind) {
            NiuQuickSetupConfigKind.WIFI -> {
                val id = link.wifiCustomId ?: return false
                val item = service.niuCustomPresets().firstOrNull { it.id == id } ?: return false
                val choice = link.wifiChoice ?: return false
                if (item.model != link.wifiModel) return false
                if (!niuQuickSetupWifiModeMatches(choice, item.settings)) return false
                service.selectNiuCustom(id)
            }
            NiuQuickSetupConfigKind.BLUETOOTH -> {
                val photo = link.blePhotoModel ?: return false
                val device = link.bleDeviceDigest ?: return false
                val protocol = link.bleProtocol ?: return false
                if (device != nowDigest) return false
                if (NiuBlePresets.lastProtocol(blePrefs, device) != protocol) return false
                val custom = NiuBleCustomPresetStore.load(bleCustomPrefs)[photo] ?: return false
                if (custom.version != protocol) return false
                val preset = NiuBlePresets.all(blePrefs).firstOrNull { it.digest == device } ?: return false
                if (NiuBlePresets.selected(blePrefs)?.digest != device) {
                    NiuBlePresets.select(blePrefs, preset)
                }
                if (NiuBlePresets.associatedModel(blePrefs, device) != photo) {
                    if (!NiuBlePresets.setAssociatedModel(blePrefs, device, photo)) return false
                }
                if (NiuBleCustomPresetStore.activeForModel(bleCustomPrefs, photo) == null) {
                    if (!NiuBleCustomPresetStore.activate(bleCustomPrefs, photo)) return false
                }
                onSelectPhotoModel(photo)
                if (service.state.value.model != InstrumentModel.NIU_BLE) {
                    service.selectModel(InstrumentModel.NIU_BLE)
                }
                if (service.state.value.model != InstrumentModel.NIU_BLE) return false
                onBleRevisionBump()
                true
            }
        }
    }

    fun confirmCurrentVehicle() {
        if (busy) return
        val digest = currentDigest
        val matched = resolvedMatch as? NiuQuickSetupMatch.Matched
        when (niuQuickSetupConfirmAction(editable, digest, matched != null)) {
            NiuQuickSetupConfirmAction.NEEDS_VEHICLE -> {
                error = "请先登录并选择当前车辆。"
                return
            }
            NiuQuickSetupConfirmAction.LOCKED -> {
                error = niuQuickSetupGuardMessage(NiuQuickSetupGuard.LOCKED)
                return
            }
            NiuQuickSetupConfirmAction.CHOOSE_MODE -> {
                confirmedDigest = digest
                error = null
                notice = null
                onStepChange(2)
            }
            NiuQuickSetupConfirmAction.APPLY_LINK -> {
                confirmedDigest = digest
                error = null
                notice = null
                busy = true
                try {
                    if (matched == null || !service.canEditNiuPresets() || !applyLink(matched.link)) {
                        error = "套用本车已有配置失败，请确认车辆、设备与连接状态后重试。"
                        return
                    }
                    val persisted = if (matched.derived) {
                        NiuQuickSetupLinkStore.save(quickPrefs, matched.link)
                    } else true
                    populateFromLink(matched.link)
                    completedLink = matched.link
                    completionActive = true
                    if (!persisted) {
                        error = "已套用本车已有配置，但关联保存失败；下次可能需要重新确认。"
                    }
                    onStepChange(4)
                } finally {
                    busy = false
                }
            }
        }
    }

    fun performSave(replaceBleVersionConfirmed: Boolean = false) {
        if (busy) return
        val choice = selectedChoice ?: run {
            error = "请先选择连接方式。"
            onStepChange(2)
            return
        }
        val expected = confirmedDigest ?: currentDigest ?: run {
            error = "请先确认当前车辆。"
            onStepChange(1)
            return
        }
        val isBle = choice.isBluetooth
        if (isBle) {
            val photo = selectedPhotoModel
            val protocol = protocolSnapshot
            val existing = photo?.let { bleCustoms[it] }
            if (!replaceBleVersionConfirmed && photo != null && protocol != null &&
                existing != null && existing.version != protocol
            ) {
                pendingBleReplace = Triple(photo, existing.version, protocol)
                return
            }
        }
        if (choice.isDirectP2p && (selectedWifiModel == null ||
                service.niuQuickP2pTarget(selectedWifiModel!!) == null)
        ) {
            error = "请先在 Wi-Fi Direct 扫描并选择仪表。"
            onStepChange(3)
            return
        }
        if (isBle && protocolSnapshot == null) {
            error = niuQuickSetupGuardMessage(NiuQuickSetupGuard.PROTOCOL_MISSING)
            onStepChange(3)
            return
        }
        val nowDigest = niuCurrentVehicleDigest(NiuKqiCredentialVault.current())
        val checksBluetooth = isBle || (choice.isWifi && choice.wifiUsesBluetooth)
        val guard = niuQuickSetupSaveGuard(
            expectedVehicleDigest = expected,
            currentVehicleDigest = nowDigest,
            editable = editable && service.canEditNiuPresets(),
            expectedDeviceDigest = if (checksBluetooth) expected else null,
            selectedDeviceDigest = if (checksBluetooth) selectedBleDigest else null,
            allowUnselectedDevice = !isBle,
            expectedProtocol = if (isBle) protocolSnapshot else null,
            observedProtocol = if (isBle) NiuBlePresets.lastProtocol(blePrefs, expected) else null,
        )
        if (guard != NiuQuickSetupGuard.OK) {
            error = niuQuickSetupGuardMessage(guard)
            when (guard) {
                NiuQuickSetupGuard.VEHICLE_CHANGED -> {
                    resetDraft()
                    onStepChange(1)
                }
                NiuQuickSetupGuard.DEVICE_MISMATCH, NiuQuickSetupGuard.PROTOCOL_MISSING -> onStepChange(3)
                else -> Unit
            }
            return
        }
        busy = true
        error = null
        notice = null
        try {
            if (isBle) {
                val photo = selectedPhotoModel ?: run {
                    error = "请选择蓝牙车型。"
                    onStepChange(2)
                    return
                }
                val protocol = protocolSnapshot ?: run {
                    error = niuQuickSetupGuardMessage(NiuQuickSetupGuard.PROTOCOL_MISSING)
                    onStepChange(3)
                    return
                }
                val device = expected
                val nextCustom = niuQuickSetupBleConfig(bleCustoms[photo], photo, protocol) ?: run {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                if (NiuBleCustomPresetStore.saveActive(bleCustomPrefs, nextCustom) == null) {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                val baseConfig = NiuBleTransferConfigStore.load(blePrefs, device, photo, protocol)
                val nextConfig = niuQuickSetupTransferConfig(baseConfig, protocol) ?: run {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                if (!NiuBleTransferConfigStore.save(blePrefs, device, photo, protocol, nextConfig)) {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                if (!NiuBlePresets.setAssociatedModel(blePrefs, device, photo)) {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                val preset = NiuBlePresets.all(blePrefs).firstOrNull { it.digest == device } ?: run {
                    error = "蓝牙设备已失效，请回到第 3 步重新选择。"
                    onStepChange(3)
                    return
                }
                if (NiuBlePresets.selected(blePrefs)?.digest != device) {
                    NiuBlePresets.select(blePrefs, preset)
                }
                if (!service.canEditNiuPresets()) {
                    error = niuQuickSetupGuardMessage(NiuQuickSetupGuard.LOCKED)
                    return
                }
                onSelectPhotoModel(photo)
                if (service.state.value.model != InstrumentModel.NIU_BLE) {
                    service.selectModel(InstrumentModel.NIU_BLE)
                }
                if (service.state.value.model != InstrumentModel.NIU_BLE) {
                    error = "无法切换到小牛蓝牙投屏，请先停止投屏并重试。"
                    return
                }
                val link = NiuQuickSetupLink(
                    vehicleDigest = expected,
                    kind = NiuQuickSetupConfigKind.BLUETOOTH,
                    blePhotoModel = photo,
                    bleDeviceDigest = device,
                    bleProtocol = protocol,
                ).normalized() ?: run {
                    error = "无法保存蓝牙配置，请重试。"
                    return
                }
                if (!NiuQuickSetupLinkStore.save(quickPrefs, link)) {
                    error = "无法保存本机关联，请重试。"
                    return
                }
                onBleRevisionBump()
                populateFromLink(link)
                completedLink = link
                completionActive = true
                onStepChange(4)
            } else {
                val model = selectedWifiModel ?: run {
                    error = "请选择车型与屏幕。"
                    onStepChange(2)
                    return
                }
                val settings = niuQuickSetupWifiSettings(model, service.niuBuiltinSettings(model), choice)
                val id = service.createNiuQuickWifiCustom(model, settings) ?: run {
                    error = "无法保存自定义车型，请先停止投屏并重试。"
                    return
                }
                val link = NiuQuickSetupLink(
                    vehicleDigest = expected,
                    kind = NiuQuickSetupConfigKind.WIFI,
                    wifiCustomId = id,
                    wifiModel = model,
                    wifiChoice = choice,
                ).normalized()
                if (link == null || !NiuQuickSetupLinkStore.save(quickPrefs, link)) {
                    service.deleteNiuCustom(id)
                    error = "无法保存本机关联，请重试。"
                    return
                }
                populateFromLink(link)
                completedLink = link
                completionActive = true
                onStepChange(4)
            }
        } finally {
            busy = false
        }
    }

    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        QuickSetupProgress(
            current = currentStep.number,
            completed = completionActive,
            onStepClick = { target -> if (!busy) onStepChange(target) },
        )
        if (!editable) {
            Surface(
                color = MaterialTheme.colorScheme.errorContainer,
                shape = RoundedCornerShape(18.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(
                    Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text(
                        "请先停止投屏或连接再编辑",
                        color = MaterialTheme.colorScheme.onErrorContainer,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        "停止投屏并断开连接后才能确认、连接或保存配置。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onErrorContainer,
                    )
                }
            }
        }
        error?.let { message ->
            Surface(
                color = MaterialTheme.colorScheme.errorContainer,
                shape = RoundedCornerShape(18.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    message,
                    Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                    color = MaterialTheme.colorScheme.onErrorContainer,
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }
        notice?.let { message ->
            Surface(
                color = MaterialTheme.colorScheme.secondaryContainer,
                shape = RoundedCornerShape(18.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    message,
                    Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }

        when (currentStep) {
            NiuQuickSetupStep.VEHICLE -> {
                Group("第 1 步 · 登录账号并选车") {
                    if (!vaultReady) {
                        Column(Modifier.padding(horizontal = 16.dp, vertical = 14.dp)) {
                            Text("正在读取本机车辆…")
                        }
                    } else if (credentials == null || currentDigest == null) {
                        Setting(
                            SettingsSymbols.Account, IconIndigo, "登录小牛账号",
                            subtitle = "尚未登录车辆。复用现有小牛账号页登录或换车；返回后自动刷新。",
                            enabled = editable,
                            onClick = onOpenAccount,
                        )
                    } else {
                        Setting(
                            SettingsSymbols.Account, IconBlue, "当前车辆",
                            detail = vehicleDisplay,
                            rawDetail = true,
                            subtitle = "本机已登录的车辆；不会输出原始 SN 或完整设备标识。",
                            chevron = false,
                        )
                        Rule()
                        Setting(
                            SettingsSymbols.Account, IconIndigo, "登录 / 换车",
                            subtitle = "打开小牛账号页切换车辆或更新登录，返回后刷新。",
                            enabled = editable && !busy,
                            onClick = onOpenAccount,
                        )
                        Rule()
                        Setting(
                            SettingsSymbols.ShieldCheck,
                            if (confirmedDigest == currentDigest) IconGreen else IconBlue,
                            if (confirmedDigest == currentDigest) "已确认当前车辆" else "确认当前车辆，继续",
                            subtitle = "请确认这是本次要配置的车辆。多车用户可先换车，再确认当前车辆。",
                            enabled = editable && !busy,
                            onClick = { confirmCurrentVehicle() },
                        )
                    }
                }
                if (credentials != null && currentDigest != null) {
                    when (val match = resolvedMatch) {
                        is NiuQuickSetupMatch.Invalid -> {
                            Text(
                                NiuLoc.template(
                                    "发现本车关联但不可直接复用：{1}。不会猜测套用，确认车辆后可重新选择方式。",
                                    NiuLoc.tr(match.reason.message),
                                ),
                                Modifier.padding(horizontal = 8.dp),
                                color = MaterialTheme.colorScheme.error,
                                style = MaterialTheme.typography.bodySmall,
                            )
                        }
                        is NiuQuickSetupMatch.Matched -> {
                            Text(
                                if (!editable) {
                                    "检测到本车有唯一有效关联；停止投屏后确认当前车辆才会套用。"
                                } else {
                                    "确认当前车辆后会直接套用本车唯一有效关联，不会在进入页面时自动修改。"
                                },
                                Modifier.padding(horizontal = 8.dp),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        NiuQuickSetupMatch.None -> Unit
                    }
                }
            }

            NiuQuickSetupStep.MODE -> {
                Group("第 2 步 · 投屏时，谁连接谁？") {
                    Column(
                        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        visibleChoices.forEach { choice ->
                            val icon = when (choice) {
                                NiuQuickSetupChoice.COMPATIBLE_WIFI -> NiuQuickSetupCompatWifiIcon
                                NiuQuickSetupChoice.PHONE_HOTSPOT -> SettingsSymbols.PhoneHotspot
                                NiuQuickSetupChoice.INSTRUMENT_WIFI -> SettingsSymbols.Wifi
                                NiuQuickSetupChoice.WIFI_DIRECT_P2P -> NiuQuickSetupDirectIcon
                                NiuQuickSetupChoice.BLE_IMAGE -> NiuQuickSetupBluetoothIcon
                            }
                            val accent = when (choice) {
                                NiuQuickSetupChoice.COMPATIBLE_WIFI -> IconTeal
                                NiuQuickSetupChoice.PHONE_HOTSPOT -> IconBlue
                                NiuQuickSetupChoice.INSTRUMENT_WIFI -> IconGreen
                                NiuQuickSetupChoice.WIFI_DIRECT_P2P -> IconOrange
                                NiuQuickSetupChoice.BLE_IMAGE -> IconIndigo
                            }
                            QuickChoiceRow(
                                icon, accent,
                                choice.title,
                                choice.clue,
                                selectedChoice == choice,
                                editable,
                                recommended = recommendation.choice == choice,
                            ) {
                                choiceId = choice.name
                                error = null
                            }
                        }
                        OutlinedButton(
                            onClick = { showUncertain = true },
                            modifier = Modifier.fillMaxWidth(),
                        ) { Text("还不确定") }
                    }
                }
                Text(
                    "手动选择优先；推荐仅作提示，不会自动选中。",
                    Modifier.padding(horizontal = 8.dp),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                if (recommendation.wifiFallbackHint) {
                    Text(
                        "若投屏时才搜到 NIU Link+ XXXXXX，请改选兼容 Wi-Fi。",
                        Modifier.padding(horizontal = 8.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                val choice = selectedChoice
                if (choice != null && choice.isWifi) {
                    Group("车型与屏幕") {
                        val preview = selectedWifiModel?.let { model ->
                            runCatching {
                                niuQuickSetupWifiSettings(
                                    model, service.niuBuiltinSettings(model), choice,
                                )
                            }.getOrNull()
                        }
                        Setting(
                            SettingsSymbols.Cube, IconBlue, "车型预设",
                            detail = selectedWifiModel?.let { NiuLoc.tr(it.title) } ?: "请选择",
                            subtitle = preview?.let {
                                NiuLoc.template(
                                    "将保存为{1} · 默认 {2}×{3} · {4} FPS · {5} Mbps",
                                    NiuLoc.tr(choice.title),
                                    it.width, it.height, it.fps, it.fixedMbps,
                                )
                            } ?: "请根据实际仪表屏幕选择车型，未知时不要猜测。",
                            enabled = editable,
                            onClick = { modelPicker = "wifi" },
                        )
                    }
                } else if (choice != null && choice.isBluetooth) {
                    Group("车型与屏幕") {
                        Setting(
                            SettingsSymbols.Cube, IconIndigo, "蓝牙车型",
                            detail = selectedPhotoModel?.let { NiuLoc.tr(it.title) } ?: "请选择",
                            subtitle = "协议不在这一步选择，必须由实机实测 GATT 20/21 决定。",
                            enabled = editable,
                            onClick = { modelPicker = "ble" },
                        )
                    }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        onClick = {
                            error = null
                            onStepChange(1)
                        },
                        enabled = !busy,
                        modifier = Modifier.weight(1f),
                    ) { Text("上一步") }
                    val canNext = editable && !busy && choice != null &&
                        ((choice.isWifi && selectedWifiModel != null) ||
                            (choice.isBluetooth && selectedPhotoModel != null))
                    Button(
                        onClick = {
                            error = null
                            notice = null
                            onStepChange(3)
                        },
                        enabled = canNext,
                        modifier = Modifier.weight(1f),
                    ) { Text("下一步：连接仪表") }
                }
            }

            NiuQuickSetupStep.CONNECT -> {
                val choice = selectedChoice
                if (choice == null ||
                    (choice.isWifi && selectedWifiModel == null) ||
                    (choice.isBluetooth && selectedPhotoModel == null)
                ) {
                    Group("第 3 步 · 连接仪表") {
                        Column(
                            Modifier.padding(horizontal = 16.dp, vertical = 14.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text("请先返回上一步选择连接方式和车型。")
                            OutlinedButton(
                                onClick = { error = null; onStepChange(2) },
                                enabled = !busy,
                            ) { Text("上一步") }
                        }
                    }
                } else if (choice.isBluetooth) {
                    val selectedMatchesVehicle = currentDigest != null && selectedBleDigest == currentDigest
                    val selectedConflicts = selectedBleDigest != null && currentDigest != null &&
                        selectedBleDigest != currentDigest
                    val observed = currentDigest?.let { digest ->
                        NiuBlePresets.lastProtocol(blePrefs, digest)?.takeIf { it in setOf(20, 21) }
                    }
                    Group("蓝牙设备") {
                        when {
                            selectedBlePreset == null -> Setting(
                                SettingsSymbols.Antenna, IconOrange, "尚未选择蓝牙仪表",
                                subtitle = "请打开蓝牙管理，扫描并保存当前车辆仪表，再回到这里。",
                                enabled = editable,
                                onClick = onOpenBluetoothManager,
                            )
                            selectedConflicts -> Setting(
                                SettingsSymbols.Antenna, IconRed, "蓝牙预设与当前车辆不一致",
                                subtitle = "不会自动连接或套用其他车辆设备。请在蓝牙管理中重新选择本车仪表。",
                                enabled = editable,
                                onClick = onOpenBluetoothManager,
                            )
                            else -> {
                                Setting(
                                    SettingsSymbols.Antenna, IconGreen, "已绑定蓝牙设备",
                                    detail = selectedBlePreset.name,
                                    rawDetail = true,
                                    subtitle = "与当前登录车辆精确匹配。",
                                    chevron = false,
                                )
                                Rule()
                                Setting(
                                    SettingsSymbols.Antenna, IconBlue, "打开蓝牙管理",
                                    subtitle = "扫描、保存或改选蓝牙仪表；返回后自动刷新。",
                                    enabled = editable,
                                    onClick = onOpenBluetoothManager,
                                )
                            }
                        }
                    }
                    Group("实测协议") {
                        if (observed != null && selectedMatchesVehicle && !selectedConflicts) {
                            Setting(
                                SettingsSymbols.ShieldCheck, IconGreen, "已实测 GATT 协议",
                                detail = NiuLoc.template("蓝牙 {1}", observed),
                                rawDetail = true,
                                subtitle = "来自该设备最近一次真实 GATT 服务识别；不使用账号版本推断。",
                                chevron = false,
                            )
                            Rule()
                        } else {
                            Setting(
                                SettingsSymbols.Antenna, IconOrange, "尚未识别实测协议",
                                subtitle = "请打开真实蓝牙连接页连接本车仪表完成服务识别；未识别时不能直接保存蓝牙配置。",
                                enabled = editable,
                                onClick = onOpenBluetoothConnection,
                            )
                            Rule()
                        }
                        Setting(
                            SettingsSymbols.Antenna, IconBlue, "打开真实蓝牙连接",
                            subtitle = "使用现有扫描与 GATT 识别入口，返回后自动刷新。",
                            enabled = editable,
                            onClick = onOpenBluetoothConnection,
                        )
                    }
                    Text(
                        "蓝牙图片投屏无需开启手机热点；半屏只是可能现象，不是必要条件。不会自动启动投屏。",
                        Modifier.padding(horizontal = 8.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { error = null; onStepChange(2) },
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                        ) { Text("上一步") }
                        Button(
                            onClick = {
                                protocolSnapshot = observed
                                error = null
                                notice = null
                                onStepChange(4)
                            },
                            enabled = editable && !busy && selectedMatchesVehicle &&
                                !selectedConflicts && observed != null,
                            modifier = Modifier.weight(1f),
                        ) { Text("下一步：核对并保存") }
                    }
                } else {
                    val wifiModel = selectedWifiModel!!
                    val requiresBluetooth = choice.wifiUsesBluetooth
                    val wifiBleConflicts = requiresBluetooth && selectedBleDigest != null &&
                        currentDigest != null && selectedBleDigest != currentDigest
                    val appHotspot = runCatching { service.usesNiuAppHotspot(wifiModel) }.getOrDefault(true)
                    val hotspotSource = NiuLoc.tr(
                        if (appHotspot) "手机热点来源：应用临时热点"
                        else "手机热点来源：系统热点 / 已保存热点",
                    )
                    val modeTitle = when (choice) {
                        NiuQuickSetupChoice.COMPATIBLE_WIFI -> "兼容 Wi-Fi（蓝牙唤醒）"
                        NiuQuickSetupChoice.PHONE_HOTSPOT -> "手机热点"
                        NiuQuickSetupChoice.INSTRUMENT_WIFI -> "仪表 Wi-Fi（常亮热点）"
                        NiuQuickSetupChoice.WIFI_DIRECT_P2P -> "Wi-Fi Direct（P2P 直连）"
                        else -> choice.title
                    }
                    val modeSubtitle = when (choice) {
                        NiuQuickSetupChoice.COMPATIBLE_WIFI ->
                            "使用兼容 Wi-Fi（蓝牙唤醒仪表热点）；按现有兼容入口与系统确认连接。"
                        NiuQuickSetupChoice.PHONE_HOTSPOT ->
                            "Android 使用手机热点模式，通过当前车辆蓝牙配网。"
                        NiuQuickSetupChoice.WIFI_DIRECT_P2P ->
                            "使用 Wi-Fi Direct 直连模式，通过现有直连扫描选择仪表；不要求普通 Wi-Fi 名称或蓝牙。"
                        else ->
                            "使用普通仪表 Wi-Fi（常亮热点）；无需先连接蓝牙。"
                    }
                    val modeIcon = when (choice) {
                        NiuQuickSetupChoice.COMPATIBLE_WIFI -> NiuQuickSetupCompatWifiIcon
                        NiuQuickSetupChoice.PHONE_HOTSPOT -> SettingsSymbols.PhoneHotspot
                        NiuQuickSetupChoice.WIFI_DIRECT_P2P -> NiuQuickSetupDirectIcon
                        else -> SettingsSymbols.Wifi
                    }
                    val canOpenNetwork = editable && state.model == wifiModel
                    val directTarget = remember(wifiModel, directSelectionTick, refreshKey) {
                        if (choice == NiuQuickSetupChoice.WIFI_DIRECT_P2P) {
                            service.niuQuickP2pTarget(wifiModel)
                        } else null
                    }
                    val directPeers = if (choice == NiuQuickSetupChoice.WIFI_DIRECT_P2P) {
                        state.peers.distinctBy { it.deviceAddress }.sortedBy { it.deviceName.orEmpty() }
                    } else emptyList()
                    val directReady = choice != NiuQuickSetupChoice.WIFI_DIRECT_P2P || directTarget != null
                    Group("Wi-Fi 与蓝牙配网") {
                        Setting(
                            SettingsSymbols.Router, IconBlue, "目标车型",
                            detail = NiuLoc.tr(wifiModel.title),
                            rawDetail = true,
                            subtitle = "按所选方式生成并应用自定义车型；实际网络连接仍走现有系统入口。",
                            chevron = false,
                        )
                        Rule()
                        Setting(
                            modeIcon, IconTeal, "连接模式",
                            detail = NiuLoc.tr(modeTitle),
                            rawDetail = true,
                            subtitle = modeSubtitle,
                            chevron = false,
                        )
                        if (choice == NiuQuickSetupChoice.PHONE_HOTSPOT) {
                            Rule()
                            Setting(
                                SettingsSymbols.Wifi, IconTeal, "热点来源",
                                detail = hotspotSource,
                                rawDetail = true,
                                subtitle = "开始投屏时由现有配网流程与系统确认。",
                                chevron = false,
                            )
                        }
                        if (choice == NiuQuickSetupChoice.INSTRUMENT_WIFI) {
                            Rule()
                            Setting(
                                SettingsSymbols.ShieldCheck, IconGreen, "无需先连接蓝牙",
                                subtitle = "仪表 Wi-Fi 是常亮热点，无需蓝牙唤醒或配网；不检查蓝牙预设。",
                                chevron = false,
                            )
                        }
                        Rule()
                        if (canOpenNetwork) {
                            Setting(
                                SettingsSymbols.Router, IconGreen,
                                if (choice.isDirectP2p) "打开 Wi-Fi Direct 设置" else "打开 Wi-Fi 预设",
                                subtitle = "打开现有 Wi-Fi 设置与扫描入口，返回后自动刷新。",
                                enabled = editable,
                                onClick = onOpenWifiPreset,
                            )
                        } else {
                            Setting(
                                SettingsSymbols.Router, IconGray, "Wi-Fi 预设与网络设置",
                                subtitle = "保存并应用后会自动切换到该车型；完成页可打开 Wi-Fi 预设进行对应网络设置。",
                                enabled = false,
                                chevron = false,
                            )
                        }
                    }
                    if (choice == NiuQuickSetupChoice.WIFI_DIRECT_P2P) {
                        Group("Wi-Fi Direct（P2P）") {
                            Setting(
                                NiuQuickSetupDirectIcon, IconOrange, "直连仪表",
                                detail = directTarget?.first ?: NiuLoc.tr("未选择"),
                                rawDetail = true,
                                subtitle = if (directTarget == null) {
                                    "请先扫描并选择自己的直连仪表；名称示例 DIRECT-NIU-XXXXXX。"
                                } else {
                                    "已保存本机直连仪表选择；名称示例 DIRECT-NIU-XXXXXX。"
                                },
                                chevron = false,
                            )
                            Rule()
                            Setting(
                                NiuQuickSetupDirectIcon, IconBlue, "扫描附近 Wi-Fi Direct 仪表",
                                subtitle = "扫描并选择仪表后保存；不要求普通 Wi-Fi 名称或蓝牙。",
                                enabled = editable,
                                onClick = onScanDirect,
                            )
                            if (wifiPermissionDenied) {
                                Text(
                                    "未授予附近 Wi-Fi 设备或定位权限，无法扫描 Wi-Fi Direct 设备。",
                                    Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                    color = MaterialTheme.colorScheme.error,
                                    style = MaterialTheme.typography.bodySmall,
                                )
                            }
                            if (directPeers.isEmpty()) {
                                Text(
                                    "尚未发现 Wi-Fi Direct 仪表；请确认仪表已上电并点击扫描。",
                                    Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            } else {
                                directPeers.forEach { device ->
                                    val deviceName = device.deviceName?.trim().orEmpty()
                                    val address = device.deviceAddress?.trim().orEmpty()
                                    val selected = directTarget != null &&
                                        directTarget.first == deviceName &&
                                        directTarget.second.equals(address, ignoreCase = true)
                                    Rule()
                                    Setting(
                                        if (selected) SettingsSymbols.ShieldCheck else NiuQuickSetupDirectIcon,
                                        if (selected) IconGreen else IconIndigo,
                                        deviceName.ifEmpty { NiuLoc.tr("未命名设备") },
                                        detail = address,
                                        rawLabel = true,
                                        rawDetail = true,
                                        subtitle = if (selected) "已选择本机直连仪表。"
                                        else "点按选择自己的仪表；多设备时请核对名称。",
                                    ) {
                                        if (service.selectNiuQuickP2pTarget(wifiModel, device)) {
                                            directSelectionTick++
                                            error = null
                                        } else {
                                            error = "无法保存直连仪表选择，请重试。"
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (requiresBluetooth) {
                        Group("蓝牙设备") {
                            when {
                                selectedBlePreset == null -> Setting(
                                    SettingsSymbols.Antenna, IconOrange, "未选择蓝牙预设",
                                    subtitle = "启动时将仅使用当前车辆精确匹配的蓝牙设备；不改动自动连接预设。",
                                    enabled = editable,
                                    onClick = onOpenBluetoothManager,
                                )
                                wifiBleConflicts -> Setting(
                                    SettingsSymbols.Antenna, IconRed, "蓝牙预设与当前车辆不一致",
                                    subtitle = "请先打开蓝牙管理选择本车设备并解决冲突。",
                                    enabled = editable,
                                    onClick = onOpenBluetoothManager,
                                )
                                else -> {
                                    Setting(
                                        SettingsSymbols.Antenna, IconGreen, "已绑定蓝牙设备",
                                        detail = selectedBlePreset.name,
                                        rawDetail = true,
                                        subtitle = "与当前登录车辆精确匹配。",
                                        chevron = false,
                                    )
                                    Rule()
                                    Setting(
                                        SettingsSymbols.Antenna, IconBlue, "打开蓝牙管理",
                                        subtitle = "扫描、选择或确认本车蓝牙设备；返回后自动刷新。",
                                        enabled = editable,
                                        onClick = onOpenBluetoothManager,
                                    )
                                }
                            }
                        }
                    }
                    Text(
                        when (choice) {
                            NiuQuickSetupChoice.COMPATIBLE_WIFI ->
                                "兼容 Wi-Fi 通过蓝牙唤醒仪表热点；不会自动启动投屏。"
                            NiuQuickSetupChoice.PHONE_HOTSPOT ->
                                "手机热点通过当前车辆蓝牙配网；不会自动启动投屏。"
                            NiuQuickSetupChoice.WIFI_DIRECT_P2P ->
                                "Wi-Fi Direct（P2P）通过现有直连扫描选择仪表；不要求普通 Wi-Fi 名称或蓝牙；不会自动启动投屏。"
                            else ->
                                "仪表 Wi-Fi 无需先连接蓝牙；不会自动启动投屏。"
                        },
                        Modifier.padding(horizontal = 8.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { error = null; onStepChange(2) },
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                        ) { Text("上一步") }
                        Button(
                            onClick = {
                                error = null
                                notice = null
                                onStepChange(4)
                            },
                            enabled = editable && !busy && !wifiBleConflicts &&
                                currentDigest != null && directReady,
                            modifier = Modifier.weight(1f),
                        ) { Text("下一步：核对并保存") }
                    }
                }
            }

            NiuQuickSetupStep.SAVE -> {
                val doneLink = completionLink
                if (doneLink != null) {
                    val doneChoice = when (doneLink.kind) {
                        NiuQuickSetupConfigKind.WIFI ->
                            doneLink.wifiChoice ?: NiuQuickSetupChoice.INSTRUMENT_WIFI
                        NiuQuickSetupConfigKind.BLUETOOTH -> NiuQuickSetupChoice.BLE_IMAGE
                    }
                    val doneCustom = wifiCustoms.firstOrNull { it.id == doneLink.wifiCustomId }
                    val doneBleCustom = doneLink.blePhotoModel?.let { bleCustoms[it] }
                    val donePreset = doneLink.bleDeviceDigest?.let { digest ->
                        blePresets.firstOrNull { it.digest == digest }
                    }
                    val donePhotoOptions = doneLink.blePhotoModel?.let { loadPhotoOptions(photoPrefs, it) }
                    val doneDirectTarget = doneLink.wifiModel
                        ?.takeIf { doneChoice == NiuQuickSetupChoice.WIFI_DIRECT_P2P }
                        ?.let { service.niuQuickP2pTarget(it) }
                    val doneBleDevice = doneLink.bleDeviceDigest?.let { digest ->
                        when {
                            selectedBleDigest == digest && selectedBlePreset != null -> selectedBlePreset.name
                            donePreset != null -> donePreset.name
                            else -> "未选择"
                        }
                    }
                    Group("配置完成") {
                        Setting(
                            SettingsSymbols.ShieldCheck, IconGreen, "已保存并应用",
                            subtitle = "已保存并应用，未自动启动投屏。",
                            chevron = false,
                        )
                        Rule()
                        QuickSummaryRow("车辆", vehicleDisplay, rawValue = true)
                        Rule()
                        QuickSummaryRow(
                            "方式", NiuLoc.tr(doneChoice.title), rawValue = true,
                            note = niuQuickSetupWifiModeNote(doneChoice),
                        )
                        Rule()
                        when (doneLink.kind) {
                            NiuQuickSetupConfigKind.WIFI -> {
                                val model = doneLink.wifiModel
                                val settings = doneCustom?.settings
                                QuickSummaryRow(
                                    "车型与屏幕",
                                    model?.let { NiuLoc.tr(it.title) } ?: NiuLoc.tr("未选择"),
                                    rawValue = true,
                                    note = settings?.let {
                                        "${it.width}×${it.height} · ${it.fps} FPS · ${it.fixedMbps} Mbps"
                                    },
                                )
                                Rule()
                                if (doneChoice == NiuQuickSetupChoice.WIFI_DIRECT_P2P) {
                                    QuickSummaryRow(
                                        "已绑定设备",
                                        doneDirectTarget?.first ?: NiuLoc.tr("未选择"),
                                        rawValue = true,
                                    )
                                } else if (doneChoice == NiuQuickSetupChoice.INSTRUMENT_WIFI) {
                                    QuickSummaryRow(
                                        "已绑定设备", NiuLoc.tr("无需蓝牙"), rawValue = true,
                                    )
                                } else {
                                    QuickSummaryRow(
                                        "已绑定设备",
                                        if (selectedBleDigest == currentDigest && selectedBlePreset != null) {
                                            selectedBlePreset.name
                                        } else "当前车辆精确匹配的蓝牙设备",
                                        rawValue = selectedBleDigest == currentDigest && selectedBlePreset != null,
                                    )
                                }
                                Rule()
                                QuickSummaryRow(
                                    "自动协议/策略",
                                    niuQuickSetupWifiStrategySummary(doneChoice),
                                )
                            }
                            NiuQuickSetupConfigKind.BLUETOOTH -> {
                                QuickSummaryRow(
                                    "车型与屏幕",
                                    doneLink.blePhotoModel?.let { NiuLoc.tr(it.title) } ?: NiuLoc.tr("未选择"),
                                    rawValue = true,
                                    note = donePhotoOptions?.let {
                                        "JPEG ${it[NiuPhotoField.WIDTH]}×${it[NiuPhotoField.HEIGHT]} · " +
                                            "${it[NiuPhotoField.INTERVAL]} ms"
                                    },
                                )
                                Rule()
                                QuickSummaryRow(
                                    "已绑定设备",
                                    NiuLoc.tr(doneBleDevice ?: "未选择"),
                                    rawValue = true,
                                )
                                Rule()
                                QuickSummaryRow(
                                    "自动协议/策略",
                                    doneLink.bleProtocol?.let {
                                        NiuLoc.template("蓝牙 {1} · {2}", it, NiuLoc.tr("自动"))
                                    } ?: NiuLoc.tr("未识别"),
                                    rawValue = true,
                                    note = if (doneBleCustom != null) {
                                        "蓝牙图片投屏：自动策略（沿用现有兼容参数，保留真实协商）；半屏不是必要条件。"
                                    } else null,
                                )
                            }
                        }
                        Rule()
                        QuickSummaryRow(
                            "保存位置",
                            "车型预设 → 自定义车型",
                            note = "不会覆盖其他车辆的已有配置；只在本机保存本车指纹到该配置的关联。",
                        )
                    }
                    Text(
                        "再次进入「一键配置」并确认当前车辆后，会直接复用本车配置。",
                        Modifier.padding(horizontal = 8.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (doneLink.kind == NiuQuickSetupConfigKind.WIFI) {
                            OutlinedButton(
                                onClick = onOpenWifiPreset,
                                enabled = editable && state.model == doneLink.wifiModel,
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(
                                    if (doneChoice == NiuQuickSetupChoice.WIFI_DIRECT_P2P) {
                                        "打开 Wi-Fi Direct 设置"
                                    } else "打开 Wi-Fi 预设",
                                )
                            }
                        }
                        OutlinedButton(
                            onClick = onOpenPresets,
                            enabled = editable,
                            modifier = Modifier.weight(1f),
                        ) { Text("查看车型预设") }
                    }
                    OutlinedButton(
                        onClick = {
                            completionActive = false
                            completedLink = null
                            error = null
                            notice = null
                            onStepChange(2)
                        },
                        enabled = editable && !busy,
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text("返回改选") }
                    Button(
                        onClick = onDone,
                        enabled = !busy,
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text("完成") }
                } else {
                    val choice = selectedChoice
                    val readyToReview = choice != null &&
                        ((choice.isWifi && selectedWifiModel != null) ||
                            (choice.isBluetooth && selectedPhotoModel != null &&
                                protocolSnapshot != null && currentDigest != null &&
                                selectedBleDigest == currentDigest))
                    if (!readyToReview) {
                        Group("第 4 步 · 保存") {
                            Column(
                                Modifier.padding(horizontal = 16.dp, vertical = 14.dp),
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Text("请先完成前面的车辆、方式与连接步骤。")
                                OutlinedButton(
                                    onClick = { error = null; onStepChange(1) },
                                    enabled = !busy,
                                ) { Text("上一步") }
                            }
                        }
                    } else if (choice != null) {
                        val isBle = choice.isBluetooth
                        val wifiPreview = selectedWifiModel?.let { model ->
                            runCatching {
                                niuQuickSetupWifiSettings(model, service.niuBuiltinSettings(model), choice)
                            }.getOrNull()
                        }
                        val photoOptions = selectedPhotoModel?.let { loadPhotoOptions(photoPrefs, it) }
                        val wifiNeedsBluetooth = choice.wifiUsesBluetooth
                        val wifiIsDirect = choice.isDirectP2p
                        val directTarget = remember(selectedWifiModel, directSelectionTick, refreshKey) {
                            selectedWifiModel?.takeIf { wifiIsDirect }?.let(service::niuQuickP2pTarget)
                        }
                        val deviceDisplay = when {
                            isBle -> selectedBlePreset?.takeIf { it.digest == currentDigest }?.name
                                ?: NiuLoc.tr("未选择")
                            wifiIsDirect -> directTarget?.first ?: NiuLoc.tr("未选择")
                            !wifiNeedsBluetooth -> NiuLoc.tr("无需蓝牙")
                            else -> selectedBlePreset?.takeIf { it.digest == currentDigest }?.name
                                ?: "当前车辆精确匹配的蓝牙设备"
                        }
                        Group("第 4 步 · 保存") {
                            Setting(
                                SettingsSymbols.ShieldCheck, IconBlue, "概览与保存",
                                subtitle = "保存前会再次核对车辆、设备与运行状态。",
                                chevron = false,
                            )
                            Rule()
                            QuickSummaryRow("车辆", vehicleDisplay, rawValue = true)
                            Rule()
                            QuickSummaryRow(
                                "方式", NiuLoc.tr(choice.title), rawValue = true,
                                note = niuQuickSetupWifiModeNote(choice),
                            )
                            Rule()
                            if (isBle) {
                                QuickSummaryRow(
                                    "车型与屏幕",
                                    selectedPhotoModel?.let { NiuLoc.tr(it.title) } ?: NiuLoc.tr("未选择"),
                                    rawValue = true,
                                    note = photoOptions?.let {
                                        "JPEG ${it[NiuPhotoField.WIDTH]}×${it[NiuPhotoField.HEIGHT]} · " +
                                            "${it[NiuPhotoField.INTERVAL]} ms"
                                    },
                                )
                                Rule()
                                QuickSummaryRow("已绑定设备", deviceDisplay, rawValue = true)
                                Rule()
                                QuickSummaryRow(
                                    "自动协议/策略",
                                    protocolSnapshot?.let {
                                        NiuLoc.template("蓝牙 {1} · {2}", it, NiuLoc.tr("自动"))
                                    } ?: NiuLoc.tr("未识别"),
                                    rawValue = true,
                                )
                            } else {
                                QuickSummaryRow(
                                    "车型与屏幕",
                                    selectedWifiModel?.let { NiuLoc.tr(it.title) } ?: NiuLoc.tr("未选择"),
                                    rawValue = true,
                                    note = wifiPreview?.let {
                                        "${it.width}×${it.height} · ${it.fps} FPS · ${it.fixedMbps} Mbps"
                                    },
                                )
                                Rule()
                                QuickSummaryRow(
                                    "已绑定设备", deviceDisplay,
                                    rawValue = wifiIsDirect || !wifiNeedsBluetooth ||
                                        (selectedBlePreset != null && selectedBlePreset.digest == currentDigest),
                                )
                                Rule()
                                QuickSummaryRow(
                                    "自动协议/策略",
                                    niuQuickSetupWifiStrategySummary(choice),
                                )
                            }
                            Rule()
                            QuickSummaryRow(
                                "保存位置",
                                "车型预设 → 自定义车型",
                                note = "不会覆盖其他车辆的已有配置；只在本机保存本车指纹到该配置的关联。",
                            )
                        }
                        if (busy) {
                            Text(
                                "正在保存…",
                                Modifier.padding(horizontal = 8.dp),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(
                                onClick = { error = null; onStepChange(3) },
                                enabled = !busy,
                                modifier = Modifier.weight(1f),
                            ) { Text("上一步") }
                            Button(
                                onClick = { performSave() },
                                enabled = editable && !busy,
                                modifier = Modifier.weight(1f),
                            ) { Text("保存并应用") }
                        }
                    }
                }
            }
        }
    }

    if (showUncertain) {
        AlertDialog(
            onDismissRequest = { showUncertain = false },
            title = { Text("还不确定？") },
            text = {
                Column(
                    Modifier.heightIn(max = 440.dp).verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text("看小牛 App「互联骑行」是否有 Wi-Fi 投屏。")
                    Text("看安卓「车辆 WiFi」里是否显示「默认配置 / 手机热点」。")
                    Text("车辆上电后、未投屏先看手机 Wi-Fi 列表：")
                    Text("搜到 NIU Link+ XXXXXX：平时就有选「仪表 Wi-Fi（常亮热点）」，投屏时才出现或平时搜不到选「兼容 Wi-Fi（蓝牙唤醒）」。")
                    Text("搜到 DIRECT-NIU-XXXXXX：选「Wi-Fi Direct（直连）」。")
                    if (!accountWifiNavigation) {
                        Text("App 没有 Wi-Fi 投屏、仪表只有蓝牙时选「蓝牙图片投屏」；半屏不是必要条件。")
                    }
                    Text("仍不确定时请先停车核对仪表说明或咨询官方，不要猜测协议。")
                }
            },
            confirmButton = {
                TextButton(onClick = { showUncertain = false }) { Text("知道了") }
            },
        )
    }

    pendingBleReplace?.let { (photo, selectedVersion, liveVersion) ->
        AlertDialog(
            onDismissRequest = { pendingBleReplace = null },
            title = { Text("替换已选蓝牙版本？") },
            text = {
                Text(
                    NiuLoc.template(
                        "当前已选的 {1} 为蓝牙 {2}，本车仪表实测为蓝牙 {3}。替换后会切至“蓝牙 {3} · 自动”；保持当前选项不会保存或发送。",
                        NiuLoc.tr(photo.title), selectedVersion, liveVersion,
                    ),
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    pendingBleReplace = null
                    performSave(replaceBleVersionConfirmed = true)
                }) {
                    Text(NiuLoc.template("替换为蓝牙 {1} · 自动", liveVersion))
                }
            },
            dismissButton = {
                TextButton(onClick = {
                    pendingBleReplace = null
                    error = "已保持当前选项，未保存一键配置。"
                }) { Text("保持当前选项") }
            },
        )
    }

    modelPicker?.let { kind ->
        AlertDialog(
            onDismissRequest = { modelPicker = null },
            title = { Text(if (kind == "wifi") "车型与屏幕" else "蓝牙车型") },
            text = {
                Column(
                    Modifier.heightIn(max = 440.dp).verticalScroll(rememberScrollState()),
                ) {
                    if (kind == "wifi") {
                        niuQuickSetupWifiModels.forEach { model ->
                            val preview = runCatching {
                                niuQuickSetupWifiSettings(
                                    model,
                                    service.niuBuiltinSettings(model),
                                    selectedChoice?.takeIf { it.isWifi }
                                        ?: NiuQuickSetupChoice.INSTRUMENT_WIFI,
                                )
                            }.getOrNull()
                            TextButton(
                                onClick = {
                                    wifiModelId = model.name
                                    modelPicker = null
                                    error = null
                                },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Column(Modifier.fillMaxWidth()) {
                                    RawText(NiuLoc.tr(model.title))
                                    if (preview != null) {
                                        RawText(
                                            "${preview.width}×${preview.height} · ${preview.fps} FPS",
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        )
                                    }
                                }
                            }
                        }
                    } else {
                        NiuPhotoModel.entries.forEach { model ->
                            TextButton(
                                onClick = {
                                    photoModelId = model.name
                                    modelPicker = null
                                    error = null
                                },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                RawText(
                                    NiuLoc.tr(model.title),
                                    Modifier.fillMaxWidth(),
                                    textAlign = TextAlign.Start,
                                )
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { modelPicker = null }) { Text("取消") }
            },
        )
    }
}
