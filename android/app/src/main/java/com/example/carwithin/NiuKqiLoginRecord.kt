package com.example.carwithin

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream

/** Decrypted keep-login fields. Never contains a plaintext account password. */
internal data class NiuKqiStoredLogin(
    val mac: String,
    val sn: String,
    val region: NiuKqiRegion,
    val appId: String,
    val token: String,
    val expiresAt: Long,
    val refreshToken: String? = null,
    val fallbackAccount: String? = null,
    val fallbackPasswordHash: String? = null,
) {
    override fun toString() = "NiuKqiStoredLogin(region=$region)"
}

/** Compact backward-compatible encoding of the encrypted keep-login file. */
internal object NiuKqiLoginRecordCodec {
    fun encode(record: NiuKqiStoredLogin): ByteArray {
        val buffer = ByteArrayOutputStream()
        DataOutputStream(buffer).use { stream ->
            stream.writeUTF(record.mac)
            stream.writeUTF(record.sn)
            stream.writeUTF(record.region.name)
            stream.writeUTF(record.appId)
            stream.writeUTF(record.token)
            stream.writeLong(record.expiresAt)
            val refresh = record.refreshToken?.takeIf { it.isNotBlank() }
            stream.writeBoolean(refresh != null)
            if (refresh != null) stream.writeUTF(refresh)
            val account = record.fallbackAccount?.takeIf { it.isNotBlank() }
            val hash = record.fallbackPasswordHash?.takeIf { it.isNotBlank() }
            val hasFallback = account != null && hash != null
            stream.writeBoolean(hasFallback)
            if (hasFallback) {
                stream.writeUTF(account)
                stream.writeUTF(hash)
            }
        }
        return buffer.toByteArray()
    }

    fun decode(bytes: ByteArray): NiuKqiStoredLogin? {
        if (bytes.isEmpty()) return null
        return try {
            DataInputStream(ByteArrayInputStream(bytes)).use { stream ->
                val mac = stream.readUTF()
                val sn = stream.readUTF()
                val region = NiuKqiRegion.valueOf(stream.readUTF())
                val appId = stream.readUTF()
                val token = stream.readUTF()
                val expiresAt = stream.readLong()
                var refresh: String? = null
                var account: String? = null
                var hash: String? = null
                if (stream.available() > 0) {
                    if (stream.readBoolean()) refresh = stream.readUTF().takeIf { it.isNotBlank() }
                }
                if (stream.available() > 0) {
                    if (stream.readBoolean()) {
                        account = stream.readUTF()
                        hash = stream.readUTF()
                    }
                }
                if (stream.available() != 0) return null
                NiuKqiStoredLogin(
                    mac = mac,
                    sn = sn,
                    region = region,
                    appId = appId,
                    token = token,
                    expiresAt = expiresAt,
                    refreshToken = refresh,
                    fallbackAccount = account,
                    fallbackPasswordHash = hash,
                )
            }
        } catch (_: Exception) {
            null
        }
    }
}
