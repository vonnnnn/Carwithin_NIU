package com.example.carwithin

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import com.example.carwithin.LocalizedText as Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties

internal class OutputPickerItem(
    val label: String,
    val selected: Boolean,
    val onSelect: () -> Unit,
)

internal class OutputPickerBrand(
    val name: String,
    val selected: Boolean,
    val items: List<OutputPickerItem>,
)

private object ZeroPopupPosition : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset = IntOffset.Zero
}

@Composable
internal fun OutputPickerMenu(
    anchorBounds: IntRect,
    browser: OutputPickerItem,
    brands: List<OutputPickerBrand>,
    selectedBrand: String?,
    onOpenBrand: (String) -> Unit,
    onCollapseBrand: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val density = LocalDensity.current
    val config = LocalConfiguration.current
    val panelWidth = (config.screenWidthDp * 0.58f).dp.coerceIn(214.dp, 226.dp)
    val maxMenuHeight = (config.screenHeightDp * 0.68f).dp
    val primaryScroll = rememberScrollState()
    var submenuAnchorTop by remember { mutableStateOf<Int?>(null) }
    val submenu = selectedBrand?.let { name -> brands.firstOrNull { it.name == name } }
    val desiredSubmenuTop = submenuAnchorTop ?: anchorBounds.top
    val scrimInteraction = remember { MutableInteractionSource() }

    Popup(
        popupPositionProvider = ZeroPopupPosition,
        onDismissRequest = {
            if (submenu != null) onCollapseBrand() else onDismiss()
        },
        properties = PopupProperties(
            focusable = true,
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
        ),
    ) {
        Box(Modifier.fillMaxSize()) {
            Box(
                Modifier.fillMaxSize().clickable(
                    interactionSource = scrimInteraction,
                    indication = null,
                    onClick = onDismiss,
                ),
            )
            Layout(
                modifier = Modifier.fillMaxSize(),
                content = {
                    OutputPickerPrimaryCard(
                        browser = browser,
                        brands = brands,
                        dimmed = submenu != null,
                        onChooseBrowser = { browser.onSelect() },
                        onOpenBrand = { name, rowTop ->
                            submenuAnchorTop = rowTop
                            onOpenBrand(name)
                        },
                        scrollState = primaryScroll,
                    )
                    if (submenu != null) {
                        OutputPickerSubmenuCard(submenu, onCollapse = onCollapseBrand)
                    }
                },
            ) { measurables, constraints ->
                val windowWidth = constraints.maxWidth
                val windowHeight = constraints.maxHeight
                val marginPx = with(density) { 12.dp.roundToPx() }
                val gapPx = with(density) { 6.dp.roundToPx() }
                val panelWidthPx = with(density) { panelWidth.roundToPx() }
                    .coerceIn(1, (windowWidth - marginPx * 2).coerceAtLeast(1))
                val submenuExtraPx = with(density) { 8.dp.roundToPx() }
                val submenuWidthPx = (panelWidthPx + submenuExtraPx)
                    .coerceAtMost((windowWidth - marginPx * 2).coerceAtLeast(1))
                val maxPanelHeightPx = with(density) { maxMenuHeight.roundToPx() }
                    .coerceAtMost((windowHeight - marginPx * 2).coerceAtLeast(1))
                val primary = measurables[0].measure(
                    Constraints(
                        minWidth = panelWidthPx,
                        maxWidth = panelWidthPx,
                        maxHeight = maxPanelHeightPx,
                    ),
                )
                val submenuCard = measurables.getOrNull(1)?.measure(
                    Constraints(
                        minWidth = submenuWidthPx,
                        maxWidth = submenuWidthPx,
                        maxHeight = maxPanelHeightPx,
                    ),
                )
                val primaryLeft = (anchorBounds.right - panelWidthPx).coerceIn(
                    marginPx,
                    (windowWidth - marginPx - panelWidthPx).coerceAtLeast(marginPx),
                )
                val primaryTop = pickPanelTop(
                    anchor = anchorBounds,
                    panelHeight = primary.height,
                    windowHeight = windowHeight,
                    margin = marginPx,
                    gap = gapPx,
                )
                layout(windowWidth, windowHeight) {
                    primary.place(primaryLeft, primaryTop)
                    if (submenuCard != null) {
                        val submenuLeft = (primaryLeft - (submenuWidthPx - panelWidthPx) / 2).coerceIn(
                            marginPx,
                            (windowWidth - marginPx - submenuWidthPx).coerceAtLeast(marginPx),
                        )
                        val maxSubmenuTop = (windowHeight - marginPx - submenuCard.height).coerceAtLeast(marginPx)
                        val submenuTop = desiredSubmenuTop.coerceIn(marginPx, maxSubmenuTop)
                        submenuCard.place(submenuLeft, submenuTop)
                    }
                }
            }
        }
    }
}

