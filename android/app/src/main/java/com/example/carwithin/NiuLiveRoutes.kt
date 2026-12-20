package com.example.carwithin

/**
 * Pure live route diagnostics. These functions never read a radio, mutate a registry or start
 * a projection; they only classify a verified local network snapshot with the same subnet
 * rules used by the production route builder.
 */
internal enum class NiuLiveRouteKind(val title: String) {
    PHONE_HOTSPOT(NiuConnectionMode.PHONE_HOTSPOT.title),
    CONFIGURED_NETWORK("已配置网络"),
    WIFI_DIRECT("Wi-Fi 直连"),
    BLE_IMAGE("蓝牙图片"),
}

internal enum class NiuLiveRouteState(val text: String) {
    READY("已就绪"),
    WAITING_AUTHORIZATION("等待授权"),
    WAITING_CAPABILITY("缺少能力"),
    NEEDS_ADDRESS("等待仪表地址"),
    NEEDS_NETWORK("未找到匹配网络"),
    NO_MATCH("地址不在网段"),
    AMBIGUOUS("多个网络匹配"),
    NOT_SUPPORTED("平台不支持"),
    NEEDS_SYSTEM_ROUTE("需系统 P2P 路由"),
}

internal data class NiuLiveRouteStatus(
    val kind: NiuLiveRouteKind,
    val state: NiuLiveRouteState,
    val detail: String,
)

/**
 * Verified local-network facts. Production reads this from ConnectivityManager/NetworkInterface;
 * tests and the offline check provide the same plain data without touching a device.
 */
internal data class NiuLiveNetworkSnapshot(
    val hotspotInterfaces: List<NiuSubnetInterface> = emptyList(),
    val configuredInterfaces: List<NiuSubnetInterface> = emptyList(),
    val wifiDirectSupported: Boolean = false,
    val wifiDirectRouteAvailable: Boolean = false,
)

internal const val NIU_DASHBOARD_WIFI_INDEPENDENT_TEXT =
    "仪表 Wi-Fi 与所有已有手动模式保持独立；授权会话不会改写目标、路由或投屏状态。"

internal fun niuLiveRouteStatus(
    kind: NiuLiveRouteKind,
    authorized: Boolean,
    projectionCapability: Boolean,
    imageCapability: Boolean,
    target: NiuIpv4?,
    network: NiuLiveNetworkSnapshot,
): NiuLiveRouteStatus = when (kind) {
    NiuLiveRouteKind.PHONE_HOTSPOT ->
        niuSubnetRouteStatus(kind, authorized, projectionCapability, target, network.hotspotInterfaces)
    NiuLiveRouteKind.CONFIGURED_NETWORK ->
        niuSubnetRouteStatus(kind, authorized, projectionCapability, target, network.configuredInterfaces)
    NiuLiveRouteKind.WIFI_DIRECT -> when {
        !network.wifiDirectSupported -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.NOT_SUPPORTED,
            "系统未声明 Wi-Fi Direct 支持；授权不会创建 P2P 组或自动配对。",
        )
        !network.wifiDirectRouteAvailable -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.NEEDS_SYSTEM_ROUTE,
            "需在投屏页建立系统 P2P 路由；授权状态既不创建也不替代该路由。",
        )
        else -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.READY,
            "沿用现有系统 P2P 路由；与车辆授权和自动配对无关。",
        )
    }
    NiuLiveRouteKind.BLE_IMAGE -> when {
        !authorized -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.WAITING_AUTHORIZATION,
            "尚无已授权车辆会话；不会自动发送图片。",
        )
        !imageCapability -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.WAITING_CAPABILITY,
            "已授权会话未提供蓝牙图片能力；不会使用离线回环冒充真实发送。",
        )
        else -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.READY,
            "图片传输能力已绑定；仍需在图片测试页手动发送，本页不自动发送。",
        )
    }
}

private fun niuSubnetRouteStatus(
    kind: NiuLiveRouteKind,
    authorized: Boolean,
    projectionCapability: Boolean,
    target: NiuIpv4?,
    interfaces: List<NiuSubnetInterface>,
): NiuLiveRouteStatus {
    if (!authorized) {
        return NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.WAITING_AUTHORIZATION,
            "尚无已授权车辆会话；不会读取地址或切换网络。",
        )
    }
    if (!projectionCapability) {
        return NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.WAITING_CAPABILITY,
            "已授权会话未提供投影读取能力；手动 IPv4 仍保持独立。",
        )
    }
    if (target == null) {
        return NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.NEEDS_ADDRESS,
            "等待现有投影会话返回地址，或由用户显式填写 IPv4；不会猜测网关。",
        )
    }
    if (interfaces.isEmpty()) {
        return NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.NEEDS_NETWORK,
            "本机没有可用于校验的对应网络接口。",
        )
    }
    return when (val choice = niuChooseSubnetInterface(interfaces, target)) {
        is NiuSubnetChoice.Selected -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.READY,
            "地址 $target 已通过本机接口 ${choice.candidate.name}/${choice.candidate.prefixLength} 校验。",
        )
        NiuSubnetChoice.NoMatch -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.NO_MATCH,
            "地址 $target 与本机对应网络不在同一网段；不会回退到其他网络。",
        )
        NiuSubnetChoice.Ambiguous -> NiuLiveRouteStatus(
            kind,
            NiuLiveRouteState.AMBIGUOUS,
            "多个本机接口都匹配地址 $target，无法确定路由。",
        )
    }
}

internal data class NiuOfflineRouteReport(
    val title: String,
    val routes: List<NiuLiveRouteStatus>,
)

/**
 * Deterministic offline check over the same pure classifier as the live screen. It never
 * touches NiuAuthorizedIntegration or any production registry.
 */
internal object NiuOfflineRouteSimulation {
    private val target = requireNotNull(NiuIpv4.parse("192.168.43.2"))
    private val local = requireNotNull(NiuIpv4.parse("192.168.43.1"))
    private val network = NiuLiveNetworkSnapshot(
        hotspotInterfaces = listOf(NiuSubnetInterface("ap0", local, 24)),
        configuredInterfaces = listOf(NiuSubnetInterface("wlan0", local, 24)),
        wifiDirectSupported = true,
        wifiDirectRouteAvailable = true,
    )

    fun run(): List<NiuOfflineRouteReport> = listOf(
        report("完整能力", authorized = true, projection = true, image = true),
        report("仅蓝牙图片", authorized = true, projection = false, image = true),
        report("未授权（离线检查）", authorized = false, projection = false, image = false),
    )

    private fun report(
        title: String,
        authorized: Boolean,
        projection: Boolean,
        image: Boolean,
    ): NiuOfflineRouteReport = NiuOfflineRouteReport(
        title = title,
        routes = NiuLiveRouteKind.entries.map { kind ->
            niuLiveRouteStatus(
                kind = kind,
                authorized = authorized,
                projectionCapability = projection,
                imageCapability = image,
                target = target,
                network = network,
            )
        },
    )
}
