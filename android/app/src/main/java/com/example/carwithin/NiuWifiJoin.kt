package com.example.carwithin

import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText

import android.Manifest
import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiConfiguration
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.net.wifi.WifiSsid
import android.os.Build
import android.os.Handler
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.Inet4Address
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal const val NIU_SSID_EXAMPLE = "NIU Link+ XXXXXX"
internal const val NIU_PHONE_HOTSPOT_TEMPORARY_NOTICE =
    "当前签名无法访问系统安全存储，热点密码仅在本次 App 运行期间保留，重新启动后需重新输入。"

internal fun niuNewNetworkSsid(mode: NiuConnectionMode, initial: String = ""): String =
    initial.ifBlank { if (mode == NiuConnectionMode.DASHBOARD_WIFI) NIU_SSID_EXAMPLE else "" }

internal fun niuSuggestedSsid(id: String, existing: String?, hidden: Boolean, connected: String? = null): String {
    if (existing != null) return existing
    if (hidden || !id.endsWith("." + NiuConnectionMode.DASHBOARD_WIFI.name)) return ""
    val name = connected?.removeSurrounding("\"")
    return name?.takeIf { it.startsWith("NIU Link+ ") && it.removePrefix("NIU Link+ ").isNotBlank() &&
        NiuJoinProfile(it, "").valid() } ?: NIU_SSID_EXAMPLE
}

internal const val NIU_GLOBAL_CURRENT_WIFI_AUTO_KEY = "auto_match_current_wifi"
internal const val NIU_GLOBAL_CURRENT_WIFI_AUTO_DEFAULT = false

/** New single global boolean, independent from the legacy per-model auto switch. */
internal object NiuGlobalCurrentWifiPrefs {
    private const val PREFS = "niu_wifi_current"

    fun autoMatchEnabled(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(NIU_GLOBAL_CURRENT_WIFI_AUTO_KEY, NIU_GLOBAL_CURRENT_WIFI_AUTO_DEFAULT)

    fun setAutoMatchEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(NIU_GLOBAL_CURRENT_WIFI_AUTO_KEY, enabled).apply()
    }
}

internal fun niuGlobalCurrentWifiModeSupported(mode: NiuConnectionMode): Boolean =
    mode == NiuConnectionMode.DASHBOARD_WIFI || mode == NiuConnectionMode.CONFIGURED_NETWORK

internal data class NiuCurrentWifiResult(
    val ok: Boolean,
    val message: String,
    val unmatchedSsid: String? = null,
)

/**
 * Global exact-SSID matcher across existing saved app presets. Never requests permission,
 * never reads system passwords and never creates or connects a network.
 */
internal fun niuGlobalCurrentWifiMatch(
    autoMatchEnabled: Boolean,
    permissionGranted: Boolean,
    currentSsid: String?,
    savedProfiles: List<NiuJoinProfile>,
): NiuJoinProfile? {
    if (!autoMatchEnabled || !permissionGranted) return null
    val ssid = currentSsid?.trim().orEmpty()
    if (ssid.isEmpty() || ssid == NIU_SSID_EXAMPLE) return null
    return savedProfiles.firstOrNull {
        it.valid() && it.name != NIU_SSID_EXAMPLE && it.name == ssid
    }
}

internal sealed interface NiuManualCurrentWifiResolution {
    data class Saved(val profile: NiuJoinProfile) : NiuManualCurrentWifiResolution
    data class NotSaved(val ssid: String) : NiuManualCurrentWifiResolution
    data object Unavailable : NiuManualCurrentWifiResolution
}

/** Manual "使用当前 Wi-Fi": select existing saved profile or return the SSID for editing only. */
internal fun niuManualCurrentWifiResolution(
    permissionGranted: Boolean,
    currentSsid: String?,
    savedProfiles: List<NiuJoinProfile>,
): NiuManualCurrentWifiResolution {
    if (!permissionGranted) return NiuManualCurrentWifiResolution.Unavailable
    val ssid = currentSsid?.trim().orEmpty()
    if (ssid.isEmpty() || ssid == NIU_SSID_EXAMPLE) return NiuManualCurrentWifiResolution.Unavailable
    val match = savedProfiles.firstOrNull {
        it.valid() && it.name != NIU_SSID_EXAMPLE && it.name == ssid
    }
    return if (match != null) NiuManualCurrentWifiResolution.Saved(match)
    else NiuManualCurrentWifiResolution.NotSaved(ssid)
}

/** Captured before async SSID lookup; compared again before applying any result. */
internal data class NiuAutoMatchSnapshot(
    val model: InstrumentModel,
    val mode: NiuConnectionMode,
    val selectedName: String?,
    val selectedFingerprint: String?,
)

internal fun niuAutoMatchSnapshot(
    model: InstrumentModel,
    mode: NiuConnectionMode,
    selected: NiuJoinProfile?,
): NiuAutoMatchSnapshot = NiuAutoMatchSnapshot(
    model = model,
    mode = mode,
    selectedName = selected?.name,
    selectedFingerprint = selected?.let(::niuProfileFingerprint),
)

internal fun niuAutoMatchResultValid(
    autoEnabled: Boolean,
    snapshot: NiuAutoMatchSnapshot,
    currentModel: InstrumentModel,
    currentMode: NiuConnectionMode?,
    currentSelectedName: String?,
    currentSelectedFingerprint: String?,
    editing: Boolean,
    busy: Boolean,
): Boolean = autoEnabled && !editing && !busy &&
    currentModel == snapshot.model &&
    currentMode == snapshot.mode &&
    currentSelectedName == snapshot.selectedName &&
    currentSelectedFingerprint == snapshot.selectedFingerprint

/** Never read the current SSID without the runtime permission needed by Android. */
internal fun niuWifiSsidReadPermission(context: Context): Boolean {
    val fine = context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
    if (fine) return true
    return Build.VERSION.SDK_INT >= 33 &&
        context.checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) == PackageManager.PERMISSION_GRANTED
}

/** Returns the current SSID only after permission is already granted; never reads a password. */
@Suppress("DEPRECATION")
internal fun niuReadCurrentWifiSsid(context: Context): String? {
    if (!niuWifiSsidReadPermission(context)) return null
    val raw = runCatching {
        context.applicationContext.getSystemService(WifiManager::class.java)?.connectionInfo?.ssid
    }.getOrNull() ?: return null
    val ssid = raw.removeSurrounding("\"").trim()
    if (ssid.isEmpty() || ssid.equals("<unknown ssid>", ignoreCase = true) || ssid == NIU_SSID_EXAMPLE) return null
    return ssid
}

/**
 * Auto mode never requests permission and never reads system passwords. It only picks an
 * already-saved profile for the same model/mode whose SSID equals the current network;
 * phone hotspot and P2P are never touched.
 */
internal fun niuCurrentWifiPresetFor(
    autoEnabled: Boolean,
    permissionGranted: Boolean,
    mode: NiuConnectionMode,
    currentSsid: String?,
    savedProfiles: List<NiuJoinProfile>,
    currentPrimary: NiuJoinProfile?,
): NiuJoinProfile? {
    if (!autoEnabled || !permissionGranted) return null
    if (mode != NiuConnectionMode.DASHBOARD_WIFI && mode != NiuConnectionMode.CONFIGURED_NETWORK) return null
    val ssid = currentSsid?.trim().orEmpty()
    if (ssid.isEmpty() || ssid == NIU_SSID_EXAMPLE) return null
    if (currentPrimary != null && currentPrimary.valid() && currentPrimary.name == ssid) return null
    return savedProfiles.firstOrNull { it.valid() && it.name == ssid }
}

@Suppress("DEPRECATION")
private fun currentDashboardSsid(service: ProjectionService): String? = niuReadCurrentWifiSsid(service)

/** Never include passwords in data-class descriptions or the projection settings JSON. */
internal class NiuJoinProfile(val name: String, val password: String) {
    fun valid() = name != NIU_SSID_EXAMPLE && name.isNotBlank() && !name.contains('\u0000') && name.toByteArray().size in 1..32 &&
        (password.isEmpty() || (password.length in 8..63 && password.all { it.code in 32..126 }))
    override fun toString() = "NiuJoinProfile(ssid=$name)"
}

internal enum class NiuDashboardJoinStatus { NONE, MISSING_PASSWORD, READY }

internal data class NiuDashboardJoinInfo(val ssid: String?, val status: NiuDashboardJoinStatus)

internal fun niuDashboardJoinInfo(profile: NiuJoinProfile?): NiuDashboardJoinInfo {
    if (profile == null) return NiuDashboardJoinInfo(null, NiuDashboardJoinStatus.NONE)
    val ssid = profile.name
    if (ssid == NIU_SSID_EXAMPLE || !profile.valid() || ssid.isBlank()) {
        return NiuDashboardJoinInfo(null, NiuDashboardJoinStatus.NONE)
    }
    if (profile.password.isEmpty()) return NiuDashboardJoinInfo(ssid, NiuDashboardJoinStatus.MISSING_PASSWORD)
    return NiuDashboardJoinInfo(ssid, NiuDashboardJoinStatus.READY)
}

internal fun niuDashboardJoinProfileForAutoJoin(expectedSsid: String?, profile: NiuJoinProfile?): NiuJoinProfile? {
    if (expectedSsid == null || expectedSsid == NIU_SSID_EXAMPLE) return null
    return profile?.takeIf {
        it.name == expectedSsid && it.valid() && it.password.isNotEmpty()
    }
}

internal fun niuDashboardAutoJoinAllowed(
    requested: Boolean,
    requestedSsid: String?,
    currentBindingSsid: String?,
    boundSsid: String?,
    preset: NiuJoinProfile?,
    requestConfirmed: Boolean,
    tcpReady: Boolean,
    live: Boolean,
): Boolean {
    if (!requested || !requestConfirmed || !tcpReady || !live) return false
    val expected = requestedSsid ?: return false
    if (expected == NIU_SSID_EXAMPLE || currentBindingSsid != expected || boundSsid != expected) return false
    return niuDashboardJoinProfileForAutoJoin(expected, preset)?.name == expected
}

/** Only a confirmed, routable IPv4 address may complete a system Wi-Fi join. */
internal fun niuJoinLocalIpv4Valid(address: String?): Boolean {
    if (address == null) return false
    val parts = address.split('.')
    if (parts.size != 4) return false
    val octets = IntArray(4)
    for (index in parts.indices) {
        val part = parts[index]
        if (part.isEmpty() || part.length > 3 || part.any { it !in '0'..'9' } ||
            (part.length > 1 && part.startsWith('0'))) return false
        octets[index] = part.toIntOrNull()?.takeIf { it in 0..255 } ?: return false
    }
    if (octets[0] == 0 || octets[0] == 127) return false
    if (octets[0] == 169 && octets[1] == 254) return false
    if (octets[0] >= 224) return false
    return !octets.all { it == 255 }
}

internal class NiuDashboardJoinSnapshot internal constructor(
    internal val id: String,
    internal val ssid: String,
    internal val profile: NiuJoinProfile,
) {
    internal fun sameAs(current: NiuJoinProfile?): Boolean =
        current != null && current.name == ssid && profile.name == ssid &&
            profile.valid() && profile.password.isNotEmpty() &&
            current.password == profile.password && current.valid()

    override fun toString() = "NiuDashboardJoinSnapshot(ssid=$ssid)"
}

internal sealed interface NiuDashboardJoinOutcome {
    data class Joined(val ssid: String) : NiuDashboardJoinOutcome
    data class Failed(val message: String) : NiuDashboardJoinOutcome
    data object Stale : NiuDashboardJoinOutcome
}

internal fun niuJoinKey(model: InstrumentModel, mode: NiuConnectionMode): String? =
    if (model.usesNiu && (mode == NiuConnectionMode.DASHBOARD_WIFI || mode == NiuConnectionMode.CONFIGURED_NETWORK))
        "niu.join." + model.name + "." + mode.name
    else null

/** Phone hotspot manual profile is scoped per vehicle/model and isolated from instrument Wi-Fi presets. */
internal fun niuPhoneHotspotKey(model: InstrumentModel): String = "niu.phonehotspot." + model.name

/** Phone hotspot requires a non-empty WPA2 password; NiuJoinProfile alone also allows open networks. */
internal fun niuPhoneHotspotProfile(name: String, password: String): NiuJoinProfile? {
    val profile = NiuJoinProfile(name.trim(), password)
    return profile.takeIf { it.valid() && it.password.isNotEmpty() }
}

internal enum class NiuPhoneHotspotSaveResult { SAVED, MEMORY_ONLY, CLEARED, INVALID, FAILED }

internal sealed interface NiuAutoStartKind {
    data class CarLife(val withInstrument: Boolean, val host: LocalCarLifeHost?) : NiuAutoStartKind
    data class Independent(val mode: NiuWifiSourceMode, val consent: android.content.Intent?) : NiuAutoStartKind
}

internal data class NiuAutoProvisionRequest(
    val id: Long,
    val model: InstrumentModel,
    val manualProfile: NiuJoinProfile?,
    val kind: NiuAutoStartKind,
    val mode: NiuConnectionMode = NiuConnectionMode.PHONE_HOTSPOT,
)

internal enum class NiuPhoneHotspotAutoSource { ACTIVE_TEMP, MANUAL, NEED_TEMP }

/** Start-time phone mode source choice: working route skips setup; temp wins when already reserved. */
internal fun niuPhoneHotspotAutoSource(
    hasWorkingRoute: Boolean,
    tempHotspotReady: Boolean,
    manualProfileValid: Boolean,
    appHotspot: Boolean? = null,
): NiuPhoneHotspotAutoSource? = when {
    hasWorkingRoute -> null
    appHotspot == false -> if (manualProfileValid) NiuPhoneHotspotAutoSource.MANUAL else null
    tempHotspotReady -> NiuPhoneHotspotAutoSource.ACTIVE_TEMP
    appHotspot == true -> NiuPhoneHotspotAutoSource.NEED_TEMP
    manualProfileValid -> NiuPhoneHotspotAutoSource.MANUAL
    else -> NiuPhoneHotspotAutoSource.NEED_TEMP
}

internal fun niuJoinModeForKey(id: String): NiuConnectionMode? =
    NiuConnectionMode.entries.firstOrNull { id.endsWith("." + it.name) }

/** Dashboard AP has no visible history UI, so never copy its password into history. */
internal fun niuHistorySaveAllowed(id: String): Boolean =
    niuJoinModeForKey(id) == NiuConnectionMode.CONFIGURED_NETWORK

/** Delete only the named history copy; clearAll removes legacy hidden copies for the same key. */
internal fun niuHistoryAfterPresetDelete(
    profiles: List<NiuJoinProfile>,
    deletedName: String?,
    clearAll: Boolean,
): List<NiuJoinProfile> = when {
    clearAll -> emptyList()
    deletedName == null -> profiles
    else -> profiles.filter { it.name != deletedName }
}

internal data class NiuConfirmedEntry(
    val vehicleDigest: String,
    val profileFingerprint: String,
)

internal fun niuConfirmedVehicleDigestValid(value: String?): Boolean =
    value != null && value.matches(Regex("[0-9a-f]{64}"))

/** One-way fingerprint used only to bind confirmation metadata to a saved profile; never stored password. */
internal fun niuProfileFingerprint(profile: NiuJoinProfile): String {
    val digest = java.security.MessageDigest.getInstance("SHA-256").digest(
        ("niu-profile-v1\u0000" + profile.name + "\u0000" + profile.password).toByteArray(Charsets.UTF_8),
    )
    return digest.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
}

internal fun niuConfirmedEntryValid(entry: NiuConfirmedEntry): Boolean =
    niuConfirmedVehicleDigestValid(entry.vehicleDigest) &&
        entry.profileFingerprint.matches(Regex("[0-9a-f]{64}"))

internal fun niuConfirmedProfileSaved(savedProfiles: List<NiuJoinProfile>, submitted: NiuJoinProfile?): Boolean {
    if (submitted == null || !submitted.valid() || submitted.password.isEmpty()) return false
    return savedProfiles.any {
        it.valid() && it.password.isNotEmpty() &&
            it.name == submitted.name && it.password == submitted.password
    }
}

internal fun niuConfirmedEntriesPruned(
    entries: List<NiuConfirmedEntry>,
    savedProfiles: List<NiuJoinProfile>,
): List<NiuConfirmedEntry> {
    val validFingerprints = savedProfiles
        .filter { it.valid() && it.password.isNotEmpty() }
        .map(::niuProfileFingerprint)
        .toSet()
    return entries
        .filter { niuConfirmedEntryValid(it) && it.profileFingerprint in validFingerprints }
        .distinct()
        .takeLast(64)
}

internal fun niuEncodeConfirmedEntries(entries: List<NiuConfirmedEntry>): ByteArray =
    entries.take(64).joinToString("\n") { it.vehicleDigest + ":" + it.profileFingerprint }.toByteArray(Charsets.UTF_8)

internal fun niuDecodeConfirmedEntries(bytes: ByteArray): List<NiuConfirmedEntry> {
    if (bytes.isEmpty()) return emptyList()
    val lines = bytes.decodeToString().split('\n')
    if (lines.any { it.isEmpty() }) return emptyList()
    val entries = lines.map { line ->
        val parts = line.split(':')
        if (parts.size != 2) return emptyList()
        NiuConfirmedEntry(parts[0], parts[1]).takeIf(::niuConfirmedEntryValid) ?: return emptyList()
    }
    return entries.distinct().take(64)
}

/** UI label separating merely saved local history from a vehicle-confirmed success. */
internal fun niuHistoryConfirmLabel(confirmed: Boolean): String =
    if (confirmed) "已确认成功" else "仅保存"

/** Only a fresh, explicitly configured-network acceptance may mark a saved profile confirmed. */
internal fun niuSetupConfirmationEligible(
    mode: NiuConnectionMode,
    replyClass: NiuReplyClass,
    submittedProfilePresent: Boolean,
    statusVerified: Boolean,
): Boolean = mode == NiuConnectionMode.CONFIGURED_NETWORK &&
    replyClass == NiuReplyClass.ACCEPTED &&
    submittedProfilePresent && statusVerified

internal fun niuUpdatedHotspotNames(names: Set<String>, old: String?, next: String?, createdAsHotspot: Boolean): Set<String> {
    val tagged = if (old == null) createdAsHotspot else old in names
    return names.toMutableSet().apply {
        if (old != null) remove(old)
        if (tagged && next != null) add(next)
    }
}

internal class NiuJoinStore(private val prefs: SharedPreferences) {
    fun exampleHidden(id: String) = prefs.getBoolean("$id.hideExample", false)
    fun hideExample(id: String) { prefs.edit().putBoolean("$id.hideExample", true).apply() }

    private fun key(create: Boolean): SecretKey {
        val alias = "niu-wifi-join-v1"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        check(create)
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(spec)
            generateKey()
        }
    }

    private fun encrypt(id: String, clear: ByteArray): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        cipher.updateAAD(id.toByteArray())
        return Base64.encodeToString(cipher.iv + cipher.doFinal(clear), Base64.NO_WRAP)
    }

    private fun decrypt(id: String, raw: String): ByteArray {
        val bytes = Base64.decode(raw, Base64.NO_WRAP)
        require(bytes.size >= 30)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, bytes.copyOf(12)))
        cipher.updateAAD(id.toByteArray())
        return cipher.doFinal(bytes, 12, bytes.size - 12)
    }

    fun save(id: String, profile: NiuJoinProfile?) {
        if (profile == null) {
            prefs.edit().remove(id).apply()
            if (niuHistorySaveAllowed(id)) pruneConfirmed(id)
            return
        }
        require(profile.valid())
        val name = profile.name.toByteArray()
        val raw = byteArrayOf(name.size.toByte()) + name + profile.password.toByteArray()
        prefs.edit().putString(id, encrypt(id, raw)).apply()
        if (niuHistorySaveAllowed(id)) pruneConfirmed(id)
    }

    fun read(id: String): NiuJoinProfile? = readLegacy(id)

    private val sharedKey = "niu.shared.networks.v1"
    // Keep the origin tag separate from the credential format and encrypted like the SSIDs.
    private val hotspotNamesKey = "niu.shared.hotspotNames.v1"
    @Synchronized fun hotspotNames(): Set<String> =
        prefs.getString(hotspotNamesKey, null)?.let { raw ->
            decodeProfiles(decrypt(hotspotNamesKey, raw)).mapTo(mutableSetOf()) { it.name }
        }.orEmpty()
    private fun bindingIds() = InstrumentModel.entries.filter { it.usesNiu }.flatMap { model ->
        NiuConnectionMode.entries.mapNotNull { niuJoinKey(model, it) } + niuPhoneHotspotKey(model)
    }

    /** Legacy passwords remain scoped until an explicit edit. Merely opening the list never writes. */
    @Synchronized fun sharedNetworks(): List<NiuJoinProfile> {
        val stored = prefs.getString(sharedKey, null)?.let { decodeProfiles(decrypt(sharedKey, it)) }.orEmpty()
        val bindings = bindingIds()
        return (stored + bindings.mapNotNull { readLegacy(it) } + bindings.flatMap { history(it) })
            .filter { it.valid() && it.name != NIU_SSID_EXAMPLE }.distinctBy { it.name }
    }

    private fun readLegacy(id: String): NiuJoinProfile? {
        val raw = prefs.getString(id, null) ?: return null
        val clear = decrypt(id, raw)
        val split = 1 + clear[0].toInt()
        require(split in 2..clear.size)
        return NiuJoinProfile(clear.decodeToString(1, split), clear.decodeToString(split)).also { require(it.valid()) }
    }

    internal enum class SharedSaveResult { SAVED, DUPLICATE, INVALID, FAILED }

    @Synchronized fun saveSharedNetwork(
        name: String, password: String, isOpen: Boolean, updating: String? = null, createdAsHotspot: Boolean = false,
    ): SharedSaveResult = runCatching {
        val profile = NiuJoinProfile(name.trim(), if (isOpen) "" else password)
        if (profile.name == NIU_SSID_EXAMPLE || !profile.valid() || (!isOpen && password.isEmpty()))
            return SharedSaveResult.INVALID
        val current = sharedNetworks()
        if (profile.name != updating && current.any { it.name == profile.name }) return SharedSaveResult.DUPLICATE
        if (updating != null && current.none { it.name == updating }) return SharedSaveResult.FAILED
        replaceShared(current, updating, profile, createdAsHotspot)
        SharedSaveResult.SAVED
    }.getOrDefault(SharedSaveResult.FAILED)

    @Synchronized fun deleteSharedNetwork(ssid: String): Boolean = runCatching {
        val current = sharedNetworks()
        if (current.none { it.name == ssid }) return false
        replaceShared(current, ssid, null)
        true
    }.getOrDefault(false)

    // Stage all encrypted writes together. An unreadable record must not be treated as an empty list.
    private fun replaceShared(current: List<NiuJoinProfile>, old: String?, next: NiuJoinProfile?,
                              createdAsHotspot: Boolean = false) {
        val editor = prefs.edit()
        val updated = current.filterNot { it.name == old } + listOfNotNull(next)
        require(updated.size <= 512)
        val origins = niuUpdatedHotspotNames(hotspotNames(), old, next?.name, createdAsHotspot)
            .intersect(updated.map { it.name }.toSet())
        if (origins.isEmpty()) editor.remove(hotspotNamesKey)
        else editor.putString(hotspotNamesKey, encrypt(hotspotNamesKey,
            encodeProfiles(origins.map { NiuJoinProfile(it, "") })))
        if (updated.isEmpty()) editor.remove(sharedKey)
        else editor.putString(sharedKey, encrypt(sharedKey, encodeProfiles(updated)))
        if (old != null) for (id in bindingIds()) {
            val prior = readLegacy(id)
            val affected = prior?.name == old
            val replacement = next?.takeUnless { id.startsWith("niu.phonehotspot.") && it.password.isEmpty() }
            if (affected) {
                if (replacement == null) editor.remove(id)
                else {
                    val name = replacement.name.toByteArray()
                    val raw = byteArrayOf(name.size.toByte()) + name + replacement.password.toByteArray()
                    editor.putString(id, encrypt(id, raw))
                }
            }
            val key = historyKey(id)
            val history = prefs.getString(key, null)?.let { decodeProfiles(decrypt(key, it)) }.orEmpty()
            val changed = history.any { it.name == old }
            val revised = history.mapNotNull { if (it.name == old) replacement else it }.distinctBy { it.name }
            if (changed) {
                if (revised.isEmpty()) editor.remove(key)
                else editor.putString(key, encrypt(key, encodeProfiles(revised)))
            }
            if (changed || affected) {
                val remaining = revised + listOfNotNull(if (affected) replacement else prior)
                val valid = niuConfirmedEntriesPruned(confirmedEntries(id), remaining)
                val ck = confirmedKey(id)
                if (valid.isEmpty()) editor.remove(ck)
                else editor.putString(ck, encrypt(ck, niuEncodeConfirmedEntries(valid)))
            }
        }
        check(editor.commit())
    }

    private fun historyKey(id: String) = "$id.history"
    private fun confirmedKey(id: String) = "$id.confirmed"

    fun history(id: String): List<NiuJoinProfile> = runCatching {
        val raw = prefs.getString(historyKey(id), null) ?: return@runCatching emptyList()
        decodeProfiles(decrypt(historyKey(id), raw))
    }.getOrDefault(emptyList())

    private fun savedProfiles(id: String): List<NiuJoinProfile> =
        history(id) + listOfNotNull(runCatching { read(id) }.getOrNull()?.takeIf { it.valid() })

    /** Existing encrypted profiles for this exact model/mode only; never cross-model. */
    fun savedProfilesForSelection(id: String): List<NiuJoinProfile> = savedProfiles(id)

    /**
     * Existing encrypted Wi-Fi presets across all NIU instrument modes for the new global
     * exact-SSID matcher. Phone hotspot profiles and P2P bindings are deliberately excluded;
     * the preferred (current model/mode) primary preset is ordered first. Never crosses into
     * non-NIU models and never mutates any stored profile.
     */
    fun allSavedWifiProfiles(preferredId: String? = null): List<NiuJoinProfile> {
        val ids = mutableListOf<String>()
        if (preferredId != null) ids += preferredId
        for (model in InstrumentModel.entries) {
            for (mode in listOf(NiuConnectionMode.DASHBOARD_WIFI, NiuConnectionMode.CONFIGURED_NETWORK)) {
                val id = niuJoinKey(model, mode) ?: continue
                if (id !in ids) ids += id
            }
        }
        val result = mutableListOf<NiuJoinProfile>()
        for (id in ids) {
            val primary = runCatching { read(id) }.getOrNull()
            val ordered = listOfNotNull(primary) + history(id)
            for (profile in ordered) {
                if (!profile.valid() || profile.name == NIU_SSID_EXAMPLE) continue
                if (result.none { it.name == profile.name && it.password == profile.password }) {
                    result += profile
                }
            }
        }
        return result
    }

    private fun confirmedEntries(id: String): List<NiuConfirmedEntry> = runCatching {
        val raw = prefs.getString(confirmedKey(id), null) ?: return@runCatching emptyList()
        niuDecodeConfirmedEntries(decrypt(confirmedKey(id), raw))
    }.getOrDefault(emptyList())

    private fun writeConfirmed(id: String, entries: List<NiuConfirmedEntry>) {
        val key = confirmedKey(id)
        if (entries.isEmpty()) {
            prefs.edit().remove(key).apply()
        } else {
            prefs.edit().putString(key, encrypt(key, niuEncodeConfirmedEntries(entries))).apply()
        }
    }

    private fun pruneConfirmed(id: String) {
        val existing = confirmedEntries(id)
        if (existing.isEmpty()) return
        val pruned = niuConfirmedEntriesPruned(existing, savedProfiles(id))
        if (pruned != existing) writeConfirmed(id, pruned)
    }

    /** Confirmed history names for this exact masked vehicle identity only; no cross-vehicle reuse. */
    fun confirmedNames(id: String, vehicleDigest: String?): Set<String> {
        if (!niuConfirmedVehicleDigestValid(vehicleDigest)) return emptySet()
        val fingerprints = confirmedEntries(id)
            .filter { it.vehicleDigest == vehicleDigest }
            .map { it.profileFingerprint }
            .toSet()
        if (fingerprints.isEmpty()) return emptySet()
        return history(id)
            .filter { it.valid() && it.password.isNotEmpty() && niuProfileFingerprint(it) in fingerprints }
            .map { it.name }
            .toSet()
    }

    /** Only an explicit configured-network preset save records history; never call from setup form. */
    fun rememberProfile(id: String, profile: NiuJoinProfile?) {
        if (profile == null || !profile.valid() || !niuHistorySaveAllowed(id)) return
        val next = (listOf(profile) + history(id).filter { it.name != profile.name }).take(10)
        saveHistory(id, next)
        pruneConfirmed(id)
    }

    /**
     * Marks an explicitly saved profile as confirmed for one stable masked vehicle digest.
     * Never stores a second password; manual/QR-only profiles do not match saved history
     * and are rejected. Returns true only when the confirmation metadata was written.
     */
    fun rememberConfirmed(id: String, vehicleDigest: String?, profile: NiuJoinProfile?): Boolean {
        if (!niuHistorySaveAllowed(id) || !niuConfirmedVehicleDigestValid(vehicleDigest)) return false
        val saved = savedProfiles(id)
        if (!niuConfirmedProfileSaved(saved, profile)) return false
        val target = profile ?: return false
        val fingerprint = niuProfileFingerprint(target)
        val entries = niuConfirmedEntriesPruned(confirmedEntries(id), saved)
        val next = (entries.filterNot {
            it.vehicleDigest == vehicleDigest && it.profileFingerprint == fingerprint
        } + NiuConfirmedEntry(vehicleDigest!!, fingerprint)).takeLast(64)
        writeConfirmed(id, next)
        return true
    }

    fun forgetProfileName(id: String, name: String): Boolean = runCatching {
        val current = history(id)
        val existingConfirmed = confirmedEntries(id)
        val next = niuHistoryAfterPresetDelete(current, name, clearAll = false)
        val savedPreset = listOfNotNull(runCatching { read(id) }.getOrNull()?.takeIf { it.valid() })
        val nextConfirmed = niuConfirmedEntriesPruned(existingConfirmed, next + savedPreset)
        if (next.size == current.size && nextConfirmed == existingConfirmed) return@runCatching true
        val editor = prefs.edit()
        if (next.isEmpty()) editor.remove(historyKey(id))
        else editor.putString(historyKey(id), encrypt(historyKey(id), encodeProfiles(next)))
        if (nextConfirmed.isEmpty()) editor.remove(confirmedKey(id))
        else editor.putString(confirmedKey(id), encrypt(confirmedKey(id), niuEncodeConfirmedEntries(nextConfirmed)))
        editor.commit()
    }.getOrDefault(false)

    fun clearHistory(id: String): Boolean =
        runCatching {
            prefs.edit().remove(historyKey(id)).remove(confirmedKey(id)).commit()
        }.getOrDefault(false)

    /** Remove a preset and its same-name history in one commit; other configured networks stay. */
    fun deletePreset(id: String, presetName: String?, clearAllHistory: Boolean = false): Boolean =
        runCatching {
            val remaining = niuHistoryAfterPresetDelete(history(id), presetName, clearAllHistory)
            val remainingConfirmed = niuConfirmedEntriesPruned(confirmedEntries(id), remaining)
            val editor = prefs.edit().remove(id)
            if (remaining.isEmpty()) editor.remove(historyKey(id))
            else editor.putString(historyKey(id), encrypt(historyKey(id), encodeProfiles(remaining)))
            if (remainingConfirmed.isEmpty()) editor.remove(confirmedKey(id))
            else editor.putString(confirmedKey(id), encrypt(confirmedKey(id), niuEncodeConfirmedEntries(remainingConfirmed)))
            editor.commit()
        }.getOrDefault(false)

    private fun encodeProfiles(profiles: List<NiuJoinProfile>): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        for (profile in profiles) {
            if (!profile.valid()) continue
            val name = profile.name.toByteArray()
            val password = profile.password.toByteArray()
            if (name.size !in 1..32 || password.size > 63) continue
            out.write(name.size)
            out.write(name)
            out.write(password.size)
            out.write(password)
        }
        return out.toByteArray()
    }

    private fun saveHistory(id: String, profiles: List<NiuJoinProfile>) {
        val clear = encodeProfiles(profiles)
        if (clear.isEmpty()) prefs.edit().remove(historyKey(id)).apply()
        else prefs.edit().putString(historyKey(id), encrypt(historyKey(id), clear)).apply()
    }

    private fun decodeProfiles(clear: ByteArray): List<NiuJoinProfile> {
        val result = mutableListOf<NiuJoinProfile>()
        var index = 0
        while (index < clear.size && result.size < 512) {
            val nameLength = clear[index++].toInt() and 255
            require(nameLength in 1..32 && index + nameLength <= clear.size)
            val name = clear.decodeToString(index, index + nameLength)
            index += nameLength
            require(index < clear.size)
            val passwordLength = clear[index++].toInt() and 255
            require(passwordLength in 0..63 && index + passwordLength <= clear.size)
            val password = clear.decodeToString(index, index + passwordLength)
            index += passwordLength
            val profile = NiuJoinProfile(name, password)
            require(profile.valid())
            result += profile
        }
        require(index == clear.size)
        return result
    }
}

