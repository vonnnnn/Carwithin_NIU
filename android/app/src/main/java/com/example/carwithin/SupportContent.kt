package com.example.carwithin

import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.vectorResource
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

internal const val SUPPORT_EMAIL = "luojuly517@qq.com"
private const val UPSTREAM_ALIPAY_URL = "https://qr.alipay.com/fkx16608y1puemmltuocze0"
private const val NIU_ALIPAY_URL = "https://qr.alipay.com/2m610324rhm8pk2xfrsbmee"
private const val MAINTAINER_LIST_NOTE = "这份赞赏名单属于 CarWithin 原作者，感谢大家对原作者的支持。"

private data class QrCrop(val resource: Int, val x: Int, val y: Int, val size: Int)

private val NIU_WECHAT_CROP = QrCrop(R.drawable.luojuly_weixin, 202, 256, 424)
private val NIU_ALIPAY_CROP = QrCrop(R.drawable.luojuly_alipay, 200, 345, 452)

private enum class SaveTarget {
    NIU_WECHAT,
    NIU_ALIPAY,
    UPSTREAM_WECHAT,
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SupportContent(
    coffee: Boolean,
) {
    val context = LocalContext.current
    val store = remember(context) { SupporterStore(context) }
    var directory by remember(store) { mutableStateOf<SupporterDirectory?>(null) }
    var loading by remember(store) { mutableStateOf(true) }
    var refreshing by remember { mutableStateOf(false) }
    var contact by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<String?>(null) }
    var confirmSave by rememberSaveable { mutableStateOf<SaveTarget?>(null) }
    var previewTarget by remember { mutableStateOf<SaveTarget?>(null) }
    var pendingSave by rememberSaveable { mutableStateOf<SaveTarget?>(null) }
    var saving by remember { mutableStateOf<SaveTarget?>(null) }
    val scope = rememberCoroutineScope()

    fun openAlipay(url: String) {
        val link = Uri.Builder().scheme("alipays").authority("platformapi").path("/startapp")
            .appendQueryParameter("appId", "20000067")
            .appendQueryParameter("url", url).build()
        val intent = Intent(Intent.ACTION_VIEW, link).setPackage("com.eg.android.AlipayGphone")
        if (runCatching { context.startActivity(intent) }.isFailure) {
            message = "无法打开支付宝。可以轻点收款码查看，再用支付宝「扫一扫」从相册选择。"
        }
    }

    fun save(target: SaveTarget) {
        if (saving != null) return
        saving = target
        scope.launch {
            val success = withContext(Dispatchers.IO) {
                runCatching {
                    when (target) {
                        SaveTarget.NIU_WECHAT ->
                            saveCroppedQr(context, NIU_WECHAT_CROP, "CarWithin-LuoJuly-WeChat")
                        SaveTarget.NIU_ALIPAY ->
                            saveCroppedQr(context, NIU_ALIPAY_CROP, "CarWithin-LuoJuly-Alipay")
                        SaveTarget.UPSTREAM_WECHAT -> saveWechatImage(context)
                    }
                }.isSuccess
            }
            saving = null
            message = if (success) "已保存到相册，可在微信或支付宝「扫一扫」中从相册选择。"
            else "未能保存收款码，请检查存储空间后重试。"
        }
    }

