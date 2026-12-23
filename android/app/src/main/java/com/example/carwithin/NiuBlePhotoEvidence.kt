package com.example.carwithin

/** Only the image path consumes this decision. A missing declaration is not a rejection. */
internal object NiuBlePhotoPolicy {
    const val UNSUPPORTED = "当前车辆明确不支持蓝牙图片导航，未开启图片通道。"
    const val AUTH_CHANGED = "车辆授权失效或绑定已变化，未发送图片。"
    const val BUSY = "蓝牙图片通道已占用，请等待上一张图片结束。"
    const val HISTORY = "蓝牙图片 · 该仪表近 30 天有完整分片回执记录，仅供参考"
    const val CONFIRMED = "蓝牙图片 · 本次会话首次收到完整分片回执，不代表仪表已显示"
    const val DIAGNOSTIC_CREDENTIALS_UNAVAILABLE = "图片通道未开启：本机车辆凭据缺失或无法读取。"
    const val DIAGNOSTIC_CREDENTIALS_CHANGED = "图片通道未开启：本机车辆凭据已更新，请重新授权。"
    const val DIAGNOSTIC_SESSION_CHANGED = "图片通道未开启：连接代次无效或授权会话已变化。"
    const val DIAGNOSTIC_PEER_MISMATCH = "图片通道未开启：已保存车辆凭据与当前蓝牙设备不匹配。"
    const val DIAGNOSTIC_CHANNEL_NOT_READY = "图片通道未就绪，无法确认具体原因。"
    const val DIAGNOSTIC_SESSION_KEY_INVALID = "图片通道未开启：协议 21 票据连接协议 20 仪表时缺少有效的会话密钥。"
    private const val TTL = 30L * 24 * 60 * 60 * 1000

    private enum class Block {
        CREDENTIALS_UNAVAILABLE,
        CREDENTIALS_CHANGED,
        SESSION_CHANGED,
        PROTOCOL_MISMATCH,
        PEER_MISMATCH,
        UNSUPPORTED,
        SESSION_KEY_INVALID,
    }

    /**
     * Single image gate used by capability discovery and every pre-write recheck.
     * Explicit support allows both v20<->v21 directions; ticket v21 on live v20 also
     * requires the already-authorized 16-byte legacy session key.
     */
    fun blocked(
        credentials: NiuKqiCredentials?,
        binding: NiuLiveConnectionContext,
        sessionKey: String? = null,
        credentialsChanged: Boolean = false,
    ): String? = when (classify(credentials, binding, credentialsChanged, sessionKey)) {
        null -> null
        Block.UNSUPPORTED -> UNSUPPORTED
        else -> AUTH_CHANGED
    }

    /** Fixed, safe diagnostics for the same gates as [blocked]; never includes identifiers or secrets. */
    fun diagnostic(
        credentials: NiuKqiCredentials?,
        binding: NiuLiveConnectionContext,
        credentialsChanged: Boolean = false,
        sessionKey: String? = null,
    ): String? = when (classify(credentials, binding, credentialsChanged, sessionKey)) {
        null -> null
        Block.CREDENTIALS_UNAVAILABLE -> DIAGNOSTIC_CREDENTIALS_UNAVAILABLE
        Block.CREDENTIALS_CHANGED -> DIAGNOSTIC_CREDENTIALS_CHANGED
        Block.SESSION_CHANGED -> DIAGNOSTIC_SESSION_CHANGED
        Block.PEER_MISMATCH -> DIAGNOSTIC_PEER_MISMATCH
        Block.PROTOCOL_MISMATCH ->
            "图片通道未开启：已保存协议 ${safeProtocol(credentials?.protocolVersion)} 与当前 GATT " +
                "${safeProtocol(binding.protocolVersion)} 不一致。"
        Block.UNSUPPORTED -> UNSUPPORTED
        Block.SESSION_KEY_INVALID -> DIAGNOSTIC_SESSION_KEY_INVALID
    }

    /**
     * Evidence-only history gate: device, generation, protocol capability and explicit
     * same/two-way compatibility. It is never a transport authorization and intentionally
     * does not take or return the session key; reverse evidence is only recorded after the
     * strictly key-checked authorized channel has confirmed a real transfer.
     */
    fun evidenceAllowed(
        credentials: NiuKqiCredentials?,
        binding: NiuLiveConnectionContext,
    ): Boolean = classify(credentials, binding, requireReverseKey = false) == null

    private fun classify(
        credentials: NiuKqiCredentials?,
        binding: NiuLiveConnectionContext,
        credentialsChanged: Boolean = false,
        sessionKey: String? = null,
        requireReverseKey: Boolean = true,
    ): Block? {
        if (credentials == null) return Block.CREDENTIALS_UNAVAILABLE
        if (credentialsChanged) return Block.CREDENTIALS_CHANGED
        if (binding.generation <= 0L) return Block.SESSION_CHANGED
        val supported = credentials.projectionFeatures["bluetooth_pic_navigation"]
        val same = credentials.protocolVersion == binding.protocolVersion
        val forward = credentials.protocolVersion == 20 && binding.protocolVersion == 21 &&
            supported == true
        val reverse = credentials.protocolVersion == 21 && binding.protocolVersion == 20 &&
            supported == true
        if (same || forward || reverse) {
            if (!credentials.matchesPeer(binding.peer)) return Block.PEER_MISMATCH
            if (supported == false) return Block.UNSUPPORTED
            if (requireReverseKey && reverse && !validLegacy20SessionKey(sessionKey)) {
                return Block.SESSION_KEY_INVALID
            }
            return null
        }
        return if (supported == false) Block.UNSUPPORTED else Block.PROTOCOL_MISMATCH
    }

    /** Same check as NiuWindPhotoChannel's legacy v20 readiness; never logs the key. */
    fun validLegacy20SessionKey(sessionKey: String?): Boolean =
        sessionKey != null && runCatching {
            NiuKqiCrypto.keyBytes(sessionKey).size == 16
        }.getOrDefault(false)

    private fun safeProtocol(version: Int?): String =
        if (version != null && version in setOf(10, 20, 21)) "v$version" else "无效版本"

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
