package com.example.carwithin

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.PersistableBundle
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.foundation.layout.padding
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import androidx.compose.material3.OutlinedTextField
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.PasswordVisualTransformation
import com.google.zxing.BinaryBitmap
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun InstrumentQrDialog(onUseWifi: ((InstrumentQr) -> Unit)? = null, useLabel: String = "填入 Wi-Fi 预设", onDismiss: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var input by remember { mutableStateOf("") }
    var result by remember { mutableStateOf<InstrumentQr?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var reading by remember { mutableStateOf(false) }

    fun parse(text: String) {
        try {
            result = InstrumentQr.parse(text)
            input = ""
            error = null
        } catch (failure: IllegalArgumentException) {
            result = null
            error = failure.message
        }
    }

    val pickImage = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) {
            reading = true
            result = null
            error = null
            scope.launch {
                val text = withContext(Dispatchers.IO) {
                    runCatching { readInstrumentQrImage(context.contentResolver, uri) }.getOrNull()
                }
                reading = false
                if (text != null) parse(text) else error = "未识别到二维码，请裁剪图片后重试"
            }
        }
    }

    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text(if (onUseWifi != null) "扫描 Wi-Fi 二维码" else "仪表二维码") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                OutlinedTextField(
                    value = input,
                    onValueChange = {
                        input = it.take(8193)
                        result = null
                        error = null
                    },
                    label = { Text("粘贴二维码内容") },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    enabled = !reading,
                )
                ScanQr(!reading) { parse(it) }
                TextButton({
                    pickImage.launch(androidx.activity.result.PickVisualMediaRequest(
                        ActivityResultContracts.PickVisualMedia.ImageOnly))
                }, enabled = !reading) {
                    Icon(painterResource(R.drawable.ic_wifi_photo), contentDescription = null)
                    Text(if (reading) "正在识别…" else "从相册导入", Modifier.padding(start = 8.dp))
                }
                error?.let { Text(it) }
                result?.let { qr ->
                    SelectionContainer {
                        Column {
                            RawText(NiuLoc.tr("Wi-Fi 名称：") + qr.ssid)
                            qr.mac?.let { RawText(NiuLoc.tr("二维码 MAC：") + it) }
                        }
                    }
                    if (onUseWifi != null) {
                        TextButton(onClick = { onUseWifi(qr) }) { Text(useLabel) }
                    } else if (qr.password.isNotEmpty()) {
                        SavePanelNetwork(qr.ssid, null, qr.password, "交给系统添加热点")
                        TextButton({
                            val clip = ClipData.newPlainText(NiuLoc.tr("仪表 Wi-Fi 密码"), qr.password)
                            clip.description.extras = PersistableBundle().apply {
                                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                            }
                            context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
                        }) { Text("复制 Wi-Fi 密码") }
                    }
                    TextButton({
                        runCatching { context.startActivity(Intent(Settings.ACTION_WIFI_SETTINGS)) }
                            .onFailure { error = "请从系统设置手动打开 Wi-Fi" }
                    }) { Text("打开 Wi-Fi 设置") }
                }
            }
        },
        confirmButton = { TextButton({ parse(input) }, enabled = input.isNotBlank() && !reading) { Text("解析") } },
    )
}

internal fun readInstrumentQrImage(resolver: ContentResolver, uri: Uri): String {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
    require(bounds.outWidth > 0 && bounds.outHeight > 0)

    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / sample > 2048) sample *= 2
    val options = BitmapFactory.Options().apply { inSampleSize = sample }
    val bitmap = requireNotNull(resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) })
    try {
        val pixels = IntArray(bitmap.width * bitmap.height)
        bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
        return decodeInstrumentQrPixels(bitmap.width, bitmap.height, pixels)
    } finally {
        bitmap.recycle()
    }
}

internal fun decodeInstrumentQrPixels(width: Int, height: Int, pixels: IntArray): String {
    val source = RGBLuminanceSource(width, height, pixels)
    val hints = mapOf(com.google.zxing.DecodeHintType.TRY_HARDER to true,
        com.google.zxing.DecodeHintType.CHARACTER_SET to "UTF-8")
    fun decode(input: com.google.zxing.LuminanceSource) =
        QRCodeReader().decode(BinaryBitmap(HybridBinarizer(input)), hints).text
    return try { decode(source) } catch (_: com.google.zxing.ReaderException) { decode(source.invert()) }
}