    val storagePermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val target = pendingSave
        pendingSave = null
        if (granted && target != null) save(target) else if (!granted) {
            message = "请在系统应用设置中允许存储权限，然后重试。"
        }
    }
    fun saveWithPermission(target: SaveTarget) {
        if (saving != null) return
        pendingSave = target
        if (Build.VERSION.SDK_INT < 29 &&
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
        ) {
            storagePermission.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
        } else {
            pendingSave = null
            save(target)
        }
    }

    LaunchedEffect(store) {
        directory = store.local()
        loading = false
        store.refresh()?.let { directory = it }
    }

    val niuWechatQr = rememberCroppedQr(NIU_WECHAT_CROP)
    val niuAlipayQr = rememberCroppedQr(NIU_ALIPAY_CROP)

    PullToRefreshBox(isRefreshing = refreshing, onRefresh = {
        if (!refreshing) {
            refreshing = true
            scope.launch {
                try { store.refresh()?.let { directory = it } }
                finally { refreshing = false }
            }
        }
    }, modifier = Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 18.dp),
            verticalArrangement = Arrangement.spacedBy(22.dp)) {
            if (coffee) {
                Group {
                    Column(Modifier.padding(horizontal = 18.dp, vertical = 16.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text("感谢你对开发与维护的支持", style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.Bold)
                        Text("赞赏完全自愿，不影响功能使用。付款前请核对收款方。",
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                Group("小牛版作者 LuoJuly", titleStyle = MaterialTheme.typography.titleMedium) {
                    PaymentCards(
                        first = { modifier ->
                            PaymentCode("微信", bitmap = niuWechatQr,
                                description = "七月(**奇) 微信收款码",
                                action = if (saving == SaveTarget.NIU_WECHAT) "正在保存…" else "保存收款码",
                                modifier = modifier, wechatStyle = true, enabled = saving == null,
                                onImageClick = { previewTarget = SaveTarget.NIU_WECHAT },
                                onActionClick = { confirmSave = SaveTarget.NIU_WECHAT },
                                onLongClick = { confirmSave = SaveTarget.NIU_WECHAT })
                        },
                        second = { modifier ->
                            PaymentCode("支付宝", bitmap = niuAlipayQr,
                                description = "3D打印小世界 支付宝收款码",
                                action = "打开支付宝",
                                modifier = modifier, wechatStyle = false,
                                onImageClick = { previewTarget = SaveTarget.NIU_ALIPAY },
                                onActionClick = { openAlipay(NIU_ALIPAY_URL) },
                                onLongClick = { confirmSave = SaveTarget.NIU_ALIPAY })
                        },
                    )
                }
                Group("CarWithin 原作者", titleStyle = MaterialTheme.typography.titleMedium) {
                    PaymentCards(
                        first = { modifier ->
                            PaymentCode("微信赞赏", image = R.drawable.support_wechat,
                                description = "微信赞赏码",
                                action = if (saving == SaveTarget.UPSTREAM_WECHAT) "正在保存…" else "保存赞赏码",
                                modifier = modifier, wechatStyle = true, enabled = saving == null,
                                onImageClick = { saveWithPermission(SaveTarget.UPSTREAM_WECHAT) },
                                onActionClick = { saveWithPermission(SaveTarget.UPSTREAM_WECHAT) },
                                onLongClick = { confirmSave = SaveTarget.UPSTREAM_WECHAT })
                        },
                        second = { modifier ->
                            PaymentCode("支付宝", image = R.drawable.support_alipay,
                                description = "支付宝收款码",
                                action = "打开支付宝",
                                modifier = modifier, wechatStyle = false,
                                onImageClick = { openAlipay(UPSTREAM_ALIPAY_URL) },
                                onActionClick = { openAlipay(UPSTREAM_ALIPAY_URL) })
                        },
                    )
                }
            } else {
                Group {
                    SupportDescription("感谢每一位同行者", "一起让更多车型用上 CarPlay。感谢大家的代码、适配测试、资料与赞赏支持。")
                }
                ContributorGroup("小牛版开发与测试贡献", niuContributors, maxLines = Int.MAX_VALUE) { message = it }
                val originalContributors = remember(directory) {
                    (appContributors + directory?.contributors.orEmpty()).distinctBy { it.name }
                        .distinctBy { it.github?.lowercase() ?: it.name }
                }
                ContributorGroup("Carwithin 原版开发与测试贡献", originalContributors, maxLines = 1) { message = it }
            }

            SupporterGroup("小牛版赞赏名单", niuSupporters)
            SupporterGroup("CarWithin 原作者 赞赏名单", directory?.people.orEmpty(), loading)
            SupportFooter(MAINTAINER_LIST_NOTE)
            if (!coffee) {
                Group {
                    SupportDescription("联系作者", SUPPORT_EMAIL, Modifier.clickable(role = Role.Button) { contact = true })
                }
                SupportFooter("原作者名单更新于 ${directory?.updatedAt ?: "—"}。昵称有误、漏登或需要匿名、移除，可通过邮箱联系作者。")
            }
        }
    }
    if (contact) {
        AlertDialog(onDismissRequest = { contact = false }, title = { Text("联系作者") },
            text = { Text(SUPPORT_EMAIL) }, confirmButton = {
                TextButton(onClick = {
                    contact = false
                    if (!sendSupportEmail(context)) message = "未找到邮件应用，可以复制邮箱后手动发送。"
                }) { Text("发送邮件") }
            }, dismissButton = {
                TextButton(onClick = {
                    contact = false
                    copySupportEmail(context)
                    message = "已复制邮箱 $SUPPORT_EMAIL"
                }) { Text("复制邮箱") }
                TextButton(onClick = { contact = false }) { Text("取消") }
            })
    }
    previewTarget?.let { target ->
        if (target == SaveTarget.NIU_WECHAT || target == SaveTarget.NIU_ALIPAY) {
            val wechat = target == SaveTarget.NIU_WECHAT
            val bitmap = if (wechat) niuWechatQr else niuAlipayQr
            val recipient = if (wechat) "七月(**奇)" else "3D打印小世界"
            AlertDialog(onDismissRequest = { previewTarget = null },
                title = { Text(if (wechat) "微信收款码" else "支付宝收款码") },
                text = {
                    Column(verticalArrangement = Arrangement.spacedBy(12.dp),
                        horizontalAlignment = Alignment.CenterHorizontally) {
                        Image(bitmap, "$recipient 收款码",
                            Modifier.fillMaxWidth().aspectRatio(1f).background(Color.White),
                            contentScale = ContentScale.Fit)
                        Text("小牛版作者 LuoJuly · $recipient",
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                },
                confirmButton = {
                    TextButton(onClick = {
                        previewTarget = null
                        confirmSave = target
                    }) { Text("保存到相册") }
                },
                dismissButton = {
                    TextButton(onClick = { previewTarget = null }) { Text(NiuLoc.pick("关闭", "Close")) }
                })
        }
    }
    confirmSave?.let { target ->
        val (title, text) = when (target) {
            SaveTarget.NIU_WECHAT -> "保存微信收款码" to "保存小牛版作者 LuoJuly（七月(**奇)）的微信收款码到相册。"
            SaveTarget.NIU_ALIPAY -> "保存支付宝收款码" to "保存小牛版作者 LuoJuly（3D打印小世界）的支付宝收款码到相册。"
            SaveTarget.UPSTREAM_WECHAT -> "保存微信赞赏码" to "保存到相册后，可在微信「扫一扫」中从相册选择。"
        }
        AlertDialog(onDismissRequest = { confirmSave = null }, title = { Text(title) },
            text = { Text(text) },
            confirmButton = {
                TextButton(onClick = {
                    confirmSave = null
                    saveWithPermission(target)
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { confirmSave = null }) { Text("取消") } })
    }
    message?.let { SupportNotice(it) { message = null } }
}

@Composable
private fun PaymentCards(
    first: @Composable (Modifier) -> Unit,
    second: @Composable (Modifier) -> Unit,
) {
    Column(Modifier.padding(16.dp)) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val sideBySide = maxWidth >= 310.dp && LocalDensity.current.fontScale < 1.3f
            if (sideBySide) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    first(Modifier.weight(1f))
                    second(Modifier.weight(1f))
                }
            } else {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    first(Modifier.fillMaxWidth())
                    second(Modifier.fillMaxWidth())
                }
            }
        }
    }
}