internal fun niuMatchesDashboardWifi(expected: String, reported: String?): Boolean {
    val name = reported?.removeSurrounding("\"") ?: return false
    return name.isNotBlank() && !name.equals("<unknown ssid>", true) && name == expected
}

internal fun niuHiddenDashboardWifi(reported: String?, local: String?): Boolean =
    (reported.isNullOrEmpty() || reported.removeSurrounding("\"").equals("<unknown ssid>", true)) &&
        niuJoinLocalIpv4Valid(local)

internal fun niuConfirmedDashboardWifi(expected: String, reported: String?,
                                       confirmedAddress: String, currentAddress: String?): Boolean =
    confirmedAddress == currentAddress && niuJoinLocalIpv4Valid(currentAddress) &&
        (niuMatchesDashboardWifi(expected, reported) || niuHiddenDashboardWifi(reported, currentAddress))

/** The request is held for the life of the route. Never change the process default network. */
internal class NiuWifiJoin(private val manager: ConnectivityManager, private val main: Handler) {
    private val currentChoice = MutableStateFlow<((Boolean) -> Unit)?>(null)
    val confirmation = currentChoice.asStateFlow()
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var timeout: Runnable? = null
    var generation = 0L
        private set
    var network: Network? = null
        private set
    val pending get() = callback != null && network == null

    /** Release the current request. Passing a stale generation leaves newer requests untouched. */
    fun release(expectedGeneration: Long? = null): Boolean {
        if (expectedGeneration != null && expectedGeneration != generation) return false
        currentChoice.value = null
        generation++
        timeout?.let(main::removeCallbacks)
        timeout = null
        val old = callback
        callback = null
        network = null
        if (old != null) runCatching { manager.unregisterNetworkCallback(old) }
        return true
    }

    fun start(profile: NiuJoinProfile, dashboard: Boolean = false, manualOnly: Boolean = false, forceRequest: Boolean = false,
              ready: () -> Unit, failed: (String, Long) -> Unit): Long {
        release()
        return startJoin(profile, dashboard, null, ready, failed, manualOnly, forceRequest)
    }

    private fun startJoin(profile: NiuJoinProfile, dashboard: Boolean, confirmed: Pair<Network, String>?,
                          ready: () -> Unit, failed: (String, Long) -> Unit, manualOnly: Boolean = false, forceRequest: Boolean = false): Long {
        // Manual confirmation continues the same request. Its owner still holds this
        // token and must be able to cancel it and receive onLost for this network.
        val token = generation
        if (Build.VERSION.SDK_INT < 29 || !profile.valid()) {
            failed("请在系统设置中加入目标 Wi-Fi", token)
            return token
        }
        fun wifi(net: Network) = manager.getNetworkCapabilities(net)?.takeIf {
            it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && it.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        }
        fun local(net: Network) = manager.getLinkProperties(net)?.linkAddresses
            ?.firstOrNull { it.address is Inet4Address && niuJoinLocalIpv4Valid(it.address.hostAddress) }?.address?.hostAddress
        fun matches(net: Network): Boolean = runCatching {
            val caps = wifi(net) ?: return@runCatching false
            val ssid = (caps.transportInfo as? android.net.wifi.WifiInfo)?.ssid
            if (confirmed == null) niuMatchesDashboardWifi(profile.name, ssid)
            else net == confirmed.first &&
                niuConfirmedDashboardWifi(profile.name, ssid, confirmed.second, local(net))
        }.getOrDefault(false)
        @Suppress("DEPRECATION")
        val existing = confirmed?.first ?: if (dashboard && (!forceRequest || manualOnly)) runCatching { manager.allNetworks.singleOrNull(::matches) }.getOrNull() else null
        fun joinFailed(message: String) {
            if (generation != token || network != null || currentChoice.value != null) return
            @Suppress("DEPRECATION")
            val candidate = if (dashboard && existing == null) runCatching {
                val net = manager.allNetworks.singleOrNull { wifi(it) != null } ?: return@runCatching null
                val address = local(net) ?: return@runCatching null
                val caps = wifi(net) ?: return@runCatching null
                val reported = (caps.transportInfo as? android.net.wifi.WifiInfo)?.ssid
                if (niuHiddenDashboardWifi(reported, address)) net to address else null
            }.getOrNull() else null
            if (candidate == null) {
                release(token)
                failed(message, token)
                return
            }
            timeout?.let(main::removeCallbacks)
            val old = callback
            callback = null
            if (old != null) runCatching { manager.unregisterNetworkCallback(old) }
            val answer: (Boolean) -> Unit = answer@{ accepted ->
                if (generation != token || currentChoice.value == null) return@answer
                currentChoice.value = null
                timeout?.let(main::removeCallbacks)
                timeout = null
                if (accepted) startJoin(profile, true, candidate, ready, failed)
                else {
                    release(token)
                    failed(message, token)
                }
            }
            currentChoice.value = answer
            timeout = Runnable { answer(false) }.also { main.postDelayed(it, 30_000L) }
        }
        if (manualOnly && existing == null && dashboard) {
            joinFailed("请先在系统 Wi-Fi 中连接仪表热点，返回后重试。自动加入需要允许附近设备或定位权限。")
            return token
        }
        val listener = object : ConnectivityManager.NetworkCallback() {
            private fun owns() = callback === this && generation == token

            override fun onLinkPropertiesChanged(net: Network, properties: LinkProperties) {
                if (!owns() || network != null) return
                if (currentChoice.value != null || (existing != null && net != existing)) return
                if (existing != null && !matches(net)) {
                    joinFailed("网络已变化，请重新连接仪表 Wi-Fi")
                    return
                }
                val valid = properties.linkAddresses.any {
                    val address = it.address
                    address is Inet4Address && niuJoinLocalIpv4Valid(address.hostAddress)
                }
                if (!valid) return
                timeout?.let(main::removeCallbacks)
                timeout = null
                network = net
                ready()
            }

            override fun onUnavailable() {
                if (!owns() || network != null) return
                joinFailed("未能加入指定 Wi-Fi，请检查权限、网络名称和密码，或使用当前网络")
            }

            override fun onLost(net: Network) {
                if (!owns() || (network != net && existing != net)) return
                release(token)
                failed("已失去指定 Wi-Fi，请重新连接", token)
            }
        }
        try {
            val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            callback = listener
            if (existing != null) {
                // Observe loss without asking Android to join the same dashboard again.
                manager.registerNetworkCallback(request.build(), listener, main)
            } else {
                val wifi = WifiNetworkSpecifier.Builder().setSsid(profile.name)
                if (profile.password.isNotEmpty()) wifi.setWpa2Passphrase(profile.password)
                manager.requestNetwork(request.setNetworkSpecifier(wifi.build()).build(), listener, main, 40_000)
            }
            val watchdog = Runnable {
                if (callback === listener && generation == token && network == null) {
                    release(token)
                    failed("目标 Wi-Fi 未分配有效 IPv4，请重试", token)
                }
            }
            timeout = watchdog
            main.postDelayed(watchdog, 42_000L)
        } catch (_: Exception) {
            joinFailed("系统未允许请求网络，请检查 Wi-Fi 和附近设备权限，或改为手动连接")
        }
        return token
    }
}

/** A retry may reconnect only to the same live model/mode/target/session and only after the user sees no active output. */
internal fun niuReconnectAllowed(
    tokenMatches: Boolean,
    modelAndModeMatch: Boolean,
    targetMatches: Boolean,
    setupSessionMatches: Boolean,
    outputIdle: Boolean,
    sourceMatches: Boolean,
    independentBusy: Boolean = false,
): Boolean = tokenMatches && modelAndModeMatch && targetMatches && setupSessionMatches && outputIdle && sourceMatches && !independentBusy

/**
 * Launch identity gate for automatic NIU TCP retries. A retry started with a bound
 * authorized provider/generation/vehicle identity may only continue while that exact
 * identity is still current and ready. A launch that never had a bound provider may
 * continue only while it remains unbound with the same (usually absent) vehicle identity.
 */
internal fun niuRetryLaunchIdentityMatches(
    launchProviderBound: Boolean,
    currentProviderBound: Boolean,
    sameProvider: Boolean,
    providerReady: Boolean,
    launchGeneration: Long,
    currentGeneration: Long,
    launchVehicleDigest: String?,
    currentVehicleDigest: String?,
): Boolean {
    if (launchVehicleDigest != currentVehicleDigest) return false
    if (launchProviderBound != currentProviderBound) return false
    if (!launchProviderBound) return true
    return sameProvider && providerReady && launchGeneration > 0L && currentGeneration == launchGeneration
}

internal const val NIU_TEMP_HOTSPOT_UNUSED_TIMEOUT_MS = 120_000L

internal enum class NiuLocalHotspotPreflight(val message: String) {
    READY(""),
    NEED_PERMISSION("创建临时热点需要附近 Wi-Fi 设备权限（Android 12 及以下需要精确位置权限）。未授权，未创建临时热点；可手动开启系统个人热点。"),
    LOCATION_DISABLED("系统定位已关闭，Android 12 及以下无法创建临时热点；请开启定位，或在系统设置手动开启个人热点。"),
    UNSUPPORTED("当前系统不支持应用创建临时热点；请手动开启系统个人热点或手动填写网络信息。"),
}

internal fun niuLocalHotspotRequiredPermissions(sdk: Int): List<String> =
    if (sdk >= 33) listOf(Manifest.permission.NEARBY_WIFI_DEVICES)
    else listOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)

internal fun niuLocalHotspotPreflight(
    sdk: Int,
    hasWifi: Boolean,
    hasPermission: Boolean,
    locationEnabled: Boolean,
): NiuLocalHotspotPreflight = when {
    sdk < 26 || !hasWifi -> NiuLocalHotspotPreflight.UNSUPPORTED
    !hasPermission -> NiuLocalHotspotPreflight.NEED_PERMISSION
    sdk < 33 && !locationEnabled -> NiuLocalHotspotPreflight.LOCATION_DISABLED
    else -> NiuLocalHotspotPreflight.READY
}

internal fun niuLocalHotspotPreflight(context: Context): NiuLocalHotspotPreflight {
    val app = context.applicationContext
    val sdk = Build.VERSION.SDK_INT
    val wifi = app.getSystemService(Context.WIFI_SERVICE)
    val hasWifi = app.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI) && wifi is WifiManager
    val permission = niuLocalHotspotRequiredPermissions(sdk).first()
    val hasPermission = app.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    val locationEnabled = if (sdk >= 33) true else {
        val location = app.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        if (sdk >= 28) location?.isLocationEnabled == true else runCatching {
            location?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
                location?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
        }.getOrDefault(false)
    }
    return niuLocalHotspotPreflight(sdk, hasWifi, hasPermission, locationEnabled)
}

internal data class NiuLocalHotspotCredentials(
    val ssid: String,
    val preSharedKey: String,
    val wpa2Psk: Boolean,
) {
    override fun toString() = "NiuLocalHotspotCredentials(<redacted>)"
}

/** Only a valid system-created WPA2 SSID/passphrase may be adopted; secrets stay in memory. */
internal fun niuLocalHotspotProfile(credentials: NiuLocalHotspotCredentials?): NiuJoinProfile? {
    if (credentials == null || !credentials.wpa2Psk) return null
    val rawSsid = credentials.ssid
    val ssid = if (rawSsid.length >= 2 && rawSsid.startsWith("\"") && rawSsid.endsWith("\""))
        rawSsid.substring(1, rawSsid.length - 1) else rawSsid
    fun validPassword(value: String) = value.length in 8..63 && value.all { it.code in 32..126 }
    val rawPassword = credentials.preSharedKey
    val password = if (rawPassword.length >= 10 && rawPassword.startsWith("\"") && rawPassword.endsWith("\"")) {
        rawPassword.substring(1, rawPassword.length - 1).takeIf(::validPassword)
    } else {
        rawPassword.takeIf(::validPassword)
    } ?: return null
    val profile = NiuJoinProfile(ssid, password)
    return profile.takeIf { it.valid() && it.password.isNotEmpty() }
}

internal fun niuLocalHotspotFailureMessage(reason: Int): String = when (reason) {
    WifiManager.LocalOnlyHotspotCallback.ERROR_NO_CHANNEL ->
        "系统无线信道被占用（可能已有热点或投屏），无法创建临时热点；请先关闭原热点/投屏，或手动开启系统个人热点。"
    WifiManager.LocalOnlyHotspotCallback.ERROR_INCOMPATIBLE_MODE ->
        "当前 Wi-Fi/热点状态不支持应用临时热点（可能已开启系统个人热点）；请直接使用系统个人热点或手动连接。"
    WifiManager.LocalOnlyHotspotCallback.ERROR_TETHERING_DISALLOWED ->
        "系统策略禁止应用创建临时热点；请手动开启系统个人热点。"
    else ->
        "系统未能创建临时热点（可能已有热点占用）；请手动开启系统个人热点或手动连接。"
}

internal sealed interface NiuTempHotspotStatus {
    data object Idle : NiuTempHotspotStatus
    data object Starting : NiuTempHotspotStatus
    data class Ready(val ssid: String, val adopted: Boolean) : NiuTempHotspotStatus
    data class Failed(val message: String, val systemStopped: Boolean = false) : NiuTempHotspotStatus
}

/** Explicit attribution only while a session is actually using this app's temporary hotspot. */
internal fun niuTempHotspotLostMessage(activeSession: Boolean, systemStopped: Boolean): String? =
    if (activeSession && systemStopped) {
        "本应用临时热点被系统关闭，当前小牛投屏连接已失去热点；未确认仪表恢复，请重新创建临时热点或改用手动热点。"
    } else null

internal enum class NiuHotspotBluetoothState { UNKNOWN, DISCONNECTED, CONNECTED_UNAUTHORIZED, AUTHORIZED }
internal enum class NiuHotspotVehicleState { UNKNOWN, MISSING_ADDRESS_OR_PAIRING, NETWORK_FAILED, TCP_NOT_READY }
internal sealed interface NiuHotspotTempHotspotState {
    data object None : NiuHotspotTempHotspotState
    data object Active : NiuHotspotTempHotspotState
    data class Failed(val detail: String) : NiuHotspotTempHotspotState
    data class Lost(val detail: String) : NiuHotspotTempHotspotState
}

internal sealed interface NiuHotspotStartupProblem {
    data object BluetoothDisconnected : NiuHotspotStartupProblem
    data object BluetoothAuthorizationUnavailable : NiuHotspotStartupProblem
    data object MissingAuthorizedBluetooth : NiuHotspotStartupProblem
    data object MissingVehicleAddressOrPairing : NiuHotspotStartupProblem
    data object VehicleNetworkFailed : NiuHotspotStartupProblem
    data object TcpNotReady : NiuHotspotStartupProblem
    data object NoHotspotNetwork : NiuHotspotStartupProblem
    data class TempHotspotFailed(val detail: String) : NiuHotspotStartupProblem
    data class TempHotspotLost(val detail: String) : NiuHotspotStartupProblem

    val message: String get() = when (this) {
        BluetoothDisconnected ->
            "未连接仪表蓝牙，请先打开「小牛蓝牙连接」连接仪表并完成授权，再启动手机热点投屏。"
        BluetoothAuthorizationUnavailable ->
            "已连接仪表蓝牙，但授权不可用；请在「小牛蓝牙连接」重新完成授权后再试。"
        MissingAuthorizedBluetooth ->
            "未检测到已授权的仪表蓝牙连接；请打开「小牛蓝牙连接」连接并授权仪表，或手动填写手机热点中的仪表 IPv4 后重试。"
        MissingVehicleAddressOrPairing ->
            "仪表蓝牙已授权，但尚未取得车辆仪表 IP 或配网信息；请在「Wi-Fi 预设」核对手机热点后重新启动投屏，也可手动填写手机热点中的仪表 IPv4 后重试。"
        VehicleNetworkFailed ->
            "车辆加入手机热点失败；请确认手机个人热点已开启且仪表已加入，并核对「Wi-Fi 预设」中的热点名称与密码。"
        TcpNotReady ->
            "车辆已加入手机热点，但仪表 TCP 11119 尚未就绪；请稍候重试或检查仪表投屏服务。"
        NoHotspotNetwork ->
            "未检测到手机热点网络，请确认已开启个人热点且仪表已加入；也可在 Wi-Fi 预设中创建临时热点。"
        is TempHotspotFailed ->
            (detail.ifBlank { "临时热点创建失败。" }) + " 请手动开启系统个人热点，或重试创建临时热点。"
        is TempHotspotLost ->
            (detail.ifBlank { "临时热点已失效。" }) + " 请重新开启热点或重试创建临时热点。"
    }
}

/** Pure phone-hotspot diagnosis; valid target + matching hotspot route never reports a BLE problem. */
internal fun niuPhoneHotspotStartupProblem(
    hasTarget: Boolean,
    hasMatchingHotspotInterface: Boolean,
    bluetooth: NiuHotspotBluetoothState,
    vehicle: NiuHotspotVehicleState,
    tempHotspot: NiuHotspotTempHotspotState = NiuHotspotTempHotspotState.None,
): NiuHotspotStartupProblem? {
    if (hasTarget && hasMatchingHotspotInterface) return null
    if (!hasMatchingHotspotInterface) {
        return when (tempHotspot) {
            is NiuHotspotTempHotspotState.Failed -> NiuHotspotStartupProblem.TempHotspotFailed(tempHotspot.detail)
            is NiuHotspotTempHotspotState.Lost -> NiuHotspotStartupProblem.TempHotspotLost(tempHotspot.detail)
            else -> NiuHotspotStartupProblem.NoHotspotNetwork
        }
    }
    return when (bluetooth) {
        NiuHotspotBluetoothState.DISCONNECTED -> NiuHotspotStartupProblem.BluetoothDisconnected
        NiuHotspotBluetoothState.CONNECTED_UNAUTHORIZED ->
            NiuHotspotStartupProblem.BluetoothAuthorizationUnavailable
        NiuHotspotBluetoothState.AUTHORIZED -> when (vehicle) {
            NiuHotspotVehicleState.NETWORK_FAILED -> NiuHotspotStartupProblem.VehicleNetworkFailed
            NiuHotspotVehicleState.TCP_NOT_READY -> NiuHotspotStartupProblem.TcpNotReady
            else -> NiuHotspotStartupProblem.MissingVehicleAddressOrPairing
        }
        NiuHotspotBluetoothState.UNKNOWN -> when (vehicle) {
            NiuHotspotVehicleState.NETWORK_FAILED -> NiuHotspotStartupProblem.VehicleNetworkFailed
            NiuHotspotVehicleState.TCP_NOT_READY -> NiuHotspotStartupProblem.TcpNotReady
            else -> NiuHotspotStartupProblem.MissingAuthorizedBluetooth
        }
    }
}

internal interface NiuLocalHotspotScheduler {
    /** Returns a cancellation callback for the scheduled action. */
    fun postDelayed(delayMs: Long, action: () -> Unit): () -> Unit
}

internal interface NiuLocalHotspotBackend {
    interface Callback {
        fun onStarted(reservation: Any, credentials: NiuLocalHotspotCredentials?)
        fun onFailed(message: String)
        fun onSystemStopped()
    }
    fun start(callback: Callback)
    fun close(reservation: Any)
    fun exceptionMessage(error: Exception): String
}

