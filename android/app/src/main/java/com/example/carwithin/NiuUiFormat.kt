package com.example.carwithin

/** UI-only display helpers for NiuSettings. Logic/model summaries stay Chinese. */

internal fun niuUiWifiPresetLabel(settings: NiuSettings, ssid: String?): String {
    val name = ssid?.trim().orEmpty()
    return when {
        settings.dashboardCompatibility ->
            NiuLoc.tr("兼容 Wi-Fi") + if (name.isEmpty()) "" else " · $name"
        settings.connectionMode == NiuConnectionMode.DASHBOARD_WIFI ->
            name.ifEmpty { NiuLoc.tr("仪表 Wi-Fi · 仅使用当前网络") }
        settings.connectionMode == NiuConnectionMode.PHONE_HOTSPOT ->
            name.ifEmpty { NiuLoc.tr("手机 Wi-Fi · 未设置") }
        settings.connectionMode == NiuConnectionMode.CONFIGURED_NETWORK ->
            name.ifEmpty { NiuLoc.tr("已配置网络") }
        settings.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P ->
            NiuLoc.tr("Wi-Fi 直连（P2P）")
        else -> name
    }
}

internal fun niuUiShortSummary(niu: NiuSettings, model: InstrumentModel): String {
    val bitrate = if (niu.autoBitrate) NiuLoc.template("自动 {1} kbps", niu.effectiveBitrate / 1000)
    else "${niu.fixedMbps} Mbps"
    return "${NiuLoc.tr(niu.connectionTitle)} · ${NiuLoc.tr(niu.presetTitle(model))} · " +
        "${niu.width}×${niu.height} · ${NiuLoc.tr(niu.packetFormatLabel)} · H.264 ${NiuLoc.tr(niu.fpsLabel)} · $bitrate"
}

internal fun niuUiBleProfileNote(profile: NiuBleImageProfile): String = when (profile) {
    NiuBleImageProfile.LEGACY ->
        NiuLoc.tr("保留已有 345×255、JPEG 50/70、2048 字节最小长度和原有载荷公式。")
    NiuBleImageProfile.ADAPTIVE_NAVIGATION ->
        NiuLoc.tr("默认 345×255；CarLife 优先按仪表比例生成，比例不同时可拉伸铺满或等比显示并模糊填边，普通导入的导航图片仍居中裁剪填满；单图上限 9 KiB，首帧/单次从质量 40 起、后续 60 起，按质量二分收缩。") +
            NiuLoc.tr("任务 MTU 减 16（v1/v2）或减 20（v2.1），不强制 2048 字节。")
}

internal fun niuUiDetailSummary(niu: NiuSettings, model: InstrumentModel, sourceFps: Int): String {
    val transport = when (niu.effectivePacketFormat) {
        NiuPacketFormat.TIMESTAMP -> NiuLoc.tr("时间戳 TCP")
        NiuPacketFormat.TIMESTAMP_COUNTDOWN -> NiuLoc.tr("时间戳＋倒计数 TCP")
        NiuPacketFormat.COUNTDOWN -> "TCP"
    }
    val checksum = when (niu.effectivePacketFormat) {
        NiuPacketFormat.TIMESTAMP -> NiuLoc.tr("无校验字段")
        NiuPacketFormat.TIMESTAMP_COUNTDOWN -> NiuLoc.tr("CRC16（固定）")
        NiuPacketFormat.COUNTDOWN -> if (niu.effectiveChecksum) "CRC16" else "00 00"
    }
    val startup = when {
        niu.p2pTransmitActive -> " · " + NiuLoc.template("启动策略 {1}", NiuLoc.tr(niu.nxStartupStrategy.title))
        niu.dashboardCompatibility -> " · " + NiuLoc.tr("兼容 Wi-Fi")
        niu.dashboardHotspotCompatActive -> " · " + NiuLoc.tr("仪表直连")
        else -> ""
    }
    return "${niuUiShortSummary(niu, model)} · ${NiuLoc.tr("源 ")}${sourceFps} FPS · " +
        "$transport 11119 · $checksum$startup · ${NiuLoc.tr("4096 字节分片")}"
}