@Composable
internal fun SupportInfo() {
    val context = LocalContext.current
    var message by remember { mutableStateOf<String?>(null) }
    Group {
        SupportDescription("每一份支持，都值得感谢", "小牛版和 CarWithin 原作者的赞赏名单分别展示，感谢每一份支持。")
    }
    Group("昵称与展示") {
        SupportDescription("展示昵称", "优先使用备注昵称。未备注时，微信使用赞赏昵称，支付宝使用脱敏姓名。")
        HorizontalDivider(Modifier.padding(horizontal = 18.dp))
        SupportDescription("匿名或不上名单", "备注「匿名」隐藏昵称；备注「不上名单」不展示。")
        HorizontalDivider(Modifier.padding(horizontal = 18.dp))
        SupportDescription("累计与颜色", "小牛版仅展示昵称。原作者名单按累计赞赏金额区分颜色，不展示具体金额。")
    }
    SupportFooter("赞赏自愿，不影响软件使用或适配安排。")
    Group("修改、补登与核对") {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(SUPPORT_EMAIL, fontWeight = FontWeight.SemiBold)
            Text("请说明昵称、支持的作者和需要修改的内容。涉及原作者名单时，由小牛版作者协助核对。请勿发送完整订单号或未遮挡的支付截图。",
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                FilledTonalButton(onClick = {
                    if (!sendSupportEmail(context, "赞赏名单修改或核对")) {
                        message = "未找到邮件应用，可以复制邮箱后手动发送。"
                    }
                }) { Text("发送邮件") }
                OutlinedButton(onClick = {
                    copySupportEmail(context)
                    message = "已复制邮箱 $SUPPORT_EMAIL"
                }) { Text("复制邮箱") }
            }
        }
    }
    Group("名单归属") {
        SupportDescription("小牛版", "感谢大家对小牛版开发与维护的支持。")
        HorizontalDivider(Modifier.padding(horizontal = 18.dp))
        SupportDescription("CarWithin 原作者", MAINTAINER_LIST_NOTE)
    }
    SupportFooter("名单定期整理；离线设备可能稍后同步。")
    message?.let { SupportNotice(it) { message = null } }
}

