package com.example.carwithin

import org.json.JSONObject
import java.io.BufferedReader
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.security.MessageDigest
import kotlin.math.roundToInt

/**
 * Read-only NIU cloud calls needed to obtain a vehicle's BLE credentials.
 *
 * Ported from the MIT-licensed `BaesTheorem/niu-kqi` project (`niu_cloud.py`).
 * Login sends `md5(password)` and then reads `v5/ble/bleinfo?sn=` (bound
 * vehicles) or `v5/device/bluetooth_secret?mac=` (kick scooters). Every reply
 * is `{status, desc, data}`; `status != 0` is an error.
 *
 * Design rules kept from the reference implementation:
 *  - only the account owner's own vehicle is queried;
 *  - the plaintext password is never stored; the caller keeps it in memory only;
 *  - credential material never appears in logs, exceptions or UI strings.
 */
internal enum class NiuKqiRegion(val accountHost: String, val apiHost: String) {
    OVERSEAS("https://account-fk.niu.com/", "https://app-api-fk.niu.com/"),
    DOMESTIC("https://account.niu.com/", "https://app-api.niu.com/"),
}

internal data class NiuKqiCloudSession(
    val token: String,
    val region: NiuKqiRegion,
    val appId: String,
    val expiresAt: Long = Long.MAX_VALUE,
) {
    override fun toString() = "NiuKqiCloudSession(region=$region)"
}

/** 账号绑定的一辆车，用于登录后的车辆选择。 */
internal data class NiuKqiBoundVehicle(
    val sn: String,
    val name: String,
    val model: String,
    val artwork: NiuWidgetArt = NiuWidgetArt(),
) {
    val displayName: String get() = if (model.isBlank() || name == model) name else "$name · $model"
    val selectionLabel: String get() = "$displayName · SN …" + if (sn.length > 4) sn.takeLast(4) else "****"
}

// Keep the full serial in memory only. Names and masked serials can collide.
internal fun niuSwitchableVehicles(vehicles: List<NiuKqiBoundVehicle>, currentSn: String): List<NiuKqiBoundVehicle> {
    val unique = vehicles.filter { it.sn.isNotBlank() }.distinctBy { it.sn }
    return if (unique.size > 1 && unique.any { it.sn == currentSn }) unique else emptyList()
}

// Only the saved-vehicle card expands the existing compact selection label.
internal fun niuSavedVehicleSummary(label: String): String {
    val marker = " · SN …"
    val index = label.lastIndexOf(marker)
    if (index < 0) return label
    return label.replaceFirst(" · ", "\n")
}

/** Verified cloud battery/range snapshot. Fields are independent; zero and partial data are preserved. */
internal data class NiuKqiBatteryInfo(
    val soc: Int? = null,
    val rangeKm: Int? = null,
)

internal data class NiuKqiWheelReading(
    val value: Double,
    val updatedAtMs: Long,
)

internal data class NiuKqiWheelInfo(
    val frontPressureBar: NiuKqiWheelReading? = null,
    val backPressureBar: NiuKqiWheelReading? = null,
    val frontTemperatureC: NiuKqiWheelReading? = null,
    val backTemperatureC: NiuKqiWheelReading? = null,
) {
    val isEmpty: Boolean
        get() = frontPressureBar == null && backPressureBar == null &&
            frontTemperatureC == null && backTemperatureC == null
}

internal object NiuKqiCloud {
    private const val USER_AGENT =
        "manager/5.12.2 (android; Pixel 8 14);lang=zh-CN;clientIdentifier=Overseas;timezone=Asia/Shanghai"
    private const val TIMEOUT_MILLIS = 15_000
    private val APP_IDS = listOf("niu_8xt1afu6", "niu_ktdrr960")