private fun pickPanelTop(
    anchor: IntRect,
    panelHeight: Int,
    windowHeight: Int,
    margin: Int,
    gap: Int,
): Int {
    val maxTop = (windowHeight - margin - panelHeight).coerceAtLeast(margin)
    val below = anchor.bottom + gap
    val above = anchor.top - gap - panelHeight
    val preferAbove = anchor.top > windowHeight / 2
    val chosen = when {
        preferAbove && above >= margin -> above
        below <= maxTop -> below
        above >= margin -> above
        else -> if (preferAbove) above else below
    }
    return chosen.coerceIn(margin, maxTop)
}

@Composable
private fun OutputPickerPrimaryCard(
    browser: OutputPickerItem,
    brands: List<OutputPickerBrand>,
    dimmed: Boolean,
    onChooseBrowser: () -> Unit,
    onOpenBrand: (String, Int) -> Unit,
    scrollState: androidx.compose.foundation.ScrollState,
) {
    val colors = MaterialTheme.colorScheme
    val cardInteraction = remember { MutableInteractionSource() }
    val blockerInteraction = remember { MutableInteractionSource() }
    Surface(
        shape = RoundedCornerShape(28.dp),
        color = colors.surface,
        contentColor = colors.onSurface,
        tonalElevation = 0.dp,
        shadowElevation = 16.dp,
        border = BorderStroke(0.5.dp, colors.outlineVariant.copy(alpha = 0.7f)),
        modifier = Modifier.fillMaxWidth().clickable(
            interactionSource = cardInteraction,
            indication = null,
            onClick = {},
        ),
    ) {
        Box(Modifier.fillMaxWidth()) {
            Column(Modifier.fillMaxWidth().verticalScroll(scrollState, enabled = !dimmed)) {
                OutputPickerRow(
                    label = browser.label,
                    selected = browser.selected,
                    dimmed = dimmed,
                    enabled = !dimmed,
                    showArrow = false,
                    onClick = onChooseBrowser,
                )
                brands.forEach { brand ->
                    val top = remember { intArrayOf(0) }
                    OutputPickerRow(
                        label = brand.name,
                        selected = brand.selected,
                        dimmed = dimmed,
                        enabled = !dimmed,
                        showArrow = true,
                        onClick = { onOpenBrand(brand.name, top[0]) },
                        onBounds = { top[0] = it.top.toInt() },
                    )
                }
            }
            if (dimmed) {
                Box(
                    Modifier.matchParentSize().clickable(
                        interactionSource = blockerInteraction,
                        indication = null,
                        onClick = {},
                    ),
                )
            }
        }
    }
}