/**
 * Owns only the LocalOnlyHotspotReservation returned for this app's request. Every callback
 * and timer is bound to a generation so duplicate/late callbacks are closed or ignored.
 */
internal class NiuLocalHotspotController(
    private val backend: NiuLocalHotspotBackend,
    private val scheduler: NiuLocalHotspotScheduler,
    private val unusedTimeoutMs: Long = NIU_TEMP_HOTSPOT_UNUSED_TIMEOUT_MS,
) {
    private val mutableStatus = MutableStateFlow<NiuTempHotspotStatus>(NiuTempHotspotStatus.Idle)
    val status: StateFlow<NiuTempHotspotStatus> = mutableStatus.asStateFlow()
    /** UI/service observer for explicit loss attribution; never included in persisted state. */
    var onStatusChanged: ((NiuTempHotspotStatus) -> Unit)? = null
    private var generation = 0L
    private var reservation: Any? = null
    private var activeProfile: NiuJoinProfile? = null
    private var adopted = false
    private var cancelUnusedTimer: (() -> Unit)? = null

    private fun setStatus(next: NiuTempHotspotStatus) {
        mutableStatus.value = next
        onStatusChanged?.invoke(next)
    }

    @Synchronized
    fun start(): Boolean {
        val current = mutableStatus.value
        if (current is NiuTempHotspotStatus.Starting || current is NiuTempHotspotStatus.Ready) return false
        val token = ++generation
        cancelUnusedTimer?.invoke()
        cancelUnusedTimer = null
        reservation = null
        activeProfile = null
        adopted = false
        setStatus(NiuTempHotspotStatus.Starting)
        val callback = object : NiuLocalHotspotBackend.Callback {
            override fun onStarted(reservation: Any, credentials: NiuLocalHotspotCredentials?) =
                handleStarted(token, reservation, credentials)
            override fun onFailed(message: String) = handleFailed(token, message)
            override fun onSystemStopped() = handleSystemStopped(token)
        }
        cancelUnusedTimer = scheduler.postDelayed(unusedTimeoutMs) { handleStartTimeout(token) }
        try {
            backend.start(callback)
        } catch (error: Exception) {
            if (token == generation && mutableStatus.value is NiuTempHotspotStatus.Starting) {
                generation++
                cancelUnusedTimer?.invoke()
                cancelUnusedTimer = null
                setStatus(NiuTempHotspotStatus.Failed(backend.exceptionMessage(error)))
            }
        }
        return true
    }

    @Synchronized
    private fun handleStartTimeout(token: Long) {
        if (token != generation || mutableStatus.value !is NiuTempHotspotStatus.Starting) return
        generation++
        cancelUnusedTimer = null
        releaseInternal()
        setStatus(NiuTempHotspotStatus.Failed(
            "创建临时热点超时，未收到系统确认；请重试或手动开启系统个人热点。"
        ))
    }

    @Synchronized
    fun fail(message: String) {
        val current = mutableStatus.value
        if (current is NiuTempHotspotStatus.Starting || current is NiuTempHotspotStatus.Ready) return
        generation++
        releaseInternal()
        setStatus(NiuTempHotspotStatus.Failed(message.ifBlank {
            "临时热点不可用；请手动开启系统个人热点。"
        }))
    }

    @Synchronized
    private fun handleStarted(token: Long, reservation: Any, credentials: NiuLocalHotspotCredentials?) {
        if (token != generation || mutableStatus.value !is NiuTempHotspotStatus.Starting) {
            backend.close(reservation)
            return
        }
        val profile = niuLocalHotspotProfile(credentials)
        if (profile == null) {
            generation++
            backend.close(reservation)
            cancelUnusedTimer?.invoke()
            cancelUnusedTimer = null
            this.reservation = null
            activeProfile = null
            adopted = false
            setStatus(NiuTempHotspotStatus.Failed(
                "系统返回的临时热点不是有效 WPA2 配置或缺少可用名称/密码，未采用；请手动开启个人热点。"
            ))
            return
        }
        this.reservation = reservation
        activeProfile = profile
        adopted = false
        setStatus(NiuTempHotspotStatus.Ready(profile.name, false))
        cancelUnusedTimer?.invoke()
        val timerToken = generation
        cancelUnusedTimer = scheduler.postDelayed(unusedTimeoutMs) { handleUnusedTimeout(timerToken) }
    }

    @Synchronized
    private fun handleUnusedTimeout(token: Long) {
        val current = mutableStatus.value
        if (token != generation || current !is NiuTempHotspotStatus.Ready || current.adopted || adopted) return
        generation++
        cancelUnusedTimer = null
        releaseInternal()
        setStatus(NiuTempHotspotStatus.Failed(
            "临时热点长时间未使用，已关闭；请重新创建或手动开启系统个人热点。"
        ))
    }

    @Synchronized
    private fun handleFailed(token: Long, message: String) {
        if (token != generation || mutableStatus.value !is NiuTempHotspotStatus.Starting) return
        generation++
        releaseInternal()
        setStatus(NiuTempHotspotStatus.Failed(message.ifBlank {
            "系统未能创建临时热点；请手动开启系统个人热点。"
        }))
    }

    @Synchronized
    private fun handleSystemStopped(token: Long) {
        if (token != generation) return
        val current = mutableStatus.value
        if (current !is NiuTempHotspotStatus.Starting && current !is NiuTempHotspotStatus.Ready) return
        generation++
        releaseInternal()
        setStatus(NiuTempHotspotStatus.Failed(
            "临时热点已被系统关闭，请重新创建或手动开启系统个人热点。",
            systemStopped = true,
        ))
    }

    private fun releaseInternal() {
        cancelUnusedTimer?.invoke()
        cancelUnusedTimer = null
        val old = reservation
        reservation = null
        activeProfile = null
        adopted = false
        if (old != null) backend.close(old)
    }

    @Synchronized
    fun release(reason: String? = null): Boolean {
        val current = mutableStatus.value
        val active = current is NiuTempHotspotStatus.Starting || current is NiuTempHotspotStatus.Ready ||
            reservation != null
        generation++
        releaseInternal()
        if (active) {
            setStatus(
                if (reason.isNullOrBlank()) NiuTempHotspotStatus.Idle
                else NiuTempHotspotStatus.Failed(reason),
            )
        }
        return active
    }

    @Synchronized
    fun releaseIfUnused(reason: String? = null): Boolean {
        val current = mutableStatus.value
        if (current is NiuTempHotspotStatus.Starting) return release(reason)
        if (current is NiuTempHotspotStatus.Ready && !current.adopted && !adopted) return release(reason)
        return false
    }

    @Synchronized
    fun adopt(profile: NiuJoinProfile?): Boolean {
        val current = mutableStatus.value
        val active = activeProfile ?: return false
        if (current !is NiuTempHotspotStatus.Ready || profile == null) return false
        if (!profile.valid() || profile.name != active.name || profile.password != active.password) return false
        return adoptIdentity(generation)
    }

    /** Identity is an opaque in-memory generation token, never an SSID or password. */
    @Synchronized
    fun identityFor(profile: NiuJoinProfile?): Long? {
        val current = mutableStatus.value
        val active = activeProfile
        if (current !is NiuTempHotspotStatus.Ready || profile == null || active == null) return null
        if (!profile.valid() || profile.name != active.name || profile.password != active.password) return null
        return generation
    }

    @Synchronized
    fun isCurrent(identity: Long?): Boolean {
        val current = mutableStatus.value
        return identity != null && identity > 0L && identity == generation && current is NiuTempHotspotStatus.Ready
    }

    /** Already-adopted current hotspots may be confirmed again; stale/replaced identities fail closed. */
    @Synchronized
    fun adoptIdentity(identity: Long?): Boolean {
        val current = mutableStatus.value
        val active = activeProfile ?: return false
        if (identity == null || identity <= 0L || identity != generation || current !is NiuTempHotspotStatus.Ready) {
            return false
        }
        if (adopted) return true
        adopted = true
        cancelUnusedTimer?.invoke()
        cancelUnusedTimer = null
        setStatus(NiuTempHotspotStatus.Ready(active.name, true))
        return true
    }

    @Synchronized
    fun profile(): NiuJoinProfile? =
        if (mutableStatus.value is NiuTempHotspotStatus.Ready) activeProfile else null
}

@Suppress("DEPRECATION")
internal class AndroidNiuLocalHotspotBackend(
    private val wifi: WifiManager?,
    private val main: Handler,
) : NiuLocalHotspotBackend {
    override fun start(callback: NiuLocalHotspotBackend.Callback) {
        val manager = wifi
        if (manager == null) {
            callback.onFailed("系统 Wi-Fi 服务不可用，无法创建临时热点；请手动开启系统个人热点。")
            return
        }
        val localCallback = object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation?) {
                if (reservation == null) {
                    callback.onFailed("系统未返回临时热点，请手动开启系统个人热点。")
                    return
                }
                val credentials = runCatching { readCredentials(reservation) }.getOrNull()
                callback.onStarted(reservation, credentials)
            }

            override fun onFailed(reason: Int) {
                callback.onFailed(niuLocalHotspotFailureMessage(reason))
            }

            override fun onStopped() {
                callback.onSystemStopped()
            }
        }
        if (Build.VERSION.SDK_INT >= 36) {
            val configured = runCatching { localOnlyHotspot24Configuration() }.getOrNull()
            if (configured != null && runCatching { manager.validateSoftApConfiguration(configured) }.getOrDefault(false)) {
                try {
                    manager.startLocalOnlyHotspotWithConfiguration(
                        configured,
                        java.util.concurrent.Executor { command -> main.post(command) },
                        localCallback,
                    )
                    return
                } catch (_: Exception) {
                    // Fall through to the system-default local-only hotspot on this device/OEM.
                }
            }
        }
        try {
            manager.startLocalOnlyHotspot(localCallback, main)
        } catch (error: Exception) {
            callback.onFailed(exceptionMessage(error))
        }
    }

    /**
     * Newer devices may create the default local-only hotspot on 5/6 GHz, while some NIU
     * dashboards only join 2.4 GHz. Pin the temporary hotspot to 2.4 GHz channel 6 with WPA2
     * when the platform exposes the configured local-only hotspot API (Android 16+).
     */
    private fun localOnlyHotspot24Configuration(): SoftApConfiguration {
        val random = java.security.SecureRandom()
        fun pick(alphabet: String, count: Int) = buildString(count) {
            repeat(count) { append(alphabet[random.nextInt(alphabet.length)]) }
        }
        val ssid = "CarWithin_" + pick("0123456789", 4)
        val password = pick("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789", 16)
        return SoftApConfiguration.Builder()
            .setWifiSsid(WifiSsid.fromBytes(ssid.toByteArray(Charsets.US_ASCII)))
            .setPassphrase(password, SoftApConfiguration.SECURITY_TYPE_WPA2_PSK)
            .setChannels(android.util.SparseIntArray().apply { put(SoftApConfiguration.BAND_2GHZ, 6) })
            .build()
    }

    private fun readCredentials(reservation: WifiManager.LocalOnlyHotspotReservation): NiuLocalHotspotCredentials {
        if (Build.VERSION.SDK_INT >= 30) {
            val soft = runCatching { reservation.softApConfiguration }.getOrNull()
            if (soft != null) {
                val credentials = NiuLocalHotspotCredentials(
                    ssid = soft.ssid.orEmpty(),
                    preSharedKey = soft.passphrase.orEmpty(),
                    wpa2Psk = soft.securityType == SoftApConfiguration.SECURITY_TYPE_WPA2_PSK,
                )
                if (niuLocalHotspotProfile(credentials) != null) return credentials
            }
        }
        val legacy = runCatching { reservation.wifiConfiguration }.getOrNull()
        return NiuLocalHotspotCredentials(
            ssid = legacy?.SSID.orEmpty(),
            preSharedKey = legacy?.preSharedKey.orEmpty(),
            wpa2Psk = legacy?.allowedKeyManagement?.get(WifiConfiguration.KeyMgmt.WPA2_PSK) == true,
        )
    }

    override fun close(reservation: Any) {
        runCatching { (reservation as? WifiManager.LocalOnlyHotspotReservation)?.close() }
    }

    override fun exceptionMessage(error: Exception): String = when (error) {
        is SecurityException ->
            "无法创建临时热点：缺少附近 Wi-Fi 或定位权限；请授权，或手动开启系统个人热点。"
        is UnsupportedOperationException, is IllegalStateException ->
            "系统当前无法创建临时热点（可能已有个人热点占用或模式不支持）；请手动开启系统个人热点。"
        else ->
            "系统无法创建临时热点；请手动开启系统个人热点或手动连接。"
    }
}

