package com.example.carwithin

/** Local advice only. A route can be suggested without having a safe preset to apply. */
internal data class NiuProjectionRecommendation(
    val title: String,
    val guidance: String,
    val model: InstrumentModel? = null,
    val preferredMode: NiuConnectionMode? = null,
) {
    val preview: String? get() = model?.let {
        val defaults = NiuSettings.defaultFor(it)
        it.title.removeSuffix("（实验）") + "\n" +
            "${defaults.width}×${defaults.height} · ${defaults.fps} FPS · ${defaults.fixedMbps} Mbps"
    }

    companion object {
        const val WIFI_PRESET_SELECTED = "explicit_wifi_preset"

        fun bluetoothImageWarning(flags: Map<String, Boolean>, wifiPreset: Boolean): String? = when {
            flags["wifi_navigation"] == true && flags["bluetooth_pic_navigation"] == false ->
                "检测到您小牛账号关联选择的车型仪表仅兼容 Wi-Fi 导航，不兼容蓝牙图片导航，相关功能将停止运行。"
            wifiPreset -> "您已经选择了 Wi-Fi 投屏机型配置，系统不兼容蓝牙投屏，相关功能将停止运行。"
            else -> null
        }


        fun settingsFor(model: InstrumentModel, current: NiuSettings, preferredMode: NiuConnectionMode? = null): NiuSettings {
            val standard = NiuSettings.standardFor(model, current)
            val preserveDynamic = current.dynamicFps &&
                (model == InstrumentModel.NIU_OS_FIVE || model == InstrumentModel.NIU_NXT_HYPER)
            return standard.copy(
                connectionMode = preferredMode ?: NiuSettings.defaultFor(model).connectionMode,
                dashboardApRequested = niuPhoneHotspotCompatibilityModel(model) &&
                    preferredMode == NiuConnectionMode.DASHBOARD_WIFI,
                fps = if (preserveDynamic) NIU_DYNAMIC_FPS else standard.fps,
            )
        }

        fun suggest(label: String?, panel: String?, flags: Map<String, Boolean>): NiuProjectionRecommendation {
            val otherVisibleCapabilities = listOf(
                "cast_navigation",
                "wifi_navigation",
                "bluetooth_pic_navigation",
                "p2p_navigation",
                "sup_conf_network",
                "dashboard_ble",
            )
            if (flags["bluetooth_navigation"] == true &&
                otherVisibleCapabilities.none { flags[it] == true }) {
                return NiuProjectionRecommendation(
                    "不支持",
                    "当前车辆仅支持蓝牙导航提示，不支持画面投屏。",
                )
            }
            val direct = flags["p2p_navigation"] == true
            val wifi = flags["wifi_navigation"]
            if (direct && wifi == false) {
                return NiuProjectionRecommendation("手动选择", "直连和 Wi-Fi 导航配置不一致，请核对实际仪表。")
            }
            if (wifi != true && !direct) {
                return when {
                    flags["bluetooth_pic_navigation"] == true ->
                        NiuProjectionRecommendation("蓝牙图片投屏", "建议先在蓝牙投屏页做静态图片测试，实车出图仍需验证。")
                    flags["bluetooth_navigation"] == true ->
                        NiuProjectionRecommendation("手动选择", "蓝牙导航提示不能确认图片投屏能力，请核对实际仪表。")
                    else -> NiuProjectionRecommendation("手动选择", "缺少明确的投屏方式，请按实际仪表选择车型预设。")
                }
            }
            val candidate = matchModel(label)
            val capturePhoneHotspot = candidate != null && niuPhoneHotspotCaptureModel(candidate)
            val dashboard = candidate == InstrumentModel.NIU_U3_2026
            val title = if (direct && !dashboard) "Wi-Fi 直连（P2P）" else "仪表 Wi-Fi"
            val hint = if (direct && !dashboard) "在输出设置中扫描并选择仪表。" else "请先让手机加入仪表热点。"
            val defaults = candidate?.let { NiuSettings.defaultFor(it) }
            val reason = when {
                candidate == null || defaults == null -> "未匹配到车型，请保留或手动选择仪表预设。"
                wifi != true -> "Wi-Fi 导航能力待确认，请手动选择预设。"
                !dashboard && (candidate == InstrumentModel.NIU_OS_FIVE) != direct -> "直连配置与车型预设不一致，请手动选择。"
                else -> {
                    val acceptedPanels = when {
                        candidate in niuNewSessionModels -> setOf("800×336")
                        candidate == InstrumentModel.NIU_NX_HYPER -> setOf("800×480", "800×336")
                        candidate == InstrumentModel.NIU_NXT_HYPER -> setOf("800×260", "800×336")
                        niuPhoneHotspotCompatibilityModel(candidate) ->
                            // 2025 Pro panels report 800×480 while the shared output preset is 800×336.
                            setOf("800×480", "800×336")
                        else -> setOf("${defaults!!.width}×${defaults.height}")
                    }
                    if (panel != null && panel !in acceptedPanels) {
                        "云端分辨率与预设不同，请按实际仪表手动选择。"
                    } else null
                }
            }
            if (reason == null && dashboard) {
                return NiuProjectionRecommendation(title, hint, candidate, NiuConnectionMode.DASHBOARD_WIFI)
            }
            if (reason == null && capturePhoneHotspot && candidate != null) {
                val captureDefaults = defaults ?: NiuSettings.defaultFor(candidate)
                val preset = "${captureDefaults.width}×${captureDefaults.height} · ${captureDefaults.fps} FPS · " +
                    "${captureDefaults.fixedMbps} Mbps（源 ${captureDefaults.resolvedSourceFps()} FPS）"
                val presetEn = "${captureDefaults.width}×${captureDefaults.height} · ${captureDefaults.fps} FPS · " +
                    "${captureDefaults.fixedMbps} Mbps (source ${captureDefaults.resolvedSourceFps()} FPS)"
                return NiuProjectionRecommendation(NiuConnectionMode.PHONE_HOTSPOT.title,
                    NiuLoc.pick(
                        "在「蓝牙预设」选择本车仪表，在「手机 Wi-Fi」选择临时热点或系统热点，启动投屏时通过蓝牙让仪表加入手机热点。推荐预设 $preset。请勿同时启动两路投屏。",
                        "Select this dashboard in “Bluetooth Presets” and temporary or system hotspot in “Phone Wi-Fi”; projection start lets dashboard join phone hotspot via Bluetooth. Recommended preset $presetEn. Do not run two projections at once.",
                    ),
                    candidate, NiuConnectionMode.PHONE_HOTSPOT)
            }
            if (reason == null && !direct && candidate != null && niuPhoneHotspotCompatibilityModel(candidate)) {
                val hotspotDefaults = defaults ?: NiuSettings.defaultFor(candidate)
                return NiuProjectionRecommendation(NiuConnectionMode.PHONE_HOTSPOT.title,
                    "在「蓝牙预设」选择本车仪表，在「手机 Wi-Fi」选择临时热点或系统热点，启动投屏时通过蓝牙让仪表加入手机热点。推荐预设 ${hotspotDefaults.width}×${hotspotDefaults.height} · 60 FPS · 6 Mbps（源 60 FPS）。请勿同时启动两路投屏。",
                    candidate, NiuConnectionMode.PHONE_HOTSPOT)
            }
            if (reason == null && !direct && flags["sup_conf_network"] == true) {
                return NiuProjectionRecommendation(title, hint, candidate, NiuConnectionMode.DASHBOARD_WIFI)
            }
            val route = if (candidate == InstrumentModel.NIU_OS_FIVE && !direct) "手动选择" else title
            return NiuProjectionRecommendation(route, reason ?: hint, candidate.takeIf { reason == null })
        }

        // Stored selectionLabel is "nickname · model · SN …tail". A lone nickname
        // or a resolution shared by multiple models is not a model identifier.
        private fun matchModel(label: String?): InstrumentModel? {
            val parts = label?.split(" · ") ?: return null
            if (parts.size != 3 || !parts.last().startsWith("SN …")) return null
            val sku = parts[1].uppercase().replace(Regex("[\\s_-]+"), "").removePrefix("小牛")
            return when {
                sku.matches(Regex("NX(2026款?风速PRO|风速PRO2026款?)(?![A-Z0-9]).*")) -> InstrumentModel.NIU_OS_FIVE
                sku.matches(Regex("NX(?:202[46]款?)?(?:HYPER|赛道版)(?:202[46]款?)?(?:5寸)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_NX_HYPER
                sku.matches(Regex("NX(2025款?PRO|PRO2025款?)(?![A-Z0-9]).*")) -> InstrumentModel.NIU_NX_PRO_2025
                sku.matches(Regex("FX(2025款?)?(顶配版|PRO)(2025款?)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_FX_PRO_2025
                sku.matches(Regex("NXT(2024款?)?HYPER(2024款?)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_NXT_HYPER
                sku.matches(Regex("NXT(2025款?)?(ULTRA|大师版?)(2025款?)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_NXT_MASTER_2025
                sku.matches(Regex("FXT(2025款?)?ULTRA(2025款?)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_FXT_ULTRA_2025
                sku.matches(Regex("U3(2026款?)?PRO(2026款?)?(?![A-Z0-9]).*")) -> InstrumentModel.NIU_U3_2026
                else -> null
            }
        }
    }
}