    /** Login sends `md5(password)`; callers must clear the plaintext afterwards. */
    fun passwordHash(password: String): String =
        MessageDigest.getInstance("MD5")
            .digest(password.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it.toInt() and 0xFF) }

    fun login(
        account: String,
        password: String,
        region: NiuKqiRegion,
        appId: String? = null,
    ): Result<NiuKqiCloudSession> {
        if (account.isBlank() || password.isEmpty()) {
            return Result.failure(NiuKqiCloudError("账号或密码为空"))
        }
        val hash = passwordHash(password)
        var lastError: NiuKqiCloudError? = null
        for (candidate in (appId?.let { listOf(it) } ?: APP_IDS)) {
            try {
                val form = linkedMapOf(
                    "account" to account,
                    "password" to hash,
                    "grant_type" to "password",
                    "scope" to "base",
                    "app_id" to candidate,
                )
                val data = request(
                    method = "POST",
                    url = region.accountHost + "v3/api/oauth2/token",
                    form = form,
                )
                val token = data.optJSONObject("token")?.optString("access_token").orEmpty()
                if (token.isNotBlank()) {
                    val info = data.getJSONObject("token")
                    val ttl = sequenceOf("expires_in", "expiresIn", "expire_in")
                        .map { info.optLong(it, -1) }.firstOrNull { it > 0 } ?: 86400L
                    val expiresAt = System.currentTimeMillis() + ttl.coerceAtMost(31_536_000L) * 1000L
                    return Result.success(NiuKqiCloudSession(token, region, candidate, expiresAt))
                }
                lastError = NiuKqiCloudError("登录响应缺少 token")
            } catch (error: NiuKqiCloudError) {
                lastError = error
            } catch (error: RuntimeException) {
                lastError = NiuKqiCloudError(error.message ?: "登录失败")
            }
        }
        return Result.failure(lastError ?: NiuKqiCloudError("登录失败"))
    }

    private val featureTypes = mapOf("16" to "cast_navigation", "17" to "wifi_navigation",
        "18" to "bluetooth_pic_navigation", "52" to "sup_conf_network", "54" to "p2p_navigation")
    val projectionLabels = linkedMapOf(
        "cast_navigation" to "导航投屏",
        "wifi_navigation" to "Wi-Fi 导航",
        "bluetooth_pic_navigation" to "蓝牙图片导航",
        "bluetooth_navigation" to "蓝牙导航提示",
        "p2p_navigation" to "Wi-Fi 直连",
        "sup_conf_network" to "车辆网络配置",
        // Official vehicle-level declaration only; it never identifies a nearby BLE device.
        "dashboard_ble" to "仪表蓝牙",
    )

    internal fun projectionFeatures(data: JSONObject): Map<String, Boolean> {
        val flags = mutableMapOf<String, Boolean>()
        val conflicts = mutableSetOf<String>()
        fun ingest(row: JSONObject, id: String? = null) {
            val names = listOfNotNull(
                firstString(row, "featureName", "feature_name")?.takeIf { it in projectionLabels },
                featureTypes[row.optString("featureType")], featureTypes[row.optString("feature_type")],
                id?.let { featureTypes[it] }
            ).distinct()
            if (names.size != 1) { conflicts.addAll(names); return }
            val supported = when ((row.opt("isSupport") ?: row.opt("is_support"))?.toString()?.lowercase()) {
                "true", "1" -> true
                "false", "0" -> false
                else -> return
            }
            val key = names.single()
            if (flags.put(key, supported)?.let { it != supported } == true) conflicts += key
        }
        data.optJSONArray("features")?.let { rows ->
            for (i in 0 until rows.length()) rows.optJSONObject(i)?.let { ingest(it) }
        }
        data.optJSONObject("featureDic")?.let { dict ->
            for (id in featureTypes.keys) dict.optJSONObject(id)?.let { ingest(it, id) }
            // Unknown numeric ids are unknown only for the named declaration we explicitly accept.
            val unknownKeys = dict.keys().asSequence().filter { it !in featureTypes }
            for (id in unknownKeys) {
                val row = dict.optJSONObject(id) ?: continue
                if (firstString(row, "featureName", "feature_name") == "dashboard_ble") ingest(row)
            }
        }
        busFeatures(data).forEach { (name, value) -> flags[name] = value }
        return flags - conflicts
    }

    // Bus type selects a field table. It is not a BLE version when the latter is explicit.
    internal const val CAN_BUS = "can_bus"
    internal fun busFeatures(data: JSONObject): Map<String, Boolean> =
        when (data.optInt("bus_protocol_type", -1)) {
            1 -> mapOf(CAN_BUS to true)
            0, 2 -> mapOf(CAN_BUS to false)
            else -> emptyMap()
        }

    internal fun bleVersion(data: JSONObject): Int {
        val explicit = data.optInt("protocolVersion", 0)
        if (explicit in setOf(10, 20, 21)) return explicit
        return when (val raw = data.optInt("bus_protocol_type", explicit)) {
            10, 20, 21 -> raw
            1 -> 10
            else -> 20
        }
    }

    fun screenSize(raw: String?): String? {
        val size = raw?.trim()?.lowercase()?.replace('×', 'x') ?: return null
        if (!size.matches(Regex("[1-9][0-9]{1,3}x[1-9][0-9]{1,3}"))) return null
        return size.replace('x', '×')
    }

    /** Only persist recognized capabilities and the panel size, never the complete reply. */
    fun withFeatures(session: NiuKqiCloudSession, vehicle: NiuKqiBoundVehicle,
                     credentials: NiuKqiCredentials): NiuKqiCredentials {
        if (!vehicle.sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))) return credentials
        return try {
            val data = request("GET", session.region.apiHost + "v5/scooter/detail/" + encode(vehicle.sn),
                token = session.token, timeout = 4500)
            credentials.copy(projectionFeatures = credentials.projectionFeatures.filterKeys { it == CAN_BUS } + projectionFeatures(data),
                panelSize = screenSize(firstString(data, "screen_resolution", "screenResolution")))
        } catch (_: Exception) { credentials }
    }

    fun fetchBySerial(session: NiuKqiCloudSession, sn: String): Result<NiuKqiCredentials> {
        if (sn.isBlank()) return Result.failure(NiuKqiCloudError("车辆 SN 为空"))
        return try {
            val data = request(
                method = "GET",
                url = session.region.apiHost + "v5/ble/bleinfo?sn=" + encode(sn),
                token = session.token,
            )
            parseCredentials(data, fallbackMac = null)
        } catch (error: NiuKqiCloudError) {
            Result.failure(error)
        } catch (error: RuntimeException) {
            Result.failure(NiuKqiCloudError(error.message ?: "读取车辆凭据失败"))
        }
    }

    fun fetchByMac(session: NiuKqiCloudSession, mac: String): Result<NiuKqiCredentials> {
        if (mac.isBlank()) return Result.failure(NiuKqiCloudError("车辆 MAC 为空"))
        return try {
            val data = request(
                method = "GET",
                url = session.region.apiHost + "v5/device/bluetooth_secret?mac=" + encode(mac),
                token = session.token,
            )
            parseCredentials(data, fallbackMac = mac)
        } catch (error: NiuKqiCloudError) {
            Result.failure(error)
        } catch (error: RuntimeException) {
            Result.failure(NiuKqiCloudError(error.message ?: "读取车辆凭据失败"))
        }
    }

    /** 获取当前账号绑定的所有车辆。 */
    // Only the read-only list request may be repeated. Never retry sign-in or
    // vehicle selection, and never expose cloud descriptions or token-bearing URLs.
    internal suspend fun readVehicleList(read: () -> List<NiuKqiBoundVehicle>): List<NiuKqiBoundVehicle> {
        try {
            return read()
        } catch (error: java.io.IOException) {
            if (error !is java.net.SocketTimeoutException && error !is java.net.SocketException &&
                error !is java.net.UnknownHostException) throw error
            kotlinx.coroutines.delay(650)
            return read()
        }
    }

    internal fun listFailureMessage(error: Throwable): String = when (error) {
        is java.net.SocketTimeoutException -> "账户已登录，读取车辆列表超时。请检查网络后重试。"
        is java.io.IOException -> "账户已登录，无法连接小牛云。请检查手机能否上网。"
        is NiuKqiCloudError -> when (error.message) {
            "车辆列表格式无效", "车辆条目格式无效", "车辆条目缺少 SN" ->
                "账户已登录，车辆列表格式异常。请导出日志反馈。"
            else -> vehicleListRetryMessage
        }
        else -> vehicleListRetryMessage
    }

    private const val vehicleListRetryMessage =
        "账户已登录，但未能读取车辆列表。请在小牛 APP 中重新登录账号然后回到 Carwithin 重新登录账号尝试，或检查网络后重试。"

    fun fetchBoundVehicles(session: NiuKqiCloudSession): Result<List<NiuKqiBoundVehicle>> {
        return try {
            val response = request(
                method = "GET",
                url = session.region.apiHost + "v5/scooter/list",
                token = session.token,
                keepEnvelope = true,
            )
            Result.success(parseBoundVehicles(response))
        } catch (error: NiuKqiCloudError) {
            Result.failure(error)
        } catch (error: RuntimeException) {
            Result.failure(NiuKqiCloudError(error.message ?: "读取车辆列表失败"))
        }
    }

    /**
     * Read-only battery/range snapshot for the already selected bound vehicle in the
     * session's own region. Uses the existing v3 endpoint; never writes to the vehicle
     * and never leaks raw URLs or server errors to callers.
     */
    fun fetchBatteryInfo(session: NiuKqiCloudSession, sn: String): Result<NiuKqiBatteryInfo> {
        if (session.token.isBlank() || !sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))) {
            return Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
        }
        return try {
            val url = batteryInfoUrl(session, sn)
                ?: return Result.failure(NiuKqiCloudError("车辆云端地址无效"))
            val response = request(method = "GET", url = url, token = session.token, keepEnvelope = true)
            val parsed = parseBatteryInfoEnvelope(response)
                ?: return Result.failure(NiuKqiCloudError("车辆云端数据格式无效"))
            Result.success(parsed)
        } catch (_: Exception) {
            Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
        }
    }

    /**
     * Read-only wheel pressure/temperature snapshot for the already selected bound vehicle.
     * Uses the existing v5 index_info endpoint once for all wheel metrics, in the session's region.
     */
    fun fetchWheelInfo(session: NiuKqiCloudSession, sn: String): Result<NiuKqiWheelInfo> {
        if (session.token.isBlank() || session.expiresAt <= System.currentTimeMillis() ||
            !sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))
        ) {
            return Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
        }
        return try {
            val url = wheelInfoUrl(session, sn)
                ?: return Result.failure(NiuKqiCloudError("车辆云端地址无效"))
            val response = request(
                method = "GET",
                url = url,
                token = session.token,
                keepEnvelope = true,
                timeout = 4_500,
            )
            val parsed = parseWheelInfoEnvelope(response, sn, System.currentTimeMillis())
                ?: return Result.failure(NiuKqiCloudError("车辆云端数据格式无效"))
            Result.success(parsed)
        } catch (_: Exception) {
            Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
        }
    }

    internal fun wheelInfoUrl(session: NiuKqiCloudSession, sn: String): String? {
        if (!sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))) return null
        return try {
            restrictedHttpsUrl(session, "v5/scooter/motor_data/index_info?sn=" + encode(sn),
                allowedPath = "/v5/scooter/motor_data/index_info")
        } catch (_: Exception) {
            null
        }
    }

    /** Same-region read-only URL for battery_info; SN is validated and encoded, token stays in header. */
    internal fun batteryInfoUrl(session: NiuKqiCloudSession, sn: String): String? {
        if (!sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))) return null
        return try {
            restrictedHttpsUrl(session, "v3/motor_data/battery_info?sn=" + encode(sn))
        } catch (_: Exception) {
            null
        }
    }

    private fun restrictedHttpsUrl(
        session: NiuKqiCloudSession,
        pathAndQuery: String,
        allowedPath: String = "/v3/motor_data/battery_info",
    ): String {
        val base = session.region.apiHost
        val root = URL(base)
        val endpoint = URL(base + pathAndQuery)
        val valid = endpoint.protocol == "https" && root.protocol == "https" &&
            endpoint.host.equals(root.host, ignoreCase = true) &&
            (endpoint.port == -1 || endpoint.port == 443) &&
            endpoint.userInfo == null &&
            endpoint.path == allowedPath
        if (!valid) throw NiuKqiCloudError("车辆云端地址无效")
        return endpoint.toString()
    }

    internal const val WHEEL_FRESH_MAX_AGE_MS = 60_000L
    internal const val WHEEL_FRESH_FUTURE_TOLERANCE_MS = 5_000L
    private const val MIN_WHEEL_MILLISECONDS = 100_000_000_000L

    internal fun isFreshWheelTimestamp(timestampMs: Long, nowMs: Long): Boolean {
        if (timestampMs < MIN_WHEEL_MILLISECONDS || nowMs <= 0L) return false
        val age = nowMs - timestampMs
        return age >= -WHEEL_FRESH_FUTURE_TOLERANCE_MS && age <= WHEEL_FRESH_MAX_AGE_MS
    }

    private fun freshWheelTimestamp(value: Any?, nowMs: Long): Long? {
        val timestamp = strictWheelTimestamp(value) ?: return null
        return timestamp.takeIf { isFreshWheelTimestamp(it, nowMs) }
    }

    private fun strictWheelTimestamp(value: Any?): Long? {
        val integer: Long = when (value) {
            null, is Boolean -> return null
            is Number -> {
                val number = value.toDouble()
                if (!number.isFinite() || number != kotlin.math.floor(number)) return null
                if (number < Long.MIN_VALUE.toDouble() || number > Long.MAX_VALUE.toDouble()) return null
                number.toLong()
            }
            is String -> {
                val trimmed = value.trim()
                if (trimmed.isEmpty() || !trimmed.all { it in '0'..'9' }) return null
                trimmed.toLongOrNull() ?: return null
            }
            else -> return null
        }
        if (integer <= 0L) return null
        if (integer >= MIN_WHEEL_MILLISECONDS) return integer
        if (integer > Long.MAX_VALUE / 1_000L) return null
        return integer * 1_000L
    }

    private fun strictWheelBit(value: Any?): Int? = when (value) {
        null, is Boolean -> null
        is Number -> {
            val number = value.toDouble()
            if (!number.isFinite() || number != kotlin.math.floor(number)) null
            else if (number == 0.0) 0 else if (number == 1.0) 1 else null
        }
        is String -> when (value.trim()) {
            "0" -> 0
            "1" -> 1
            else -> null
        }
        else -> null
    }

    /** Pure parser for `v5/scooter/motor_data/index_info` wheel fields. Zero temperature is valid. */
    internal fun parseWheelInfoEnvelope(response: JSONObject, sn: String, nowMs: Long): NiuKqiWheelInfo? {
        if (sn.isEmpty() || !response.has("status")) return null
        val status = strictNumber(response.opt("status")) ?: return null
        if (status != 0.0) return null
        val data = response.optJSONObject("data") ?: return null
        if (data.has("sn")) {
            val value = data.opt("sn") as? String ?: return null
            if (value != sn) return null
        }
        if (data.has("ss_online_sta") && strictWheelBit(data.opt("ss_online_sta")) != 1) return null
        if (nowMs <= 0L) return null
        val frontTimestamp = freshWheelTimestamp(data.opt("front_wheel_update_timestamp"), nowMs)
        val backTimestamp = freshWheelTimestamp(data.opt("back_wheel_update_timestamp"), nowMs)
        fun reading(key: String, timestamp: Long?, pressure: Boolean): NiuKqiWheelReading? {
            if (timestamp == null || !data.has(key)) return null
            val value = strictNumber(data.opt(key)) ?: return null
            if (pressure) {
                if (value <= 0.0 || value > 20.0) return null
            } else {
                if (value < -100.0 || value > 200.0) return null
            }
            return NiuKqiWheelReading(value, timestamp)
        }
        val info = NiuKqiWheelInfo(
            frontPressureBar = reading("front_wheel_pressure", frontTimestamp, true),
            backPressureBar = reading("back_wheel_pressure", backTimestamp, true),
            frontTemperatureC = reading("front_wheel_temperature", frontTimestamp, false),
            backTemperatureC = reading("back_wheel_temperature", backTimestamp, false),
        )
        return info.takeUnless { it.isEmpty }
    }

    private fun strictNumber(value: Any?): Double? = when (value) {
        is Number -> value.toDouble()
        is String -> value.trim().takeIf { it.isNotEmpty() }?.toDoubleOrNull()
        else -> null
    }?.takeIf { it.isFinite() }

    private fun strictBoundedDecimal(value: Any?, max: Double): Double? {
        val number = strictNumber(value) ?: return null
        if (number < 0.0 || number > max) return null
        return number
    }

    private fun roundHalfUp(value: Double): Int = value.roundToInt()

    private fun compartmentConnected(value: Any?): Boolean = when (value) {
        true -> true
        is Number -> value.toDouble().let { it.isFinite() && it == 1.0 }
        is String -> value.trim().lowercase().let { it == "true" || it == "1" }
        else -> false
    }

    /**
     * Pure parser for already-unwrapped battery_info `data`. SOC and estimated mileage are
     * independent: either one valid field is a partial success, both invalid/missing reject.
     * Centre battery is never a fallback; non-finite/out-of-bounds values are rejected per field.
     */
    internal fun parseBatteryInfoData(data: JSONObject): NiuKqiBatteryInfo? {
        val levels = ArrayList<Double>()
        data.optJSONObject("batteries")?.let { batteries ->
            for (key in listOf("compartmentA", "compartmentB")) {
                val compartment = batteries.optJSONObject(key) ?: continue
                if (!compartmentConnected(compartment.opt("isConnected"))) continue
                val charging = strictBoundedDecimal(compartment.opt("batteryCharging"), 100.0) ?: continue
                levels.add(charging)
            }
        }
        // Conservative minimum across connected, valid compartments; centreCtrlBattery is never used.
        val soc = levels.minOrNull()?.let { roundHalfUp(it) }
        val range = if (data.has("estimatedMileage")) {
            strictBoundedDecimal(data.opt("estimatedMileage"), 9_999.0)?.let { roundHalfUp(it) }
        } else null
        if (soc == null && range == null) return null
        return NiuKqiBatteryInfo(soc = soc, rangeKm = range)
    }

    /** Strict envelope helper: status must be present and numerically zero. */
    internal fun parseBatteryInfoEnvelope(response: JSONObject): NiuKqiBatteryInfo? {
        if (!response.has("status")) return null
        val status = strictNumber(response.opt("status")) ?: return null
        if (status != 0.0) return null
        val data = response.optJSONObject("data") ?: return null
        return parseBatteryInfoData(data)
    }

    internal fun parseBoundVehicles(response: JSONObject): List<NiuKqiBoundVehicle> {
        val items = vehicleArray(response) ?: throw NiuKqiCloudError("车辆列表格式无效")
        return (0 until items.length()).map { index ->
            val item = items.optJSONObject(index) ?: throw NiuKqiCloudError("车辆条目格式无效")
            val sn = firstString(item, "sn_id", "sn") ?: throw NiuKqiCloudError("车辆条目缺少 SN")
            val name = firstString(item, "scooter_name", "vehicleName", "nickName", "name", "vehicleNickName") ?: "车辆"
            val model = firstString(item, "sku_name", "skuName", "model", "vehicleModel", "vehicleType", "seriesName", "product_type", "productType").orEmpty()
            NiuKqiBoundVehicle(sn, name, model, NiuWidgetArt.parse(item))
        }.distinctBy { it.sn }
    }

    fun widgetArt(session: NiuKqiCloudSession, sn: String): NiuWidgetArt {
        if (!sn.matches(Regex("[A-Za-z0-9_-]{4,64}"))) return NiuWidgetArt()
        val detail = runCatching {
            NiuWidgetArt.parse(request("GET", session.region.apiHost + "v5/scooter/detail/" + encode(sn),
                token = session.token, timeout = 4500))
        }.getOrDefault(NiuWidgetArt())
        if (detail.day.isNotEmpty()) return detail
        val item = fetchBoundVehicles(session).getOrNull()?.firstOrNull { it.sn == sn }
        return item?.artwork ?: detail
    }

    private fun vehicleArray(data: JSONObject): org.json.JSONArray? {
        for (key in listOf("data", "items", "list", "vehicles", "scooters", "bindList")) {
            data.optJSONArray(key)?.let { return it }
            data.optJSONObject(key)?.let { vehicleArray(it) }?.let { return it }
        }
        return null
    }

    private fun firstString(item: JSONObject, vararg keys: String): String? {
        for (key in keys) {
            val value = (item.opt(key) as? String)?.trim() ?: continue
            if (value.isNotEmpty()) return value
        }
        return null
    }

    private fun parseCredentials(data: JSONObject, fallbackMac: String?): Result<NiuKqiCredentials> {
        val mac = data.optString("bleMac").ifBlank { fallbackMac.orEmpty() }
        val password = data.optString("blePassword")
        if (mac.isBlank()) return Result.failure(NiuKqiCloudError("车辆凭据缺少 BLE MAC"))
        if (password.isBlank()) return Result.failure(NiuKqiCloudError("车辆凭据缺少 BLE 密码"))
        return Result.success(
            NiuKqiCredentials(
                bleMac = mac,
                blePassword = password,
                bleAes = data.optString("bleAes").ifBlank { null },
                bleSign = data.optString("bleSign").ifBlank { null },
                bleName = data.optString("bleName").ifBlank { null },
                protocolVersion = bleVersion(data),
                projectionFeatures = busFeatures(data),
            ),
        )
    }

    private fun request(
        method: String,
        url: String,
        token: String? = null,
        form: Map<String, String>? = null,
        keepEnvelope: Boolean = false,
        timeout: Int = TIMEOUT_MILLIS,
    ): JSONObject {
        val connection = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = timeout
            readTimeout = timeout
            instanceFollowRedirects = false
            useCaches = false
            setRequestProperty("User-Agent", USER_AGENT)
            setRequestProperty("X-No-Encrypt", "1")
            setRequestProperty("Accept", "application/json")
            if (token != null) setRequestProperty("token", token)
        }
        try {
            if (form != null) {
                connection.doOutput = true
                connection.setRequestProperty(
                    "Content-Type",
                    "application/x-www-form-urlencoded; charset=UTF-8",
                )
                val body = form.entries.joinToString("&") {
                    encode(it.key) + "=" + encode(it.value)
                }
                connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            }
            val code = connection.responseCode
            val stream = if (code in 200..299) connection.inputStream else connection.errorStream
            val text = stream?.bufferedReader()?.use(BufferedReader::readText).orEmpty()
            val json = runCatching { JSONObject(text) }.getOrNull()
                ?: throw NiuKqiCloudError("服务器返回了非 JSON 内容（HTTP $code）")
            val status = json.optInt("status", 0)
            if (status != 0) {
                // Never echo the body: it may carry vehicle data.
                throw NiuKqiCloudError("小牛云返回 ${json.optString("desc").ifBlank { "错误" }}（status $status）")
            }
            if (code !in 200..299) throw NiuKqiCloudError("HTTP $code")
            if (keepEnvelope) return json
            return json.optJSONObject("data") ?: JSONObject()
        } catch (error: NiuKqiCloudError) {
            throw error
        } catch (error: RuntimeException) {
            throw NiuKqiCloudError(error.message ?: "网络请求失败")
        } finally {
            connection.disconnect()
        }
    }

    private fun encode(value: String): String = URLEncoder.encode(value, "UTF-8")
}

internal class NiuKqiCloudError(message: String) : RuntimeException(message)
