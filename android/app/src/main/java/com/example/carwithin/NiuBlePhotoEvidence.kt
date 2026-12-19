package com.example.carwithin

/** Only the image path consumes this decision. A missing declaration is not a rejection. */
internal object NiuBlePhotoPolicy {
    const val UNSUPPORTED = "当前车辆明确不支持蓝牙图片导航，未开启图片通道。"
    const val AUTH_CHANGED = "车辆授权失效或绑定已变化，未发送图片。"
    const val BUSY = "蓝牙图片通道已占用，请等待上一张图片结束。"
    const val HISTORY = "蓝牙图片 · 该仪表近 30 天有完整分片回执记录，仅供参考"
    const val CONFIRMED = "蓝牙图片 · 本次会话首次收到完整分片回执，不代表仪表已显示"
    private const val TTL = 30L * 24 * 60 * 60 * 1000

    fun blocked(credentials: NiuKqiCredentials?, binding: NiuLiveConnectionContext): String? = when {
        credentials == null || binding.generation <= 0L || binding.protocolVersion != credentials.protocolVersion ||
            !credentials.matchesPeer(binding.peer) -> AUTH_CHANGED
        credentials.projectionFeatures["bluetooth_pic_navigation"] == false -> UNSUPPORTED
        else -> null
    }

    fun key(binding: NiuLiveConnectionContext, vehicleDigest: String): String =
        "ack_" + niuBleDeviceDigest("photo.v1|" + vehicleDigest + "|" +
            niuBleDeviceDigest(binding.peer) + "|" + binding.protocolVersion)

    fun recent(saved: Long, now: Long): Boolean = saved > 0 && saved <= now && now - saved < TTL

    // Limit diagnostics to known protocol identifiers. No MAC, local name or unknown UUIDs.
    fun gatt(services: List<NiuBleService>): List<String> = niuBleProtocolServices.mapNotNull { family ->
        val service = services.firstOrNull { it.uuid.equals(family.serviceUuid, true) } ?: return@mapNotNull null
        val found = service.characteristics.filter { ch -> family.characteristicUuids.any { it.equals(ch.uuid, true) } }
        val chars = found.take(4).joinToString { short(it.uuid) + "/0x" + it.properties.toString(16) }
        "GATT v" + family.protocolVersion + " · 服务 " + short(family.serviceUuid) +
            " · 特征/属性 " + chars.ifEmpty { "未发现" }
    }

    private fun short(uuid: String) = uuid.take(8).uppercase() + "…" + uuid.takeLast(4).uppercase()
}
