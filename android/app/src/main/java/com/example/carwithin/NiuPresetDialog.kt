package com.example.carwithin

import com.example.carwithin.LocalizedText as Text

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties

/**
 * Full-screen child flow. Keep the caller composed while it owns a BLE session,
 * permissions or a network request. The body owns its scroll state.
 */
@Composable
internal fun NiuSettingsScreen(
    onDismissRequest: () -> Unit,
    title: @Composable () -> Unit,
    text: @Composable () -> Unit,
    confirmButton: (@Composable () -> Unit)? = null,
    dismissButton: (@Composable () -> Unit)? = null,
    grouped: Boolean = true,
) {
    Dialog(
        onDismissRequest = onDismissRequest,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
            dismissOnClickOutside = false,
        ),
    ) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing).imePadding()) {
                Box(Modifier.fillMaxWidth().heightIn(min = 58.dp).padding(horizontal = 16.dp)) {
                    NavigationButton(Icons.AutoMirrored.Outlined.ArrowBack, "返回",
                        Modifier.align(Alignment.CenterStart), onClick = onDismissRequest)
                    Box(Modifier.align(Alignment.Center).padding(horizontal = 56.dp)) {
                        ProvideTextStyle(MaterialTheme.typography.titleMedium.copy(
                            fontWeight = FontWeight.Bold,
                            textAlign = androidx.compose.ui.text.style.TextAlign.Center,
                        ), content = title)
                    }
                }
                Box(Modifier.weight(1f).fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp)) {
                    if (grouped) {
                        Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(20.dp)) {
                            Box(Modifier.fillMaxWidth().padding(16.dp)) {
                                ProvideTextStyle(MaterialTheme.typography.bodyMedium, content = text)
                            }
                        }
                    } else text()
                }
                if (confirmButton != null || dismissButton != null) {
                    Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 6.dp),
                        horizontalAlignment = Alignment.CenterHorizontally) {
                        confirmButton?.invoke()
                        dismissButton?.invoke()
                    }
                }
            }
        }
    }
}

@Composable
internal fun NiuPresetDialog(
    title: String,
    onDismissRequest: () -> Unit,
    confirmText: String? = null,
    onConfirm: () -> Unit = onDismissRequest,
    modifier: Modifier = Modifier,
    dismissText: String? = null,
    onDismiss: (() -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    NiuSettingsScreen(
        title = { Text(title) },
        onDismissRequest = onDismissRequest,
        text = {
            Column(
                modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                content = content,
            )
        },
        confirmButton = {
            if (dismissText != null && onDismiss != null) {
                TextButton(onClick = onDismiss, modifier = Modifier.fillMaxWidth()) { Text(dismissText) }
            }
            if (confirmText != null) {
                Button(onClick = onConfirm, modifier = Modifier.fillMaxWidth()) { Text(confirmText) }
            }
        },
    )
}
