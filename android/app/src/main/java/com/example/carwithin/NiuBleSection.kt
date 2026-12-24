package com.example.carwithin

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.draw.clip
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.Button
import androidx.compose.material3.Surface
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.material3.AlertDialog
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Shared capture controls: Bluetooth page, diagnostics and 车把按键 during Wi-Fi projection. */
@Composable
internal fun NiuWheelCapturePanel(onLog: (String) -> Unit = {}, showTitle: Boolean = true) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var version by remember { mutableStateOf(0L) }
    var exportSnapshot by remember { mutableStateOf<String?>(null) }
    var exportNote by remember { mutableStateOf("") }
    val exportLauncher = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("text/plain")) { uri ->
        val text = exportSnapshot
        exportSnapshot = null
        if (uri == null) {
            exportNote = if (text != null) NiuLoc.tr("已取消导出。") else ""
            return@rememberLauncherForActivityResult
        }
        if (text == null) {
            exportNote = NiuLoc.tr("导出快照已失效，请重新导出。")
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    requireNotNull(context.contentResolver.openOutputStream(uri, "wt"))
                        .bufferedWriter(Charsets.UTF_8).use { it.write(text) }
                }
                exportNote = NiuLoc.tr("已保存导出文件。")
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                exportNote = NiuLoc.tr("导出失败，请检查保存位置后重试。")
            }
        }
    }
    LaunchedEffect(Unit) {
        while (true) {
            version = NiuWheelCapture.version
            kotlinx.coroutines.delay(300L)
        }
    }
    val snap = remember(version) { NiuWheelCapture.snapshot() }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (showTitle) {
            Text("魔术轮抓取", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
        }
        Text(NiuLoc.template("仅记录真实蓝牙通知和系统交给本应用的媒体键事件（不证明物理双击），本地测试不计入。界面仅预览最近 {1} 条，手动导出包含截至点击时本次会话的全部通知和媒体事件，蓝牙通知附完整原始字节（HEX）。", snap.capacity),
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(NiuLoc.tr("状态：") + (if (snap.capturing) NiuLoc.tr("抓取中") else NiuLoc.tr("已停止")) +
            NiuLoc.template(" · 放大 {1} · 缩小 {2} · 未知通知 {3}", snap.zoomIn, snap.zoomOut, snap.unknown),
            style = MaterialTheme.typography.bodySmall)
        RawText(NiuLoc.pick("蓝牙：", "Bluetooth: ") + snap.liveStatusDisplay.displayText(),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { NiuWheelCapture.start() }, enabled = !snap.capturing) { Text("开始抓取") }
            OutlinedButton(onClick = { NiuWheelCapture.stop() }, enabled = snap.capturing) { Text("停止抓取") }
            OutlinedButton(onClick = {
                exportSnapshot = NiuWheelCapture.exportText()
                exportNote = ""
                onLog("魔术轮抓取正在准备导出通知和媒体事件")
                runCatching {
                    exportLauncher.launch("CarWithin-Magic-Wheel-capture-" + System.currentTimeMillis() + ".txt")
                }.onFailure {
                    exportSnapshot = null
                    exportNote = NiuLoc.tr("无法打开文件选择器")
                }
            }) { Text("导出文本") }
        }
        Text("注意：导出文件包含完整原始字节（HEX），可能含敏感信息，请仅在私密环境查看和分享。",
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
        if (exportNote.isNotBlank()) {
            RawText(exportNote, style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (snap.entries.isNotEmpty()) {
            Column(Modifier.fillMaxWidth().heightIn(max = 180.dp).verticalScroll(rememberScrollState())) {
                snap.entries.takeLast(60).forEach { line ->
                    RawText(line, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                }
            }
        } else {
            Text("计数为零，尚未抓取真实通知。", style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

private const val NIU_BLE_WARNING =
    "可扫描、连接和查看通知。默认不订阅通知、不写入特征。使用图片投屏时，请先将当前输出切换到小牛蓝牙投屏。"

private data class NiuBlePermissionRequest(
    val scan: Boolean,
    val address: String? = null,
    val enableNotify: Boolean = false,
)

internal data class NiuBlePreset(val digest: String, val name: String)

private data class NiuBleVersionGate(
    val mismatch: NiuBleVersionMismatch,
    val context: NiuLiveConnectionContext,
    val peerDigest: String,
    val key: String,
    val customPreset: NiuBleCustomPreset?,
    val identity: NiuBleVersionGateIdentity,
)

/** Keeps MainActivity selection prompts and the mounted NiuBleSection send guard to one dialog. */
internal object NiuBleSelectionVersionGateCoordinator {
    var activeIdentity by mutableStateOf<NiuBleVersionGateIdentity?>(null)
    var dismissedIdentity by mutableStateOf<NiuBleVersionGateIdentity?>(null)

    fun activate(identity: NiuBleVersionGateIdentity) {
        activeIdentity = identity
        dismissedIdentity = null
    }

    fun reject(identity: NiuBleVersionGateIdentity) {
        activeIdentity = null
        dismissedIdentity = identity
    }

    fun clear() {
        activeIdentity = null
        dismissedIdentity = null
    }

    fun clearDismissed() {
        dismissedIdentity = null
    }
}

internal fun niuPresetImageAuthorizationAllowed(
    matched: String?, selected: String?, connected: String?, vehicleMatches: Boolean,
): Boolean = !matched.isNullOrBlank() && matched == selected && matched == connected && vehicleMatches

internal object NiuBlePresets {
    private const val NOTE_PREFIX = "meta.note."
    private const val PROTOCOL_PREFIX = "meta.lastGattProtocol."
    private const val PHOTO_MODEL_PREFIX = "meta.photoModel."
    private val OBSERVED_PROTOCOLS = setOf(10, 20, 21)
    private const val MAX_NOTE_LENGTH = 60

    private fun prefs(context: android.content.Context) =
        context.getSharedPreferences("niu_ble_presets", android.content.Context.MODE_PRIVATE)

    internal fun all(prefs: android.content.SharedPreferences): List<NiuBlePreset> =
        prefs.all.mapNotNull { (key, value) ->
            if (key.length == 64 && value is String) NiuBlePreset(key, value) else null
        }.sortedBy { it.name }

    fun all(context: android.content.Context) = all(prefs(context))

    internal fun selected(prefs: android.content.SharedPreferences): NiuBlePreset? {
        val key = prefs.getString("active", null) ?: return null
        return prefs.getString(key, null)?.let { NiuBlePreset(key, it) }
    }

    fun selected(context: android.content.Context): NiuBlePreset? = selected(prefs(context))

    internal fun select(prefs: android.content.SharedPreferences, item: NiuBlePreset?) {
        val edit = prefs.edit()
        if (item != null) edit.putString(item.digest, item.name)
        edit.putString("active", item?.digest).apply()
    }

    fun select(context: android.content.Context, item: NiuBlePreset?) = select(prefs(context), item)

    internal fun forget(prefs: android.content.SharedPreferences, item: NiuBlePreset) {
        val selectedNow = selected(prefs)?.digest == item.digest
        val edit = prefs.edit()
            .remove(item.digest)
            .remove(NOTE_PREFIX + item.digest)
            .remove(PROTOCOL_PREFIX + item.digest)
            .remove(PHOTO_MODEL_PREFIX + item.digest)
        val transferPrefix = NiuBleTransferConfigStore.PREFIX + item.digest + "."
        prefs.all.keys.filter { it.startsWith(transferPrefix) }.forEach(edit::remove)
        if (selectedNow) edit.remove("active")
        edit.apply()
    }

    fun forget(context: android.content.Context, item: NiuBlePreset) = forget(prefs(context), item)

    internal fun associatedModel(
        prefs: android.content.SharedPreferences,
        digest: String,
    ): NiuPhotoModel? {
        if (prefs.getString(digest, null) == null) return null
        val stored = prefs.getString(PHOTO_MODEL_PREFIX + digest, null) ?: return null
        return NiuPhotoModel.entries.firstOrNull { it.name == stored }
    }

    fun associatedModel(context: android.content.Context, digest: String): NiuPhotoModel? =
        associatedModel(prefs(context), digest)

    internal fun setAssociatedModel(
        prefs: android.content.SharedPreferences,
        digest: String,
        model: NiuPhotoModel?,
    ): Boolean {
        if (prefs.getString(digest, null) == null) return false
        val edit = prefs.edit()
        if (model == null) edit.remove(PHOTO_MODEL_PREFIX + digest)
        else edit.putString(PHOTO_MODEL_PREFIX + digest, model.name)
        edit.apply()
        return true
    }

    fun setAssociatedModel(context: android.content.Context, digest: String, model: NiuPhotoModel?) =
        setAssociatedModel(prefs(context), digest, model)

    internal fun associatedPresets(
        prefs: android.content.SharedPreferences,
        model: NiuPhotoModel,
    ): List<NiuBlePreset> = all(prefs).filter { associatedModel(prefs, it.digest) == model }

    fun associatedPresets(context: android.content.Context, model: NiuPhotoModel): List<NiuBlePreset> =
        associatedPresets(prefs(context), model)

    internal fun displayProtocolLabel(prefs: android.content.SharedPreferences, digest: String): String {
        lastProtocol(prefs, digest)?.let { return NiuLoc.template("蓝牙 {1}", it) }
        val model = associatedModel(prefs, digest) ?: return NiuLoc.tr("待识别")
        return NiuLoc.template("蓝牙 {1}", niuPhotoModelReferenceProtocol(model)) +
            " · " + NiuLoc.tr("待识别")
    }

    fun displayProtocolLabel(context: android.content.Context, digest: String): String =
        displayProtocolLabel(prefs(context), digest)

    internal fun modelProtocolLabel(prefs: android.content.SharedPreferences, model: NiuPhotoModel): String {
        val selectedDigest = selected(prefs)?.digest
        if (selectedDigest != null && associatedModel(prefs, selectedDigest) == model) {
            lastProtocol(prefs, selectedDigest)?.let { return NiuLoc.template("蓝牙 {1}", it) }
        }
        return NiuLoc.template("蓝牙 {1}", niuPhotoModelReferenceProtocol(model))
    }

    fun modelProtocolLabel(context: android.content.Context, model: NiuPhotoModel): String =
        modelProtocolLabel(prefs(context), model)

    internal fun note(prefs: android.content.SharedPreferences, digest: String): String? {
        if (prefs.getString(digest, null) == null) return null
        return prefs.getString(NOTE_PREFIX + digest, null)?.takeIf { it.isNotBlank() }
    }

    fun note(context: android.content.Context, digest: String): String? = note(prefs(context), digest)

    internal fun setNote(
        prefs: android.content.SharedPreferences,
        digest: String,
        note: String?,
    ): Boolean {
        if (prefs.getString(digest, null) == null) return false
        val clean = note?.trim()?.take(MAX_NOTE_LENGTH).orEmpty()
        val edit = prefs.edit()
        if (clean.isEmpty()) edit.remove(NOTE_PREFIX + digest)
        else edit.putString(NOTE_PREFIX + digest, clean)
        edit.apply()
        return true
    }

    fun setNote(context: android.content.Context, digest: String, note: String?) =
        setNote(prefs(context), digest, note)

    internal fun lastProtocol(prefs: android.content.SharedPreferences, digest: String): Int? {
        if (prefs.getString(digest, null) == null) return null
        val version = runCatching { prefs.getInt(PROTOCOL_PREFIX + digest, 0) }.getOrDefault(0)
        return version.takeIf { it in OBSERVED_PROTOCOLS }
    }

    fun lastProtocol(context: android.content.Context, digest: String): Int? =
        lastProtocol(prefs(context), digest)

    internal fun recordProtocol(
        prefs: android.content.SharedPreferences,
        digest: String,
        version: Int?,
    ): Boolean {
        if (version == null || version !in OBSERVED_PROTOCOLS) return false
        if (prefs.getString(digest, null) == null) return false
        val current = runCatching { prefs.getInt(PROTOCOL_PREFIX + digest, 0) }.getOrDefault(0)
        if (current == version) return true
        prefs.edit().putInt(PROTOCOL_PREFIX + digest, version).apply()
        return true
    }

    fun recordProtocol(context: android.content.Context, digest: String, version: Int?) =
        recordProtocol(prefs(context), digest, version)
}

/** UI-only reference protocol hint; never used by the sender or authorization. */
internal fun niuPhotoModelReferenceProtocol(model: NiuPhotoModel): String = when (model) {
    NiuPhotoModel.PLAY, NiuPhotoModel.NLT_CITI_2025,
    NiuPhotoModel.WIND, NiuPhotoModel.FX_WIND,
    NiuPhotoModel.NX_WIND_PLUS, NiuPhotoModel.FX_WIND_PLUS -> "20"
    NiuPhotoModel.MT_SPORT_2026, NiuPhotoModel.NXT2_CITI_2026,
    NiuPhotoModel.NXT2_SPORT_2026, NiuPhotoModel.NX_MARATHON_2026 -> "21"
    else -> "20/21"
}

/** The settings sheet can disappear before TCP connects. Retain only the authenticated
 * network link, never a Compose callback, a password, or a disconnected controller. */
internal class NiuWifiBleOwner(
    val onWheel: (NiuWheelDirection, NiuAuthorizedWheelSession) -> Unit,
    private val projecting: () -> Boolean,
) {
    private val main = Handler(Looper.getMainLooper())
    private var until = 0L
    private var held: Link? = null
    class Link(val controller: NiuBleController, val host: NiuLiveAuthorizationHost,
               val handoff: NiuKqiImageHandoff, val factory: NiuKqiAuthorizedSdkFactory) {
        fun release() {
            host.onStateChanged = null
            handoff.stop()
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
            controller.release()
        }
    }
    private val check = object : Runnable {
        override fun run() {
            val link = held ?: return
            link.host.onObservedConnection(link.controller.liveConnectionContext())
            link.host.tick(500)
            if (!link.host.state.authorized || link.host.state.projection != NiuLiveCapabilityState.BOUND ||
                (!projecting() && SystemClock.elapsedRealtime() >= until)) stop()
            else main.postDelayed(this, 500)
        }
    }
    fun take(): Link? {
        main.removeCallbacks(check)
        val link = held
        held = null
        return link
    }
    fun retain(link: Link) {
        stop()
        held = link
        until = SystemClock.elapsedRealtime() + 120_000L
        main.postDelayed(check, 500)
    }
    fun stop() { take()?.release() }
    /** True while the retained authenticated Wi-Fi projection BLE link is physically connected. */
    fun isConnected(): Boolean = held?.controller?.state?.value?.connected == true
}

@Composable
private fun NiuBleProtocolBadge(protocolVersion: Int?) {
    val colors = MaterialTheme.colorScheme
    val identified = protocolVersion != null
    val protocolLabel = if (protocolVersion != null) {
        NiuLoc.template("蓝牙 {1}", protocolVersion)
    } else {
        NiuLoc.tr("待识别")
    }
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(6.dp))
            .background(
                if (identified) colors.primary.copy(alpha = 0.14f)
                else colors.onSurface.copy(alpha = 0.10f),
            )
            .padding(horizontal = 8.dp, vertical = 3.dp),
    ) {
        RawText(
            protocolLabel,
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.SemiBold,
            color = if (identified) colors.primary else colors.onSurfaceVariant,
            maxLines = 1,
        )
    }
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun NiuSavedBluetoothPresetRow(
    item: NiuBlePreset,
    active: Boolean,
    protocolVersion: Int?,
    conflictLabel: String?,
    associated: NiuPhotoModel?,
    note: String?,
    onSelect: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = colors.surface,
    ) {
        NiuSwipeActions(enabled = true, edit = onEdit, delete = onDelete) { swipeModifier, close ->
            Column(
                swipeModifier
                    .combinedClickable(
                        enabled = true,
                        onClickLabel = if (active) null else NiuLoc.tr("设为自动连接"),
                        onLongClickLabel = NiuLoc.tr("编辑蓝牙"),
                        onLongClick = { close(); onEdit() },
                        onClick = { if (!close() && !active) onSelect() },
                    )
                    .padding(horizontal = 14.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    RawText(
                        item.name,
                        modifier = Modifier.weight(1f),
                        style = MaterialTheme.typography.bodyLarge,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.onSurface,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (active) {
                        Text("自动连接", style = MaterialTheme.typography.labelSmall,
                            color = colors.onSurfaceVariant, maxLines = 1)
                        RawText("✓", style = MaterialTheme.typography.titleMedium,
                            color = colors.primary, fontWeight = FontWeight.Bold)
                    }
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text("仪表协议", style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant)
                    NiuBleProtocolBadge(protocolVersion)
                }
                conflictLabel?.let { label ->
                    Text(label, style = MaterialTheme.typography.bodySmall, color = colors.error)
                }
                associated?.let { model ->
                    RawText(
                        NiuLoc.template("关联机型：{1}", NiuLoc.tr(model.title)) +
                            if (model.isExplicitlyUnverified) NiuLoc.tr("（未验证）") else "",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
                note?.takeIf { it.isNotBlank() }?.let { text ->
                    RawText(
                        NiuLoc.template("备注：{1}", text),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun NiuSavedBluetoothPresetList(
    presets: List<NiuBlePreset>,
    selectedDigest: String?,
    currentVehicle: NiuKqiCredentials?,
    currentDigest: String?,
    connectedDigest: String?,
    connectedObservedProtocol: Int?,
    onSelect: (NiuBlePreset, String?) -> Unit,
    onEdit: (NiuBlePreset) -> Unit,
    onDelete: (NiuBlePreset) -> Unit,
) {
    val context = LocalContext.current
    niuOrderPresetsForCurrentVehicle(presets, currentVehicle).forEach { item ->
        val active = selectedDigest == item.digest
        val conflict = niuBlePresetConflictMessage(item.digest, currentDigest)
        val associated = NiuBlePresets.associatedModel(context, item.digest)
        val note = NiuBlePresets.note(context, item.digest)
        val protocolVersion = if (connectedDigest != null && connectedDigest == item.digest &&
            connectedObservedProtocol != null) {
            connectedObservedProtocol
        } else {
            NiuBlePresets.lastProtocol(context, item.digest)
        }
        val conflictLabel = conflict?.let {
            if (currentDigest.isNullOrBlank()) "无法核实车辆身份" else "与当前车辆绑定不一致"
        }
        key(item.digest) {
            NiuSavedBluetoothPresetRow(
                item = item,
                active = active,
                protocolVersion = protocolVersion,
                conflictLabel = conflictLabel,
                associated = associated,
                note = note,
                onSelect = { onSelect(item, conflict) },
                onEdit = { onEdit(item) },
                onDelete = { onDelete(item) },
            )
        }
    }
}

@Composable
internal fun NiuBleSection(
    diagnostics: NiuBleDiagnosticLog,
    wifiOwner: NiuWifiBleOwner? = null,
    homeStream: androidx.compose.runtime.MutableState<Boolean>? = null,
    onPhotoConfirmed: () -> Unit = {},
    mapStreamEnded: (() -> Unit)? = null,
    onLog: (String) -> Unit = {},
    currentPreviewFrame: (() -> Pair<Long, ByteArray>?)? = null,
    photoOptions: NiuPhotoOptions? = null,
    showConnection: Boolean = false,
    homeDismiss: (() -> Unit)? = null,
    pictureReady: Boolean = false,
    singleTest: Boolean = false,
    diagnosticsLayout: Boolean = false,
    diagnosticsExtraExperimental: (@Composable ColumnScope.() -> Unit)? = null,
    onManualConnect: (() -> Unit)? = null,
    requestFrames: (Boolean) -> Unit = {},
    capabilityMode: NiuConnectionMode? = null,
    presetManagement: Boolean = false,
    onOpenManagement: (() -> Unit)? = null,
    onRestorePhotoModel: ((NiuPhotoModel) -> Unit)? = null,
    onWheel: ((NiuWheelDirection, NiuAuthorizedWheelSession) -> Unit)? = null,
    presetRevision: Int = 0,
    onPresetChanged: (() -> Unit)? = null,
    onBleLinkStateChanged: ((Boolean, String?) -> Unit)? = null,
    onBlePhotoActiveChanged: ((Boolean) -> Unit)? = null,
    onBlePhotoStopped: (() -> Unit)? = null,
    autoStopToken: Int = 0,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    var lifecycleResumed by remember {
        mutableStateOf(lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
    }
    val retained = remember(wifiOwner) { wifiOwner?.take() }
    val selectingPreset = homeDismiss != null && photoOptions == null
    val presetPicker = selectingPreset && !presetManagement
    val controller = remember(diagnostics, selectingPreset) {
        retained?.controller ?: NiuBleController(context.applicationContext, diagnostics, preferLink = selectingPreset)
    }
    val state by controller.state.collectAsState()
    val liveMain = remember { Handler(Looper.getMainLooper()) }
    val liveHost = remember {
        retained?.host ?: NiuLiveAuthorizationHost(dispatch = { block -> liveMain.post(block) })
    }
    val imageHandoff = remember(controller) { retained?.handoff ?: NiuKqiImageHandoff(controller) }
    val kqiFactory = remember(controller, imageHandoff) {
        retained?.factory ?: NiuKqiAuthorizedSdkFactory(
            host = object : NiuKqiAuthHost {
                override val networkController = if (wifiOwner != null) controller else null
                override fun authenticate(
                    credentials: NiuKqiCredentials,
                    generation: Long,
                    callback: (NiuKqiAuthResult) -> Unit,
                ): Boolean = controller.authenticateWithKqi(credentials, generation, callback)
            },
            capabilityProvider = imageHandoff,
            windEnabled = photoOptions != null,
        )
    }
    val globalLog by rememberUpdatedState(onLog)
    val logLive: (String) -> Unit = { message ->
        diagnostics.record(message)
        globalLog(NiuBleDiagnosticLog.sanitize(message))
    }
    val logLocal: (String) -> Unit = { message ->
        diagnostics.record(message, offline = true)
        globalLog(NiuBleDiagnosticLog.sanitize(message))
    }
    var liveAuthState by remember { mutableStateOf(liveHost.state) }
    var open by remember { mutableStateOf(homeDismiss != null) }
    var target by remember { mutableStateOf(if (homeDismiss != null && !selectingPreset) NiuBlePresets.selected(context) else null) }
    var currentVehicle by remember(context) { mutableStateOf(NiuKqiCredentialVault.current()) }
    var credentialsLoaded by remember(context) { mutableStateOf(false) }
    LaunchedEffect(context) {
        withContext(Dispatchers.IO) { NiuKqiCredentialVault.install(context.applicationContext) }
        currentVehicle = NiuKqiCredentialVault.current()
        credentialsLoaded = true
    }
    val currentVehicleDigest = niuCurrentVehicleDigest(currentVehicle)
    val scanPreference = niuPresetScanPreference(
        selectingPreset,
        currentVehicleDigest,
        if (selectingPreset) NiuBlePresets.selected(context)?.digest else target?.digest,
    )
    var confirmed by remember(state.connectedAddress, liveAuthState.authorized) { mutableStateOf<ByteArray?>(null) }
    var previewOpen by remember { mutableStateOf(false) }
    var streamOpen by remember { mutableStateOf(false) }
    var navTestOpen by remember { mutableStateOf(false) }
    var authTestOpen by remember { mutableStateOf(false) }
    var liveAuthOpen by remember { mutableStateOf(false) }
    var settingsOpen by remember { mutableStateOf(false) }
    var baseSettings by remember { mutableStateOf(NiuBleSettingsStore.load(context)) }
    var policyRevision by remember { mutableStateOf(0) }
    var dismissedVersionGateKey by remember { mutableStateOf<String?>(null) }
    var versionGateNotice by remember { mutableStateOf<String?>(null) }
    val policyModel = photoOptions?.model
    val policyDigest = liveAuthState.context?.peer?.let(::niuBleDeviceDigest)
        ?: state.connectedAddress?.let(::niuBleDeviceDigest)
        ?: target?.digest
        ?: NiuBlePresets.selected(context)?.digest
    val customPreset = NiuBleCustomPresetStore.activeForModel(context, policyModel)
    val preferredPresetVersion = policyModel?.let {
        niuBlePreferredPresetVersion(context, it, policyDigest)
    } ?: NiuBleCustomPresetVersion20
    val policyProtocol = liveAuthState.context?.protocolVersion?.takeIf { it in 20..21 }
        ?: state.detectedProtocolVersion?.takeIf { it in 20..21 }
        ?: policyDigest?.let { NiuBlePresets.lastProtocol(context, it) }?.takeIf { it in 20..21 }
        ?: preferredPresetVersion
    val resolvedTransferPolicy = if (policyModel != null) {
        policyRevision // local refresh after a confirmed version switch
        presetRevision // parent bumps this after custom-preset edits so policy recomputes
        val basePolicy = when {
            policyDigest != null -> NiuBleTransferConfigStore.load(context, policyDigest, policyModel, policyProtocol)
            customPreset != null -> niuBleDefaultTransferConfig(policyModel, policyProtocol)
            else -> null
        }
        basePolicy?.let {
            niuBleApplyCustomPresetStrategy(it, policyModel, customPreset, policyProtocol)
        }
    } else null
    val settings = (photoOptions?.applyTo(baseSettings) ?: baseSettings).let {
        if (resolvedTransferPolicy != null) it.copy(transferPolicy = resolvedTransferPolicy) else it
    }
    val liveVehicleCredentials = NiuKqiCredentialVault.current()
    val liveGattContext = controller.liveGattConnectionContext()
    val liveMismatchContext = liveGattContext?.takeIf { ctx ->
        policyModel != null &&
            ctx.protocolVersion in setOf(20, 21) &&
            liveVehicleCredentials?.matchesPeer(ctx.peer) == true &&
            niuCurrentVehicleDigest(liveVehicleCredentials) == niuBleDeviceDigest(ctx.peer)
    }
    val versionGate = liveMismatchContext?.let { ctx ->
        val mismatch = niuBleVersionMismatch(policyModel, customPreset, ctx.protocolVersion)
            ?: return@let null
        val digest = niuBleDeviceDigest(ctx.peer)
        val key = niuBleVersionGateKey(mismatch, ctx, digest, customPreset)
        val identity = niuBleVersionGateIdentity(mismatch, digest, customPreset)
        NiuBleVersionGate(mismatch, ctx, digest, key, customPreset, identity)
    }
    val versionGateBlocked = versionGate != null
    val coordinatorPrompting = versionGate != null &&
        NiuBleSelectionVersionGateCoordinator.activeIdentity == versionGate.identity
    val coordinatorDismissed = versionGate != null &&
        NiuBleSelectionVersionGateCoordinator.dismissedIdentity == versionGate.identity
    val effectiveVersionGateDismissed = versionGate != null &&
        (dismissedVersionGateKey == versionGate.key || coordinatorDismissed)
    val versionGateMessage = when {
        versionGate == null -> null
        effectiveVersionGateDismissed -> "已保持当前选项，本次蓝牙图片投屏已停止。"
        else -> versionGateNotice ?: NiuLoc.template(
            "当前选择蓝牙 {1}，本车仪表实测蓝牙 {2}；请先确认版本切换。",
            versionGate.mismatch.selectedVersion,
            versionGate.mismatch.liveVersion,
        )
    }
    LaunchedEffect(versionGateBlocked) {
        if (versionGateBlocked) {
            previewOpen = false
            streamOpen = false
        }
    }
    LaunchedEffect(versionGate?.key) {
        if (versionGate != null && dismissedVersionGateKey != versionGate.key && !coordinatorDismissed) {
            versionGateNotice = null
        }
    }
    val liveReconnect = remember(controller, liveHost, diagnostics) {
        NiuBleLiveReconnectController(context, controller, liveHost, diagnostics)
    }
    DisposableEffect(liveReconnect) {
        onDispose { liveReconnect.dispose() }
    }
    val selectedBlePresetDigest = NiuBlePresets.selected(context)?.digest
    LaunchedEffect(state.connectedAddress, selectedBlePresetDigest) {
        onBleLinkStateChanged?.invoke(state.connectedAddress != null, state.connectedAddress)
    }
    DisposableEffect(Unit) {
        onDispose { onBleLinkStateChanged?.invoke(false, null) }
    }
    LaunchedEffect(settings.photoOptions?.model, settings.photoOptions?.autoReconnect, selectedBlePresetDigest) {
        imageHandoff.onPhotoModelChanged(settings.photoOptions?.model)
        NiuBleTransferStatsStore.reset()
        liveReconnect.onContextChanged(
            settings.photoOptions?.model,
            selectedBlePresetDigest,
            settings.photoOptions?.autoReconnect == true,
        )
    }
    val capture = remember { mutableStateOf<NiuScreenCaptureService.Capture?>(null) }
    val carLifeStream = homeStream ?: remember { mutableStateOf(false) }
    val wantsFrames = streamOpen || (open && photoOptions != null && !singleTest)
    DisposableEffect(wantsFrames) {
        if (wantsFrames) requestFrames(true)
        onDispose { if (wantsFrames) requestFrames(false) }
    }
    var localProfile by remember { mutableStateOf(NiuBleLocalProfileStore.load(context)) }
    var capabilityDraft by remember(localProfile) {
        mutableStateOf(localProfile?.capability ?: NiuBleLocalCapability.UNKNOWN)
    }
    var pendingPermission by remember { mutableStateOf<NiuBlePermissionRequest?>(null) }

    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) {
        val request = pendingPermission
        pendingPermission = null
        if (request != null && open &&
            lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        ) {
            val permissions = if (request.scan) NiuBleController.scanPermissions()
            else NiuBleController.connectPermissions()
            if (NiuBleController.hasPermissions(context, permissions)) {
                when {
                    request.enableNotify -> controller.startNotifications()
                    request.scan -> controller.startScan(scanPreference)
                    else -> request.address?.let(controller::connect)
                }
            } else {
                logLive("蓝牙：未获得所需权限")
            controller.permissionDenied(
                    when {
                        request.enableNotify -> "通知"
                        request.scan -> "扫描"
                        else -> "连接"
                    },
                )
            }
        }
    }

    val requestScan: () -> Unit = {
        val permissions = NiuBleController.scanPermissions()
        if (NiuBleController.hasPermissions(context, permissions)) {
            controller.startScan(scanPreference)
        } else {
            pendingPermission = NiuBlePermissionRequest(scan = true)
            permissionLauncher.launch(permissions)
        }
    }
    val requestConnect: (String) -> Unit = { address ->
        val permissions = NiuBleController.connectPermissions()
        if (NiuBleController.hasPermissions(context, permissions)) {
            controller.connect(address)
        } else {
            pendingPermission = NiuBlePermissionRequest(scan = false, address = address)
            permissionLauncher.launch(permissions)
        }
    }
    val requestNotifications: () -> Unit = {
        val permissions = NiuBleController.connectPermissions()
        if (NiuBleController.hasPermissions(context, permissions)) {
            controller.startNotifications()
        } else {
            pendingPermission = NiuBlePermissionRequest(scan = false, enableNotify = true)
            permissionLauncher.launch(permissions)
        }
    }

    LaunchedEffect(capture.value, carLifeStream.value) {
        if (!carLifeStream.value && capture.value == null && !lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            diagnostics.record("停止蓝牙 · 后台无活动投屏")
            liveHost.stop()
            imageHandoff.stop()
            controller.onBackground()
        }
    }
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            lifecycleResumed = lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
            if (event == Lifecycle.Event.ON_STOP && carLifeStream.value) {
                diagnostics.record("进入后台 · 保留已授权的蓝牙连续发送")
            } else if (event == Lifecycle.Event.ON_STOP && capture.value?.active != true) {
                diagnostics.record("停止蓝牙 · 页面进入后台")
                pendingPermission = null
                liveHost.stop()
                imageHandoff.stop()
                controller.onBackground()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
        }
    }

    val latestOnLog by rememberUpdatedState(logLive)
    val latestOnWheel by rememberUpdatedState(onWheel)
    DisposableEffect(liveHost, controller, imageHandoff, kqiFactory, wifiOwner) {
        // A retained link keeps its own factory until release.
        NiuAuthorizedSdkRegistry.install(kqiFactory)
        controller.onWheelNotification = wheel@{ owner, direction ->
            val liveWheelSession = NiuLiveWheelSession {
                val auth = liveHost.state
                auth.authorized && auth.context?.sameAs(owner) == true &&
                    auth.projection == NiuLiveCapabilityState.BOUND &&
                    controller.liveConnectionContext()?.sameAs(owner) == true
            }
            if (!runCatching { liveWheelSession.isReady() }.getOrDefault(false)) {
                return@wheel
            }
            // One notification feeds exactly one owner: either the BLE projection callback or
            // the existing Wi-Fi auxiliary-wheel path, never both.
            val callback = latestOnWheel
            if (callback != null) callback(direction, liveWheelSession)
            else wifiOwner?.onWheel?.invoke(direction, liveWheelSession)
        }
        liveHost.onStateChanged = { next ->
            val previous = liveAuthState
            liveAuthState = next
            if (next.status != previous.status || next.image != previous.image) {
                val detail = if (next.authorized) " · " + next.imageChannelSummary(controller.liveObservedMtu()) else ""
                val v21Note = if (next.authorized && next.context?.protocolVersion == 21) {
                    " · v2.1 图片按投屏策略发送；可选自动进出图片导航（默认关闭，未知总线需手动进入）"
                } else ""
                latestOnLog("车辆授权会话：state=${next.status.text} · reason=${next.reason}$detail$v21Note")
            }
            val bindingContext = next.context
            if (next.authorized && bindingContext != null) {
                controller.publishLiveAuthorizationBinding(
                    NiuBleLiveAuthorizationBinding(
                        generation = bindingContext.generation,
                        projection = next.projection == NiuLiveCapabilityState.BOUND,
                        image = next.image == NiuLiveCapabilityState.BOUND,
                        navigation = next.navigation == NiuLiveCapabilityState.BOUND,
                    ),
                )
            } else {
                controller.clearLiveAuthorizationBinding()
            }
            imageHandoff.onLiveState(next)
        }
        liveHost.refreshSdkAvailability()
        onDispose {
            liveHost.onStateChanged = null
            val link = NiuWifiBleOwner.Link(controller, liveHost, imageHandoff, kqiFactory)
            if (wifiOwner != null && liveHost.state.authorized && liveHost.state.projection == NiuLiveCapabilityState.BOUND) {
                wifiOwner.retain(link)
            } else {
                if (liveHost.state.active) diagnostics.record("停止蓝牙 · 连接页面销毁")
                link.release()
            }
        }
    }

    DisposableEffect(liveAuthState.active) {
        if (!liveAuthState.active) return@DisposableEffect onDispose {}
        val ticker = object : Runnable {
            private var last = SystemClock.elapsedRealtime()

            override fun run() {
                val now = SystemClock.elapsedRealtime()
                liveHost.onObservedConnection(controller.liveConnectionContext())
                liveHost.tick((now - last).coerceIn(0L, 1_000L))
                last = now
                liveMain.postDelayed(this, 250L)
            }
        }
        liveMain.postDelayed(ticker, 250L)
        onDispose { liveMain.removeCallbacks(ticker) }
    }

    val connectedDigest = state.connectedAddress?.let(::niuBleDeviceDigest)
    val connectingDigest = state.connectingAddress?.let(::niuBleDeviceDigest)
    val connectionInProgress = state.connectedAddress != null || state.connectingAddress != null
    val localVersionForPreview = niuBleCachedVersionForOfflinePreview(
        localProfile,
        connectionInProgress,
    )
    val candidateMatch = niuBlePrimaryCompleteMatch(
        state.protocolMatches,
        state.detectedProtocolVersion,
    )
    val connectedObservedProtocol: Int? = if (connectedDigest != null) {
        candidateMatch?.protocolVersion?.takeIf { it in setOf(10, 20, 21) }
            ?: liveAuthState.context?.takeIf {
                liveAuthState.authorized && it.protocolVersion in setOf(10, 20, 21) &&
                    niuBleDeviceDigest(it.peer) == connectedDigest
            }?.protocolVersion
    } else null
    val rememberDigest = state.connectedAddress
        ?.takeIf { candidateMatch != null }
        ?.let(::niuBleDeviceDigest)

    if (homeDismiss == null) {
        if (diagnosticsLayout) {
            Group {
                Setting(SettingsSymbols.Antenna, IconBlue, "蓝牙连接与调试") { open = true }
            }
            Group("实验性功能") {
                Setting(SettingsSymbols.Photo, IconOrange,
                    if (photoOptions != null) "单图预览（实车发送请进入连接页）" else "蓝牙导航图片测试") {
                    previewOpen = true
                }
                Rule()
                Setting(SettingsSymbols.Repeat, IconBlue, "连续导航图片（本地回环）") {
                    streamOpen = true
                }
                Rule()
                Setting(SettingsSymbols.Compass, IconBlue, "蓝牙导航测试（本地）") {
                    navTestOpen = true
                }
                Rule()
                Setting(SettingsSymbols.ShieldCheck, IconGreen, "车辆认证（离线测试）") {
                    authTestOpen = true
                }
                Rule()
                Setting(SettingsSymbols.Key, IconBlue, "车辆授权会话") {
                    liveAuthOpen = true
                }
                Rule()
                Setting(SettingsSymbols.Sliders, IconGray, "蓝牙参数") {
                    settingsOpen = true
                }
                diagnosticsExtraExperimental?.let { extra ->
                    Rule()
                    extra()
                }
            }
            Group("魔术轮抓取") {
                NiuWheelCapturePanel(onLog = onLog, showTitle = false)
            }
        } else {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (showConnection) FilledTonalButton(
                    onClick = { open = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("蓝牙连接与调试")
                }
                OutlinedButton(
                    onClick = { previewOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(if (photoOptions != null) "单图预览（实车发送请进入连接页）" else "蓝牙导航图片测试")
                }
                OutlinedButton(
                    onClick = { streamOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("连续导航图片（本地回环）")
                }
                OutlinedButton(
                    onClick = { navTestOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("蓝牙导航测试（本地）")
                }
                OutlinedButton(
                    onClick = { authTestOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("车辆认证（离线测试）")
                }
                OutlinedButton(
                    onClick = { liveAuthOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("车辆授权会话")
                }
                OutlinedButton(
                    onClick = { settingsOpen = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("蓝牙参数")
                }
                NiuWheelCapturePanel(onLog = onLog)
            }
        }
    }

    if (open && homeDismiss != null) {
        var presets by remember { mutableStateOf(NiuBlePresets.all(context)) }
        var selected by remember { mutableStateOf(NiuBlePresets.selected(context)) }
        val selectPreset: (NiuBlePreset?) -> Unit = { choice ->
            selected = choice
            NiuBlePresets.select(context, choice)
            if (choice != null && connectedDigest == choice.digest && connectedObservedProtocol != null) {
                NiuBlePresets.recordProtocol(context, choice.digest, connectedObservedProtocol)
            }
            onPresetChanged?.invoke()
        }
        LaunchedEffect(presetRevision) {
            presets = NiuBlePresets.all(context)
            selected = NiuBlePresets.selected(context)
        }
        fun observedProtocolForItem(digest: String): Int? =
            (if (connectedDigest == digest) connectedObservedProtocol else null)
                ?: NiuBlePresets.lastProtocol(context, digest)
        val currentDigest = currentVehicleDigest
        val verifiedDigest = liveAuthState.context?.peer
            ?.takeIf { liveAuthState.authorized && currentVehicle?.matchesPeer(it) == true }
            ?.let(::niuBleDeviceDigest)
        val liveAvailability = runCatching { NiuAuthorizedIntegration.projectionAvailability() }.getOrNull()
        val liveSetupSession = liveAvailability?.takeIf { it.available }?.session
        val liveNetworkSetup = liveSetupSession?.let(::networkSetupFor)
        val presetCapabilityLabel = niuPresetSetupCapabilityLabel(
            credentials = currentVehicle,
            currentVaultCredentials = NiuKqiCredentialVault.current(),
            mode = capabilityMode,
            sessionAuthorized = liveSetupSession != null,
            setup = liveNetworkSetup,
        )
        val currentSessionDevice = verifiedDigest != null && verifiedDigest == currentDigest
        val currentDeviceDiagnostics = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = currentVehicle,
            vaultVehicle = NiuKqiCredentialVault.current(),
            currentDeviceDigest = currentDigest,
            connectedDeviceDigest = connectedDigest,
            authorizedDeviceDigest = verifiedDigest,
            sessionAuthorized = liveAuthState.authorized,
            observedProtocolVersion = when {
                currentSessionDevice -> liveAuthState.context?.protocolVersion
                connectedDigest != null && connectedDigest == currentDigest -> candidateMatch?.protocolVersion
                else -> null
            },
            imageState = if (currentSessionDevice) liveAuthState.image else null,
            imageUnavailableReason = if (currentSessionDevice) liveAuthState.reason else null,
            setupVerifiedLabel = presetCapabilityLabel,
        )
        var candidate by remember { mutableStateOf<NiuBlePreset?>(null) }
        var editingPreset by remember { mutableStateOf<NiuBlePreset?>(null) }
        var deletePreset by remember { mutableStateOf<NiuBlePreset?>(null) }
        var selectConflict by remember { mutableStateOf<Pair<NiuBlePreset, String>?>(null) }
        var noteDraft by remember { mutableStateOf("") }
        var modelDraft by remember { mutableStateOf<NiuPhotoModel?>(null) }
        var editorProtocol by remember { mutableStateOf(20) }
        var editorConfig by remember { mutableStateOf(NiuBleTransferConfig()) }
        var configDrafts by remember { mutableStateOf(emptyMap<Int, NiuBleTransferConfig>()) }
        var advancedOpen by remember { mutableStateOf(false) }
        var sawScan by remember { mutableStateOf(false) }
        fun startEditingPreset(item: NiuBlePreset) {
            editingPreset = item
            noteDraft = NiuBlePresets.note(context, item.digest).orEmpty()
            val associated = NiuBlePresets.associatedModel(context, item.digest)
            modelDraft = associated
            val sameConnected = state.connectedAddress?.let(::niuBleDeviceDigest) == item.digest
            val liveProtocol = if (sameConnected) {
                liveAuthState.context?.protocolVersion?.takeIf { it in 20..21 }
                    ?: state.detectedProtocolVersion?.takeIf { it in 20..21 }
            } else null
            val initialProtocol = liveProtocol
                ?: NiuBlePresets.lastProtocol(context, item.digest)?.takeIf { it in 20..21 }
                ?: associated?.let {
                    niuBlePreferredPresetVersion(context, it, item.digest)
                }
                ?: preferredPresetVersion
            editorProtocol = initialProtocol
            configDrafts = emptyMap()
            editorConfig = NiuBleTransferConfigStore.load(
                context,
                item.digest,
                associated,
                initialProtocol,
            )
            advancedOpen = false
        }
        fun forgetPreset(item: NiuBlePreset) {
            if (editingPreset?.digest == item.digest) {
                editingPreset = null
                advancedOpen = false
            }
            NiuBlePresets.forget(context, item)
            policyRevision++
            onPresetChanged?.invoke()
            presets = NiuBlePresets.all(context)
            selected = NiuBlePresets.selected(context)
        }
        val close = {
            pendingPermission = null
            target = null
            diagnostics.record("停止蓝牙 · 用户关闭连接页")
            liveHost.stop()
            controller.onScreenExit()
            open = false
            homeDismiss()
        }
        var testIssue by remember { mutableStateOf<String?>(null) }
        var matchedPreset by remember { mutableStateOf<String?>(null) }
        var notifyRequested by remember { mutableStateOf(false) }
        var authRequested by remember { mutableStateOf(false) }
        fun connectImageDevice(address: String, preset: String?) {
            matchedPreset = preset
            notifyRequested = false
            authRequested = false
            testIssue = null
            requestConnect(address)
        }
        LaunchedEffect(controller, credentialsLoaded) {
            if (!credentialsLoaded) return@LaunchedEffect
            if (singleTest) {
                if (selected == null) {
                    testIssue = "请先在「蓝牙预设」中选择自动连接的仪表。"
                    return@LaunchedEffect
                }
                if (NiuKqiCredentialVault.current() == null) {
                    testIssue = "请先登录小牛账户并选择车辆。"
                    return@LaunchedEffect
                }
            }
            if (!selectingPreset) requestScan()
        }
        if (singleTest || homeStream != null) {
            LaunchedEffect(state.connectedAddress, state.gattRoles, state.notify.phase, currentVehicle, matchedPreset) {
                val address = state.connectedAddress ?: return@LaunchedEffect
                if (state.gattRoles == null || testIssue != null) return@LaunchedEffect
                // Subscribe once on both manual and preset connections. Recovery owns its own subscription.
                if (!notifyRequested && state.notify.phase == NiuBleNotifyPhase.OFF) {
                    notifyRequested = true
                    logLive("蓝牙图片：已识别仪表服务，正在自动订阅通知")
                    requestNotifications()
                    return@LaunchedEffect
                }
                if (!state.notify.listening || authRequested || liveHost.state.active || matchedPreset == null) return@LaunchedEffect
                val vehicle = NiuKqiCredentialVault.current()
                // A foreground ticket refresh can replace the credentials for the same vehicle.
                // Validate the current peer and selected preset instead of object identity.
                currentVehicle = vehicle
                if (!niuPresetImageAuthorizationAllowed(matchedPreset, NiuBlePresets.selected(context)?.digest,
                        connectedDigest, vehicle?.matchesPeer(address) == true)) {
                    testIssue = "预设仪表与账户车辆不匹配，请检查后重试。"
                    logLive("蓝牙图片：当前车辆、预设与已连接仪表不匹配，未请求授权")
                    return@LaunchedEffect
                }
                val binding = controller.liveConnectionContext()
                authRequested = true
                logLive("蓝牙图片：通知已就绪，正在请求车辆授权")
                if (binding == null || !liveHost.start(binding)) testIssue = "车辆授权未启动，请检查连接和账户。"
            }
        }
        LaunchedEffect(state.scanning, state.phase, state.notify.phase) {
            logLive("蓝牙 · 扫描=${state.scanning} · 连接=${state.phase} · 通知=${state.notify.phase.text}")
            if (state.scanning) sawScan = true
            else if (sawScan && target != null && !connectionInProgress) logLive("蓝牙投屏：扫描结束，未匹配预设")
        }
        LaunchedEffect(state.devices, state.scanning, target) {
            val saved = target ?: return@LaunchedEffect
            if (!state.scanning || connectionInProgress || NiuBlePresets.selected(context) != saved) return@LaunchedEffect
            niuBlePresetConflictMessage(saved.digest, currentDigest)?.let { conflict ->
                controller.stopScan()
                target = null
                sawScan = false
                logLive("蓝牙预设：" + conflict)
                return@LaunchedEffect
            }
            val match = state.devices.firstOrNull { niuBleDeviceDigest(it.address) == saved.digest }
                ?: return@LaunchedEffect
            if (singleTest && NiuKqiCredentialVault.current()?.matchesPeer(match.address) != true) {
                controller.stopScan()
                testIssue = "预设仪表与账户车辆不匹配，请检查后重试。"
                return@LaunchedEffect
            }
            target = null
            sawScan = false
            logLive("蓝牙投屏：已匹配预设仪表，正在连接")
            connectImageDevice(match.address, saved.digest)
        }
        var expanded by remember { mutableStateOf(true) }
        val ready = liveAuthState.authorized && liveAuthState.image == NiuLiveCapabilityState.BOUND
        LaunchedEffect(ready, liveAuthState.context) {
            if (ready && homeStream != null) expanded = false
        }
        if (!selectingPreset && !singleTest) {
            if (!ready && testIssue != null) Text(testIssue.orEmpty(), color = MaterialTheme.colorScheme.error)
            else if (!ready && liveAuthState.authorized) {
                Text(liveAuthState.reason.orEmpty(), color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall)
            }
            val noPreset = NiuBlePresets.selected(context) == null
            Row(
                Modifier.fillMaxWidth().clickable { expanded = true }.padding(vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    RawText(NiuLoc.tr(state.status) + " · " + NiuLoc.tr(liveAuthState.status.text),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text("连接详情", style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.primary)
                    if (noPreset) {
                        Text("尚未选择蓝牙预设，请点击上方「蓝牙预设」选择仪表或手动连接。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, "连接详情",
                    tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (versionGateBlocked) {
                Text(
                    versionGateMessage.orEmpty(),
                    Modifier.fillMaxWidth().padding(vertical = 4.dp),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
                if (versionGate != null && effectiveVersionGateDismissed) {
                    OutlinedButton(
                        onClick = {
                            if (lifecycleResumed) {
                                dismissedVersionGateKey = null
                                versionGateNotice = null
                                NiuBleSelectionVersionGateCoordinator.clearDismissed()
                            }
                        },
                        modifier = Modifier.fillMaxWidth(),
                    ) { Text("重新确认蓝牙版本") }
                }
            } else if (versionGateNotice != null) {
                Text(
                    versionGateNotice.orEmpty(),
                    Modifier.fillMaxWidth().padding(vertical = 4.dp),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
            }
            NiuLivePhotos(settings, diagnostics, currentPreviewFrame, ready,
                sendBlocked = versionGateBlocked,
                blockedMessage = versionGateMessage,
                capture = capture, onLog = logLive,
                pictureReady = pictureReady, carLifeStream = carLifeStream, onConfirmed = { confirmed = it; onPhotoConfirmed() },
                mapStreamEnded = mapStreamEnded,
                autoBinding = liveAuthState.context?.takeIf { ready && homeStream != null },
                autoSession = { binding ->
                    val vehicle = NiuKqiCredentialVault.current()
                    val preset = matchedPreset
                    if (vehicle?.matchesPeer(binding.peer) != true ||
                        (preset != null && preset != NiuBlePresets.selected(context)?.digest)) null
                    else imageHandoff.currentPhotoSession(binding)
                },
                onStreamActiveChanged = onBlePhotoActiveChanged,
                onProjectionStop = onBlePhotoStopped,
                autoStopToken = autoStopToken,
                reconnect = liveReconnect, preview = {
                    val jpeg = confirmed
                    val bitmap = remember(jpeg) { jpeg?.let { BitmapFactory.decodeByteArray(it, 0, it.size)?.asImageBitmap() } }
                    Text("蓝牙输出预览 · ${settings.imageWidth}×${settings.imageHeight}",
                        maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                    if (ready || bitmap != null) {
                        androidx.compose.foundation.layout.Box(
                            Modifier.fillMaxWidth().aspectRatio(settings.imageWidth.toFloat() / settings.imageHeight),
                            contentAlignment = Alignment.Center,
                        ) {
                            if (bitmap != null) {
                                Image(bitmap, "最近获仪表回执的蓝牙图片", Modifier.fillMaxWidth())
                            } else {
                                Text("等待仪表确认首图", style = MaterialTheme.typography.bodySmall)
                            }
                        }
                    }
                })
            TextButton(onClick = close) { Text("断开并关闭") }
        }
        if (singleTest) {
            val status = testIssue ?: when {
                sawScan && !state.scanning && target != null -> "未找到预设仪表，请检查车辆蓝牙后重新打开测试。"
                !state.notify.listening -> state.gattRoleFailure?.text ?: state.status
                !liveAuthState.authorized -> liveAuthState.status.text
                !ready -> liveAuthState.reason ?: "已授权，图片通道尚未就绪。"
                else -> null
            }
            NiuBleImagePreviewDialog(settings, state.detectedProtocolVersion, localVersionForPreview,
                liveState = liveAuthState, diagnostics = diagnostics, observedMtu = state.observedMtu,
                onLog = logLocal, onLiveLog = logLive, singleTest = true, preparationStatus = status,
                testConnectionValid = {
                    val binding = controller.liveConnectionContext()
                    val auth = liveHost.state
                    binding != null && auth.authorized && auth.image == NiuLiveCapabilityState.BOUND &&
                        binding == auth.context && NiuBlePresets.selected(context)?.digest == niuBleDeviceDigest(binding.peer) &&
                        NiuKqiCredentialVault.current()?.matchesPeer(binding.peer) == true
                },
                onDismiss = close)
        }
        val collapse: () -> Unit = { if (selectingPreset) close() else expanded = false }
        if (expanded && !singleTest) NiuPresetDialog(
            title = when {
                presetManagement -> "蓝牙管理"
                presetPicker -> "蓝牙预设"
                else -> "连接仪表"
            },
            onDismissRequest = collapse,
            dismissText = if (selectingPreset && onManualConnect != null) "手动连接" else null,
            onDismiss = { close(); onManualConnect?.invoke() },
        ) {
            Column(Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                val presetConflict = niuBlePresetConflictMessage(
                    selected?.digest ?: NiuBlePresets.selected(context)?.digest,
                    currentDigest,
                )
                if (presetConflict != null) {
                    Text(presetConflict, color = MaterialTheme.colorScheme.error,
                        style = MaterialTheme.typography.bodySmall)
                }
                if (presetManagement) {
                    androidx.compose.material3.Surface(
                        modifier = Modifier.fillMaxWidth(),
                        shape = MaterialTheme.shapes.large,
                        color = MaterialTheme.colorScheme.surfaceContainer,
                    ) {
                        Column(Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            NiuInstrumentHeader("添加仪表", "选中仪表后，投屏时会自动连接。")
                            androidx.compose.material3.Button(
                                onClick = { if (state.scanning) controller.stopScan() else requestScan() },
                                modifier = Modifier.fillMaxWidth(),
                                shape = MaterialTheme.shapes.medium,
                            ) {
                                Text(if (state.scanning) "停止扫描" else if (sawScan) "重新扫描" else "扫描附近仪表")
                            }
                        }
                    }
                    var showDetails by remember(currentVehicle) { mutableStateOf(false) }
                    currentVehicle?.let { vehicle ->
                        TextButton(onClick = { showDetails = !showDetails }) {
                            Text(if (showDetails) "收起设备诊断" else "当前车辆与配网能力 · $presetCapabilityLabel")
                        }
                        if (showDetails) {
                            RawText(NiuLoc.tr("当前车辆：") + (vehicle.vehicleLabel ?: vehicle.bleName ?: vehicle.maskedMac()),
                                style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold)
                            Text(niuVehicleDashboardBleLabel(vehicle.projectionFeatures),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            RawText(NiuLoc.template("配网能力：{1}", NiuLoc.tr(presetCapabilityLabel)) +
                                NiuLoc.tr(if (presetCapabilityLabel == "支持配网") "（当前会话已核实）"
                                else "（需当前设备授权并按连接方式确认）"),
                                style = MaterialTheme.typography.bodySmall,
                                color = if (presetCapabilityLabel == "支持配网") MaterialTheme.colorScheme.primary
                                else MaterialTheme.colorScheme.onSurfaceVariant)
                            Text("当前设备诊断（账户声明与会话验证分开显示）：",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            currentDeviceDiagnostics.lines.forEach { line ->
                                Text(line, style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            Text("会话验证结果只属于当前绑定设备，不会标记给其他候选预设。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            if (vehicle.projectionFeatures["dashboard_ble"] == true) {
                                Text("仪表蓝牙仅为车辆级声明，不能指认附近某个广播设备就是仪表。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                    if (presets.isNotEmpty()) {
                        Text("已保存", style = MaterialTheme.typography.titleSmall)
                        NiuSavedBluetoothPresetList(
                            presets = presets,
                            selectedDigest = selected?.digest,
                            currentVehicle = currentVehicle,
                            currentDigest = currentDigest,
                            connectedDigest = connectedDigest,
                            connectedObservedProtocol = connectedObservedProtocol,
                            onSelect = { item, conflict ->
                                if (conflict != null) {
                                    selectConflict = item to conflict
                                } else {
                                    selectPreset(item)
                                }
                            },
                            onEdit = { startEditingPreset(it) },
                            onDelete = { deletePreset = it },
                        )
                        Text("轻点选中，长按编辑，左滑可编辑或删除。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                } else if (presetPicker) {
                    Text("已保存的蓝牙设备", style = MaterialTheme.typography.titleSmall)
                    if (presets.isEmpty()) {
                        Text("暂无已保存的蓝牙设备。", style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Button(
                            onClick = { onOpenManagement?.invoke() },
                            enabled = onOpenManagement != null,
                            modifier = Modifier.fillMaxWidth(),
                        ) { Text("前往蓝牙管理") }
                    } else {
                        NiuSavedBluetoothPresetList(
                            presets = presets,
                            selectedDigest = selected?.digest,
                            currentVehicle = currentVehicle,
                            currentDigest = currentDigest,
                            connectedDigest = connectedDigest,
                            connectedObservedProtocol = connectedObservedProtocol,
                            onSelect = { item, conflict ->
                                if (conflict != null) {
                                    selectConflict = item to conflict
                                } else {
                                    selectPreset(item)
                                }
                            },
                            onEdit = { startEditingPreset(it) },
                            onDelete = { deletePreset = it },
                        )
                        Text("轻点选中，长按编辑，左滑可编辑或删除。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                } else {
                    Text(photoOptions?.model?.title.orEmpty(), fontWeight = FontWeight.SemiBold)
                    target?.let {
                        if (sawScan && !state.scanning)
                            Text("未发现预设仪表，可重新扫描或手动选择。")
                        else RawText(NiuLoc.tr("预设仪表：") + it.name)
                    }
                }
                if (presetManagement) {
                    Text("附近设备", style = MaterialTheme.typography.titleSmall)
                    Text(if (state.scanning) "正在查找附近的 NIU Link 和其他设备…" else state.status,
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    val currentDevice = niuFindCurrentVehicleDevice(state.devices, currentVehicle)
                    val groups = state.devices
                        .filter { currentDevice == null || it.address != currentDevice.address }
                        .partition { niuIsLinkName(it.name) }
                    val scanSections = buildList {
                        if (currentDevice != null) add("当前车辆" to listOf(currentDevice))
                        add("NIU Link" to groups.first)
                        add("其他设备" to groups.second)
                    }
                    scanSections.forEach { (title, devices) ->
                        if (devices.isNotEmpty()) {
                            Text(title, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                            androidx.compose.material3.Surface(shape = MaterialTheme.shapes.large,
                                color = MaterialTheme.colorScheme.surface) {
                                Column {
                                    devices.forEachIndexed { index, device ->
                                        val digest = niuBleDeviceDigest(device.address)
                                        val current = currentDigest != null && digest == currentDigest
                                        val selectedItem = selected?.digest == digest
                                        val verified = verifiedDigest != null && digest == verifiedDigest
                                        if (index > 0) HorizontalDivider()
                                        Column(Modifier.fillMaxWidth().clickable {
                                            candidate = NiuBlePreset(digest, device.displayName)
                                        }.padding(horizontal = 16.dp, vertical = 12.dp)) {
                                            RawText(device.displayName, style = MaterialTheme.typography.bodyLarge)
                                            RawText((if (current) NiuLoc.tr("当前车辆 · ") else "") +
                                                (if (selectedItem) NiuLoc.tr("已选中 · 自动连接 · ") else "") +
                                                (if (verified) NiuLoc.tr("已验证 · ") else "") +
                                                device.shortId + (if (device.rssi == 127) "" else " · " + device.rssi + " dBm"),
                                                style = MaterialTheme.typography.bodySmall,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if (presetPicker) {
                    // 蓝牙预设只选择已保存设备，不自动扫描或显示附近设备。
                } else if (!connectionInProgress) {
                    Text(state.status, color = MaterialTheme.colorScheme.primary)
                    OutlinedButton(onClick = {
                        if (state.scanning) controller.stopScan() else requestScan()
                    }, modifier = Modifier.fillMaxWidth()) {
                        Text(if (state.scanning) "停止扫描" else "扫描附近蓝牙")
                    }
                    state.devices.sortedBy { if (niuBleDeviceDigest(it.address) == selected?.digest) 0 else 1 }
                        .forEach { device ->
                            TextButton(onClick = {
                                target = null
                                connectImageDevice(device.address, null)
                            }, modifier = Modifier.fillMaxWidth()) {
                                RawText(device.displayName + " · " + device.shortId + " · " + device.rssi + " dBm")
                            }
                        }
                } else {
                    Text(state.status, color = MaterialTheme.colorScheme.primary)
                    TextButton(onClick = { diagnostics.record("停止蓝牙 · 用户断开"); liveHost.stop(); controller.disconnect() }) { Text("断开连接") }
                    if (state.connected) {
                        RawText(state.connectedName ?: NiuLoc.tr("蓝牙仪表"))
                        if (state.gattRoles == null) {
                            Text(state.gattRoleFailure?.text ?: "等待识别仪表服务…")
                        } else {
                            RawText(NiuLoc.tr("接收通知 · ") + NiuLoc.tr(state.notify.phase.text))
                            if (state.notify.phase == NiuBleNotifyPhase.LISTENING) {
                                RawText(NiuLoc.tr("车辆授权 · ") + NiuLoc.tr(liveAuthState.status.text))
                                FilledTonalButton(onClick = { liveAuthOpen = true },
                                    modifier = Modifier.fillMaxWidth()) { Text("车辆授权会话") }
                            } else {
                                FilledTonalButton(onClick = requestNotifications,
                                    enabled = state.notify.phase != NiuBleNotifyPhase.ENABLING &&
                                        state.notify.phase != NiuBleNotifyPhase.STOPPING,
                                    modifier = Modifier.fillMaxWidth()) { Text("开启通知") }
                            }
                        }
                    }
                }
                if (!selectingPreset) {
                    if (liveAuthState.authorized && !ready) Text("已授权，图片通道尚未就绪。")
                    if (ready) {
                        OutlinedButton(onClick = { previewOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("单张图片测试")
                        }
                    }
                    Text("授权成功且画面就绪后自动连续发送，可在首页停止。", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
        candidate?.let { item ->
            AlertDialog(
                title = { RawText(item.name) },
                text = { Text("保存名称和设备标识摘要，启动蓝牙投屏时自动连接此仪表？") },
                onDismissRequest = { candidate = null },
                dismissButton = { TextButton(onClick = { candidate = null }) { Text("取消") } },
                confirmButton = {
                    TextButton(onClick = {
                        controller.stopScan()
                        selectPreset(item)
                        candidate = null
                        close()
                    }) { Text("保存并自动连接") }
                },
            )
        }
        editingPreset?.let { item ->
            val sameConnected = state.connectedAddress?.let(::niuBleDeviceDigest) == item.digest
            val liveProtocolForEdit = if (sameConnected) {
                liveAuthState.context?.protocolVersion?.takeIf { it in 20..21 }
                    ?: state.detectedProtocolVersion?.takeIf { it in 20..21 }
            } else null
            if (!advancedOpen) {
                AlertDialog(
                    onDismissRequest = { editingPreset = null; advancedOpen = false },
                    title = { Text("编辑蓝牙") },
                    text = {
                        Column(
                            Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            RawText(item.name, fontWeight = FontWeight.SemiBold)
                            val editProtocolVersion = observedProtocolForItem(item.digest)
                            val editVerificationParts = buildList {
                                if (niuPresetIsCurrentVehicle(item, currentVehicle)) add(NiuLoc.tr("当前车辆"))
                                if (verifiedDigest == item.digest) add(NiuLoc.tr("已验证"))
                                if (isEmpty()) add(NiuLoc.tr("已保存"))
                            }
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text("仪表协议", style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                NiuBleProtocolBadge(editProtocolVersion)
                            }
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text("设备标识摘要", style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                RawText("…" + item.digest.takeLast(6),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text("状态：", style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                RawText(editVerificationParts.joinToString(" · "),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            Text("仅在本机保存备注、关联机型和按设备/机型/协议区分的投屏方式；不会改变当前车型预设、自动连接选择或车辆绑定。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                            if (selected?.digest == item.digest) {
                                TextButton(
                                    onClick = { selectPreset(null) },
                                    modifier = Modifier.fillMaxWidth(),
                                ) { Text("关闭自动连接") }
                            }
                            OutlinedTextField(
                                value = noteDraft,
                                onValueChange = { noteDraft = it.take(60) },
                                label = { Text("本机备注（可留空）") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            Text("关联机型（仅保存于本机，不切换当前车型预设）", style = MaterialTheme.typography.titleSmall)
                            Row(
                                Modifier.fillMaxWidth().clickable {
                                    modelDraft = null
                                    configDrafts = emptyMap()
                                    editorConfig = NiuBleTransferConfigStore.load(
                                        context, item.digest, null, editorProtocol,
                                    )
                                }.padding(vertical = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                RadioButton(selected = modelDraft == null, onClick = null)
                                Text("不关联机型")
                            }
                            NiuPhotoModel.entries.forEach { model ->
                                Row(
                                    Modifier.fillMaxWidth().clickable {
                                        val next = if (modelDraft == model) null else model
                                        modelDraft = next
                                        configDrafts = emptyMap()
                                        editorConfig = NiuBleTransferConfigStore.load(
                                            context, item.digest, next, editorProtocol,
                                        )
                                    }.padding(vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    RadioButton(selected = modelDraft == model, onClick = null)
                                    RawText(NiuLoc.tr(model.title) +
                                        " · " + NiuLoc.template("蓝牙 {1}", niuPhotoModelReferenceProtocol(model)) +
                                        if (model.isExplicitlyUnverified) NiuLoc.tr(" · 未验证") else "")
                                }
                            }
                            if (modelDraft != null) {
                                Text("编辑协议配置", style = MaterialTheme.typography.titleSmall)
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    listOf(20, 21).forEach { candidate ->
                                        FilterChip(
                                            selected = editorProtocol == candidate,
                                            onClick = {
                                                if (candidate != editorProtocol) {
                                                    val saved = configDrafts[candidate]
                                                    configDrafts = configDrafts + (editorProtocol to editorConfig)
                                                    editorProtocol = candidate
                                                    editorConfig = saved ?: NiuBleTransferConfigStore.load(
                                                        context,
                                                        item.digest,
                                                        modelDraft,
                                                        candidate,
                                                    )
                                                }
                                            },
                                            label = { Text("协议 $candidate") },
                                        )
                                    }
                                }
                                NiuBleTransferPolicyModeEditor(
                                    digest = item.digest,
                                    model = modelDraft,
                                    protocol = editorProtocol,
                                    config = editorConfig,
                                    liveProtocol = liveProtocolForEdit,
                                    connected = sameConnected,
                                    onConfigChange = {
                                        editorConfig = it
                                        configDrafts = configDrafts + (editorProtocol to it)
                                    },
                                    onOpenAdvanced = { advancedOpen = true },
                                )
                            }
                        }
                    },
                    dismissButton = {
                        Row {
                            if (noteDraft.isNotEmpty() || NiuBlePresets.note(context, item.digest) != null) {
                                TextButton(onClick = { noteDraft = "" }) { Text("清除备注") }
                            }
                            TextButton(onClick = { editingPreset = null; advancedOpen = false }) { Text("取消") }
                        }
                    },
                    confirmButton = {
                        TextButton(onClick = {
                            NiuBlePresets.setNote(context, item.digest, noteDraft)
                            NiuBlePresets.setAssociatedModel(context, item.digest, modelDraft)
                            if (modelDraft != null) {
                                val previousMode = NiuBleTransferConfigStore.load(
                                    context, item.digest, modelDraft, editorProtocol,
                                ).mode
                                val all = configDrafts + (editorProtocol to editorConfig)
                                all.forEach { (protocol, config) ->
                                    NiuBleTransferConfigStore.save(
                                        context,
                                        item.digest,
                                        modelDraft,
                                        protocol,
                                        config,
                                    )
                                }
                                // If this device owns the active custom BLE vehicle, keep that
                                // protocol's custom strategy in sync with the explicit edit. A
                                // device-only save with unchanged strategy leaves the custom intact.
                                if (NiuBlePresets.selected(context)?.digest == item.digest) {
                                    val active = NiuBleCustomPresetStore.activeForModel(context, modelDraft)
                                    val activeMode = active?.modeFor(editorProtocol)
                                    val strategyChanged = if (activeMode != null) {
                                        activeMode != editorConfig.mode
                                    } else {
                                        editorConfig.mode != previousMode
                                    }
                                    if (active != null && strategyChanged) {
                                        NiuBleCustomPresetStore.saveActive(
                                            context,
                                            active.withMode(editorProtocol, editorConfig.mode),
                                        )
                                    }
                                }
                                policyRevision++
                            }
                            if (NiuBlePresets.selected(context)?.digest == item.digest) {
                                policyRevision++
                            }
                            onPresetChanged?.invoke()
                            editingPreset = null
                            advancedOpen = false
                        }) { Text("保存") }
                    },
                )
            } else if (modelDraft != null) {
                NiuBleAdvancedTransferDialog(
                    digest = item.digest,
                    model = modelDraft,
                    protocol = editorProtocol,
                    initial = editorConfig,
                    liveProtocol = liveProtocolForEdit,
                    connected = sameConnected,
                    onDismiss = { advancedOpen = false },
                    onSave = { saved ->
                        editorConfig = saved
                        configDrafts = configDrafts + (editorProtocol to saved)
                        advancedOpen = false
                    },
                )
            }
        }
        deletePreset?.let { target ->
            AlertDialog(
                onDismissRequest = { deletePreset = null },
                title = { Text("删除已保存的蓝牙设备？") },
                text = {
                    RawText(NiuLoc.template(
                        "确认删除「{1}」？仅删除该设备的备注、关联机型、上次协议记录和投屏配置，不影响当前车型或车辆绑定。",
                        target.name,
                    ))
                },
                confirmButton = {
                    TextButton(onClick = {
                        deletePreset = null
                        forgetPreset(target)
                    }) { Text("删除") }
                },
                dismissButton = {
                    TextButton(onClick = { deletePreset = null }) { Text("取消") }
                },
            )
        }
        selectConflict?.let { (target, conflict) ->
            AlertDialog(
                onDismissRequest = { selectConflict = null },
                title = { RawText(target.name) },
                text = { Text(conflict) },
                confirmButton = {
                    TextButton(onClick = {
                        selectConflict = null
                        selectPreset(target)
                    }) { Text("设为自动连接") }
                },
                dismissButton = {
                    TextButton(onClick = { selectConflict = null }) { Text("取消") }
                },
            )
        }
    }
    if (open && homeDismiss == null) {
        val keepNetwork = wifiOwner != null && liveAuthState.authorized &&
            liveAuthState.projection == NiuLiveCapabilityState.BOUND
        val closeDialog = {
            open = false
            pendingPermission = null
            if (!keepNetwork) {
                liveHost.stop()
                controller.onScreenExit()
            }
            Unit
        }
        NiuSettingsScreen(
            onDismissRequest = closeDialog,
            title = { Text("蓝牙连接与调试") },
            grouped = false,
            text = {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    Text(NIU_BLE_WARNING, style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    NiuDiagnosticCard("连接状态") {
                        Text(state.status, style = MaterialTheme.typography.bodyMedium)
                        if (state.connectedAddress != null) {
                            RawText(
                                NiuLoc.template("已连接蓝牙设备：{1}（{2}）",
                                    state.connectedName ?: NiuLoc.tr("蓝牙设备"),
                                    niuBleShortId(state.connectedAddress!!)),
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                        Button(onClick = { if (state.scanning) controller.stopScan() else requestScan() },
                            modifier = Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium) {
                            Text(if (state.scanning) "停止扫描" else "扫描附近蓝牙设备")
                        }
                        if (state.connected || state.connectingAddress != null) {
                            OutlinedButton(onClick = {
                                liveHost.stop()
                                controller.disconnect()
                            }, modifier = Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium) {
                                Text("断开连接", color = MaterialTheme.colorScheme.error)
                            }
                        }
                        OutlinedButton(onClick = { settingsOpen = true },
                            modifier = Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium) {
                            Text("蓝牙参数")
                        }
                    }
                    NiuDiagnosticCard("本地仪表") {
                        Text(
                            "只在本机保存 GATT 连接摘要和协议推断；不保存授权或就绪状态，也不代表业务会话或投屏可用。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        if (localProfile == null) {
                            Text(
                                "未保存本地仪表。连接并识别小牛服务、配套特征齐全后可显式记住当前设备。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        } else {
                            val profile = localProfile!!
                            Text(
                                "已记住 GATT 设备（未授权） · 摘要 ${profile.maskedDigest}",
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.SemiBold,
                            )
                            Text(
                                "协议 v${profile.protocolVersion}（按服务推断） · 能力：${profile.capability.title}",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                            val warning = when {
                                state.connectedAddress == null -> null
                                connectedDigest != profile.digest ->
                                    "当前连接的设备不是本地档案；本次不会复用档案版本或能力。"
                                state.services.isEmpty() -> "正在重新校验当前设备的服务与特征…"
                                else -> {
                                    val savedMatch = state.protocolMatches.firstOrNull {
                                        it.protocolVersion == profile.protocolVersion
                                    }
                                    when {
                                        state.detectedProtocolVersion != null &&
                                            state.detectedProtocolVersion != profile.protocolVersion ->
                                            "当前优先协议版本 v${state.detectedProtocolVersion} 与档案 v${profile.protocolVersion} 不一致；请重新保存或忘记。"
                                        savedMatch == null ->
                                            "当前设备未发现档案中的协议版本 ${profile.protocolVersion}；档案已过期，请重新保存或忘记。"
                                        savedMatch.hasBothCharacteristics != true ->
                                            "当前设备的配套特征不完整；本地档案不视为可用，请重新保存或忘记。"
                                        else ->
                                            "当前设备与本地档案匹配；仍需每次重新发现服务，且不代表授权、业务就绪或投屏可用。"
                                    }
                                }
                            }
                            warning?.let {
                                Text(
                                    it,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.error,
                                )
                            }
                            Spacer(Modifier.height(4.dp))
                            val canEditSavedProfile = niuBleCanEditLocalCapability(
                                profile,
                                connectedDigest,
                                connectingDigest,
                            )
                            if (canEditSavedProfile) {
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    FilterChip(
                                        selected = capabilityDraft == NiuBleLocalCapability.UNKNOWN,
                                        onClick = { capabilityDraft = NiuBleLocalCapability.UNKNOWN },
                                        label = { Text(NiuBleLocalCapability.UNKNOWN.title) },
                                    )
                                    FilterChip(
                                        selected = capabilityDraft == NiuBleLocalCapability.WIFI_MIRROR,
                                        onClick = { capabilityDraft = NiuBleLocalCapability.WIFI_MIRROR },
                                        label = { Text(NiuBleLocalCapability.WIFI_MIRROR.title) },
                                    )
                                }
                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    FilterChip(
                                        selected = capabilityDraft == NiuBleLocalCapability.BLE_IMAGE,
                                        onClick = { capabilityDraft = NiuBleLocalCapability.BLE_IMAGE },
                                        label = { Text(NiuBleLocalCapability.BLE_IMAGE.title) },
                                    )
                                    FilterChip(
                                        selected = capabilityDraft == NiuBleLocalCapability.BLE_DIRECTION,
                                        onClick = { capabilityDraft = NiuBleLocalCapability.BLE_DIRECTION },
                                        label = { Text(NiuBleLocalCapability.BLE_DIRECTION.title) },
                                    )
                                }
                                Text(
                                    capabilityDraft.guidance,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                TextButton(
                                    enabled = capabilityDraft != profile.capability,
                                    onClick = {
                                        val updated = profile.copy(capability = capabilityDraft)
                                        NiuBleLocalProfileStore.save(context, updated)
                                        localProfile = NiuBleLocalProfileStore.load(context)
                                    },
                                ) {
                                    Text("保存本地能力")
                                }
                            } else {
                                Text(
                                    "当前连接或正在连接的是另一台设备；先记住或替换当前仪表后才能修改本地能力。仍可忘记已保存档案。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.error,
                                )
                            }
                        }
                        if (state.connectedAddress != null) {
                            val completeMatch = candidateMatch
                            val candidateDigest = rememberDigest
                            if (completeMatch != null && candidateDigest != null) {
                                val matchVersion = completeMatch.protocolVersion
                                val rememberLabel = when {
                                    localProfile == null -> "记住当前仪表"
                                    localProfile?.digest == candidateDigest -> "更新当前仪表"
                                    else -> "替换并记住当前仪表"
                                }
                                OutlinedButton(onClick = {
                                    val capability = localProfile
                                        ?.takeIf { it.digest == candidateDigest }
                                        ?.capability ?: NiuBleLocalCapability.UNKNOWN
                                    NiuBleLocalProfileStore.save(
                                        context,
                                        NiuBleLocalProfile(candidateDigest, matchVersion, capability),
                                    )
                                    localProfile = NiuBleLocalProfileStore.load(context)
                                }) {
                                    Text(rememberLabel)
                                }
                            } else {
                                Text(
                                    "当前连接尚未完成主协议的小牛服务与配套特征校验，暂不能记住。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                        if (localProfile != null) {
                            TextButton(onClick = {
                                NiuBleLocalProfileStore.clear(context)
                                localProfile = null
                                capabilityDraft = NiuBleLocalCapability.UNKNOWN
                            }) {
                                Text("忘记仪表")
                            }
                        }
                        Text(
                            "重新扫描后点按标有“已记住 · 点按重连”的同一设备；同名设备不会匹配，也不会自动连接。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    NiuDiagnosticCard("附近设备") {
                        if (state.devices.isNotEmpty()) {
                            state.devices
                                .sortedBy { device ->
                                    if (localProfile?.digest == niuBleDeviceDigest(device.address)) 0 else 1
                                }
                                .forEach { device ->
                                    val connected = state.connectedAddress.equals(device.address, ignoreCase = true)
                                    val connecting = state.connectingAddress.equals(device.address, ignoreCase = true)
                                    val remembered = localProfile?.digest == niuBleDeviceDigest(device.address)
                                    Row(
                                        Modifier
                                            .fillMaxWidth()
                                            .clickable(enabled = !connected && !connecting) {
                                                requestConnect(device.address)
                                            }
                                            .padding(vertical = 5.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Column(Modifier.weight(1f)) {
                                            RawText(
                                                device.displayName,
                                                style = MaterialTheme.typography.bodyMedium,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                            Text(
                                                "${device.shortId} · ${device.rssi} dBm",
                                                style = MaterialTheme.typography.bodySmall,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                fontFamily = FontFamily.Monospace,
                                            )
                                            if (remembered) {
                                                Text(
                                                    "已记住 · 点按重连",
                                                    style = MaterialTheme.typography.bodySmall,
                                                    color = MaterialTheme.colorScheme.primary,
                                                )
                                            }
                                        }
                                        TextButton(
                                            onClick = { requestConnect(device.address) },
                                            enabled = !connected && !connecting,
                                        ) {
                                            Text(
                                                when {
                                                    connected -> "已连接"
                                                    connecting -> "连接中…"
                                                    else -> "连接"
                                                },
                                            )
                                        }
                                    }
                                }
                        } else if (!state.scanning) {
                            Spacer(Modifier.height(8.dp))
                            Text(
                                "未发现设备。扫描不按名称过滤，请选择自己的蓝牙设备。",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        } else Text("正在扫描附近设备…", style = MaterialTheme.typography.bodySmall)
                    }
                    val services = state.services.takeIf { state.connectedAddress != null }.orEmpty()
                    var selectedService by remember(state.connectedAddress, services) { mutableStateOf<Int?>(null) }
                    NiuDiagnosticCard("GATT 服务") {
                        if (state.connectedAddress == null) {
                            Text("连接设备后显示 GATT 服务。")
                        } else if (services.isEmpty()) {
                            Text("正在发现服务…")
                        } else {
                            if (state.protocolMatches.isEmpty()) {
                                Text(
                                    "未识别到小牛服务",
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            } else {
                                state.protocolMatches.forEach { match ->
                                    Text(
                                        "协议版本 ${match.protocolVersion}（按服务推断）",
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = FontWeight.SemiBold,
                                    )
                                    RawText(
                                        match.serviceUuid,
                                        style = MaterialTheme.typography.bodySmall,
                                        fontFamily = FontFamily.Monospace,
                                    )
                                    Text(
                                        niuBleMatchStatus(match),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                            }
                            services.forEachIndexed { index, service ->
                                val selected = selectedService == index
                                Surface(onClick = { selectedService = index }, modifier = Modifier.fillMaxWidth(),
                                    shape = MaterialTheme.shapes.small,
                                    color = if (selected) MaterialTheme.colorScheme.primaryContainer
                                        else MaterialTheme.colorScheme.surfaceContainerHigh) {
                                    RawText(service.uuid, Modifier.padding(12.dp),
                                        style = MaterialTheme.typography.bodySmall,
                                        fontWeight = if (selected) FontWeight.Bold else FontWeight.Normal,
                                        fontFamily = FontFamily.Monospace)
                                }
                            }
                        }
                    }
                    NiuDiagnosticCard("服务特征") {
                        val service = selectedService?.let { services.getOrNull(it) }
                        when {
                            service == null -> Text("点选服务后显示特征 UUID 与属性。")
                            !service.characteristicsChecked -> Text("正在发现特征…")
                            service.characteristics.isEmpty() -> Text("该服务没有可发现的特征。")
                            else -> service.characteristics.forEach { characteristic ->
                                RawText(characteristic.uuid, style = MaterialTheme.typography.bodySmall,
                                    fontFamily = FontFamily.Monospace)
                                Text("属性：${niuBlePropertyLabels(characteristic.properties).joinToString(" / ")}",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                    NiuDiagnosticCard("实时通知（可选）") {
                        if (services.isEmpty()) {
                            Text("连接设备并识别服务后，可手动开启通知。")
                        } else {
                            val roles = state.gattRoles
                            if (roles == null) {
                                Text(
                                    "主协议配套特征不完整或重复：${state.gattRoleFailure?.text ?: "未识别"}。通知保持关闭，也不会自动订阅。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            } else {
                                Text(
                                    "接收特征（通知）：${roles.notifyUuid}",
                                    style = MaterialTheme.typography.bodySmall,
                                    fontFamily = FontFamily.Monospace,
                                )
                                Text(
                                    "发送特征（TX）：${roles.txUuid} · ${niuBleTxSupportText(roles)}",
                                    style = MaterialTheme.typography.bodySmall,
                                    fontFamily = FontFamily.Monospace,
                                )
                                val notify = state.notify
                                Text(
                                    "链路状态：${notify.phase.text} · 已接收 ${notify.packets} 包 / ${notify.bytes} 字节",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                Text(
                                    state.observedMtu?.let { "MTU：已观测 $it（GATT 回调，真实值）" }
                                        ?: "MTU：未观测（未知）；不把离线估算当作真实值。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    if (notify.phase == NiuBleNotifyPhase.LISTENING ||
                                        notify.phase == NiuBleNotifyPhase.ENABLING ||
                                        notify.phase == NiuBleNotifyPhase.STOPPING
                                    ) {
                                        OutlinedButton(
                                            onClick = {
                                                liveHost.stop()
                                                controller.stopNotifications()
                                            },
                                            enabled = notify.phase != NiuBleNotifyPhase.STOPPING,
                                        ) { Text("停止通知") }
                                    } else {
                                        OutlinedButton(onClick = requestNotifications) {
                                            Text("开启通知")
                                        }
                                    }
                                }
                                Text(
                                    if (state.liveAuthorization?.navigation == true) {
                                        "仅接收通知并统计包数与字节数，不保存内容、不显示原始报文。车辆授权会话已绑定导航字段能力；写入仍只由现有授权测试显式触发。"
                                    } else {
                                        "仅接收通知并统计包数与字节数，不保存内容、不显示原始报文。TX 未注入授权导航会话，保持禁用；本页没有发送入口。"
                                    },
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            val liveBinding = state.liveAuthorization
                            if (liveBinding != null) {
                                Text(
                                    NiuLoc.tr("车辆授权会话：已建立（连接代次 ${liveBinding.generation}）· ") +
                                        NiuLoc.tr("投影 ${if (liveBinding.projection) "已绑定" else "未提供"} · ") +
                                        NiuLoc.tr("图片 ${if (liveBinding.image) "已绑定" else "未提供"} · ") +
                                        NiuLoc.tr("导航 ${if (liveBinding.navigation) "已绑定" else "未提供"}。") +
                                        NiuLoc.tr("仍不代表仪表已显示、投屏成功或图片已发送。"),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.primary,
                                )
                                if (liveAuthState.context?.protocolVersion == 21) {
                                    Text(
                                        "协议 v2.1 图片：按投屏策略使用无旧版 AES 的图片帧与严格回执；标准模式组内普通片优先无响应，开始/信息/组尾/补发保持有响应。可选自动进出图片导航默认关闭：未知总线或入场 1500 ms 未确认回执会回退提示手动，仪表拒绝则停止；仅本会话确认进入后正常停止时允许退出。",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                            } else {
                                Text(
                                    "业务会话：不可用（无车辆授权，也没有已验证的发送命令）。即使通知已开启，也只代表 GATT 链路可收包，不代表授权、业务就绪或投屏可用。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.error,
                                )
                            }
                        }
                    }
                    NiuDiagnosticCard("BLE 诊断日志") {
                        NiuBleDiagnosticPanel(diagnostics)
                    }
                    NiuDiagnosticCard("车辆授权会话") {
                        Text(liveAuthState.status.text, style = MaterialTheme.typography.bodyMedium)
                        OutlinedButton(onClick = { liveAuthOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("查看车辆授权")
                        }
                    }
                    if (photoOptions != null) {
                        NiuDiagnosticCard("图片投屏") {
                            if (versionGateBlocked) {
                                Text(
                                    versionGateMessage.orEmpty(),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.primary,
                                )
                                if (versionGate != null && effectiveVersionGateDismissed) {
                                    OutlinedButton(
                                        onClick = {
                                            if (lifecycleResumed) {
                                                dismissedVersionGateKey = null
                                                versionGateNotice = null
                                                NiuBleSelectionVersionGateCoordinator.clearDismissed()
                                            }
                                        },
                                        modifier = Modifier.fillMaxWidth(),
                                    ) { Text("重新确认蓝牙版本") }
                                }
                            } else if (versionGateNotice != null) {
                                Text(
                                    versionGateNotice.orEmpty(),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.primary,
                                )
                            }
                            RawText(NiuLoc.template("{1} · 连接仪表、开启通知并启动车辆授权会话。保持本页打开。", NiuLoc.tr(photoOptions.model.title)))
                            OutlinedButton(onClick = { previewOpen = true }, modifier = Modifier.fillMaxWidth()) {
                                Text("单张图片测试")
                            }
                            NiuLivePhotos(settings, diagnostics, currentPreviewFrame,
                                liveAuthState.authorized && liveAuthState.image == NiuLiveCapabilityState.BOUND,
                                sendBlocked = versionGateBlocked,
                                blockedMessage = versionGateMessage,
                                capture = capture, onLog = logLive)
                        }
                    }
                    NiuDiagnosticCard("蓝牙导航测试") {
                        OutlinedButton(onClick = { navTestOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("蓝牙导航测试（本地）")
                        }
                        OutlinedButton(onClick = { authTestOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("车辆认证（离线测试）")
                        }
                    }
                    NiuDiagnosticCard("蓝牙参数") {
                        if (services.isEmpty()) {
                            Text("连接设备后显示 MTU 与协议估算。")
                        } else {
                            val effectiveVersion = settings.effectiveProtocolVersion(
                                state.detectedProtocolVersion,
                            )
                            val versionLabel = when {
                                settings.protocolVersion != 0 ->
                                    "手动覆盖协议 v${settings.protocolVersion}（仅估算）"
                                state.detectedProtocolVersion != null ->
                                    "检测协议 v$effectiveVersion（按服务推断）"
                                else -> "未检测到小牛服务，示例假设协议 v$effectiveVersion"
                            }
                            val calculatedBudget = niuBlePayloadBudget(settings.mtu, effectiveVersion)
                            val effectivePayload = settings.effectivePayloadBudget(
                                state.detectedProtocolVersion,
                            )
                            val manualLimit = if (settings.payloadLimit > 0) {
                                "，手动上限 ${settings.payloadLimit}"
                            } else {
                                ""
                            }
                            Text(
                                NiuLoc.tr("仅枚举 UUID 与属性；默认不订阅，也不会自动探测。真实 MTU：") +
                                    (state.observedMtu?.let { NiuLoc.tr("已观测 $it（回调）") } ?: NiuLoc.tr("未观测（未知）")) +
                                    NiuLoc.tr("。离线估算仍使用保存的假设 MTU ${settings.mtu}，$versionLabel；有效 payload $effectivePayload（协议预算 $calculatedBudget$manualLimit），仅为估算，不代表真实连接。"),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                    NiuDiagnosticCard("蓝牙导航图片 · 仅离线预览") {
                        OutlinedButton(onClick = { previewOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("图片预览")
                        }
                        OutlinedButton(onClick = { streamOpen = true }, modifier = Modifier.fillMaxWidth()) {
                            Text("连续导航图片（本地回环）")
                        }
                    }
                    Text(
                        "配网授权成功后可保留连接返回。诊断页退出会停止测试。主动共享屏幕时可在系统通知中停止。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = closeDialog,
                ) {
                    Text(if (keepNetwork) "保留连接并返回配网" else if (liveAuthState.active) "关闭并停止会话" else NiuLoc.pick("关闭", "Close"))
                }
            },
        )
    }


    if (liveAuthOpen) {
        NiuLiveAuthorizationDialog(
            controller = controller,
            host = liveHost,
            state = liveAuthState,
            onDismiss = { liveAuthOpen = false },
        )
    }

    if (navTestOpen) {
        NiuNavigationTestDialog(onDismiss = { navTestOpen = false }, onLog = logLocal, onLiveLog = logLive)
    }

    if (authTestOpen) {
        NiuVehicleAuthDialog(onDismiss = { authTestOpen = false }, onLog = logLocal)
    }

    if (previewOpen && !versionGateBlocked) {
        NiuBleImagePreviewDialog(
            settings,
            state.detectedProtocolVersion,
            localVersionForPreview,
            liveState = liveAuthState,
            diagnostics = diagnostics,
            observedMtu = state.observedMtu,
            onLog = logLocal,
            onLiveLog = logLive,
            onConfirmed = { confirmed = it }, singleTest = singleTest,
        ) { previewOpen = false }
    }

    if (streamOpen && !versionGateBlocked) {
        NiuBleStreamDialog(
            settings = settings,
            detectedProtocolVersion = state.detectedProtocolVersion,
            localProfileVersion = localVersionForPreview,
            localCapability = localProfile
                ?.takeIf { niuBleCanEditLocalCapability(it, connectedDigest, connectingDigest) }
                ?.capability,
            currentPreviewFrame = currentPreviewFrame,
            onLog = logLocal,
            onLiveLog = logLive,
            onDismiss = { streamOpen = false },
        )
    }

    if (settingsOpen) {
        NiuBleSettingsDialog(
            initial = baseSettings,
            onDismiss = { settingsOpen = false },
            onSave = { saved ->
                NiuBleSettingsStore.save(context, saved)
                baseSettings = NiuBleSettingsStore.load(context)
                settingsOpen = false
            },
        )
    }

    val gate = versionGate
    if (gate != null && lifecycleResumed && !effectiveVersionGateDismissed && !coordinatorPrompting) {
        val mismatch = gate.mismatch
        fun rejectVersionSwitch() {
            dismissedVersionGateKey = gate.key
            versionGateNotice = "已保持当前选项，本次蓝牙图片投屏已停止。"
        }
        AlertDialog(
            onDismissRequest = { rejectVersionSwitch() },
            title = { Text("蓝牙版本与实测不一致") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        NiuLoc.template(
                            "当前选择的是蓝牙 {1}，本车仪表实测为蓝牙 {2}。",
                            mismatch.selectedVersion, mismatch.liveVersion,
                        ),
                    )
                    Text(
                        NiuLoc.template(
                            "是否切换到“蓝牙 {1} · 自动”？确认前本次蓝牙图片投屏暂停；保持当前选项会保留原配置并停止本次发送。",
                            mismatch.liveVersion,
                        ),
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val credentialsNow = NiuKqiCredentialVault.current()
                    val digestNow = niuCurrentVehicleDigest(credentialsNow)
                    val liveNow = controller.liveGattConnectionContext()
                    val selectedNow = niuBleSelectedPhotoModel(context)
                    val customNow = NiuBleCustomPresetStore.activeForModel(context, selectedNow)
                    val stillValid = liveNow != null &&
                        niuBleSelectionVersionSwitchStillValid(
                            expectedPeerDigest = gate.peerDigest,
                            currentPeerDigest = digestNow,
                            expectedGeneration = gate.context.generation,
                            currentGeneration = liveNow.generation,
                            expectedLiveVersion = mismatch.liveVersion,
                            currentLiveVersion = liveNow.protocolVersion,
                            sameVehicle = credentialsNow?.matchesPeer(liveNow.peer) == true &&
                                digestNow == niuBleDeviceDigest(liveNow.peer),
                            sameLiveConnection = liveNow.sameAs(gate.context),
                            currentModelMatches = selectedNow == mismatch.model,
                            currentSelectionMatches = niuBleVersionSelectionStillMatches(
                                mismatch, gate.customPreset, selectedNow, customNow,
                            ),
                        )
                    if (!stillValid) {
                        dismissedVersionGateKey = gate.key
                        versionGateNotice = "连接、设备或车辆已变化，未写入配置；本次发送已停止。"
                        return@TextButton
                    }
                    val existing = NiuBleCustomPresetStore.activeForModel(context, mismatch.model)
                    val nextPreset = niuBleCustomPresetForLiveVersion(
                        existing, mismatch.model, mismatch.liveVersion,
                    )
                    val savedPreset = nextPreset != null &&
                        NiuBleCustomPresetStore.saveActive(context, nextPreset) != null
                    val baseConfig = NiuBleTransferConfigStore.load(
                        context, gate.peerDigest, mismatch.model, mismatch.liveVersion,
                    )
                    val nextConfig = baseConfig.copy(
                        mode = NiuBleTransferMode.AUTO,
                        autoFallbackOnAckTimeout = true,
                    ).sanitized(mismatch.liveVersion)
                    val savedConfig = NiuBleTransferConfigStore.save(
                        context, gate.peerDigest, mismatch.model, mismatch.liveVersion, nextConfig,
                    )
                    if (!savedPreset || !savedConfig) {
                        dismissedVersionGateKey = gate.key
                        versionGateNotice = "无法保存蓝牙版本切换，本次发送已停止。"
                        return@TextButton
                    }
                    dismissedVersionGateKey = null
                    versionGateNotice = NiuLoc.template(
                        "已切换到蓝牙 {1} · 自动，将继续本次投屏。", mismatch.liveVersion,
                    )
                    policyRevision++
                    onPresetChanged?.invoke()
                    liveReconnect.onContextChanged(
                        mismatch.model,
                        selectedBlePresetDigest,
                        settings.photoOptions?.autoReconnect == true,
                    )
                }) {
                    Text(NiuLoc.template("切换到蓝牙 {1} · 自动", mismatch.liveVersion))
                }
            },
            dismissButton = {
                TextButton(onClick = { rejectVersionSwitch() }) { Text("保持当前选项") }
            },
        )
    }
}

@Composable
private fun NiuDiagnosticCard(title: String, content: @Composable ColumnScope.() -> Unit) {
    Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.large) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            content()
        }
    }
}