@Composable
private fun OutputPickerRow(
    label: String,
    selected: Boolean,
    dimmed: Boolean,
    enabled: Boolean,
    showArrow: Boolean,
    onClick: () -> Unit,
    onBounds: ((androidx.compose.ui.geometry.Rect) -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    val interaction = remember { MutableInteractionSource() }
    val alpha = if (dimmed) 0.45f else 1f
    val textStyle = MaterialTheme.typography.bodyLarge.copy(
        fontSize = 16.sp,
        lineHeight = 21.sp,
        fontWeight = FontWeight.Normal,
    )
    Row(
        Modifier.fillMaxWidth()
            .then(if (onBounds != null) Modifier.onGloballyPositioned { onBounds(it.boundsInWindow()) } else Modifier)
            .clickable(
                interactionSource = interaction,
                indication = null,
                enabled = enabled,
                onClick = onClick,
            )
            .heightIn(min = 46.dp)
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (selected) {
            Icon(
                Icons.Outlined.Check,
                contentDescription = NiuLoc.tr("当前选中"),
                modifier = Modifier.size(18.dp),
                tint = colors.primary.copy(alpha = alpha),
            )
            Spacer(Modifier.width(8.dp))
        }
        Text(
            label,
            modifier = Modifier.weight(1f),
            style = textStyle,
            color = colors.onSurface.copy(alpha = alpha),
        )
        if (showArrow) {
            Spacer(Modifier.width(6.dp))
            Icon(
                Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                contentDescription = NiuLoc.tr("展开"),
                modifier = Modifier.size(20.dp),
                tint = colors.onSurfaceVariant.copy(alpha = alpha),
            )
        }
    }
}

@Composable
private fun OutputPickerSubmenuCard(
    brand: OutputPickerBrand,
    onCollapse: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val cardInteraction = remember { MutableInteractionSource() }
    val headerInteraction = remember { MutableInteractionSource() }
    val itemInteractions = brand.items.map { remember { MutableInteractionSource() } }
    val submenuScroll = rememberScrollState()
    val textStyle = MaterialTheme.typography.bodyLarge.copy(fontSize = 16.sp, lineHeight = 21.sp)
    Surface(
        shape = RoundedCornerShape(26.dp),
        color = colors.surface,
        contentColor = colors.onSurface,
        tonalElevation = 0.dp,
        shadowElevation = 18.dp,
        border = BorderStroke(0.5.dp, colors.outlineVariant.copy(alpha = 0.7f)),
        modifier = Modifier.fillMaxWidth().clickable(
            interactionSource = cardInteraction,
            indication = null,
            onClick = {},
        ),
    ) {
        Column(Modifier.fillMaxWidth()) {
            Row(
                Modifier.fillMaxWidth()
                    .clickable(
                        interactionSource = headerInteraction,
                        indication = null,
                        onClick = onCollapse,
                    )
                    .heightIn(min = 46.dp)
                    .padding(horizontal = 16.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(Modifier.width(20.dp), contentAlignment = Alignment.CenterStart) {
                    if (brand.selected) {
                        Icon(
                            Icons.Outlined.Check,
                            contentDescription = NiuLoc.tr("当前选中"),
                            modifier = Modifier.size(18.dp),
                            tint = colors.primary,
                        )
                    }
                }
                Spacer(Modifier.width(8.dp))
                Text(
                    brand.name,
                    modifier = Modifier.weight(1f),
                    style = textStyle.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.onSurface,
                )
                Spacer(Modifier.width(6.dp))
                Icon(
                    Icons.Outlined.KeyboardArrowDown,
                    contentDescription = NiuLoc.tr("收起"),
                    modifier = Modifier.size(20.dp),
                    tint = colors.onSurfaceVariant,
                )
            }
            HorizontalDivider(
                modifier = Modifier.padding(horizontal = 16.dp),
                thickness = 0.5.dp,
                color = colors.outlineVariant.copy(alpha = 0.75f),
            )
            Column(
                Modifier.weight(1f, fill = false)
                    .fillMaxWidth()
                    .verticalScroll(submenuScroll)
                    .padding(vertical = 4.dp),
            ) {
                brand.items.forEachIndexed { index, item ->
                    Row(
                        Modifier.fillMaxWidth()
                            .clickable(
                                interactionSource = itemInteractions[index],
                                indication = null,
                                onClick = item.onSelect,
                            )
                            .heightIn(min = 44.dp)
                            .padding(horizontal = 16.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box(Modifier.width(20.dp), contentAlignment = Alignment.CenterStart) {
                            if (item.selected) {
                                Icon(
                                    Icons.Outlined.Check,
                                    contentDescription = NiuLoc.tr("当前选中"),
                                    modifier = Modifier.size(18.dp),
                                    tint = colors.primary,
                                )
                            }
                        }
                        Spacer(Modifier.width(8.dp))
                        Text(
                            item.label,
                            modifier = Modifier.weight(1f),
                            style = textStyle,
                            color = colors.onSurface,
                        )
                    }
                }
            }
        }
    }
}