@Composable
internal fun NiuWifiJoinDialog(
    service: ProjectionService,
    id: String,
    initialSsid: String? = null,
    dismiss: () -> Unit,
) {
    val previous = remember(id, initialSsid) { runCatching { service.niuJoinStore.read(id) } }
    var name by remember(id, initialSsid) {
        val prefill = initialSsid?.trim()?.takeIf { it.isNotEmpty() && it != NIU_SSID_EXAMPLE }
        mutableStateOf(prefill ?: niuSuggestedSsid(id, previous.getOrNull()?.name,
            previous.isFailure || service.niuJoinStore.exampleHidden(id),
            if (id.endsWith("." + NiuConnectionMode.DASHBOARD_WIFI.name)) currentDashboardSsid(service) else null))
    }
    var password by remember(id, initialSsid) { mutableStateOf("") }
    var open by remember(id, initialSsid) {
        mutableStateOf(initialSsid == null && previous.getOrNull()?.password?.isEmpty() == true)
    }
    var issue by remember(id) { mutableStateOf(if (previous.isFailure) "请重新配置或移除无法读取的预设" else "") }
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val required = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES
            else Manifest.permission.ACCESS_FINE_LOCATION
        if (it[required] == true) dismiss()
        else issue = "预设已保存。请允许附近设备或定位权限，或选择仅使用当前网络。"
    }
    var scan by remember(id) { mutableStateOf(false) }
    if (scan) {
        InstrumentQrDialog(onUseWifi = { qr ->
            name = qr.ssid
            password = qr.password
            open = false
            issue = if (qr.password.isEmpty()) "未提供密码，请核实后填写或手动选择开放网络。" else ""
            scan = false
        }) { scan = false }
        return
    }
    NiuPresetDialog(
        title = "仪表 Wi-Fi 设置",
        onDismissRequest = dismiss,
        confirmText = "保存并启用",
        onConfirm = {
            val saved = previous.getOrNull()?.takeIf { it.name == name }?.password.orEmpty()
            val profile = NiuJoinProfile(name, if (open) "" else password.ifEmpty { saved })
            if (name == NIU_SSID_EXAMPLE) {
                issue = "请填写实际 Wi-Fi 名称"
            } else if (!profile.valid() || (!open && profile.password.isEmpty())) {
                issue = "名称限 1–32 字节，WPA2 密码限 8–63 个可打印 ASCII 字符"
            } else if (runCatching {
                    service.niuJoinStore.save(id, profile)
                    if (niuHistorySaveAllowed(id)) service.niuJoinStore.rememberProfile(id, profile)
                }.isFailure) {
                issue = "无法加密保存，请使用系统 Wi-Fi 设置"
            } else {
                service.notifyNiuPresetSelectionChanged()
                permissions.launch(if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
                    else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
            }
        },
    ) {
        val fieldColors = OutlinedTextFieldDefaults.colors(
            focusedTextColor = MaterialTheme.colorScheme.onSurface,
            unfocusedTextColor = MaterialTheme.colorScheme.onSurface,
            focusedContainerColor = MaterialTheme.colorScheme.surface,
            unfocusedContainerColor = MaterialTheme.colorScheme.surface,
            cursorColor = MaterialTheme.colorScheme.primary,
            focusedBorderColor = MaterialTheme.colorScheme.primary,
            unfocusedBorderColor = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.9f),
            focusedLabelColor = MaterialTheme.colorScheme.primary,
            unfocusedLabelColor = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text("仅用于当前小牛车型和连接方式。系统可能要求确认。密码由 Android 密钥库保护，不会写入车辆。",
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        TextButton(onClick = { scan = true }) { Text("从 Wi-Fi 二维码填入") }
        OutlinedTextField(name, {
            if (it.isEmpty()) service.niuJoinStore.hideExample(id)
            name = it
            issue = ""
        }, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
            label = { Text("准确的 Wi-Fi 名称") }, singleLine = true, colors = fieldColors)
        if (name == NIU_SSID_EXAMPLE) Text("请将 XXXXXX 换成仪表实际后缀，或清空后输入完整名称。")
        val stored = previous.getOrNull()
        val reusing = stored != null && stored.name == name && stored.password.isNotEmpty()
        if (!open) OutlinedTextField(password, { password = it },
            modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
            label = { Text(if (reusing) "WPA2 密码（留空保留已保存的密码）" else "WPA2 密码") },
            singleLine = true, visualTransformation = PasswordVisualTransformation(), colors = fieldColors)
        TextButton(onClick = { open = !open }) { Text(if (open) "✓ 开放网络" else "使用开放网络") }
        if (issue.isNotEmpty()) Text(issue, color = MaterialTheme.colorScheme.error)
        TextButton(onClick = {
            val removedName = previous.getOrNull()?.name ?: name
            val clearHiddenDashboardHistory = niuJoinModeForKey(id) == NiuConnectionMode.DASHBOARD_WIFI
            val deleted = runCatching {
                service.niuJoinStore.hideExample(id)
                if (!service.niuJoinStore.deletePreset(id, removedName, clearAllHistory = clearHiddenDashboardHistory)) {
                    error("delete failed")
                }
            }.isSuccess
            if (deleted) {
                service.notifyNiuPresetSelectionChanged()
                dismiss()
            } else issue = "无法删除本机预设或同名历史，请重试。"
        }) { Text("移除预设，仅使用当前网络") }
    }
}

/** Optional capability on the same authorized source that owns projection status.
 * Implementations must check generation and navigation availability at write time,
 * respect the timeout and report only the matching vehicle acknowledgement. */
internal enum class NiuNetworkWaitRoute(val budgetMs: Long) {
    HOTSPOT(20_000L), FX_HOTSPOT(NIU_FX_HOTSPOT_POLL_BUDGET_MS), TCP(15_000L);

    fun delayMs(first: Boolean): Long = when (this) {
        HOTSPOT -> 1_000L
        FX_HOTSPOT -> NIU_FX_HOTSPOT_POLL_INTERVAL_MS
        TCP -> if (first) 2_000L else 500L
    }
}

internal interface NiuAuthorizedNetworkSetup {
    val networkWaitRoute: NiuNetworkWaitRoute get() = NiuNetworkWaitRoute.HOTSPOT
    /** Non-null only when this live setup supports FX phone-hotspot compatibility polling. */
    val fxNetworkWaitRoute: NiuNetworkWaitRoute? get() = null
    val setupVehicleName: String
    /** Canonical digest of the authorized BLE peer bound to this setup capability. */
    val setupDeviceDigest: String? get() = null
    /** Negotiated BLE protocol version for this setup capability, checked separately from mode. */
    val setupProtocolVersion: Int? get() = null
    val hotspotV21Upgrade: Boolean get() = false
    val upgradeMode: NiuConnectionMode get() = NiuConnectionMode.PHONE_HOTSPOT
    /** True only while the bound BLE link still has notifications listening and live context. */
    val notificationsAvailable: Boolean get() = true
    fun supportsSetup(mode: NiuConnectionMode): Boolean
    /** Precise user-facing reason when setup cannot be submitted; null when it can. */
    fun setupBlockReason(mode: NiuConnectionMode): String? = null
    fun submitNetwork(request: NiuNetworkRequest, generation: Long, timeoutMillis: Long): NiuNetworkReply
    /** Attempt-scoped FX polling token; zero/legacy implementations keep returning zero. */
    fun beginFxPhoneAttempt(): Long = 0L
    fun endFxPhoneAttempt(token: Long) = Unit
    fun pollFxPhoneStatus(token: Long, timeoutMillis: Long): NiuAuthorizedProjectionStatusReply? = null
}

/**
 * Business operations of one already authenticated BLE session. The owner must
 * check generation and the idle navigation slot again at the actual write, and
 * return only the matching vehicle response, never a local GATT write result.
 */
internal interface NiuHotspotBusiness {
    val dashboardSetup: Boolean get() = false
    val canPrepareDashboard: Boolean get() = false
    fun prepareDashboard(generation: Long, timeoutMs: Long): NiuNetworkReply = NiuNetworkReply.Rejected
    val vehicleName: String
    val generation: Long
    val supportsVehicleNetwork: Boolean?
    val deviceDigest: String? get() = null
    val protocolVersion: Int? get() = null
    /** Overridden by the live controller-backed implementation; fakes inherit authorization. */
    val notificationsAvailable: Boolean get() = authorized()
    /** True only for an authorized v20/v21 session that can use the FX phone compatibility flow. */
    val supportsFxPhoneHotspot: Boolean get() = false
    fun authorized(): Boolean
    fun navigationIdle(): Boolean
    fun startHotConfig(profile: NiuJoinProfile, type: Int, generation: Long, timeoutMs: Long): NiuNetworkReply
    fun startVehicleNetwork(profile: NiuJoinProfile, generation: Long, timeoutMs: Long): NiuNetworkReply
    fun startHotConfigGuarded(
        profile: NiuJoinProfile,
        type: Int,
        generation: Long,
        timeoutMs: Long,
        stillValid: () -> Boolean,
    ): NiuNetworkReply = if (stillValid()) startHotConfig(profile, type, generation, timeoutMs)
        else NiuNetworkReply.Rejected
    fun startVehicleNetworkGuarded(
        profile: NiuJoinProfile,
        generation: Long,
        timeoutMs: Long,
        stillValid: () -> Boolean,
    ): NiuNetworkReply = if (stillValid()) startVehicleNetwork(profile, generation, timeoutMs)
        else NiuNetworkReply.Rejected
    fun startFxPhoneHotspotGuarded(
        profile: NiuJoinProfile,
        generation: Long,
        timeoutMs: Long,
        stillValid: () -> Boolean,
    ): NiuNetworkReply = NiuNetworkReply.Rejected
    fun readHotspotStatus(generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply?
    fun readTcpStatus(type: Int, generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply?
    fun readFxHotspotStatus(generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply? = null
    /** Ends the attempt-scoped late-challenge allowance when FX polling stops or is cancelled. */
    fun endFxHotspotAttempt(generation: Long) = Unit
}

/** Register as the authorized projection source only when the negotiated SDK
 * supplies the business operations above. Never use a cloud flag as authorization. */
internal class NiuHotspotAdapter(private val link: NiuHotspotBusiness) :
    NiuAuthorizedProjectionEventSource, NiuAuthorizedNetworkSetup {
    @Volatile private var stopped = false
    private val stateLock = Any()
    private var submitting = false
    @Volatile private var lastPhoneRoute: NiuNetworkWaitRoute? = null
    private var nextFxPollToken = 0L
    private var activeFxPollToken = 0L
    private var activeFxPollGeneration = -1L

    override fun stop() {
        val wasActive = synchronized(stateLock) {
            val active = activeFxPollToken > 0L
            stopped = true
            activeFxPollToken = 0L
            activeFxPollGeneration = -1L
            active
        }
        if (wasActive) runCatching { link.endFxHotspotAttempt(bound) }
    }

    private val bound = link.generation
    private val vehicleNetwork = link.supportsVehicleNetwork
    override val setupVehicleName = link.vehicleName
    override val setupDeviceDigest: String? = link.deviceDigest
    override val setupProtocolVersion: Int? = link.protocolVersion
    override val upgradeMode = if (link.dashboardSetup) NiuConnectionMode.DASHBOARD_WIFI else NiuConnectionMode.PHONE_HOTSPOT
    override val hotspotV21Upgrade: Boolean = (link as? NiuFxPhoneHotspot)?.hotspotV21Upgrade == true
    override val notificationsAvailable: Boolean
        get() = !stopped && runCatching { link.notificationsAvailable }.getOrDefault(false)
    override val networkWaitRoute = if (vehicleNetwork == false) NiuNetworkWaitRoute.TCP else NiuNetworkWaitRoute.HOTSPOT
    internal val fxPhoneHotspotCapable: Boolean
        get() = !stopped && link.supportsFxPhoneHotspot && setupProtocolVersion in setOf(20, 21)
    override val fxNetworkWaitRoute: NiuNetworkWaitRoute?
        get() = if (fxPhoneHotspotCapable) NiuNetworkWaitRoute.FX_HOTSPOT else null

    override fun beginFxPhoneAttempt(): Long = synchronized(stateLock) {
        if (!fxPhoneHotspotCapable || setupDeviceDigest != link.deviceDigest || !isAuthorized()) return 0L
        nextFxPollToken = if (nextFxPollToken == Long.MAX_VALUE) 1L else nextFxPollToken + 1L
        activeFxPollToken = nextFxPollToken
        activeFxPollGeneration = bound
        activeFxPollToken
    }

    override fun endFxPhoneAttempt(token: Long) {
        val ended = synchronized(stateLock) {
            if (token <= 0L || token != activeFxPollToken) false
            else {
                activeFxPollToken = 0L
                activeFxPollGeneration = -1L
                true
            }
        }
        if (ended) runCatching { link.endFxHotspotAttempt(bound) }
    }

    override fun pollFxPhoneStatus(
        token: Long,
        timeoutMillis: Long,
    ): NiuAuthorizedProjectionStatusReply? {
        synchronized(stateLock) {
            if (token <= 0L || token != activeFxPollToken || activeFxPollGeneration != bound ||
                timeoutMillis <= 0L || !fxPhoneHotspotCapable || !isAuthorized() || !link.navigationIdle() ||
                submitting) {
                return null
            }
        }
        // GATT query waits for main callbacks; never hold stateLock across this blocking call.
        val reply = link.readFxHotspotStatus(bound, timeoutMillis) ?: return null
        synchronized(stateLock) {
            if (token != activeFxPollToken || activeFxPollGeneration != bound || !isAuthorized() ||
                !link.navigationIdle() || reply.generation != bound) return null
        }
        return reply
    }

    override fun activeGeneration() = bound
    override fun isAuthorized() = !stopped && bound > 0 && link.authorized() && link.generation == bound &&
        setupVehicleName.isNotBlank() && setupVehicleName == link.vehicleName &&
        vehicleNetwork != null && vehicleNetwork == link.supportsVehicleNetwork &&
        setupDeviceDigest == link.deviceDigest && notificationsAvailable
    override fun isTcpReady(rawStatus: Int) = rawStatus == 2
    override fun supportsSetup(mode: NiuConnectionMode) = isAuthorized() && link.navigationIdle() &&
        (!link.dashboardSetup || mode == NiuConnectionMode.DASHBOARD_WIFI) &&
        (!hotspotV21Upgrade || mode == upgradeMode) &&
        (mode == NiuConnectionMode.PHONE_HOTSPOT ||
            (mode == NiuConnectionMode.DASHBOARD_WIFI && link.canPrepareDashboard) ||
            (mode == NiuConnectionMode.CONFIGURED_NETWORK && vehicleNetwork == true))

    override fun setupBlockReason(mode: NiuConnectionMode): String? {
        val block: String? = try {
            when {
                stopped || bound <= 0L || !link.authorized() || link.generation != bound ->
                    "车辆授权会话已失效、未开启通知或已变化，未发送网络信息。"
                setupVehicleName.isBlank() || setupVehicleName != link.vehicleName ||
                    setupDeviceDigest != link.deviceDigest ->
                    "当前账户车辆或所选蓝牙设备与授权会话不匹配，未发送网络信息。"
                vehicleNetwork == null ->
                    "车辆配网能力未知（未声明 sup_conf_network），未发送网络信息。"
                !link.navigationIdle() ->
                    "车辆导航或投屏正忙，暂不能提交配网，未发送网络信息。"
                link.dashboardSetup && mode != NiuConnectionMode.DASHBOARD_WIFI ->
                    "本次授权仅可用于兼容 Wi-Fi。"
                hotspotV21Upgrade && mode != upgradeMode -> "本次 v21 授权与连接方式不一致。"
                mode == NiuConnectionMode.PHONE_HOTSPOT -> null
                mode == NiuConnectionMode.DASHBOARD_WIFI ->
                    if (link.canPrepareDashboard) null
                    else "当前车辆会话不支持请求仪表热点，未发送网络信息。"
                mode == NiuConnectionMode.CONFIGURED_NETWORK ->
                    if (vehicleNetwork == true) null
                    else "车辆未声明支持已配置网络（sup_conf_network=false），仅支持手机热点，未发送网络信息。"
                else -> "当前连接方式不支持车辆配网，未发送网络信息。"
            }
        } catch (_: Exception) {
            "车辆配网会话不可用，未发送网络信息。"
        }
        return block
    }

    override fun submitNetwork(request: NiuNetworkRequest, generation: Long, timeoutMillis: Long): NiuNetworkReply {
        synchronized(stateLock) {
            if (submitting) return NiuNetworkReply.Rejected
            submitting = true
            lastPhoneRoute = null
        }
        try {
            return submitNetworkInternal(request, generation, timeoutMillis)
        } finally {
            synchronized(stateLock) { submitting = false }
        }
    }

    private fun submitNetworkInternal(
        request: NiuNetworkRequest,
        generation: Long,
        timeoutMillis: Long,
    ): NiuNetworkReply {
        if (request === NiuNetworkRequest.PrepareDashboard) {
            val mode = NiuConnectionMode.DASHBOARD_WIFI
            if (generation != bound || timeoutMillis <= 0 || !supportsSetup(mode)) return NiuNetworkReply.Rejected
            val reply = link.prepareDashboard(bound, timeoutMillis)
            return if (supportsSetup(mode)) reply else NiuNetworkReply.Rejected
        }
        val (mode, profile) = when (request) {
            is NiuNetworkRequest.JoinPhoneHotspot -> NiuConnectionMode.PHONE_HOTSPOT to request.profile
            is NiuNetworkRequest.JoinConfiguredNetwork -> NiuConnectionMode.CONFIGURED_NETWORK to request.profile
            else -> return NiuNetworkReply.Rejected
        }
        if (generation != bound || timeoutMillis <= 0 || !profile.valid() || profile.password.isEmpty() ||
            !supportsSetup(mode)) return NiuNetworkReply.Rejected
        val stillValid: () -> Boolean = when (request) {
            is NiuNetworkRequest.JoinPhoneHotspot -> request.stillValid
            is NiuNetworkRequest.JoinConfiguredNetwork -> request.stillValid
            else -> return NiuNetworkReply.Rejected
        }
        if (!stillValid()) return NiuNetworkReply.Rejected
        val useFxPhone = request is NiuNetworkRequest.JoinPhoneHotspot && request.fxCompatibility &&
            fxPhoneHotspotCapable
        val reply = if (useFxPhone) {
            link.startFxPhoneHotspotGuarded(profile, bound, timeoutMillis, stillValid)
        } else if (request is NiuNetworkRequest.JoinPhoneHotspot) {
            // Phone hotspot always uses the manual/captured field 9 = 1 branch, including
            // v20 NXT Hyper, even when the vehicle also supports configured networks.
            link.startHotConfigGuarded(profile, 1, bound, timeoutMillis, stillValid)
        } else if (vehicleNetwork == true) {
            link.startVehicleNetworkGuarded(profile, bound, timeoutMillis, stillValid)
        } else NiuNetworkReply.Rejected
        if (request is NiuNetworkRequest.JoinPhoneHotspot && stillValid() &&
            (reply === NiuNetworkReply.Accepted || reply === NiuNetworkReply.Observing ||
                reply === NiuNetworkReply.Reusing || useFxPhone && reply === NiuNetworkReply.WriteUnacknowledged)) {
            lastPhoneRoute = if (useFxPhone) NiuNetworkWaitRoute.FX_HOTSPOT else networkWaitRoute
        }
        return if (supportsSetup(mode)) reply else NiuNetworkReply.Rejected
    }

    // Only read the status for the already provisioned branch. Never submit credentials here.
    fun recheckPhoneStatus(
        session: NiuProjectionSessionCoordinator,
        timeoutMs: Long,
        allowMissingPhoneTcp: Boolean = false,
    ): NiuVehicleProjectionInfo? {
        val token = synchronized(stateLock) {
            if (submitting || activeFxPollToken != 0L || session.networkSetup !== this ||
                !supportsSetup(NiuConnectionMode.PHONE_HOTSPOT) || lastPhoneRoute == null) return null
            if (lastPhoneRoute == NiuNetworkWaitRoute.FX_HOTSPOT) {
                beginFxPhoneAttempt().takeIf { it > 0L } ?: return null
            } else 0L
        }
        if (token == 0L) return if (allowMissingPhoneTcp)
            session.queryProjectionInfoAllowMissingPhoneTcp(timeoutMs)
        else session.queryProjectionInfo(timeoutMs)
        return try {
            session.queryFxProjectionInfo(token, timeoutMs, allowMissingPhoneTcp = true)
        } finally {
            endFxPhoneAttempt(token)
        }
    }

    @Synchronized override fun requestProjectionStatus(timeoutMillis: Long): NiuAuthorizedProjectionStatusReply? {
        if (!isAuthorized() || timeoutMillis <= 0) return null
        if (!link.navigationIdle()) return NiuAuthorizedProjectionStatusReply(bound, NiuProjectionNavigationReply.BUSY, byteArrayOf())
        val reply = when (networkWaitRoute) {
            NiuNetworkWaitRoute.HOTSPOT -> link.readHotspotStatus(bound, timeoutMillis)
            NiuNetworkWaitRoute.FX_HOTSPOT -> link.readFxHotspotStatus(bound, timeoutMillis)
            NiuNetworkWaitRoute.TCP -> link.readTcpStatus(1, bound, timeoutMillis)
        }
        return reply?.takeIf { it.generation == bound && isAuthorized() && link.navigationIdle() }
    }

    // The dashboard's own AP TCP service is always read through the TCP route. It must
    // never be polled through the hotspot status method, even when the vehicle supports
    // configuring another network. Reads reuse the same authorized snapshot query.
    val compatibleDashboard get() = link.dashboardSetup
    @Volatile var dashboardServer: NiuIpv4? = null
        private set

    fun dashboardStatus(timeoutMillis: Long): NiuDashboardStatus? = readDashboard(timeoutMillis).status

    @Synchronized fun readDashboard(timeoutMillis: Long): NiuDashboardRead {
        val blocked = NiuDashboardRead(null, blocked = true)
        if (!link.dashboardSetup || timeoutMillis <= 0 || !supportsSetup(NiuConnectionMode.DASHBOARD_WIFI)) return blocked
        val reply = link.readTcpStatus(1, bound, timeoutMillis) ?: return NiuDashboardRead(null)
        if (reply.generation != bound || !isAuthorized() || !link.navigationIdle() ||
            reply.navigation != NiuProjectionNavigationReply.ALLOWED_IDLE) return blocked
        val status = NiuDashboardStatus.parse(reply.data)
        dashboardServer = status?.takeIf { it.ready }?.server
        NiuBleDiagnosticLog.shared().record("兼容 Wi-Fi · 仪表 TCP " + (status?.tcp ?: "状态无效") +
            " · 地址有效 " + (dashboardServer != null))
        return NiuDashboardRead(status, blocked = status == null && reply.data.size == 40 &&
            (4..7).any { reply.data[it] != 0.toByte() })
    }

    @Synchronized fun dashboardTcpReady(timeoutMillis: Long): Boolean {
        if (link.dashboardSetup) return dashboardStatus(timeoutMillis)?.ready == true
        if (timeoutMillis <= 0 || !supportsSetup(NiuConnectionMode.DASHBOARD_WIFI)) return false
        if (!isAuthorized() || !link.navigationIdle()) return false
        val reply = link.readTcpStatus(1, bound, timeoutMillis) ?: return false
        if (reply.generation != bound || !isAuthorized() || !link.navigationIdle()) return false
        if (reply.navigation != NiuProjectionNavigationReply.ALLOWED_IDLE) return false
        var tcpRaw: Int? = null
        var hotspotState = NiuVehicleHotspotState.UNKNOWN
        var structurallyValid = false
        niuDecodeProjectionStatus(niuStatusField(reply.data) ?: reply.data, onFieldsValid = { state, tcp ->
            structurallyValid = true
            hotspotState = state
            tcpRaw = tcp
        })
        // Dashboard AP TCP-only snapshots without vehicle hotspot fields or IPv4 are valid
        // (the AP route has its own target), but an explicit hotspot failure state 2 or a
        // structurally invalid snapshot must never be reported as TCP ready.
        return structurallyValid && hotspotState != NiuVehicleHotspotState.FAILED && tcpRaw == 2
    }
}

internal sealed interface NiuNetworkRequest {
    data object PrepareDashboard : NiuNetworkRequest
    class JoinPhoneHotspot(
        val profile: NiuJoinProfile,
        val stillValid: () -> Boolean = { true },
    ) : NiuNetworkRequest {
        /** Selected at request time from FX Pro 2025 + Phone hotspot only. */
        internal var fxCompatibility: Boolean = false
    }
    class JoinConfiguredNetwork(
        val profile: NiuJoinProfile,
        val stillValid: () -> Boolean = { true },
    ) : NiuNetworkRequest
}

internal sealed interface NiuNetworkReply {
    class DashboardReady(val profile: NiuJoinProfile) : NiuNetworkReply
    data object DashboardRequested : NiuNetworkReply
    // These two preflight results require fresh status reads. Neither sent credentials.
    data object Observing : NiuNetworkReply
    data object Reusing : NiuNetworkReply
    data object ChannelOccupied : NiuNetworkReply
    data object BluetoothOccupied : NiuNetworkReply
    data class StatusCode(val code: Int) : NiuNetworkReply
    data class Abnormal(val code: Int) : NiuNetworkReply
    data object Accepted : NiuNetworkReply
    /** FX setup frame was written, but no 0x93 acknowledgement arrived; read-only verification only. */
    data object WriteUnacknowledged : NiuNetworkReply
    data object Rejected : NiuNetworkReply
}

/** Fixed, redacted labels for the shared diagnostic log; never include profile fields. */
internal fun niuNetworkReplyLogLabel(reply: NiuNetworkReply): String = when (reply) {
    is NiuNetworkReply.DashboardReady -> "DashboardReady"
    NiuNetworkReply.DashboardRequested -> "DashboardRequested"
    NiuNetworkReply.Observing -> "Observing"
    NiuNetworkReply.Reusing -> "Reusing"
    NiuNetworkReply.ChannelOccupied -> "ChannelOccupied"
    NiuNetworkReply.BluetoothOccupied -> "BluetoothOccupied"
    is NiuNetworkReply.StatusCode -> "StatusCode=${reply.code}"
    is NiuNetworkReply.Abnormal -> "Abnormal=${reply.code}"
    NiuNetworkReply.Accepted -> "Accepted"
    NiuNetworkReply.WriteUnacknowledged -> "WriteUnacknowledged"
    NiuNetworkReply.Rejected -> "Rejected"
}

/** Fixed, session-scoped, redacted Chinese stage diagnostics for the three Wi-Fi setup flows. */
internal enum class NiuWifiDiagnosticStage(val title: String) {
    BLUETOOTH("蓝牙准备"),
    AUTHORIZATION("车辆授权"),
    CONFIG_SUBMIT("配置提交"),
    INBOUND("仪表入网"),
    IP("仪表 IP"),
    TCP("TCP 服务"),
    FIRST_FRAME("首帧启动请求"),
}

/**
 * One setup session's diagnostics. Every line is redacted by construction (fixed labels and
 * caller notes only) and carries a local session number. Once failed/cancelled/finished, late
 * callbacks from that session are ignored so an old flow can never write into the new one.
 */
internal class NiuWifiSessionDiagnostics(
    private val log: NiuBleDiagnosticLog,
    val mode: NiuConnectionMode,
    val sessionId: Long,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private val startedAt = clock()
    private var stageStartedAt = startedAt
    private var current: NiuWifiDiagnosticStage? = null
    private var finished = false
    private val visitedStages = mutableSetOf<NiuWifiDiagnosticStage>()

    private fun prefix() = "配网诊断[${mode.name} · 会话#$sessionId]"
    private fun safeNote(note: String) = NiuBleDiagnosticLog.sanitize(note)
    private fun totalMs(now: Long) = (now - startedAt).coerceAtLeast(0L)
    private fun stageMs(now: Long) = (now - stageStartedAt).coerceAtLeast(0L)

    @Synchronized fun active(): Boolean = !finished

    @Synchronized fun visited(stage: NiuWifiDiagnosticStage): Boolean = stage in visitedStages

    @Synchronized fun stage(stage: NiuWifiDiagnosticStage, note: String = "") {
        if (finished) return
        val now = clock()
        val clean = safeNote(note)
        val extra = if (clean.isBlank()) "" else " · $clean"
        if (current === stage) {
            log.record(
                "${prefix()} · ${stage.title}$extra · 当前阶段已耗时 ${stageMs(now)} ms · 总耗时 ${totalMs(now)} ms",
            )
            return
        }
        current?.let { previous ->
            // Attribute elapsed time to the completed stage, never to the stage just entered.
            log.record(
                "${prefix()} · ${previous.title} · 阶段完成 · 阶段耗时 ${stageMs(now)} ms · 总耗时 ${totalMs(now)} ms",
            )
        }
        current = stage
        stageStartedAt = now
        visitedStages += stage
        log.record("${prefix()} · ${stage.title}$extra · 阶段开始 · 总耗时 ${totalMs(now)} ms")
    }

    /** Emits a stage only the first time it is observed in this session. */
    @Synchronized fun once(stage: NiuWifiDiagnosticStage, note: String = "") {
        if (finished || stage in visitedStages) return
        stage(stage, note)
    }

    @Synchronized fun detail(note: String) {
        if (finished) return
        val now = clock()
        val name = current?.title ?: "准备"
        log.record(
            "${prefix()} · $name · ${safeNote(note)} · 当前阶段已耗时 ${stageMs(now)} ms · 总耗时 ${totalMs(now)} ms",
        )
    }

    @Synchronized fun finish(note: String) {
        if (finished) return
        val now = clock()
        finished = true
        val name = current?.title ?: "准备"
        log.record(
            "${prefix()} · 流程结束 · 最后阶段 $name · 阶段耗时 ${stageMs(now)} ms · ${safeNote(note)} · 总耗时 ${totalMs(now)} ms",
        )
    }

    @Synchronized fun fail(note: String) {
        if (finished) return
        val now = clock()
        finished = true
        val name = current?.title ?: "准备"
        log.record(
            "${prefix()} · 失败位置：$name · ${safeNote(note)} · 阶段耗时 ${stageMs(now)} ms · 总耗时 ${totalMs(now)} ms",
        )
    }

    @Synchronized fun cancel(note: String) {
        if (finished) return
        val now = clock()
        finished = true
        val name = current?.title ?: "准备"
        log.record(
            "${prefix()} · 取消位置：$name · ${safeNote(note)} · 阶段耗时 ${stageMs(now)} ms · 总耗时 ${totalMs(now)} ms",
        )
    }
}

/** Reply meaning for one mode. Unknown status is read-only: it is never an explicit acceptance. */
internal enum class NiuReplyClass { ACCEPTED, REUSED, UNACKNOWLEDGED, PREFLIGHT_ONLY, UNKNOWN, BUSY, ABNORMAL, REJECTED }

internal fun niuReplyClass(mode: NiuConnectionMode, reply: NiuNetworkReply): NiuReplyClass = when (mode) {
    NiuConnectionMode.DASHBOARD_WIFI -> when (reply) {
        NiuNetworkReply.DashboardRequested -> NiuReplyClass.ACCEPTED
        is NiuNetworkReply.DashboardReady -> NiuReplyClass.ACCEPTED
        NiuNetworkReply.Observing, NiuNetworkReply.Reusing -> NiuReplyClass.PREFLIGHT_ONLY
        is NiuNetworkReply.StatusCode -> NiuReplyClass.UNKNOWN
        NiuNetworkReply.ChannelOccupied, NiuNetworkReply.BluetoothOccupied -> NiuReplyClass.BUSY
        is NiuNetworkReply.Abnormal -> NiuReplyClass.ABNORMAL
        else -> NiuReplyClass.REJECTED
    }
    NiuConnectionMode.WIFI_DIRECT_P2P -> NiuReplyClass.REJECTED
    NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK -> when (reply) {
        NiuNetworkReply.Accepted -> NiuReplyClass.ACCEPTED
        NiuNetworkReply.Reusing -> NiuReplyClass.REUSED
        NiuNetworkReply.WriteUnacknowledged -> if (mode == NiuConnectionMode.PHONE_HOTSPOT)
            NiuReplyClass.UNACKNOWLEDGED else NiuReplyClass.REJECTED
        NiuNetworkReply.Observing -> NiuReplyClass.PREFLIGHT_ONLY
        is NiuNetworkReply.StatusCode -> NiuReplyClass.UNKNOWN
        NiuNetworkReply.ChannelOccupied, NiuNetworkReply.BluetoothOccupied -> NiuReplyClass.BUSY
        is NiuNetworkReply.Abnormal -> NiuReplyClass.ABNORMAL
        else -> NiuReplyClass.REJECTED
    }
}

internal fun niuSetupReplyAllowsStart(
    reply: NiuReplyClass, mode: NiuConnectionMode, fxPhoneCompatibility: Boolean, freshReady: Boolean,
): Boolean = when (reply) {
    NiuReplyClass.ACCEPTED, NiuReplyClass.REUSED -> true
    NiuReplyClass.UNACKNOWLEDGED ->
        mode == NiuConnectionMode.PHONE_HOTSPOT && fxPhoneCompatibility && freshReady
    else -> false
}

/** Every condition must be rechecked immediately before the single post-setup launch. */
internal data class NiuAutoStartCheck(
    val requested: Boolean,
    val userConfirmed: Boolean,
    val pageActive: Boolean,
    val live: Boolean,
    val sameVehicle: Boolean,
    val sameModel: Boolean,
    val sameMode: Boolean,
    val samePreset: Boolean,
    val sameGeneration: Boolean,
    val noConflict: Boolean,
    val replyAllowsStart: Boolean,
    val freshStatusReady: Boolean,
    val ipMatchesLocalSubnet: Boolean,
    val routeMatches: Boolean,
    val dashboardPresetJoined: Boolean = true,
    val alreadyStarted: Boolean = false,
)

internal fun niuAutoStartAllowed(check: NiuAutoStartCheck): Boolean =
    check.requested && check.userConfirmed && check.pageActive && check.live && check.sameVehicle &&
        check.sameModel && check.sameMode && check.samePreset && check.sameGeneration &&
        check.noConflict && check.replyAllowsStart && check.freshStatusReady &&
        check.ipMatchesLocalSubnet && check.routeMatches && check.dashboardPresetJoined &&
        !check.alreadyStarted

internal class NiuAutoStartGate {
    private var consumed = false
    val used get() = consumed

    @Synchronized
    fun consume(check: NiuAutoStartCheck): Boolean {
        if (consumed) return false
        consumed = true
        return niuAutoStartAllowed(check)
    }
}

/** Only validated BLE abnormal frames may map these raw hex error values. */
internal fun niuBleErrorLabel(raw: Int): String? = when (raw) {
    0x04 -> "蓝牙业务超时"
    0x08 -> "帧结构异常"
    0x10 -> "无数据"
    0x20 -> "指令未定义"
    else -> null
}

internal fun niuAbnormalReplyMessage(raw: Int): String {
    val label = niuBleErrorLabel(raw) ?: "未定义的异常"
    return "仪表异常回执：$label（原始值 0x${raw.toString(16).uppercase().padStart(2, '0')} / $raw），" +
        "未获配网确认，未启动投屏。"
}

internal enum class NiuSetupProfileOrigin { MANUAL, PRESET, HISTORY }

/**
 * A submitted profile may come from local encrypted storage only when that exact entry is
 * still present. Phone hotspot has no preset key and accepts only this-session manual input;
 * configured network also accepts explicit manual/QR input without reading or writing presets.
 */
internal fun niuSetupProfileSourceAllowed(
    mode: NiuConnectionMode,
    hasJoinKey: Boolean,
    profileValid: Boolean,
    origin: NiuSetupProfileOrigin,
    singlePresetMatches: Boolean,
    historyMatches: Boolean,
): Boolean {
    if (!profileValid) return false
    return when (mode) {
        NiuConnectionMode.PHONE_HOTSPOT -> origin == NiuSetupProfileOrigin.MANUAL
        NiuConnectionMode.CONFIGURED_NETWORK -> when (origin) {
            NiuSetupProfileOrigin.MANUAL -> true
            NiuSetupProfileOrigin.PRESET -> hasJoinKey && singlePresetMatches
            NiuSetupProfileOrigin.HISTORY -> hasJoinKey && historyMatches
        }
        else -> false
    }
}

internal data class NiuWifiScanEntry(val ssid: String, val rssi: Int)

/** Recent scan results for explicit user choice only; never modifies a valid SSID. */
internal fun niuNearbyWifiResults(entries: List<NiuWifiScanEntry>): List<NiuWifiScanEntry> =
    entries.asSequence()
        .filter { entry ->
            val ssid = entry.ssid
            !ssid.isBlank() && !ssid.equals("unknown", ignoreCase = true) &&
                !ssid.startsWith("<unknown", ignoreCase = true) &&
                NiuJoinProfile(ssid, "").valid()
        }
        .groupBy { it.ssid }
        .values
        .map { group -> group.maxByOrNull { it.rssi }!! }
        .sortedWith(compareByDescending<NiuWifiScanEntry> { it.rssi }.thenBy { it.ssid })

internal data class NiuSetupStartPlan(
    val ready: Boolean,
    val message: String = "",
    val noConflict: Boolean = false,
    val addressMatches: Boolean = false,
    val routeMatches: Boolean = false,
)

internal class NiuNetworkSetupAttempt(
    val session: NiuAuthorizedVehicleProjectionSession,
    val mode: NiuConnectionMode,
    val model: InstrumentModel,
    val setup: NiuAuthorizedNetworkSetup,
    private val identityCheck: () -> Boolean = { true },
) {
    val generation = session.generation()
    val vehicle = setup.setupVehicleName
    private val fxCompatibility = niuPhoneHotspotCompatibility(model, mode) &&
        setup.fxNetworkWaitRoute == NiuNetworkWaitRoute.FX_HOTSPOT
    /** NXT Hyper v20 phone status may carry only the IPv4 tag, without TCP/hotspot tags. */
    private val allowMissingPhoneTcpStatus = mode == NiuConnectionMode.PHONE_HOTSPOT &&
        niuPhoneHotspotCaptureModel(model)
    /** Wait route is bound to this attempt's mode; dashboard AP never waits on hotspot polls. */
    val waitRoute: NiuNetworkWaitRoute = when {
        mode == NiuConnectionMode.DASHBOARD_WIFI -> NiuNetworkWaitRoute.TCP
        fxCompatibility -> NiuNetworkWaitRoute.FX_HOTSPOT
        else -> setup.networkWaitRoute
    }
    private var fxPollToken = 0L
    val fxPhoneCompatibility: Boolean get() = fxCompatibility && fxPollToken > 0L
    private var submitted = false
    private var completed = false
    var accepted = false
        private set
    /** Opaque in-memory identity of the system-created hotspot used for this attempt, never credentials. */
    internal var requestedTempHotspotId: Long? = null
        private set
    internal var discoveredPeers: NiuPhonePeers? = null
    internal var confirmedAddress: NiuIpv4? = null
    internal var confirmedInfo: NiuVehicleProjectionInfo? = null
    internal var dashboardJoined = false

    internal fun endFxPolling() {
        val token = fxPollToken
        fxPollToken = 0L
        if (token > 0L) setup.endFxPhoneAttempt(token)
    }

    /** Reauthorization may resume status reads only. No credential request is created. */
    fun resumePhonePolling(previous: NiuNetworkSetupAttempt, current: NiuAuthorizedVehicleProjectionSession?): Boolean {
        if (submitted || !fxCompatibility || !previous.accepted || !previous.fxPhoneCompatibility ||
            previous.mode != mode || previous.model != model || previous.vehicle != vehicle ||
            previous.setup.setupDeviceDigest == null || previous.setup.setupDeviceDigest != setup.setupDeviceDigest ||
            previous.session === session || !live(current)) return false
        val token = setup.beginFxPhoneAttempt()
        if (token <= 0L) return false
        fxPollToken = token
        requestedTempHotspotId = previous.requestedTempHotspotId
        submitted = true
        completed = true
        accepted = true
        previous.endFxPolling()
        return true
    }

    /** Attempt-scoped projection query: FX uses its fixed frame only while this attempt token lives. */
    fun queryProjectionStatus(timeoutMillis: Long, allowProbe: Boolean = false): NiuVehicleProjectionInfo? {
        val token = fxPollToken
        val coordinator = session as? NiuProjectionSessionCoordinator
        return if (token > 0L && coordinator != null) {
            coordinator.queryFxProjectionInfo(token, timeoutMillis, allowProbe && mode == NiuConnectionMode.PHONE_HOTSPOT)
        } else if (coordinator != null && allowMissingPhoneTcpStatus) {
            coordinator.queryProjectionInfoAllowMissingPhoneTcp(timeoutMillis)
        } else session.queryProjectionInfo(timeoutMillis)
    }

    fun confirmAddress(address: NiuIpv4) {
        if (accepted && (mode == NiuConnectionMode.PHONE_HOTSPOT || mode == NiuConnectionMode.CONFIGURED_NETWORK)) {
            confirmedAddress = address
        }
    }

    fun confirmStatus(info: NiuVehicleProjectionInfo, address: NiuIpv4) {
        if (!accepted || (mode != NiuConnectionMode.PHONE_HOTSPOT &&
                mode != NiuConnectionMode.CONFIGURED_NETWORK)) return
        if (info.canTryTcp(mode) &&
            info.serverAddress == address) {
            confirmedAddress = address
            confirmedInfo = info
        }
    }

    fun confirmDashboardJoined(current: NiuAuthorizedVehicleProjectionSession?): Boolean {
        if (mode != NiuConnectionMode.DASHBOARD_WIFI || !accepted || !live(current)) return false
        dashboardJoined = true
        return true
    }

    fun live(current: NiuAuthorizedVehicleProjectionSession?) = runCatching {
        identityCheck() &&
            generation > 0 && session === current && session.isReady() && session.generation() == generation &&
            vehicle.isNotBlank() && vehicle == setup.setupVehicleName && setup.supportsSetup(mode) &&
            networkSetupFor(session) === setup
    }.getOrDefault(false)

    fun request(
        current: NiuAuthorizedVehicleProjectionSession?,
        profile: NiuJoinProfile?,
        tempHotspotIdentity: Long? = null,
        stillValid: () -> Boolean = { true },
    ): NiuNetworkRequest? {
        if (submitted || !live(current)) return null
        val request = when (mode) {
            NiuConnectionMode.DASHBOARD_WIFI ->
                if (profile == null) NiuNetworkRequest.PrepareDashboard else return null
            NiuConnectionMode.WIFI_DIRECT_P2P -> return null
            else -> {
                if (profile == null || !profile.valid() || profile.password.isEmpty()) return null
                if (mode == NiuConnectionMode.PHONE_HOTSPOT) {
                    requestedTempHotspotId = tempHotspotIdentity?.takeIf { it > 0L }
                    if (fxCompatibility) {
                        val token = setup.beginFxPhoneAttempt()
                        if (token > 0L) fxPollToken = token
                    }
                    NiuNetworkRequest.JoinPhoneHotspot(profile, stillValid).also { request ->
                        request.fxCompatibility = fxPollToken > 0L
                    }
                } else NiuNetworkRequest.JoinConfiguredNetwork(profile, stillValid)
            }
        }
        submitted = true
        return request
    }

    fun resumeDashboard(current: NiuAuthorizedVehicleProjectionSession?): Boolean {
        val adapter = setup as? NiuHotspotAdapter ?: return false
        if (!submitted || completed || mode != NiuConnectionMode.DASHBOARD_WIFI ||
            !adapter.compatibleDashboard || adapter.dashboardServer == null || !live(current)) return false
        completed = true
        accepted = true
        return true
    }

    fun accept(current: NiuAuthorizedVehicleProjectionSession?, reply: NiuNetworkReply): Boolean {
        if (!submitted || completed || !live(current)) return false
        completed = true
        accepted = when (mode) {
            NiuConnectionMode.DASHBOARD_WIFI -> reply === NiuNetworkReply.DashboardRequested ||
                (reply is NiuNetworkReply.DashboardReady && reply.profile.valid() && reply.profile.password.isNotEmpty())
            NiuConnectionMode.PHONE_HOTSPOT -> reply === NiuNetworkReply.Accepted ||
                reply === NiuNetworkReply.Observing || reply === NiuNetworkReply.Reusing ||
                (reply === NiuNetworkReply.WriteUnacknowledged && fxPollToken > 0L)
            NiuConnectionMode.CONFIGURED_NETWORK -> reply === NiuNetworkReply.Accepted ||
                reply === NiuNetworkReply.Observing || reply === NiuNetworkReply.Reusing
            NiuConnectionMode.WIFI_DIRECT_P2P -> false
        }
        // Dashboard read-only verification is handled by the flow but never marks the
        // attempt as vehicle-accepted; it can never join/auto-start from that path.
        return accepted || (mode == NiuConnectionMode.DASHBOARD_WIFI &&
            (reply === NiuNetworkReply.Observing || reply === NiuNetworkReply.Reusing))
    }
}

internal fun networkSetupFor(session: NiuAuthorizedVehicleProjectionSession) =
    (session as? NiuProjectionSessionCoordinator)?.networkSetup ?: session as? NiuAuthorizedNetworkSetup

@Composable
internal fun NiuNetworkSetupDialog(
    service: ProjectionService, model: InstrumentModel, mode: NiuConnectionMode, dismiss: () -> Unit,
    onStartProjection: (() -> Boolean)? = null,
    onOpenBle: (() -> Unit)? = null,
    autoMode: Boolean = false,
    autoProfile: NiuJoinProfile? = null,
    onOpenManualPhoneSettings: (() -> Unit)? = null,
) {
    val appContext = LocalContext.current.applicationContext
    var credentialRefresh by remember(model, mode) { mutableStateOf(0) }
    LaunchedEffect(appContext) {
        withContext(Dispatchers.IO) { NiuKqiCredentialVault.install(appContext) }
        credentialRefresh++
    }
    var attempt by remember(model, mode, credentialRefresh) {
        mutableStateOf(service.newNiuNetworkSetup(model, mode))
    }
    if (mode == NiuConnectionMode.WIFI_DIRECT_P2P) {
        AlertDialog(onDismissRequest = dismiss, title = { Text("车辆 Wi-Fi 配网") },
            text = { Text("当前会话不提供此方式的车辆配网。仪表热点可在「Wi-Fi 管理」中选用。已配置网络可查找或手填仪表 IP。未发送网络信息。") },
            confirmButton = { TextButton(onClick = dismiss) { Text(NiuLoc.pick("关闭", "Close")) } })
        return
    }
    val dashboard = mode == NiuConnectionMode.DASHBOARD_WIFI
    val fxPhone = niuPhoneHotspotCompatibility(model, mode)
    val joinId = niuJoinKey(model, mode)
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val lifecycle = lifecycleOwner.lifecycle
    var lifecycleResumed by remember(model, mode) {
        mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
    }
    var name by remember(model, mode) {
        mutableStateOf(if (autoMode && mode == NiuConnectionMode.PHONE_HOTSPOT) autoProfile?.name.orEmpty() else "")
    }
    var password by remember(model, mode) {
        mutableStateOf(if (autoMode && mode == NiuConnectionMode.PHONE_HOTSPOT) autoProfile?.password.orEmpty() else "")
    }
    var presetOrigin by remember(model, mode) { mutableStateOf<String?>(null) }
    var status by remember(model, mode) { mutableStateOf("") }
    var busy by remember(model, mode) { mutableStateOf(false) }
    var sent by remember(model, mode) { mutableStateOf(false) }
    var readingAddress by remember(model, mode) { mutableStateOf(false) }
    var retryable by remember(model, mode) { mutableStateOf(false) }
    var startAfterSetup by remember(model, mode) { mutableStateOf(autoMode) }
    var pageActive by remember(model, mode) { mutableStateOf(true) }
    var autoStarted by remember(model, mode) { mutableStateOf(false) }
    var scanNetwork by remember(model, mode) { mutableStateOf(false) }
    var presetRefresh by remember(model, mode) { mutableStateOf(0) }
    var configurePreset by remember(model, mode) { mutableStateOf(false) }
    var nearbyResults by remember(model, mode) { mutableStateOf<List<NiuWifiScanEntry>>(emptyList()) }
    var tempHotspotFilledSsid by remember(model, mode) { mutableStateOf<String?>(null) }
    var tempHotspotIssue by remember(model, mode) { mutableStateOf("") }
    LaunchedEffect(tempHotspotIssue) {
        if (tempHotspotIssue.isNotBlank()) service.record("临时热点 · $tempHotspotIssue")
    }
    var blePhase by remember(model, mode) { mutableStateOf<NiuSetupBlePhase?>(null) }
    var bleMessage by remember(model, mode) { mutableStateOf("") }
    var bleLink by remember(model, mode) { mutableStateOf<NiuSetupBleLink?>(null) }
    var pendingJoinPreset by remember(model, mode) { mutableStateOf(false) }
    var pendingDraft by remember(model, mode) { mutableStateOf<NiuSetupDraft?>(null) }
    var autoTempAttempted by remember(model, mode) { mutableStateOf(false) }
    var autoSendTriggered by remember(model, mode) { mutableStateOf(false) }
    var permissionPendingJoin by remember(model, mode) { mutableStateOf(false) }
    var bleAwaitingPermission by remember(model, mode) { mutableStateOf(false) }
    var blePermissionResult by remember(model, mode) { mutableStateOf<Boolean?>(null) }
    var credentialDialog by remember(model, mode) { mutableStateOf(false) }
    var vehicleStatusBusy by remember(model, mode) { mutableStateOf(false) }
    var vehicleStatusText by remember(model, mode) { mutableStateOf("") }
    val wifiDiagSeq = remember(model, mode) { longArrayOf(0L) }
    var wifiDiag by remember(model, mode) { mutableStateOf<NiuWifiSessionDiagnostics?>(null) }
    fun beginWifiDiag(): NiuWifiSessionDiagnostics {
        wifiDiag?.takeIf { it.active() }?.cancel("重新发起或页面状态变化")
        val next = NiuWifiSessionDiagnostics(service.niuBleLog, mode, ++wifiDiagSeq[0])
        wifiDiag = next
        return next
    }
    fun currentWifiDiag(): NiuWifiSessionDiagnostics =
        wifiDiag?.takeIf { it.active() } ?: beginWifiDiag()
    val startGate = remember(model, mode) { NiuAutoStartGate() }
    DisposableEffect(lifecycleOwner, model, mode) {
        val observer = LifecycleEventObserver { _, _ ->
            lifecycleResumed = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            pageActive = false
            wifiDiag?.takeIf { it.active() }?.cancel("离开配网页")
            bleLink?.cancel("已退出配网页，未发送网络信息。")
            bleLink = null
        }
    }
    val boundProfile = remember(model, mode, joinId, presetRefresh) {
        if (dashboard && joinId != null) runCatching { service.niuJoinStore.read(joinId) }.getOrNull() else null
    }
    val localPreset = remember(model, mode, joinId, presetRefresh) {
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK && joinId != null)
            runCatching { service.niuJoinStore.read(joinId) }.getOrNull()
        else null
    }
    var historyVersion by remember(model, mode) { mutableStateOf(0) }
    val localHistory = remember(model, mode, joinId, presetRefresh) {
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK && joinId != null)
            runCatching { service.niuJoinStore.history(joinId) }.getOrDefault(emptyList())
        else emptyList()
    }
    val confirmedHistoryNames = remember(model, mode, joinId, presetRefresh, historyVersion) {
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK && joinId != null)
            service.niuConfirmedHistoryNames(joinId)
        else emptySet()
    }
    val boundInfo = remember(boundProfile) { niuDashboardJoinInfo(boundProfile) }
    val close = {
        pageActive = false
        wifiDiag?.takeIf { it.active() }?.cancel("关闭配网页")
        // Adopted hotspots stay alive for the handoff/retry session; only unused ones are released.
        if (mode == NiuConnectionMode.PHONE_HOTSPOT) service.releaseNiuTempHotspotIfUnused()
        dismiss()
    }
    if (scanNetwork) {
        InstrumentQrDialog(onUseWifi = { qr ->
            scanNetwork = false
            val scanSetup = attempt
            if (scanSetup != null && scanSetup.live(service.setupSession(scanSetup))) {
                name = qr.ssid
                password = qr.password
                presetOrigin = null
                status = "请核对网络名称和车辆，确认后才会发送。"
            } else {
                password = ""
                presetOrigin = null
                status = "车辆会话已变化，请重新打开配网。"
            }
        }) { scanNetwork = false }
        return
    }
    var ap by remember(model, mode) { mutableStateOf<NiuJoinProfile?>(null) }
    val tempHotspot by service.niuTempHotspotState.collectAsState()
    val tempActive = mode == NiuConnectionMode.PHONE_HOTSPOT && tempHotspot is NiuTempHotspotStatus.Ready
    val tempHotspotPermissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val check = niuLocalHotspotPreflight(appContext)
        when (check) {
            NiuLocalHotspotPreflight.READY -> {
                tempHotspotIssue = ""
                service.startNiuTempHotspot(NiuConnectionMode.PHONE_HOTSPOT)
            }
            else -> tempHotspotIssue = check.message
        }
    }
    fun startTempHotspot() {
        when (val check = niuLocalHotspotPreflight(appContext)) {
            NiuLocalHotspotPreflight.READY -> {
                tempHotspotIssue = ""
                service.startNiuTempHotspot(NiuConnectionMode.PHONE_HOTSPOT)
            }
            NiuLocalHotspotPreflight.NEED_PERMISSION -> {
                tempHotspotIssue = check.message
                tempHotspotPermissions.launch(
                    niuLocalHotspotRequiredPermissions(Build.VERSION.SDK_INT).toTypedArray()
                )
            }
            else -> tempHotspotIssue = check.message
        }
    }
    fun closeTempHotspot() {
        service.closeNiuTempHotspot()
        tempHotspotIssue = "已关闭本应用创建的临时热点；不会关闭系统手动热点。"
    }
    LaunchedEffect(tempHotspot) {
        val ready = tempHotspot as? NiuTempHotspotStatus.Ready
        if (ready != null && mode == NiuConnectionMode.PHONE_HOTSPOT) {
            if (tempHotspotFilledSsid != ready.ssid) {
                tempHotspotFilledSsid = ready.ssid
                name = ready.ssid
                password = ""
                presetOrigin = null
                if (!sent) status = if (ready.adopted) {
                    "临时热点使用中（${ready.ssid}）；关闭车辆投屏或切换连接方式时自动释放，也可点击关闭。"
                } else {
                    "临时热点已创建（${ready.ssid}）。请核对车辆后点击下方按钮确认发送；不会自动发送。"
                }
            }
        } else if (tempHotspotFilledSsid != null) {
            val filled = tempHotspotFilledSsid
            if (name == filled && !sent) {
                name = ""
                password = ""
                presetOrigin = null
            }
            tempHotspotFilledSsid = null
        }
    }
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val required = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES else Manifest.permission.ACCESS_FINE_LOCATION
        if (it[required] == true) close() else status = "热点已保存。请在系统设置中允许附近设备或定位权限。"
    }
    fun loadNearbyWifi() {
        val location = appContext.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        val enabled = if (Build.VERSION.SDK_INT >= 28) location?.isLocationEnabled == true else runCatching {
            location?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true ||
                location?.isProviderEnabled(LocationManager.NETWORK_PROVIDER) == true
        }.getOrDefault(false)
        if (!enabled) {
            nearbyResults = emptyList()
            status = "系统定位已关闭，无法读取附近 Wi-Fi；请开启定位，或手填网络名称和密码、扫码。"
            return
        }
        val wifi = appContext.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        if (wifi == null) {
            nearbyResults = emptyList()
            status = "无法访问系统 Wi-Fi 扫描结果；请手填网络名称和密码或扫码。"
            return
        }
        val entries = runCatching {
            runCatching { wifi.startScan() }
            wifi.scanResults.map { NiuWifiScanEntry(it.SSID.orEmpty(), it.level) }
        }.getOrDefault(emptyList())
        val filtered = niuNearbyWifiResults(entries)
        nearbyResults = filtered
        status = if (filtered.isEmpty()) "没有读取到手机可见的最近 Wi-Fi 结果；请手填网络名称和密码，或从二维码填入。"
        else "手机可见 · 最近扫描结果（${filtered.size} 个，按信号从强到弱）；点选只填入名称，不会自动发送。"
    }
    val nearbyPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { grants ->
        if (grants[Manifest.permission.ACCESS_FINE_LOCATION] == true) {
            loadNearbyWifi()
        } else {
            nearbyResults = emptyList()
            status = "未授予定位权限，无法读取附近 Wi-Fi；请手填网络名称和密码，或从二维码填入。"
        }
    }
    fun openNearbyWifi() {
        if (appContext.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED) {
            loadNearbyWifi()
        } else {
            status = "读取附近 Wi-Fi 需要精确位置权限（系统限制）；仅用于本次显示手机可见的最近扫描结果，不获取或保存位置。"
            nearbyPermission.launch(arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            ))
        }
    }
    val blePermissionLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        blePermissionResult = NiuBleController.hasPermissions(appContext, NiuBleController.connectPermissions())
    }
    if (configurePreset && joinId != null && (dashboard || mode == NiuConnectionMode.CONFIGURED_NETWORK)) {
        NiuWifiJoinDialog(service, joinId, dismiss = {
            configurePreset = false
            presetRefresh++
        })
        return
    }
    if (credentialDialog) {
        NiuKqiCredentialScreen(onVehicleListFailure = { service.record("小牛账户 · $it") },
            onDismiss = { credentialDialog = false }, onLoaded = {
            credentialDialog = false
            presetRefresh++
            credentialRefresh++
            status = "已载入车辆凭据，请核对车辆与网络后点击确认发送。"
        })
        return
    }
    fun startSetup(setup: NiuNetworkSetupAttempt, joinPreset: Boolean) {
        val diag = currentWifiDiag()
        if (!diag.visited(NiuWifiDiagnosticStage.BLUETOOTH) &&
            !diag.visited(NiuWifiDiagnosticStage.AUTHORIZATION)) {
            diag.stage(NiuWifiDiagnosticStage.AUTHORIZATION, "沿用当前已授权车辆会话（跳过蓝牙准备）")
        }
        if (!pageActive || !lifecycleResumed || !setup.live(service.setupSession(setup))) {
            service.niuBleLog.record("蓝牙配网：未发起（账户、设备、预设或会话已变化）")
            diag.fail("账户、设备、预设或会话已变化，未发起")
            status = "当前账户车辆、蓝牙预设或授权会话已变化，未发送网络信息；请重新打开配网页确认。"
            return
        }
        val tempProfile = if (mode == NiuConnectionMode.PHONE_HOTSPOT) service.niuTempHotspotProfile() else null
        val usingTemp = mode == NiuConnectionMode.PHONE_HOTSPOT && tempProfile != null && tempProfile.name == name
        val tempHotspotIdentity = if (usingTemp) service.niuTempHotspotIdentity(tempProfile) else null
        if (usingTemp && tempHotspotIdentity == null) {
            service.niuBleLog.record("蓝牙配网：未发起（临时热点已失效）")
            diag.fail("临时热点已失效或被替换，未发起")
            status = "临时热点已失效或被替换，未发送网络信息；请重新创建或手动填写。"
            return
        }
        val profile = if (dashboard) null else if (usingTemp) tempProfile else NiuJoinProfile(name, password)
        if (profile != null && (!profile.valid() || profile.password.isEmpty())) {
            service.niuBleLog.record("蓝牙配网：未发起（参数无效）")
            diag.fail("本次网络参数无效，未发起")
            status = "名称限 1–32 字节，WPA2 密码限 8–63 个可打印 ASCII 字符"
            return
        }
        val joinSnapshot = if (dashboard && joinPreset && boundInfo.status == NiuDashboardJoinStatus.READY) {
            runCatching { service.captureNiuDashboardJoinPreset(setup, boundInfo.ssid.orEmpty()) }.getOrNull()
        } else null
        if (dashboard && joinPreset && joinSnapshot == null) {
            service.niuBleLog.record("蓝牙配网：未发起（预设不可用）")
            diag.fail("绑定预设已变更或缺少可用密码，未请求加入")
            status = "绑定的仪表热点预设已变更或缺少可用密码，未请求加入。"
            return
        }
        val startRequested = startAfterSetup
        val originKind = when (presetOrigin) {
            "preset" -> NiuSetupProfileOrigin.PRESET
            "history" -> NiuSetupProfileOrigin.HISTORY
            else -> NiuSetupProfileOrigin.MANUAL
        }
        fun currentPresetMatches(nowProfile: NiuJoinProfile): Boolean {
            val id = joinId ?: return false
            return runCatching { service.niuJoinStore.read(id) }.getOrNull()
                ?.let { it.valid() && it.name == nowProfile.name && it.password == nowProfile.password } == true
        }
        fun currentHistoryMatches(nowProfile: NiuJoinProfile): Boolean {
            val id = joinId ?: return false
            return runCatching { service.niuJoinStore.history(id) }.getOrDefault(emptyList())
                .any { it.valid() && it.name == nowProfile.name && it.password == nowProfile.password }
        }
        if (!dashboard) {
            val sourceAllowed = profile != null && niuSetupProfileSourceAllowed(
                mode = mode,
                hasJoinKey = joinId != null,
                profileValid = profile.valid() && profile.password.isNotEmpty(),
                origin = originKind,
                singlePresetMatches = currentPresetMatches(profile),
                historyMatches = currentHistoryMatches(profile),
            )
            if (!sourceAllowed) {
                service.niuBleLog.record("蓝牙配网：未发起（本机预设来源已变化）")
                diag.fail("本机预设来源已变化，未发起")
                status = when (originKind) {
                    NiuSetupProfileOrigin.PRESET ->
                        "所选本机预设已在提交前变化或删除，未发送网络信息，也不会降级为手填；请重新选择或手动填写。"
                    NiuSetupProfileOrigin.HISTORY ->
                        "所选本机历史网络已在提交前被删除或变化，未发送网络信息，也不会降级为手填；请重新选择或手动填写。"
                    else -> "当前网络信息不可用，未发送。"
                }
                return
            }
        }
        sent = true
        readingAddress = false
        retryable = false
        busy = true
        password = ""
        val joinLabel = if (dashboard) {
            if (joinPreset) "请求并加入" else "仅请求"
        } else "提交"
        service.niuBleLog.record("蓝牙配网：发起（" + mode.name + " · " + joinLabel +
            (if (startRequested) " · 本次成功后启动投屏" else "") + "）")
        diag.detail("流程发起：" + joinLabel + (if (startRequested) " · 本次成功后启动投屏" else ""))
        val initialSetup = setup
        val initialCredentials = NiuKqiCredentialVault.current()
        val initialPreset = NiuBlePresets.selected(appContext)?.digest
        scope.launch {
            var setup = initialSetup
            var pendingJoin: NiuDashboardJoinSnapshot? = null
            val dashboardAdapter = (setup.setup as? NiuHotspotAdapter)?.takeIf { it.compatibleDashboard }
            var autoStartedLocal = false
            var succeeded = false
            var unacknowledged = false
            var recoveryCount = 0
            suspend fun recoverPhonePoll(): Boolean {
                val credentials = initialCredentials ?: return false
                val address = niuSetupBleAddress(credentials) ?: return false
                val digest = niuBleDeviceDigest(address)
                if (!setup.fxPhoneCompatibility || !setup.accepted || setup.setup.setupDeviceDigest != digest ||
                    bleLink == null) return false
                fun stillBound() = pageActive && lifecycleResumed && service.state.value.model == model &&
                    service.niuSettings(model).connectionMode == mode &&
                    NiuKqiCredentialVault.current() === credentials &&
                    NiuBlePresets.selected(appContext)?.digest == initialPreset &&
                    (!usingTemp || service.niuTempHotspotIdentityCurrent(tempHotspotIdentity))
                while (recoveryCount < 4 && stillBound()) {
                    recoveryCount++
                    bleLink?.cancel("蓝牙连接中断，准备重新授权")
                    status = "蓝牙已断开，正在重连（$recoveryCount/4），仅恢复查询，不重发密码。"
                    service.niuBleLog.record(status)
                    delay(800L)
                    if (!stillBound()) return false
                    var ready = false
                    val link = NiuSetupBleLink(appContext, service.niuBleLog, ::stillBound,
                        niuPhoneHotspotCompatibility(model, mode), onWheel = service::onNiuWheel) { phase, _ ->
                        blePhase = phase
                        bleMessage = "重连 $recoveryCount/4 · " + phase.text
                    }
                    bleLink = link
                    link.onReady = { ready = true }
                    if (!link.begin(address, digest)) {
                        link.cancel("未能建立蓝牙重连")
                        return false
                    }
                    val authorized = kotlinx.coroutines.withTimeoutOrNull(8_000L) {
                        while (!ready && !link.isReleased && stillBound()) delay(100L)
                        ready && !link.isReleased && stillBound()
                    } == true
                    if (!authorized) continue
                    val replacement = service.newNiuNetworkSetup(model, mode) ?: return false
                    if (!replacement.resumePhonePolling(setup, service.setupSession(replacement))) return false
                    setup = replacement
                    attempt = replacement
                    status = "蓝牙已重新授权，正在复核仪表 IP 与 TCP…"
                    diag.detail(status)
                    return true
                }
                return false
            }
            suspend fun tryAutoStartAfterSetup(
                replyClass: NiuReplyClass,
                presetSame: Boolean,
                        freshReady: Boolean,
                polledInfo: NiuVehicleProjectionInfo? = null,
                ) {
                if (!startRequested || autoStartedLocal) return
                if (!niuSetupReplyAllowsStart(replyClass, mode, setup.fxPhoneCompatibility, freshReady)) {
                    status = when (replyClass) {
                        NiuReplyClass.UNACKNOWLEDGED ->
                            "未收到 0x93 回执，本次手机热点的 IP 或 TCP 尚未核实，未启动投屏。"
                        NiuReplyClass.PREFLIGHT_ONLY ->
                            "仪表仍在入网或仅返回可查询状态，未自动启动投屏；请确认后手动启动。"
                        NiuReplyClass.UNKNOWN ->
                            "仪表返回未知状态码，仅查询状态，未自动启动投屏。"
                        else -> status.ifEmpty { "未获明确接受，未自动启动投屏。" }
                    }
                    diag.fail("未获明确接受，未自动启动投屏")
                    return
                }
                var activeNow = pageActive && lifecycleResumed &&
                    lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
                if (!activeNow) {
                    status = "应用不在前台或已离开配网页，未启动投屏。"
                    diag.cancel("应用不在前台或已离开配网页，未启动投屏")
                    return
                }
                var freshReadyNow = freshReady
                if (!dashboard) {
                    // Use the same fresh reply. A second BLE read can consume an unrelated notification.
                    val liveInfo = if (setup.fxPhoneCompatibility && polledInfo != null) polledInfo
                    else runInterruptible(Dispatchers.IO) {
                        if (setup.live(service.setupSession(setup))) setup.queryProjectionStatus(1_500L,
                            allowProbe = replyClass == NiuReplyClass.ACCEPTED && setup.fxPhoneCompatibility)
                        else null
                    }
                    if (liveInfo == null || !setup.live(service.setupSession(setup)) ||
                        !liveInfo.canTryTcp(mode) || liveInfo.serverAddress == null) {
                        service.clearNiuSetupProjection(setup)
                        diag.fail("最新投影状态未就绪或会话已变化，未启动投屏")
                        status = "最新投影状态未就绪或会话已变化，未启动投屏。"
                        return
                    }
                    if (!service.applyNiuSetupStatus(setup, liveInfo)) {
                        service.clearNiuSetupProjection(setup)
                        diag.fail("最新仪表 IP、本机网段或路由校验未通过，未启动投屏")
                        status = "最新仪表 IP、本机网段或路由校验未通过，未启动投屏。"
                        return
                    }
                    diag.once(NiuWifiDiagnosticStage.IP, "启动前复核仪表 IP、本机网段与路由通过（地址已隐藏）")
                    activeNow = pageActive && lifecycleResumed &&
                        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
                    if (!activeNow) {
                        service.clearNiuSetupProjection(setup)
                        diag.cancel("应用不在前台或已离开配网页，未启动投屏")
                        status = "应用不在前台或已离开配网页，未启动投屏。"
                        return
                    }
                    freshReadyNow = true
                }
                val presetSameNow = if (dashboard) presetSame else {
                    val sent = profile
                    sent != null && niuSetupProfileSourceAllowed(
                        mode = mode,
                        hasJoinKey = joinId != null,
                        profileValid = sent.valid() && sent.password.isNotEmpty(),
                        origin = originKind,
                        singlePresetMatches = currentPresetMatches(sent),
                        historyMatches = currentHistoryMatches(sent),
                    )
                }
                val liveNow = setup.live(service.setupSession(setup))
                val plan = if (liveNow) service.armNiuSetupProjection(setup)
                    else NiuSetupStartPlan(false, "车辆会话或连接方式已变化，未启动投屏。")
                val check = NiuAutoStartCheck(
                    requested = startRequested,
                    userConfirmed = true,
                    pageActive = activeNow,
                    live = liveNow,
                    sameVehicle = liveNow && setup.vehicle == setup.setup.setupVehicleName,
                    sameModel = service.state.value.model == setup.model,
                    sameMode = service.state.value.model.usesNiu &&
                        service.niuSettings(setup.model).connectionMode == setup.mode,
                    samePreset = presetSameNow,
                    sameGeneration = runCatching { setup.session.generation() }.getOrNull() == setup.generation,
                    noConflict = plan.noConflict,
                    replyAllowsStart = niuSetupReplyAllowsStart(
                        replyClass, mode, setup.fxPhoneCompatibility, freshReadyNow),
                    freshStatusReady = freshReadyNow,
                    ipMatchesLocalSubnet = plan.addressMatches,
                    routeMatches = plan.routeMatches,
                    dashboardPresetJoined = if (dashboard) setup.dashboardJoined else true,
                    alreadyStarted = autoStarted || startGate.used,
                )
                if (!plan.ready) {
                    service.clearNiuSetupProjection(setup)
                    val message = plan.message.ifEmpty { "未满足启动条件，未启动投屏。" }
                    diag.fail(message)
                    status = message
                    return
                }
                if (!startGate.consume(check)) {
                    service.clearNiuSetupProjection(setup)
                    val message = when {
                        !activeNow -> "应用不在前台或已离开配网页，未启动投屏。"
                        !presetSameNow -> when (originKind) {
                            NiuSetupProfileOrigin.PRESET -> "所选本机预设或车辆会话已变化，未启动投屏。"
                            NiuSetupProfileOrigin.HISTORY -> "所选本机历史网络或车辆会话已变化，未启动投屏。"
                            else -> "本次网络信息或车辆会话已变化，未启动投屏。"
                        }
                        !freshReadyNow -> "仪表 TCP 或地址尚未再次确认就绪，未启动投屏。"
                        !check.sameGeneration || !check.live -> "车辆会话已变化，未启动投屏。"
                        !check.noConflict -> "已有投屏或连接正在进行，未自动接管。"
                        else -> "未满足启动条件，未启动投屏。"
                    }
                    diag.fail(message)
                    status = message
                    return
                }
                autoStartedLocal = true
                autoStarted = true
                val autoLink = bleLink
                if (autoLink != null) {
                    // 启动投屏会使设置页隐藏配网对话框；先交由服务托管，避免 onDispose 释放授权会话。
                    service.retainNiuSetupBleLink(autoLink)
                    bleLink = null
                }
                val launched = onStartProjection?.invoke() == true
                if (!launched) {
                    if (autoLink != null) service.releaseNiuSetupBleLink(autoLink)
                    service.clearNiuSetupProjection(setup)
                    diag.fail("CarLife 或投屏入口未就绪，未启动投屏")
                    status = "未启动投屏：CarLife 或投屏入口未就绪，请手动启动。"
                } else {
                    service.niuBleLog.record("蓝牙配网：已按本次确认发起启动投屏")
                    diag.stage(
                        NiuWifiDiagnosticStage.FIRST_FRAME,
                        "已请求启动投屏，尚未确认首帧写入；实际首帧以投屏服务日志为准",
                    )
                    diag.finish("仅确认启动请求已发出，未确认首帧写入；实车画面待确认")
                    status = "已按本次确认发起启动投屏，请以仪表实际画面为准。"
                }
            }
            try {
                withTimeout(27_000L) setup@{
                    if (!pageActive || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                        service.niuBleLog.record("蓝牙配网：未发起（页面已离开）")
                        diag.cancel("页面已离开，未发送网络信息")
                        status = "应用不在前台或已离开配网页，已取消，未发送网络信息。"
                        return@setup
                    }
                    if (usingTemp && !service.niuTempHotspotIdentityCurrent(tempHotspotIdentity)) {
                        service.niuBleLog.record("蓝牙配网：未发起（临时热点已失效）")
                        diag.fail("临时热点已失效或被替换，未发送网络信息")
                        status = "临时热点已失效或被替换，未发送网络信息；请重新创建或手动填写。"
                        return@setup
                    }
                    status = "等待车辆确认…"
                    val request = setup.request(service.setupSession(setup), profile, tempHotspotIdentity) {
                        niuSetupRequestStillValid(
                            pageActive = pageActive,
                            lifecycleResumed = lifecycleResumed &&
                                lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED),
                            usingTempHotspot = usingTemp,
                            tempHotspotCurrent = !usingTemp ||
                                service.niuTempHotspotIdentityCurrent(tempHotspotIdentity),
                            sessionLive = setup.live(service.setupSession(setup)),
                        )
                    }
                    if (request == null) {
                        service.niuBleLog.record("蓝牙配网：未发起（账户、设备、预设、会话或参数已变化）")
                        diag.fail("账户、设备、预设、会话或参数已变化，未发送网络信息")
                        status = "当前账户车辆、蓝牙预设、授权会话或连接方式已变化，未发送网络信息；请重新确认。"
                        return@setup
                    }
                    service.resetNiuSetupAddress()
                    if (!pageActive || !lifecycleResumed ||
                        (usingTemp && !service.niuTempHotspotIdentityCurrent(tempHotspotIdentity))) {
                        service.niuBleLog.record("蓝牙配网：未发起（发送前状态已变化）")
                        diag.fail("发送前页面、临时热点或蓝牙目标已变化，未发送网络信息")
                        status = "发送前页面、临时热点或蓝牙目标已变化，未发送网络信息。"
                        return@setup
                    }
                    diag.stage(
                        NiuWifiDiagnosticStage.CONFIG_SUBMIT,
                        when (mode) {
                            NiuConnectionMode.DASHBOARD_WIFI ->
                                if (joinPreset) "请求仪表热点（成功后加入绑定预设）" else "请求仪表热点（仅请求）"
                            NiuConnectionMode.PHONE_HOTSPOT -> "提交手机热点配置（内容已隐藏）"
                            NiuConnectionMode.CONFIGURED_NETWORK -> "提交已配置网络（内容已隐藏）"
                            else -> "提交本次请求（内容已隐藏）"
                        },
                    )
                    var resumedAp = false
                    if (dashboard && dashboardAdapter != null && joinSnapshot != null && service.shouldRecheckDashboard(model)) {
                        status = "正在复查上次的仪表热点…"
                        val policy = NiuDashboardRecovery()
                        val keyguard = appContext.getSystemService(android.app.KeyguardManager::class.java)
                        fun canRecheck() = pageActive && lifecycleResumed &&
                            lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && !keyguard.isDeviceLocked &&
                            service.state.value.model == model && service.niuSettings(model).dashboardCompatibility &&
                            setup.live(service.setupSession(setup)) &&
                            joinSnapshot.sameAs(runCatching { service.niuJoinStore.read(joinSnapshot.id) }.getOrNull())
                        // Give the previous STOP time to settle before the first read.
                        delay(800L)
                        for (index in 1..NiuDashboardRecovery.RESTART_CHECKS) {
                            if (!canRecheck()) {
                                diag.cancel("重启复查已取消，页面、设备或授权状态已变化")
                                return@setup
                            }
                            val read = runInterruptible(Dispatchers.IO) { dashboardAdapter.readDashboard(1500) }
                            if (!canRecheck()) {
                                diag.cancel("复查后页面、设备或授权状态已变化")
                                return@setup
                            }
                            val state = read.status
                            val step = policy.launchStep(read, index, userStart = autoMode && startRequested)
                            service.record("兼容 Wi-Fi · 重启复查 $index/${NiuDashboardRecovery.RESTART_CHECKS}" +
                                " · TCP=${state?.tcp ?: "未知"} · 仪表 IP 有效 ${state?.server != null} · $step")
                            when (step) {
                                NiuDashboardRecovery.Step.READY -> {
                                    resumedAp = true
                                    break
                                }
                                NiuDashboardRecovery.Step.REOPEN -> break
                                NiuDashboardRecovery.Step.COLD_START -> {
                                    diag.detail("连续四次未取得仪表状态或地址，按本次启动请求开启一次热点")
                                    break
                                }
                                NiuDashboardRecovery.Step.POLL -> delay(NiuDashboardRecovery.RESTART_INTERVAL_MS)
                                NiuDashboardRecovery.Step.STOP -> {
                                    status = "未能确认仪表热点状态。请等仪表 Wi-Fi 图标消失后再启动投屏。"
                                    diag.fail(status)
                                    return@setup
                                }
                            }
                        }
                    }
                    val reply = if (resumedAp) NiuNetworkReply.Reusing else runInterruptible(Dispatchers.IO) {
                        if (!pageActive || !lifecycleResumed || !setup.live(service.setupSession(setup)) ||
                            (dashboardAdapter != null && appContext.getSystemService(android.app.KeyguardManager::class.java).isDeviceLocked)) {
                            NiuNetworkReply.Rejected
                        } else setup.setup.submitNetwork(request, setup.generation, 5_000L)
                    }
                    service.niuBleLog.record("蓝牙配网回执：" + niuNetworkReplyLogLabel(reply))
                    if (!setup.live(service.setupSession(setup))) {
                        service.niuBleLog.record("蓝牙配网：取消（会话或模式已变化）")
                        diag.cancel("回执后车辆会话或连接方式已变化")
                        status = "车辆会话或连接方式已变化，已取消等待，未启动投屏。"
                        return@setup
                    }
                    val replyClass = niuReplyClass(mode, reply)
                    unacknowledged = replyClass == NiuReplyClass.UNACKNOWLEDGED
                    diag.detail("回执 ${niuNetworkReplyLogLabel(reply)} · 分类 ${replyClass.name}")
                    if (unacknowledged) {
                        service.niuBleLog.record("蓝牙配网：已写入但未收到 0x93 回执，仅只读核实（不重发）")
                        diag.detail("未收到 0x93 回执，仅按 1 秒间隔最多 18 秒只读核实入网/TCP/IP")
                    }
                    val accepted = if (resumedAp) setup.resumeDashboard(service.setupSession(setup))
                        else setup.accept(service.setupSession(setup), reply)
                    readingAddress = setup.accepted
                    if (!accepted) {
                        when (replyClass) {
                            NiuReplyClass.UNKNOWN -> {
                                val code = (reply as? NiuNetworkReply.StatusCode)?.code
                                service.niuBleLog.record("蓝牙配网：未知状态（仅查状态）")
                                diag.detail("回执为未知状态，仅进入只读状态复查；不视为成功")
                                status = "仪表返回未知状态码 ${code ?: "未知"}，仅复查状态；不会自动视为成功或启动投屏。"
                                if (dashboard) {
                                    val adapter = setup.setup as? NiuHotspotAdapter
                                    val ready = adapter != null && withTimeoutOrNull(8_000L) {
                                        var first = true
                                        while (setup.live(service.setupSession(setup)) && pageActive &&
                                            lifecycleResumed) {
                                            delay(NiuNetworkWaitRoute.TCP.delayMs(first))
                                            first = false
                                            if (!setup.live(service.setupSession(setup)) || !pageActive ||
                                                !lifecycleResumed) break
                                            if (runInterruptible(Dispatchers.IO) { adapter.dashboardTcpReady(1500L) }) {
                                                return@withTimeoutOrNull true
                                            }
                                        }
                                        false
                                    } == true
                                    if (ready) diag.once(NiuWifiDiagnosticStage.TCP, "未知回执后只读读到 TCP 就绪，未视为成功")
                                    if (status.startsWith("仪表返回未知状态码")) {
                                        status = if (ready) {
                                            "未知状态码后仅读到 TCP 就绪；未自动加入热点或启动投屏，请手动确认。"
                                        } else {
                                            "仪表返回未知状态码，未确认 TCP 就绪；未自动加入热点或启动投屏。"
                                        }
                                    }
                                } else {
                                    val route = setup.waitRoute
                                    withTimeoutOrNull(route.budgetMs) readOnly@{
                                        var first = true
                                        while (setup.live(service.setupSession(setup)) && pageActive &&
                                            lifecycleResumed) {
                                            delay(route.delayMs(first))
                                            first = false
                                            if (!setup.live(service.setupSession(setup)) || !pageActive ||
                                                !lifecycleResumed) break
                                            val info = runInterruptible(Dispatchers.IO) {
                                                setup.queryProjectionStatus(1_500L)
                                            }
                                            if (!setup.live(service.setupSession(setup)) || !pageActive ||
                                                !lifecycleResumed) break
                                            val phase = (setup.session as? NiuProjectionSessionCoordinator)?.state
                                            if (info?.hotspotState == NiuVehicleHotspotState.CONNECTED) {
                                                diag.once(NiuWifiDiagnosticStage.INBOUND, "只读观测到仪表已入网")
                                            }
                                            when {
                                                phase == NiuProjectionSessionState.BUSY -> {
                                                    diag.fail("车辆导航忙，仅只读查询，未获明确接受")
                                                    status = "车辆导航忙，仅查询状态；未自动成功，也未启动投屏。"
                                                    return@readOnly
                                                }
                                                phase == NiuProjectionSessionState.NETWORK_FAILED ||
                                                    info?.hotspotState == NiuVehicleHotspotState.FAILED -> {
                                                    diag.fail("只读观测到仪表入网失败")
                                                    status = "仪表入网失败，请检查热点名称与密码；未启动投屏。"
                                                    return@readOnly
                                                }
                                                info?.tcpReady == true -> {
                                                    diag.once(NiuWifiDiagnosticStage.TCP, "未知回执后只读读到 TCP 就绪，未视为成功")
                                                    status = "未知状态码后仅读到 TCP 就绪；未自动视为成功，也未启动投屏，请手动核对仪表状态。"
                                                    return@readOnly
                                                }
                                                phase == NiuProjectionSessionState.WAITING_TCP ||
                                                    (info?.hotspotState == NiuVehicleHotspotState.CONNECTED && info.tcpReady != true) -> {
                                                    diag.once(NiuWifiDiagnosticStage.TCP, "只读观测到等待 TCP 服务")
                                                    status = "仪表返回未知状态码，仍在等待 TCP 服务；仅查询状态，未启动投屏。"
                                                }
                                                else -> {
                                                    diag.once(NiuWifiDiagnosticStage.INBOUND, "只读观测到等待仪表入网")
                                                    status = "仪表返回未知状态码，仍在等待入网；仅查询状态，未启动投屏。"
                                                }
                                            }
                                        }
                                        status = "车辆会话已变化或已取消，停止只读查询；未启动投屏。"
                                    }
                                }
                                if (diag.active()) {
                                    if (!setup.live(service.setupSession(setup)) || !pageActive) {
                                        diag.cancel("只读复查期间会话或页面已变化")
                                    } else {
                                        diag.finish("未知状态码仅做只读复查，未视为成功，未启动投屏")
                                    }
                                }
                                return@setup
                            }
                            NiuReplyClass.BUSY, NiuReplyClass.ABNORMAL, NiuReplyClass.REJECTED -> {
                                val blockReason = if (reply === NiuNetworkReply.Rejected)
                                    runCatching { setup.setup.setupBlockReason(mode) }.getOrNull() else null
                                status = when {
                                    !blockReason.isNullOrBlank() -> blockReason
                                    reply === NiuNetworkReply.ChannelOccupied ->
                                        "车辆报告 Wi-Fi 通道被占用。请先结束其他投屏，再手动重试；未启动投屏。"
                                    reply === NiuNetworkReply.BluetoothOccupied ->
                                        "车辆报告蓝牙通道被占用。请先结束其他蓝牙连接，再手动重试；未启动投屏。"
                                    reply is NiuNetworkReply.Abnormal -> niuAbnormalReplyMessage(reply.code)
                                    else ->
                                        "未获配网确认（仪表拒绝或当前会话不允许该操作）。请核对蓝牙连接、车辆状态与能力，勿反复提交；未启动投屏。"
                                }
                                service.niuBleLog.record("蓝牙配网：未接受（" + niuNetworkReplyLogLabel(reply) + "）")
                                diag.fail("配网未获接受（${niuNetworkReplyLogLabel(reply)}）")
                                return@setup
                            }
                            else -> {
                                diag.fail("未获配网确认")
                                status = "未获配网确认，未启动投屏。"
                                return@setup
                            }
                        }
                    }
                    if (dashboard) {
                        if (resumedAp) {
                            pendingJoin = joinSnapshot
                            status = "已确认仪表热点仍在运行，正在加入绑定的 Wi-Fi…"
                            diag.stage(NiuWifiDiagnosticStage.TCP, "已确认原仪表服务就绪，未重复开启热点")
                        } else if (reply === NiuNetworkReply.Observing || reply === NiuNetworkReply.Reusing) {
                            // Existing service or pending join: read-only verification only.
                            // Never resend, never claim the hotspot was accepted/opened.
                            service.niuBleLog.record(
                                "蓝牙配网：未重复请求，正在只读核实仪表 Wi-Fi（" +
                                    niuNetworkReplyLogLabel(reply) + "）",
                            )
                            diag.detail("仪表已有服务或正在入网：未重复请求，仅只读复核仪表 Wi-Fi/TCP 状态")
                            status = "未重复请求，正在核实仪表 Wi-Fi…（只读复核，不重新下发）"
                            val adapter = setup.setup as? NiuHotspotAdapter
                            if (adapter == null) {
                                service.niuBleLog.record("蓝牙配网：失败（配网适配器不可用）")
                                diag.fail("配网适配器不可用，无法只读核实仪表 Wi-Fi")
                                status = "配网适配器不可用，未确认仪表 Wi-Fi；未重复请求，未启动投屏。"
                                return@setup
                            }
                            var tcpReady = false
                            withTimeoutOrNull(NiuNetworkWaitRoute.TCP.budgetMs) readOnly@{
                                var first = true
                                while (setup.live(service.setupSession(setup)) && pageActive && lifecycleResumed) {
                                    delay(NiuNetworkWaitRoute.TCP.delayMs(first))
                                    first = false
                                    if (!setup.live(service.setupSession(setup)) || !pageActive ||
                                        !lifecycleResumed) break
                                    if (runInterruptible(Dispatchers.IO) { adapter.dashboardTcpReady(1500L) }) {
                                        tcpReady = true
                                        return@readOnly
                                    }
                                    status = "未重复请求，正在核实仪表 Wi-Fi…（只读复核，不重新下发）"
                                }
                            }
                            if (!setup.live(service.setupSession(setup)) || !pageActive || !lifecycleResumed) {
                                service.niuBleLog.record("蓝牙配网：取消（只读复核期间会话或页面变化）")
                                diag.cancel("只读复核期间会话或页面已变化")
                                status = if (!pageActive || !lifecycleResumed)
                                    "应用不在前台或已离开配网页，停止只读核实；未重复请求，未启动投屏。"
                                else "车辆会话已变化，停止只读核实；未重复请求，未启动投屏。"
                            } else if (tcpReady) {
                                service.niuBleLog.record("蓝牙配网：未重复请求，只读核实到 TCP 服务状态（未视为开启热点成功）")
                                diag.finish("未重复请求；只读核实到仪表 Wi-Fi/TCP 服务可进一步确认，未视为成功，未自动加入或启动投屏")
                                status = "未重复请求。只读核实到仪表 Wi-Fi/TCP 服务就绪；未自动加入热点或启动投屏，请按需手动确认。"
                            } else {
                                service.niuBleLog.record("蓝牙配网：未重复请求，只读复核结束（未确认 TCP 就绪，未自动重发）")
                                diag.finish("未重复请求；只读复核结束，未确认 TCP 就绪，未自动重发，未启动投屏")
                                status = "未重复请求；只读核实未确认 TCP 就绪。请检查仪表热点后手动重试，未自动重发，未启动投屏。"
                            }
                            return@setup
                        } else if (reply === NiuNetworkReply.DashboardRequested) {
                            status = "仪表已明确接受热点请求，正在检查新 TCP 状态…"
                            diag.once(NiuWifiDiagnosticStage.TCP, "等待仪表新 TCP 服务状态")
                            val adapter = setup.setup as? NiuHotspotAdapter
                            if (adapter == null) {
                                service.niuBleLog.record("蓝牙配网：失败（配网适配器不可用）")
                                diag.fail("配网适配器不可用，未确认 TCP 就绪")
                                status = "配网适配器不可用，未确认 TCP 就绪，未启动投屏。"
                                return@setup
                            }
                            val ready = withTimeoutOrNull(NiuNetworkWaitRoute.TCP.budgetMs) {
                                var first = true
                                while (setup.live(service.setupSession(setup)) && pageActive && lifecycleResumed) {
                                    delay(NiuNetworkWaitRoute.TCP.delayMs(first))
                                    first = false
                                    if (!setup.live(service.setupSession(setup)) || !pageActive ||
                                        !lifecycleResumed) break
                                    if (runInterruptible(Dispatchers.IO) { adapter.dashboardTcpReady(1500L) }) {
                                        return@withTimeoutOrNull true
                                    }
                                }
                                false
                            } == true
                            if (ready) succeeded = true
                            if (ready == true) {
                                diag.stage(NiuWifiDiagnosticStage.TCP, "仪表报告新 TCP 服务已就绪")
                            }
                            if (ready == true && dashboard && joinSnapshot != null) {
                                pendingJoin = joinSnapshot
                                status = "仪表报告新 TCP 已就绪，正在加入绑定的仪表热点预设…"
                            } else {
                                service.niuBleLog.record(when {
                                    !setup.live(service.setupSession(setup)) -> "蓝牙配网：取消（会话已变化）"
                                    ready == true -> "蓝牙配网：成功（TCP 已就绪）"
                                    else -> "蓝牙配网：失败（未确认 TCP 就绪）"
                                })
                                when {
                                    !setup.live(service.setupSession(setup)) ->
                                        diag.cancel("车辆会话已变化，停止等待 TCP")
                                    ready == true && startRequested -> {
                                        diag.finish("TCP 已就绪，但未绑定可用预设，未自动加入或启动投屏")
                                        status = "仪表报告新 TCP 已就绪，但未绑定可用预设，未自动加入或启动投屏。请按需手动启动。"
                                    }
                                    ready == true -> {
                                        diag.finish("TCP 已就绪，未请求自动加入热点")
                                        status = "仪表报告 TCP 已就绪。请在「Wi-Fi 管理」中扫码或选用仪表热点，再启动投屏。"
                                    }
                                    else -> {
                                        diag.fail("未确认 TCP 就绪，未自动重发")
                                        status = "未确认 TCP 就绪。请检查仪表热点是否可见，未自动重发，未启动投屏。"
                                    }
                                }
                            }
                        } else if (reply is NiuNetworkReply.DashboardReady) {
                            service.niuBleLog.record("蓝牙配网：成功（仪表热点已返回）")
                            succeeded = true
                            diag.finish("仪表热点信息已返回，需保存并绑定预设；本次未自动启动投屏")
                            status = if (startRequested)
                                "仪表返回热点信息，请先保存并绑定预设；本次未自动启动投屏。" else ""
                            ap = reply.profile
                        }
                    } else {
                        val waiting = when (replyClass) {
                            NiuReplyClass.REUSED ->
                                "仪表已有连接，仅复核本次 IP、本机网段和路由；未发送新配置。"
                            NiuReplyClass.PREFLIGHT_ONLY ->
                                "仪表正在入网或等待 TCP，仅读取状态；未发送新配置，不会自动启动投屏。"
                            NiuReplyClass.UNACKNOWLEDGED ->
                                "已写入手机热点配置，但未收到 0x93 回执；正在只读核实入网、IP 与 TCP（不重发密码，不视为自动成功）…"
                            else -> "车辆已明确接受本次配置，等待入网、TCP 服务与仪表地址…"
                        }
                        diag.detail(when (replyClass) {
                            NiuReplyClass.REUSED -> "仪表复用已有连接，未重复提交配置（跳过重复入网）"
                            NiuReplyClass.PREFLIGHT_ONLY -> "只读预检：仪表自报正在入网或等待 TCP，未提交新配置"
                            NiuReplyClass.UNACKNOWLEDGED -> "已写入但未收到 0x93 回执，仅按 1 秒间隔最多 18 秒只读核实"
                            else -> "仪表已明确接受本次配置，开始等待入网、IP 与 TCP"
                        })
                        status = waiting
                        val route = setup.waitRoute
                        try {
                            withTimeout(route.budgetMs) waitStatus@{
                                var first = true
                                var lastPhoneStatus: String? = null
                                while (pageActive && lifecycleResumed) {
                                    if (!setup.live(service.setupSession(setup))) {
                                        if (replyClass !in setOf(NiuReplyClass.ACCEPTED, NiuReplyClass.UNACKNOWLEDGED) ||
                                            !recoverPhonePoll()) break
                                    }
                                    delay(route.delayMs(first))
                                    first = false
                                    if (!pageActive || !lifecycleResumed) break
                                    if (!setup.live(service.setupSession(setup))) continue
                                    val info = runInterruptible(Dispatchers.IO) {
                                        setup.queryProjectionStatus(1_500L, allowProbe = startRequested &&
                                            replyClass in setOf(NiuReplyClass.ACCEPTED, NiuReplyClass.UNACKNOWLEDGED) &&
                                            setup.fxPhoneCompatibility)
                                    }
                                    if (!pageActive || !lifecycleResumed) break
                                    if (!setup.live(service.setupSession(setup))) continue
                                    val coordinator = setup.session as? NiuProjectionSessionCoordinator
                                    val phase = coordinator?.state
                                    if (mode == NiuConnectionMode.PHONE_HOTSPOT && service.niuSettings(setup.model).effectiveReplyLogging) {
                                        val summary = coordinator?.phoneStatusSummary ?: "未取得可用状态，阶段=$phase"
                                        if (summary != lastPhoneStatus) {
                                            service.niuBleLog.record("手机热点状态 · $summary")
                                            lastPhoneStatus = summary
                                        }
                                    }
                                    if (phase == NiuProjectionSessionState.BUSY || phase == NiuProjectionSessionState.NETWORK_FAILED ||
                                        info?.hotspotState == NiuVehicleHotspotState.FAILED) {
                                        service.niuBleLog.record("蓝牙配网：失败（车辆忙或网络失败）")
                                        diag.fail(if (phase == NiuProjectionSessionState.BUSY) {
                                            "车辆导航忙，未确认网络与 TCP"
                                        } else {
                                            "仪表入网失败，未确认网络与 TCP"
                                        })
                                        status = when {
                                            phase == NiuProjectionSessionState.BUSY ->
                                                "车辆导航忙，未确认网络与 TCP；未启动投屏，请稍后手动重试。"
                                            else -> "仪表入网失败，请检查热点名称与密码；未启动投屏。"
                                        }
                                        return@waitStatus
                                    }
                                    if (replyClass != NiuReplyClass.REUSED &&
                                        info?.hotspotState == NiuVehicleHotspotState.CONNECTED) {
                                        diag.once(NiuWifiDiagnosticStage.INBOUND, "仪表已入网（本次会话确认）")
                                    }
                                    when {
                                        phase == NiuProjectionSessionState.WAITING_NETWORK ->
                                            diag.once(
                                                NiuWifiDiagnosticStage.INBOUND,
                                                if (replyClass == NiuReplyClass.ACCEPTED) "等待仪表入网结果"
                                                else "只读观测到仪表等待入网",
                                            )
                                        phase == NiuProjectionSessionState.WAITING_TCP ||
                                            (info?.hotspotState == NiuVehicleHotspotState.CONNECTED && !info.tcpReady) ->
                                            diag.once(NiuWifiDiagnosticStage.TCP, "等待仪表 TCP 服务就绪")
                                    }
                                    status = when {
                                        phase == NiuProjectionSessionState.WAITING_NETWORK ->
                                            "仪表正在加入网络，等待入网结果…"
                                        phase == NiuProjectionSessionState.WAITING_TCP ||
                                            (info?.hotspotState == NiuVehicleHotspotState.CONNECTED && !info.tcpReady) ->
                                            "仪表已入网，等待 TCP 服务就绪…"
                                        info?.tcpReady == true ->
                                            "正在核对本次仪表 IP、本机网段与路由…"
                                        else -> waiting
                                    }
                                    if (service.applyNiuSetupStatus(setup, info)) {
                                        succeeded = true
                                        if (niuSetupConfirmationEligible(
                                                mode = mode,
                                                replyClass = replyClass,
                                                submittedProfilePresent = profile != null,
                                                statusVerified = info?.tcpReady == true,
                                            ) && service.markNiuNetworkConfirmed(setup, profile)) {
                                            historyVersion++
                                        }
                                        service.niuBleLog.record(
                                            if (info?.phoneTcpCandidate == true) "已获得仪表地址，待实连 TCP 11119"
                                            else if (replyClass == NiuReplyClass.UNACKNOWLEDGED)
                                                "蓝牙配网：未收到 0x93 回执，已核实本次 IP 与 TCP"
                                            else "蓝牙配网：成功（TCP 已确认）",
                                        )
                                        if (replyClass != NiuReplyClass.REUSED &&
                                            info?.hotspotState == NiuVehicleHotspotState.CONNECTED) {
                                            diag.once(NiuWifiDiagnosticStage.INBOUND, "仪表已入网（本次会话确认）")
                                        }
                                        diag.stage(NiuWifiDiagnosticStage.IP, "仪表 IPv4、本机网段与路由校验通过（地址已隐藏）")
                                        if (info?.tcpReady == true) {
                                            diag.stage(NiuWifiDiagnosticStage.TCP, "TCP 服务已就绪（本次会话确认）")
                                        }
                                        val freshReady = info?.canTryTcp(mode) == true && info.serverAddress != null
                                        if (startRequested) {
                                            tryAutoStartAfterSetup(
                                                replyClass = replyClass,
                                                presetSame = profile != null && !dashboard,
                                                freshReady = freshReady,
                                                polledInfo = info,
                                            )
                                        } else if (unacknowledged) {
                                            diag.finish("未收到 0x93 回执，已核实本次 IP、路由和 TCP，未请求启动投屏")
                                            status = "仪表已入网，TCP 服务就绪。未收到 0x93 回执，本次仅核实网络。"
                                        } else {
                                            diag.finish("本次流程已确认到 IP 与 TCP；未请求自动启动投屏")
                                            status = "仪表已入网，TCP 服务就绪。请启动投屏，手填 IP 仍优先。"
                                        }
                                        return@waitStatus
                                    }
                                }
                                service.niuBleLog.record("蓝牙配网：取消（会话已变化或离开页面）")
                                diag.cancel("等待网络或 TCP 期间会话变化或离开页面")
                                status = if (!pageActive || !lifecycleResumed)
                                    "应用不在前台或已离开配网页，停止等待，未启动投屏。"
                                else "车辆会话已变化，停止等待，未启动投屏。"
                            }
                        } catch (timeout: TimeoutCancellationException) {
                            if (!startRequested || autoStartedLocal || mode != NiuConnectionMode.PHONE_HOTSPOT ||
                                replyClass != NiuReplyClass.ACCEPTED || !setup.fxPhoneCompatibility ||
                                !pageActive || !lifecycleResumed || !setup.live(service.setupSession(setup))) throw timeout
                            val peers = service.phonePeers(setup.model) ?: throw timeout
                            status = "未取得可用 IP，正在尝试历史地址和手机热点内的仪表…"
                            diag.detail(status)
                            peers.discoveryDeadline = System.nanoTime() + NiuPhoneHotspotTcpWait.BUDGET_MS * 1_000_000L
                            val address = runInterruptible(Dispatchers.IO) {
                                peers.next(null, peers.discoveryDeadline) {
                                    !pageActive || !lifecycleResumed || Thread.currentThread().isInterrupted
                                }
                            } ?: throw timeout
                            setup.discoveredPeers = peers
                            val candidate = NiuVehicleProjectionInfo(
                                NiuIpv4.of(address), NiuVehicleHotspotState.UNKNOWN, false, phoneTcpCandidate = true,
                            )
                            tryAutoStartAfterSetup(replyClass, profile != null, true, candidate)
                            succeeded = autoStartedLocal
                        }
                    }
                }
                val snapshot = pendingJoin
                if (snapshot != null && (!pageActive || !lifecycleResumed)) {
                    diag.cancel("离开配网页，已取消自动加入仪表热点")
                    status = "应用不在前台或已离开配网页，已取消自动加入，未启动投屏。"
                } else if (snapshot != null) {
                    val autoOutcome = withTimeoutOrNull(if (dashboardAdapter != null) 75_000L else 45_000L) {
                        if (dashboardAdapter != null) service.joinNiuDashboardWithRetry(setup, snapshot)
                        else service.joinNiuDashboardSetupPreset(setup, snapshot)
                    }
                    val outcome = autoOutcome ?: NiuDashboardJoinOutcome.Failed("入网超时，未确认已加入目标 Wi-Fi。")
                    service.niuBleLog.record(when {
                        autoOutcome == null -> "蓝牙配网：超时（自动加入未确认）"
                        outcome is NiuDashboardJoinOutcome.Joined -> "蓝牙配网：成功（已确认加入仪表热点预设）"
                        outcome is NiuDashboardJoinOutcome.Failed -> "蓝牙配网：失败（自动加入未完成）"
                        else -> "蓝牙配网：取消（会话、模式或预设已变化）"
                    })
                    when (outcome) {
                        is NiuDashboardJoinOutcome.Joined -> {
                            succeeded = true
                            diag.stage(
                                NiuWifiDiagnosticStage.IP,
                                "已加入绑定仪表热点并确认有效 IPv4（名称与地址已隐藏）",
                            )
                            val currentPreset = runCatching { service.niuJoinStore.read(snapshot.id) }.getOrNull()
                            val joinedCurrent = snapshot.sameAs(currentPreset) &&
                                setup.confirmDashboardJoined(service.setupSession(setup))
                            if (joinedCurrent && startRequested) {
                                withTimeoutOrNull(4_000L) {
                                    while (pageActive && !lifecycleResumed) delay(100)
                                }
                                val adapter = setup.setup as? NiuHotspotAdapter
                                val tcpFresh = if (adapter != null && pageActive &&
                                    setup.live(service.setupSession(setup))) {
                                    withTimeoutOrNull(2_500L) {
                                        runInterruptible(Dispatchers.IO) { adapter.dashboardTcpReady(1_500L) }
                                    } == true
                                } else false
                                if (tcpFresh) {
                                    diag.stage(NiuWifiDiagnosticStage.TCP, "加入热点后再次确认 TCP 服务就绪")
                                }
                                tryAutoStartAfterSetup(
                                    replyClass = NiuReplyClass.ACCEPTED,
                                    presetSame = joinedCurrent,
                                    freshReady = tcpFresh,
                                )
                                if (!autoStartedLocal && status.isEmpty()) {
                                    diag.fail("加入热点后新 TCP 未再次确认就绪，未启动投屏")
                                    status = "已确认加入仪表热点「${outcome.ssid}」，但新 TCP 未再次确认就绪，未启动投屏。"
                                }
                            } else if (joinedCurrent) {
                                diag.finish("已确认加入仪表热点与有效 IPv4；未请求自动启动投屏")
                                status = "已确认加入仪表热点「${outcome.ssid}」，未自动启动投屏。请按需手动启动。"
                            } else {
                                diag.fail("已加入仪表热点，但车辆会话或预设绑定已变化，未启动投屏")
                                status = "已加入仪表热点「${outcome.ssid}」，但车辆会话或预设绑定已变化，未启动投屏。"
                            }
                        }
                        is NiuDashboardJoinOutcome.Failed -> {
                            diag.fail("自动加入仪表热点未完成：${outcome.message}")
                            status = outcome.message
                        }
                        NiuDashboardJoinOutcome.Stale -> {
                            diag.cancel("车辆会话、连接方式或预设绑定已变化，取消自动入网")
                            status = "车辆会话、连接方式或预设绑定已变化，已取消自动入网；未启动投屏。"
                        }
                    }
                }
            } catch (_: TimeoutCancellationException) {
                if (unacknowledged) {
                    service.niuBleLog.record("蓝牙配网：只读核实超时（未确认网络/TCP，未自动重发）")
                    diag.fail("只读核实未在 18 秒内确认网络与 TCP，未自动重发")
                    status = "只读核实未在 18 秒内确认仪表入网与 TCP 就绪，未自动重发，未启动投屏。"
                } else {
                    service.niuBleLog.record("蓝牙配网：超时（等待回执或网络/TCP 状态）")
                    diag.fail("等待回执或网络/TCP 状态超时，未自动重发")
                    status = "车辆未在时限内确认网络和 TCP 状态，未自动重发，未启动投屏。"
                }
            } catch (e: CancellationException) {
                service.niuBleLog.record("蓝牙配网：取消（等待被中断）")
                diag.cancel("等待被中断")
                throw e
            } catch (_: Exception) {
                service.clearNiuSetupProjection(setup)
                service.niuBleLog.record("蓝牙配网：失败（异常）")
                diag.fail("配网流程异常")
                status = "配网未完成，请检查车辆连接；未启动投屏。"
            } finally {
                setup.endFxPolling()
                if (diag.active()) diag.cancel("本次配网流程结束")
                busy = false
                if (!succeeded && pageActive) retryable = true
                val heldLink = bleLink
                if (heldLink != null) {
                    bleLink = null
                    heldLink.cancel("本次配网结束，已释放自动连接。")
                }
                if (mode == NiuConnectionMode.PHONE_HOTSPOT) service.releaseNiuTempHotspotIfUnused()
            }
        }
    }
    fun confirmSend(joinPreset: Boolean, retried: Boolean = false) {
        if (busy || sent) return
        val setup = attempt
        if (setup != null) {
            startSetup(setup, joinPreset)
            return
        }
        if (!niuSetupAutoLinkModeSupported(mode)) return
        val readiness = niuSetupBleReadiness(appContext)
        if (readiness !is NiuSetupBleReadiness.Ready) service.niuBleLog.record("配网预检 · " + readiness.message)
        if (readiness is NiuSetupBleReadiness.NeedPermission) {
            val targetAddress = niuSetupBleTargetAddress(appContext)
            val targetDigest = targetAddress?.let(::niuBleDeviceDigest)
            permissionPendingJoin = joinPreset
            pendingDraft = NiuSetupDraft(name, password, presetOrigin, startAfterSetup, joinPreset,
                targetAddress, targetDigest)
            bleAwaitingPermission = true
            blePermissionResult = null
            blePhase = NiuSetupBlePhase.FAILED
            bleMessage = readiness.message
            status = readiness.message
            blePermissionLauncher.launch(NiuBleController.connectPermissions())
            return
        }
        if (readiness !is NiuSetupBleReadiness.Ready) {
            blePhase = NiuSetupBlePhase.FAILED
            bleMessage = readiness.message
            status = readiness.message
            return
        }
        if (niuSetupNeedsExternalProfile(mode)) {
            val tempProfile = if (mode == NiuConnectionMode.PHONE_HOTSPOT) service.niuTempHotspotProfile() else null
            val usingTemp = mode == NiuConnectionMode.PHONE_HOTSPOT && tempProfile != null && tempProfile.name == name
            if (usingTemp) {
                if (service.niuTempHotspotIdentity(tempProfile) == null) {
                    service.niuBleLog.record("蓝牙配网：未发起（临时热点已失效）")
                    status = "临时热点已失效或被替换，未发送网络信息；请重新创建或手动填写。"
                    return
                }
            } else {
                val profile = NiuJoinProfile(name, password)
                if (!profile.valid() || profile.password.isEmpty()) {
                    service.niuBleLog.record("蓝牙配网：未发起（参数无效）")
                    status = "名称限 1–32 字节，WPA2 密码限 8–63 个可打印 ASCII 字符"
                    return
                }
            }
        }
        busy = true
        pendingJoinPreset = joinPreset
        pendingDraft = NiuSetupDraft(name, password, presetOrigin, startAfterSetup, joinPreset,
            readiness.address, readiness.digest)
        val diag = if (retried) currentWifiDiag() else beginWifiDiag()
        diag.stage(
            NiuWifiDiagnosticStage.BLUETOOTH,
            "开始连接当前账户精确绑定的蓝牙设备（名称不参与身份判断）",
        )
        blePhase = NiuSetupBlePhase.CONNECTING
        bleMessage = readiness.message
        status = "正在连接已选蓝牙设备并完成车辆授权，尚未发送网络信息…"
        val link = NiuSetupBleLink(
            context = appContext,
            diagnostics = service.niuBleLog,
            phoneHotspotSetup = niuPhoneHotspotCompatibility(model, mode),
            dashboardSetup = dashboard && service.niuSettings(model).dashboardCompatibility,
            onWheel = service::onNiuWheel,
            stillValid = {
                pageActive && service.state.value.model == model &&
                    service.niuSettings(model).connectionMode == mode
            },
        ) { phase, message ->
            blePhase = phase
            bleMessage = message
            when (phase) {
                NiuSetupBlePhase.CONNECTING ->
                    if (!diag.visited(NiuWifiDiagnosticStage.BLUETOOTH)) {
                        diag.stage(NiuWifiDiagnosticStage.BLUETOOTH, "正在连接当前绑定蓝牙设备")
                    }
                NiuSetupBlePhase.DISCOVERING -> diag.detail("已连接，正在发现并匹配主协议服务")
                NiuSetupBlePhase.NOTIFYING -> diag.detail("服务匹配完成，正在开启通知")
                NiuSetupBlePhase.AUTHORIZING ->
                    diag.stage(NiuWifiDiagnosticStage.AUTHORIZATION, "通知已开启，等待车辆授权")
                NiuSetupBlePhase.READY ->
                    diag.stage(NiuWifiDiagnosticStage.AUTHORIZATION, "车辆授权与当前设备会话已验证")
                NiuSetupBlePhase.FAILED -> if (!sent || mode != NiuConnectionMode.PHONE_HOTSPOT)
                    diag.fail(message.ifBlank { "蓝牙连接或授权失败" })
                NiuSetupBlePhase.CANCELLED -> if (!sent || mode != NiuConnectionMode.PHONE_HOTSPOT)
                    diag.cancel(message.ifBlank { "蓝牙连接或授权已取消" })
                else -> Unit
            }
            if (phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED) {
                if (!sent) {
                        status = message
                        busy = false
                    }
            }
        }
        val dashboardAp = dashboard && service.niuSettings(model).dashboardCompatibility
        if ((mode == NiuConnectionMode.PHONE_HOTSPOT || dashboardAp) && !retried) {
            val credentials = NiuKqiCredentialVault.current()
            val preset = NiuBlePresets.selected(appContext)?.digest
            val tempId = service.niuTempHotspotProfile()?.let { service.niuTempHotspotIdentity(it) }
            link.onTemporaryAuthFailure = retry@{ phase, auth ->
                if (!niuPhoneSetupRetryAllowed(mode, phase, auth, retried, sent, dashboardAp) || bleLink !== link ||
                    !lifecycleResumed || credentials == null) return@retry false
                status = "车辆授权暂未完成，2 秒后自动重连一次，尚未发送热点资料…"
                bleMessage = status
                diag.detail(status)
                scope.launch {
                    delay(2_000L)
                    if (bleLink !== link || !pageActive) return@launch
                    bleLink = null
                    busy = false
                    val valid = !sent && attempt == null && service.state.value.model == model &&
                        service.niuSettings(model).connectionMode == mode &&
                        (!dashboardAp || service.niuSettings(model).dashboardCompatibility) &&
                        credentials === NiuKqiCredentialVault.current() &&
                        preset == NiuBlePresets.selected(appContext)?.digest &&
                        tempId == service.niuTempHotspotProfile()?.let { service.niuTempHotspotIdentity(it) } &&
                        niuSetupDraftStillConfirmed(
                            pendingDraft, name, password, presetOrigin, startAfterSetup, joinPreset,
                            pageActive, lifecycleResumed && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED),
                            niuSetupBleReadiness(appContext), readiness.address, readiness.digest,
                        )
                    if (!valid) {
                        status = "配网条件已变化，已取消重连，未发送热点资料。"
                        bleMessage = status
                        blePhase = NiuSetupBlePhase.CANCELLED
                        diag.cancel(status)
                        pendingDraft = null
                        return@launch
                    }
                    confirmSend(joinPreset, retried = true)
                }
                true
            }
        }
        link.onReady = {
            val credentialsNow = NiuKqiCredentialVault.current()
            val readinessNow = niuSetupBleReadiness(
                credentials = credentialsNow,
                selectedDigest = NiuBlePresets.selected(appContext)?.digest,
                permissionGranted = NiuBleController.hasPermissions(appContext, NiuBleController.connectPermissions()),
                bluetoothEnabled = niuSetupBleBluetoothEnabled(appContext),
                otherSessionActive = false,
            )
            val resumedNow = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
            val expectedAddress = pendingDraft?.targetAddress
            val expectedDigest = pendingDraft?.targetDigest
            val confirmedNow = expectedAddress != null && expectedDigest != null &&
                niuSetupDraftStillConfirmed(
                    pending = pendingDraft,
                    name = name,
                    password = password,
                    presetOrigin = presetOrigin,
                    startAfterSetup = startAfterSetup,
                    joinPreset = pendingJoinPreset,
                    pageActive = pageActive,
                    lifecycleResumed = resumedNow,
                    readiness = readinessNow,
                    expectedAddress = expectedAddress,
                    expectedDigest = expectedDigest,
                )
            if (!confirmedNow) {
                val msg = when {
                    !pageActive || !resumedNow ->
                        "应用不在前台或已离开配网页，已取消本次自动连接，未发送网络信息。"
                    readinessNow is NiuSetupBleReadiness.NeedPermission ||
                        readinessNow is NiuSetupBleReadiness.BluetoothOff ->
                        readinessNow.message + " 未发送网络信息。"
                    else -> "等待期间当前账户车辆、网络信息、蓝牙目标或启动选项已变化，已取消，未发送网络信息。"
                }
                pendingDraft = null
                link.cancel(msg)
                if (!pageActive || !resumedNow) diag.cancel(msg) else diag.fail(msg)
                blePhase = NiuSetupBlePhase.FAILED
                bleMessage = msg
                status = msg
                busy = false
            } else {
                val ready = service.newNiuNetworkSetup(model, mode)
                if (ready == null) {
                    val msg = service.niuNetworkSetupUnavailableReason(model, mode)
                    pendingDraft = null
                    link.cancel(msg)
                    diag.fail(msg)
                    blePhase = NiuSetupBlePhase.FAILED
                    bleMessage = msg
                    status = msg
                    busy = false
                } else {
                    pendingDraft = null
                    attempt = ready
                    busy = false
                    startSetup(ready, pendingJoinPreset)
                    if (!sent) {
                        // startSetup 早退（参数/预设/会话已变化）时不能永久占用忙碌状态或蓝牙会话。
                        link.cancel("配网未发起（会话、预设或参数已变化），已释放本次自动连接，未发送网络信息。")
                        if (bleLink === link) bleLink = null
                        if (diag.active()) diag.fail("配网未发起（会话、预设或参数已变化），已释放本次自动连接")
                        blePhase = NiuSetupBlePhase.FAILED
                        bleMessage = status.ifBlank { "配网未发起，未发送网络信息。" }
                        busy = false
                    }
                }
            }
        }
        if (link.begin(readiness.address, readiness.digest)) bleLink = link
        else {
            if (diag.active()) diag.fail("蓝牙连接未启动")
            busy = false
            bleLink = null
        }
    }
    LaunchedEffect(autoMode, mode, autoProfile, tempHotspot, attempt, lifecycleResumed, name, password, pageActive,
        autoSendTriggered, autoTempAttempted) {
        if (autoMode && dashboard && pageActive && lifecycleResumed && !autoSendTriggered && !busy && !sent) {
            autoSendTriggered = true
            confirmSend(boundInfo.status == NiuDashboardJoinStatus.READY)
            return@LaunchedEffect
        }
        if (!autoMode || mode != NiuConnectionMode.PHONE_HOTSPOT || !pageActive || !lifecycleResumed) {
            return@LaunchedEffect
        }
        if (autoSendTriggered || busy || sent) return@LaunchedEffect
        val tempProfileNow = service.niuTempHotspotProfile()
        if (tempHotspot is NiuTempHotspotStatus.Ready && tempProfileNow != null) {
            if (name != tempProfileNow.name) {
                name = tempProfileNow.name
                password = ""
                return@LaunchedEffect
            }
            autoSendTriggered = true
            confirmSend(false)
            return@LaunchedEffect
        }
        if (autoProfile != null) {
            autoSendTriggered = true
            confirmSend(false)
            return@LaunchedEffect
        }
        if (tempHotspot is NiuTempHotspotStatus.Starting) return@LaunchedEffect
        if (!autoTempAttempted) {
            autoTempAttempted = true
            startTempHotspot()
        }
    }
    LaunchedEffect(blePermissionResult) {
        val granted = blePermissionResult ?: return@LaunchedEffect
        if (!granted) {
            bleAwaitingPermission = false
            pendingDraft = null
            blePhase = NiuSetupBlePhase.FAILED
            bleMessage = NiuSetupBleReadiness.NeedPermission.message
            status = bleMessage
            busy = false
            return@LaunchedEffect
        }
        val awaiting = bleAwaitingPermission
        bleAwaitingPermission = false
        if (awaiting) {
            val draft = pendingDraft
            val resumedNow = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
            val targetAddress = niuSetupBleTargetAddress(appContext)
            val sameDraft = draft != null && pageActive && resumedNow &&
                draft == NiuSetupDraft(name, password, presetOrigin, startAfterSetup, permissionPendingJoin,
                    targetAddress, targetAddress?.let(::niuBleDeviceDigest))
            pendingDraft = null
            if (!sameDraft) {
                val msg = "权限回调期间页面不在前台或输入、目标已变化，已取消，未发送网络信息。"
                blePhase = NiuSetupBlePhase.FAILED
                bleMessage = msg
                status = msg
                busy = false
                return@LaunchedEffect
            }
            confirmSend(permissionPendingJoin)
        }
    }
    val currentCredentials = NiuKqiCredentialVault.current()
    val selectedInstrument = NiuBlePresets.selected(appContext)
    val currentSelectedDigest = selectedInstrument?.digest
    val liveSetupAttempt = attempt?.takeIf { it.live(service.setupSession(it)) }
    val protocolSupported = currentCredentials != null && liveSetupAttempt != null && run {
        val protocol = liveSetupAttempt.setup.setupProtocolVersion
        protocol != null &&
            liveSetupAttempt.setup.matchesSetupProtocol(currentCredentials, mode) &&
            protocol in setOf(20, 21) &&
            currentCredentials.projectionFeatures["wifi_navigation"] == true &&
            currentCredentials.projectionFeatures["sup_conf_network"] != null
    }
    val modeSupported = liveSetupAttempt != null && runCatching {
        liveSetupAttempt.setup.supportsSetup(mode)
    }.getOrDefault(false)
    val setupCapabilityText = currentCredentials?.let { credentials ->
        val identity = niuSetupSendIdentity(credentials, currentSelectedDigest)
        niuSetupCapabilityLabel(mode, credentials.projectionFeatures, NiuSetupCapabilityEvidence(
            authorized = liveSetupAttempt != null,
            currentDevice = liveSetupAttempt != null && identity != null &&
                liveSetupAttempt.setup.setupDeviceDigest == identity.deviceDigest,
            currentAccount = liveSetupAttempt != null && identity != null,
            sameMode = liveSetupAttempt != null && liveSetupAttempt.mode == mode,
            protocolSupported = protocolSupported,
            modeSupported = modeSupported,
        ))
    } ?: "配网待验证"
    val showingProgress = busy && sent
    NiuSettingsScreen(onDismissRequest = { close() }, title = {
        Text(if (autoMode || busy) "配网自动授权" else "车辆 Wi-Fi 配网")
    },
        text = {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
                if (autoMode || busy) {
                    NiuInstrumentHeader(selectedInstrument?.name ?: attempt?.vehicle ?: "所选仪表",
                        "仅连接所选仪表，授权后自动配网。")
                    HorizontalDivider(Modifier.padding(vertical = 14.dp))
                    if (busy) {
                        Text(if (sent) "所选车辆已授权，正在继续本次配网…"
                            else bleMessage.ifBlank { status })
                        return@Column
                    }
                } else {
                    Text(mode.title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                }
                currentCredentials?.let { vehicle ->
                    RawText(NiuLoc.tr("当前车辆：") + (vehicle.vehicleLabel ?: vehicle.bleName ?: vehicle.maskedMac()),
                        style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.SemiBold)
                    Text(niuVehicleDashboardBleLabel(vehicle.projectionFeatures),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    RawText(NiuLoc.template("配网能力：{1}", NiuLoc.tr(setupCapabilityText)),
                        style = MaterialTheme.typography.bodySmall,
                        color = if (setupCapabilityText == "支持配网") MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (fxPhone && !autoMode) {
                    Text("可用临时热点、手机个人热点或其他设备的热点。使用外部热点时，请先让手机连上该热点，再填写相同的热点名称和密码。确认后通过已授权蓝牙发送一次热点信息，每秒查询仪表入网状态，最多等待 18 秒。核实仪表 IP 后再连接投屏。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary)
                }
                if (!sent && !autoMode) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("配网后启动投屏（仅本次）")
                            Text("默认关闭；仅在本次明确确认且新状态就绪时启动一次，不保存此选项。取消、超时、跳页、未知状态或已有投屏时不启动、不接管。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Switch(checked = startAfterSetup, enabled = !busy, onCheckedChange = { startAfterSetup = it })
                    }
                    if (startAfterSetup && dashboard && boundInfo.status != NiuDashboardJoinStatus.READY) {
                        Text("当前未绑定可用预设，「请求热点」不会自动启动投屏；请先扫码或手填绑定预设。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error)
                    } else if (startAfterSetup && dashboard) {
                        Text("「仅请求」不会自动加入或启动投屏；「请求并加入」在预设加入成功且新 TCP 就绪后才启动。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                if (mode == NiuConnectionMode.PHONE_HOTSPOT &&
                    (!sent || tempHotspot is NiuTempHotspotStatus.Starting || tempHotspot is NiuTempHotspotStatus.Ready)) {
                    if (!autoMode) Text("临时热点由 Android 系统创建，通常没有互联网，仅供本机与车辆本次配网；名称和密码只保留在内存，不写入预设、日志或剪贴板。系统不支持、定位关闭或已有热点占用时会提示改用系统个人热点或手动填写。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    when (val temp = tempHotspot) {
                        NiuTempHotspotStatus.Starting -> Text("正在请求系统创建临时热点…")
                        is NiuTempHotspotStatus.Ready -> RawText(
                            when {
                                temp.adopted -> NiuLoc.template(
                                    "临时热点使用中（{1}）。关闭车辆投屏、切换连接方式或服务结束时自动释放，也可点击关闭。", temp.ssid)
                                autoMode -> NiuLoc.template(
                                    "临时热点已创建（{1}）。正在自动通过已授权蓝牙配网，无需再次确认。", temp.ssid)
                                else -> NiuLoc.template(
                                    "临时热点已创建（{1}）。请核对车辆后点击下方「确认发送」；不会自动发送，也不会写入预设或日志。", temp.ssid)
                            }
                        )
                        is NiuTempHotspotStatus.Failed -> Text(temp.message, color = MaterialTheme.colorScheme.error)
                        NiuTempHotspotStatus.Idle -> Unit
                    }
                    if (tempHotspotIssue.isNotEmpty()) Text(tempHotspotIssue, color = MaterialTheme.colorScheme.error)
                    if (!autoMode) Row {
                        val temp = tempHotspot
                        if (!sent && temp !is NiuTempHotspotStatus.Starting && temp !is NiuTempHotspotStatus.Ready) {
                            TextButton(enabled = !busy, onClick = {
                                service.selectNiuAppHotspot(model, true)
                                startTempHotspot()
                            }) {
                                Text(if (fxPhone) "推荐：创建临时热点" else "创建临时热点")
                            }
                        }
                        if (temp is NiuTempHotspotStatus.Starting || temp is NiuTempHotspotStatus.Ready) {
                            TextButton(enabled = !busy, onClick = {
                                closeTempHotspot()
                                service.selectNiuAppHotspot(model, false)
                            }) { Text("使用系统热点") }
                        }
                    }
                }
                if (!sent && !dashboard && !autoMode) {
                    Text(if (mode == NiuConnectionMode.PHONE_HOTSPOT) "停车后可使用上方系统临时热点，或在系统设置手动开启手机热点并核对车辆与热点名称。"
                        else "请先让手机加入目标 Wi-Fi，并核对车辆与网络名称。")
                    Text("确认后仅提交一次，不保存密码。配网数据未做应用层加密，建议使用临时密码。")
                    if (attempt == null) {
                        val readiness = niuSetupBleReadiness(appContext)
        if (readiness !is NiuSetupBleReadiness.Ready) service.niuBleLog.record("配网预检 · " + readiness.message)
                        Text("当前没有已授权的蓝牙会话：可先填写并核对网络信息（仅本次界面内存，不保存、不写入日志）；点击下方确认按钮后才会连接精确匹配账户车辆的蓝牙设备并完成车辆授权。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Text(readiness.message, style = MaterialTheme.typography.bodySmall,
                            color = if (readiness is NiuSetupBleReadiness.Ready) MaterialTheme.colorScheme.primary
                            else MaterialTheme.colorScheme.error)
                        RawText(NiuLoc.tr("当前无法提交：") + NiuLoc.tr(service.niuNetworkSetupUnavailableReason(model, mode)),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (readiness == NiuSetupBleReadiness.NeedLogin) {
                            TextButton(enabled = !busy, onClick = { credentialDialog = true }) { Text("登录/导入车辆凭据") }
                        }
                        if (readiness == NiuSetupBleReadiness.NeedDevice || readiness == NiuSetupBleReadiness.Mismatch) {
                            if (onOpenBle != null) {
                                TextButton(enabled = !busy, onClick = { close(); onOpenBle() }) { Text("打开小牛蓝牙连接选择设备") }
                            } else {
                                Text("请在「小牛蓝牙连接」中保存并选择自己的蓝牙设备。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        if (readiness == NiuSetupBleReadiness.Busy) {
                            Text("请等待现有连接或授权结束，或在「小牛蓝牙连接」中断开后再重试；不会覆盖已有连接。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        val phase = blePhase
                        if (phase != null && phase != NiuSetupBlePhase.IDLE) {
                            Text(bleMessage.ifBlank { phase.text },
                                style = MaterialTheme.typography.bodySmall,
                                color = if (phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED)
                                    MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary)
                        }
                    } else {
                        TextButton(enabled = !busy && !vehicleStatusBusy, onClick = {
                            val setup = attempt
                            if (setup == null || !setup.live(service.setupSession(setup))) {
                                vehicleStatusText = "车辆蓝牙会话已变化，请重新打开配网页。"
                            } else {
                                vehicleStatusBusy = true
                                scope.launch {
                                    val info = runCatching {
                                        withContext(Dispatchers.IO) { setup.queryProjectionStatus(2_000L) }
                                    }.getOrNull()
                                    val phase = (setup.session as? NiuProjectionSessionCoordinator)?.state
                                    val currentBusy = service.state.value.connecting ||
                                        phase == NiuProjectionSessionState.BUSY
                                    val supported = runCatching { setup.setup.supportsSetup(mode) }.getOrDefault(false)
                                    vehicleStatusText = niuVehicleNetworkStatusSummary(phase, info, currentBusy, supported)
                                    vehicleStatusBusy = false
                                }
                            }
                        }) { Text(if (vehicleStatusBusy) "正在查询车辆状态…" else "查询车辆当前网络状态") }
                        if (vehicleStatusText.isNotEmpty()) {
                            Text(vehicleStatusText, style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Text("仅查询车端返回的当前网络状态与 IPv4（只读）；「本机历史网络」只保存在手机，无法读取或替换仪表端已保存列表。车端忙或已入网时请先在仪表端断开，再切换网络。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (mode == NiuConnectionMode.CONFIGURED_NETWORK && joinId != null) {
                        val saved = localPreset
                        if (saved != null && saved.valid() && saved.password.isNotEmpty()) {
                            RawText(NiuLoc.template("本机已保存预设「{1}」（仅本机，可切换或修改）。", saved.name),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Row {
                                TextButton(onClick = {
                                    name = saved.name
                                    password = saved.password
                                    presetOrigin = "preset"
                                    status = "已填入本机预设，请核对车辆和网络后确认发送；不会自动覆盖仪表当前连接。"
                                }) { Text("填入本机预设") }
                                TextButton(onClick = {
                                    val deleted = runCatching {
                                        service.niuJoinStore.deletePreset(joinId, saved.name)
                                    }.getOrDefault(false)
                                    if (deleted) {
                                        if (name == saved.name) {
                                            password = ""
                                            presetOrigin = null
                                        }
                                        presetRefresh++
                                        status = "已删除本机预设「${saved.name}」及同名历史；其他本机历史保留，未自动发送网络信息。"
                                    } else {
                                        status = "删除本机预设失败，未更改预设或历史；请重试。"
                                    }
                                }) { Text("删除本机预设") }
                            }
                        }
                        if (localHistory.isNotEmpty()) {
                            Text("本机历史网络（仅本机加密保存，最多 10 条；已确认成功与仅保存分开标记）：",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            localHistory.forEach { item ->
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    TextButton(onClick = {
                                        if (item.name != name) {
                                            password = ""
                                        }
                                        name = item.name
                                        password = item.password
                                        presetOrigin = "history"
                                        status = "已填入本机历史网络，请核对车辆后确认发送；不会自动发送。"
                                    }) { RawText(NiuLoc.template("填入 {1} · {2}", item.name, NiuLoc.tr(niuHistoryConfirmLabel(item.name in confirmedHistoryNames)))) }
                                    TextButton(onClick = {
                                        val removed = runCatching {
                                            service.niuJoinStore.forgetProfileName(joinId, item.name)
                                        }.getOrDefault(false)
                                        if (removed) {
                                            if (name == item.name) {
                                                password = ""
                                                presetOrigin = null
                                            }
                                            presetRefresh++
                                            status = "已从本机历史删除「${item.name}」；未改动本机预设；未自动发送网络信息。"
                                        } else {
                                            status = "删除本机历史失败，未更改记录；请重试。"
                                        }
                                    }) { Text("删除历史") }
                                }
                            }
                            TextButton(onClick = {
                                val cleared = runCatching {
                                    service.niuJoinStore.clearHistory(joinId)
                                }.getOrDefault(false)
                                if (cleared) {
                                    if (presetOrigin == "history") {
                                        password = ""
                                        presetOrigin = null
                                    }
                                    presetRefresh++
                                    status = "已清空本机历史网络；未改动本机预设；未自动发送网络信息。"
                                } else {
                                    status = "清空本机历史失败，未更改记录；请重试。"
                                }
                            }) { Text("清空本机历史") }
                        }
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            TextButton(onClick = { configurePreset = true }) {
                                Text(if (saved != null) "修改本机预设" else "扫码或手填本机预设")
                            }
                            TextButton(onClick = { openNearbyWifi() }) { Text("附近 Wi-Fi") }
                        }
                        Text("「附近 Wi-Fi」为手机可见/最近扫描结果，仅点击时显式读取，不后台扫描；选择只填入名称，不自动发送。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (nearbyResults.isNotEmpty()) {
                            Text("手机可见 · 最近扫描结果（按信号从强到弱；更换网络会清空原密码）",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            nearbyResults.forEach { entry ->
                                TextButton(onClick = {
                                    if (entry.ssid != name) {
                                        password = ""
                                    }
                                    presetOrigin = null
                                    name = entry.ssid
                                    status = "已选择附近 Wi-Fi 名称；请填写密码并核对车辆后确认发送，不会自动发送。"
                                }) { RawText("${entry.ssid} · ${entry.rssi} dBm") }
                            }
                        }
                    }
                    if (!tempActive) TextButton(enabled = !busy, onClick = { scanNetwork = true }) { Text("从 Wi-Fi 二维码填入") }
                    OutlinedTextField(name, {
                        if (it != name) {
                            password = ""
                            presetOrigin = null
                        }
                        name = it
                    }, label = { Text(if (tempActive) "临时热点名称（系统提供）" else "网络名称") },
                        singleLine = true, enabled = !busy && !tempActive)
                    if (!tempActive) OutlinedTextField(password, {
                        password = it
                        presetOrigin = null
                    }, label = { Text("WPA2 密码") },
                        singleLine = true, enabled = !busy,
                        visualTransformation = PasswordVisualTransformation())
                    else Text("当前使用系统本次创建的临时热点；密码由系统提供且仅保留在内存，不显示、不保存、不复制到剪贴板。关闭临时热点后可手动填写网络。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                } else if (!sent) {
                    Text("停车后请求仪表开启热点（实验）。不发送密码。")
                    if (attempt == null) {
                        val readiness = niuSetupBleReadiness(appContext)
        if (readiness !is NiuSetupBleReadiness.Ready) service.niuBleLog.record("配网预检 · " + readiness.message)
                        Text("当前没有已授权的蓝牙会话：仍可先绑定仪表热点预设并选择仅请求/请求并加入；点击下方按钮后会连接精确匹配账户车辆的蓝牙设备并授权，按原有回执、新 TCP 与预设门槛执行，不向仪表发送密码。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Text(readiness.message, style = MaterialTheme.typography.bodySmall,
                            color = if (readiness is NiuSetupBleReadiness.Ready) MaterialTheme.colorScheme.primary
                            else MaterialTheme.colorScheme.error)
                        RawText(NiuLoc.tr("当前无法提交：") + NiuLoc.tr(service.niuNetworkSetupUnavailableReason(model, mode)),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (readiness == NiuSetupBleReadiness.NeedLogin) {
                            TextButton(enabled = !busy, onClick = { credentialDialog = true }) { Text("登录/导入车辆凭据") }
                        }
                        if (readiness == NiuSetupBleReadiness.NeedDevice || readiness == NiuSetupBleReadiness.Mismatch) {
                            if (onOpenBle != null) {
                                TextButton(enabled = !busy, onClick = { close(); onOpenBle() }) { Text("打开小牛蓝牙连接选择设备") }
                            } else {
                                Text("请在「小牛蓝牙连接」中保存并选择自己的蓝牙设备。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        if (readiness == NiuSetupBleReadiness.Busy) {
                            Text("请等待现有连接或授权结束，或在「小牛蓝牙连接」中断开后再重试；不会覆盖已有连接。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        val phase = blePhase
                        if (phase != null && phase != NiuSetupBlePhase.IDLE) {
                            Text(bleMessage.ifBlank { phase.text },
                                style = MaterialTheme.typography.bodySmall,
                                color = if (phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED)
                                    MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary)
                        }
                    }
                    when (boundInfo.status) {
                        NiuDashboardJoinStatus.READY -> RawText(
                            NiuLoc.template("已绑定预设：{1}。选择「请求并加入」后，仅在该请求被明确确认并收到新 TCP 就绪状态时自动加入；是否启动投屏取决于上方本次选项。", boundInfo.ssid)
                        )
                        NiuDashboardJoinStatus.MISSING_PASSWORD -> RawText(
                            NiuLoc.template("已绑定预设「{1}」，但缺少可用密码，无法自动加入。请点「扫码或手填绑定预设」重新保存，或仅请求热点。", boundInfo.ssid)
                        )
                        NiuDashboardJoinStatus.NONE -> Text(
                            "尚未绑定此车型的仪表热点预设。首次使用可点「扫码或手填绑定预设」就地配置，或仅请求热点。"
                        )
                    }
                    if (joinId != null) {
                        TextButton(onClick = { configurePreset = true }) {
                            Text(if (boundInfo.status == NiuDashboardJoinStatus.READY) "修改绑定预设" else "扫码或手填绑定预设")
                        }
                    }
                }
                ap?.let { RawText(NiuLoc.tr("绑定仪表热点「") + it.name + NiuLoc.tr("」？启动时会请求加入，不会覆盖已有预设。")) }
                if (autoMode && !busy) {
                    val phase = blePhase
                    if (phase != null && phase != NiuSetupBlePhase.IDLE && bleMessage != status) {
                        Text(bleMessage.ifBlank { phase.text },
                            style = MaterialTheme.typography.bodySmall,
                            color = if (phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED)
                                MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary)
                    }
                    if (attempt == null) {
                        val readiness = niuSetupBleReadiness(appContext)
        if (readiness !is NiuSetupBleReadiness.Ready) service.niuBleLog.record("配网预检 · " + readiness.message)
                        if (readiness !is NiuSetupBleReadiness.Ready) {
                            Text(readiness.message, style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.error)
                            if (readiness == NiuSetupBleReadiness.NeedLogin) {
                                TextButton(onClick = { credentialDialog = true }) { Text("登录/导入车辆凭据") }
                            }
                            if ((readiness == NiuSetupBleReadiness.NeedDevice || readiness == NiuSetupBleReadiness.Mismatch) &&
                                onOpenBle != null) {
                                TextButton(onClick = { close(); onOpenBle() }) { Text("打开小牛蓝牙连接选择设备") }
                            }
                        }
                    }
                    if (!dashboard && autoProfile == null &&
                        (tempHotspot is NiuTempHotspotStatus.Failed || tempHotspotIssue.isNotEmpty()) &&
                        onOpenManualPhoneSettings != null) {
                        TextButton(onClick = {
                            close()
                            onOpenManualPhoneSettings()
                        }) { Text("改用手动热点") }
                    }
                }
                if (status.isNotEmpty()) Text(status)
                if (retryable && !busy) {
                    TextButton(onClick = {
                        attempt = null
                        sent = false
                        retryable = false
                        password = if (autoMode && autoProfile != null && mode == NiuConnectionMode.PHONE_HOTSPOT)
                            autoProfile.password else ""
                        if (autoMode) {
                            autoSendTriggered = false
                            if (autoProfile == null) autoTempAttempted = false
                        }
                        presetOrigin = null
                        status = if (autoMode) {
                            "上一次自动配网未完成；正在重试本次自动配网，不会无限重发。"
                        } else {
                            "上一次配网未完成；请重新核对网络并点击发送，可能需重新输入密码。不会自动重发。"
                        }
                    }, modifier = Modifier.fillMaxWidth()) { Text(if (autoMode) "重试自动配网" else "重新手动发起") }
                }
                if (autoMode && !busy && !sent && !retryable &&
                    (autoSendTriggered || blePhase in setOf(NiuSetupBlePhase.FAILED, NiuSetupBlePhase.CANCELLED) ||
                        attempt == null || tempHotspot is NiuTempHotspotStatus.Failed || tempHotspotIssue.isNotEmpty())) {
                    TextButton(onClick = {
                        attempt = null
                        retryable = false
                        autoSendTriggered = false
                        if (autoProfile == null) {
                            autoTempAttempted = false
                            password = ""
                        } else {
                            password = autoProfile.password
                        }
                        presetOrigin = null
                        status = "正在重试自动配网…"
                    }, modifier = Modifier.fillMaxWidth()) { Text("重试自动配网") }
                }
            }
        },
        confirmButton = {
            if (!busy && !autoMode && !sent) {
                if (dashboard) {
                    if (boundInfo.status == NiuDashboardJoinStatus.READY) {
                        Row {
                            TextButton(enabled = !busy, onClick = { confirmSend(false) }) { Text("仅请求") }
                            TextButton(enabled = !busy, onClick = { confirmSend(true) }) {
                                Text(if (startAfterSetup) "请求并加入并启动投屏" else "请求并加入")
                            }
                        }
                    } else {
                        TextButton(enabled = !busy, onClick = { confirmSend(false) }) { Text("请求热点") }
                    }
                } else {
                    TextButton(enabled = !busy, onClick = { confirmSend(false) }) {
                        Text(if (startAfterSetup) "本次配网并启动投屏" else "确认发送")
                    }
                }
            }
            if (!busy) ap?.let { network ->
                TextButton(onClick = {
                    val id = niuJoinKey(model, mode)
                    val setupNow = attempt
                    if (id == null || setupNow == null || !setupNow.live(service.setupSession(setupNow)) ||
                        service.hasNiuJoinProfile(id)) {
                        status = "会话已变化或存在预设，请在「Wi-Fi 管理」中核对已选网络。"
                    } else if (runCatching { service.niuJoinStore.save(id, network) }.isSuccess) {
                        ap = null
                        permissions.launch(if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
                            else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
                    } else status = "未能加密保存仪表热点。"
                }) { Text("保存并绑定") }
            }
        }, dismissButton = {
            if (busy && !sent) NiuStopWaitingButton(close)
        })
    if (showingProgress) {
        NiuSetupProgressDialog(readingAddress, status, close)
    }
}

@Composable
internal fun NiuInstrumentHeader(title: String, subtitle: String? = null, symbol: androidx.compose.ui.graphics.vector.ImageVector = SettingsSymbols.Antenna) {
    val colors = MaterialTheme.colorScheme
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
        Surface(shape = RoundedCornerShape(14.dp), color = colors.primary.copy(alpha = .14f)) {
            Icon(symbol, null, Modifier.padding(11.dp).size(24.dp), tint = colors.primary)
        }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            subtitle?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant) }
        }
    }
}

@Composable
private fun NiuStopWaitingButton(onStop: () -> Unit) {
    FilledTonalButton(onClick = onStop, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        shape = RoundedCornerShape(14.dp), colors = ButtonDefaults.filledTonalButtonColors(
            containerColor = MaterialTheme.colorScheme.onSurface.copy(alpha = .10f),
            contentColor = MaterialTheme.colorScheme.onSurface)) {
        Text("停止等待", fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun NiuSetupProgressDialog(readingAddress: Boolean, message: String, onStop: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Dialog(onDismissRequest = onStop, properties = DialogProperties(
        dismissOnClickOutside = false, usePlatformDefaultWidth = false)) {
        Surface(shape = RoundedCornerShape(26.dp), color = colors.surfaceContainerHigh,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 12.dp).widthIn(max = 344.dp).fillMaxWidth()) {
            Column(Modifier.verticalScroll(rememberScrollState())
                .padding(start = 22.dp, end = 22.dp, top = 24.dp, bottom = 20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                NiuInstrumentHeader("车辆 Wi-Fi 配网", symbol = SettingsSymbols.Wifi)
                NiuSetupSteps(readingAddress)
                Text(message.ifBlank { "请保持 App 在前台。" }, style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant)
                NiuStopWaitingButton(onStop)
            }
        }
    }
}

@Composable
private fun NiuSetupSteps(readingAddress: Boolean) {
    val colors = MaterialTheme.colorScheme
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        val step = if (readingAddress) 2 else 1
        val labels = listOf("车辆已授权", if (readingAddress) "已提交配网请求" else "正在确认配网请求",
            if (readingAddress) "正在获取仪表 IP" else "获取仪表 IP")
        labels.forEachIndexed { index, label ->
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                when {
                    index < step -> Icon(Icons.Filled.CheckCircle, "完成", Modifier.size(20.dp),
                        tint = androidx.compose.ui.graphics.Color(0xFF28B578))
                    index == step -> CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                    else -> Surface(Modifier.size(20.dp), shape = androidx.compose.foundation.shape.CircleShape,
                        color = colors.surfaceVariant, border = androidx.compose.foundation.BorderStroke(1.dp, colors.outline)) {}
                }
                Text(label, color = if (step == index) colors.primary else colors.onSurfaceVariant,
                    fontWeight = if (step == index) FontWeight.Bold else FontWeight.Normal)
            }
        }
    }
}