@Composable
private fun SupporterGroup(title: String, people: List<Supporter>, loading: Boolean = false) {
    Group(title, titleStyle = MaterialTheme.typography.titleMedium) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            when {
                loading -> Text("正在读取名单…")
                people.isEmpty() -> Text("暂无可显示的名单")
                else -> {
                    val dark = isSystemInDarkTheme()
                    val groups = remember(people) { people.groupBy { it.color } }
                    SupportColor.entries.asReversed().forEach { color ->
                        groups[color]?.let { group ->
                            val names = group.joinToString("    ") { it.name.codePoints().toArray()
                                .joinToString("\u2060") { codePoint -> String(Character.toChars(codePoint)) } }
                            RawText(names, Modifier.clearAndSetSemantics {
                                contentDescription = group.joinToString(NiuLoc.tr("，")) { it.name }
                            }, color = supporterTextColor(color, dark),
                                style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ContributorGroup(
    title: String,
    contributors: List<SupportContributor>,
    maxLines: Int,
    onError: (String) -> Unit,
) {
    val uriHandler = LocalUriHandler.current
    Group(title) {
        contributors.forEachIndexed { index, person ->
            if (index > 0) HorizontalDivider(Modifier.padding(horizontal = 18.dp))
            val action = person.github?.let { login ->
                Modifier.clickable(role = Role.Button) {
                    if (runCatching { uriHandler.openUri("https://github.com/$login") }.isFailure) {
                        onError("无法打开 GitHub")
                    }
                }
            } ?: Modifier
            Box(
                action.fillMaxWidth().heightIn(min = 48.dp)
                    .padding(horizontal = 18.dp, vertical = 8.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                RawText(
                    buildAnnotatedString {
                        withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(person.name) }
                        withStyle(SpanStyle(color = MaterialTheme.colorScheme.onSurfaceVariant)) {
                            append(" · ")
                            append(NiuLoc.tr(person.contribution))
                        }
                    },
                    style = MaterialTheme.typography.bodyMedium,
                    maxLines = maxLines,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun SupportDescription(title: String, detail: String, modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
        Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun SupportFooter(text: String) {
    Text(text, Modifier.padding(horizontal = 8.dp), style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant)
}

internal fun sendSupportEmail(context: Context, subject: String = "CarWithin 小牛版反馈"): Boolean {
    val uri = Uri.parse("mailto:$SUPPORT_EMAIL?subject=" + Uri.encode(subject))
    return runCatching { context.startActivity(Intent(Intent.ACTION_SENDTO, uri)) }.isSuccess
}

internal fun copySupportEmail(context: Context) {
    context.getSystemService(ClipboardManager::class.java)
        .setPrimaryClip(ClipData.newPlainText(NiuLoc.tr("作者邮箱"), SUPPORT_EMAIL))
}

@Composable
private fun SupportNotice(message: String, dismiss: () -> Unit) {
    AlertDialog(onDismissRequest = dismiss, title = { Text("提示") }, text = { Text(message) },
        confirmButton = { TextButton(onClick = dismiss) { Text("完成") } })
}

@Composable
private fun rememberCroppedQr(crop: QrCrop): ImageBitmap {
    val context = LocalContext.current
    return remember(context, crop) { decodeCroppedQr(context, crop).asImageBitmap() }
}

private fun decodeCroppedQr(context: Context, crop: QrCrop): Bitmap {
    val options = BitmapFactory.Options().apply { inScaled = false }
    val source = checkNotNull(BitmapFactory.decodeResource(context.resources, crop.resource, options)) {
        "无法读取收款码图片"
    }
    check(crop.x >= 0 && crop.y >= 0 &&
        crop.x + crop.size <= source.width && crop.y + crop.size <= source.height) {
        "收款码裁剪范围超出图片"
    }
    val cropped = Bitmap.createBitmap(source, crop.x, crop.y, crop.size, crop.size)
    if (cropped !== source) source.recycle()
    return cropped
}

@Composable
private fun PaymentCode(
    title: String,
    image: Int? = null,
    bitmap: ImageBitmap? = null,
    description: String,
    action: String,
    modifier: Modifier,
    enabled: Boolean = true,
    wechatStyle: Boolean,
    onLongClick: (() -> Unit)? = null,
    onImageClick: () -> Unit,
    onActionClick: () -> Unit = onImageClick,
) {
    val colors = MaterialTheme.colorScheme
    val dark = isSystemInDarkTheme()
    Surface(modifier, shape = RoundedCornerShape(25.dp), color = colors.surface) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 14.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold,
                textAlign = TextAlign.Center)
            val imageModifier = Modifier.widthIn(max = 240.dp).fillMaxWidth().aspectRatio(1f)
                .background(Color.White)
                .combinedClickable(enabled = enabled, role = Role.Button, onClickLabel = action,
                    onLongClickLabel = if (onLongClick != null) NiuLoc.tr("确认保存") else null,
                    onLongClick = onLongClick, onClick = onImageClick)
            if (bitmap != null) {
                Image(bitmap, description, imageModifier, contentScale = ContentScale.Fit)
            } else {
                Image(painterResource(checkNotNull(image)), description, imageModifier)
            }
            FilledTonalButton(onClick = onActionClick, enabled = enabled,
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                contentPadding = PaddingValues(horizontal = 6.dp, vertical = 8.dp),
                colors = ButtonDefaults.filledTonalButtonColors(
                    containerColor = if (!wechatStyle) colors.primaryContainer else if (dark) Color(0xFF193B2A) else Color(0xFFDCF0E0),
                    contentColor = if (wechatStyle) supporterTextColor(SupportColor.GREEN, dark) else colors.onPrimaryContainer,
                )) {
                Icon(if (wechatStyle) Icons.Outlined.KeyboardArrowDown else ImageVector.vectorResource(R.drawable.ic_external_link),
                    null, modifier = Modifier.size(17.dp))
                Spacer(Modifier.width(4.dp))
                Text(action, textAlign = TextAlign.Center)
            }
        }
    }
}

@Composable
private fun supporterTextColor(color: SupportColor, dark: Boolean): Color = when (color) {
    SupportColor.STANDARD -> MaterialTheme.colorScheme.onSurface
    SupportColor.GREEN -> if (dark) Color(0xFF8EDAA7) else Color(0xFF21653E)
    SupportColor.BLUE -> MaterialTheme.colorScheme.primary
    SupportColor.PURPLE -> if (dark) Color(0xFFCDB4F6) else Color(0xFF713E9E)
    SupportColor.GOLD -> if (dark) Color(0xFFF2CD76) else Color(0xFF805800)
}

private fun saveCroppedQr(context: Context, crop: QrCrop, baseName: String) {
    val bitmap = decodeCroppedQr(context, crop)
    try {
        saveBitmap(context, bitmap, "$baseName-${System.currentTimeMillis()}.png")
    } finally {
        bitmap.recycle()
    }
}

// This drawable is a PNG file. Copy its original bytes to preserve the payment code.
@android.annotation.SuppressLint("ResourceType")
@Suppress("DEPRECATION")
private fun saveWechatImage(context: Context) {
    val name = "CarWithin-WeChat-${System.currentTimeMillis()}.png"
    if (Build.VERSION.SDK_INT < 29) {
        val folder = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "CarWithin")
        check(folder.isDirectory || folder.mkdirs())
        val file = File(folder, name)
        try {
            context.resources.openRawResource(R.drawable.support_wechat).use { input ->
                file.outputStream().use { input.copyTo(it) }
            }
            MediaScannerConnection.scanFile(context, arrayOf(file.path), arrayOf("image/png"), null)
        } catch (failure: Exception) {
            file.delete()
            throw failure
        }
        return
    }
    val resolver = context.contentResolver
    val values = ContentValues().apply {
        put(MediaStore.Images.Media.DISPLAY_NAME, name)
        put(MediaStore.Images.Media.MIME_TYPE, "image/png")
        put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/CarWithin")
        put(MediaStore.Images.Media.IS_PENDING, 1)
    }
    val item = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
    try {
        checkNotNull(resolver.openOutputStream(item)).use { output ->
            context.resources.openRawResource(R.drawable.support_wechat).use { it.copyTo(output) }
        }
        values.clear()
        values.put(MediaStore.Images.Media.IS_PENDING, 0)
        check(resolver.update(item, values, null, null) == 1)
    } catch (failure: Exception) {
        resolver.delete(item, null, null)
        throw failure
    }
}

private fun saveBitmap(context: Context, bitmap: Bitmap, name: String) {
    if (Build.VERSION.SDK_INT < 29) {
        val folder = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "CarWithin")
        check(folder.isDirectory || folder.mkdirs())
        val file = File(folder, name)
        try {
            file.outputStream().use { output ->
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output))
            }
            MediaScannerConnection.scanFile(context, arrayOf(file.path), arrayOf("image/png"), null)
        } catch (failure: Exception) {
            file.delete()
            throw failure
        }
        return
    }
    val resolver = context.contentResolver
    val values = ContentValues().apply {
        put(MediaStore.Images.Media.DISPLAY_NAME, name)
        put(MediaStore.Images.Media.MIME_TYPE, "image/png")
        put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/CarWithin")
        put(MediaStore.Images.Media.IS_PENDING, 1)
    }
    val item = checkNotNull(resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
    try {
        checkNotNull(resolver.openOutputStream(item)).use { output ->
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output))
        }
        values.clear()
        values.put(MediaStore.Images.Media.IS_PENDING, 0)
        check(resolver.update(item, values, null, null) == 1)
    } catch (failure: Exception) {
        resolver.delete(item, null, null)
        throw failure
    }
}
