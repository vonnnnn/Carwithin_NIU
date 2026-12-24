package com.example.carwithin

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Only the BLE record is serialized. The account password and cloud token never enter this type. */
internal object NiuVehicleEnvelope {
    private const val DOMAIN = "carwithin.niu.ble.v1"
    private const val TRANSFORM = "AES/GCM/NoPadding"

    fun seal(value: NiuKqiCredentials, key: SecretKey): ByteArray {
        require(value.validForStorage())
        val buffer = ByteArrayOutputStream()
        DataOutputStream(buffer).use { stream ->
            stream.writeUTF(value.bleMac)
            stream.writeUTF(value.blePassword)
            listOf(value.bleAes, value.bleSign, value.bleName).forEach {
                stream.writeBoolean(it != null)
                if (it != null) stream.writeUTF(it)
            }
            stream.writeInt(value.protocolVersion)
            value.vehicleLabel?.let { stream.writeUTF(it) }
            val flags = value.projectionFeatures.filterKeys { it in NiuKqiCloud.projectionLabels || it == NiuKqiCloud.CAN_BUS }
            if (flags.isNotEmpty() || value.panelSize != null) {
                if (value.vehicleLabel == null) stream.writeUTF("")
                stream.writeByte(flags.size)
                flags.forEach { (key, supported) ->
                    stream.writeUTF(key)
                    stream.writeBoolean(supported)
                }
                value.panelSize?.let { stream.writeUTF(it) }
            }
        }
        val plain = buffer.toByteArray()
        try {
            val cipher = Cipher.getInstance(TRANSFORM)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            check(cipher.iv.size == 12)
            cipher.updateAAD(DOMAIN.toByteArray())
            return (cipher.iv + cipher.doFinal(plain)).also { require(it.size <= 65536) }
        } finally { plain.fill(0) }
    }

    fun open(bytes: ByteArray, key: SecretKey): NiuKqiCredentials {
        require(bytes.size in 29..65536)
        val cipher = Cipher.getInstance(TRANSFORM)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes.copyOf(12)))
        cipher.updateAAD(DOMAIN.toByteArray())
        val plain = cipher.doFinal(bytes, 12, bytes.size - 12)
        try {
            return DataInputStream(ByteArrayInputStream(plain)).use { stream ->
                fun optional() = if (stream.readBoolean()) stream.readUTF() else null
                val value = NiuKqiCredentials(stream.readUTF(), stream.readUTF(), optional(),
                    optional(), optional(), stream.readInt(),
                    if (stream.available() > 0) stream.readUTF().ifBlank { null } else null,
                    if (stream.available() > 0) buildMap {
                        val count = stream.readUnsignedByte()
                        require(count in 0..(NiuKqiCloud.projectionLabels.size + 1) && (count > 0 || stream.available() > 0))
                        repeat(count) {
                            val name = stream.readUTF()
                            require((name in NiuKqiCloud.projectionLabels || name == NiuKqiCloud.CAN_BUS) && name !in this)
                            put(name, stream.readBoolean())
                        }
                    } else emptyMap(),
                    if (stream.available() > 0) requireNotNull(NiuKqiCloud.screenSize(stream.readUTF())) else null)
                require(stream.available() == 0 && value.validForStorage())
                value
            }
        } finally { plain.fill(0) }
    }
}

internal class NiuKqiCredentialStore(context: Context) {
    private val storage = AtomicFile(File(context.noBackupFilesDir, "niu-vehicle-v1.bin"))
    private val alias = "carwithin.niu.vehicle.v1"
    private val login = AtomicFile(File(context.noBackupFilesDir, "niu-login-v1.bin"))
    private val loginPrefs = context.getSharedPreferences("niu-login", Context.MODE_PRIVATE)
    private val loginKey = "keepLogin"
    private val autoReloginKey = "autoRelogin"
    fun keepLogin() = loginPrefs.getBoolean(loginKey, true)
    fun autoRelogin() = keepLogin() && loginPrefs.getBoolean(autoReloginKey, false)

    fun enableLogin(enable: Boolean) {
        if (enable) {
            loginPrefs.edit().putBoolean(loginKey, true).commit()
            return
        }
        loginPrefs.edit()
            .putBoolean(loginKey, false)
            .putBoolean(autoReloginKey, false)
            .remove("slot")
            .commit()
        login.delete()
    }

    fun setAutoRelogin(enable: Boolean): Boolean {
        if (enable && !keepLogin()) {
            loginPrefs.edit().putBoolean(autoReloginKey, false).commit()
            return false
        }
        val stored = loginPrefs.edit().putBoolean(autoReloginKey, enable).commit()
        if (!enable) clearStoredFallback()
        return stored
    }

    fun disableAutoRelogin(): Boolean {
        val stored = loginPrefs.edit().putBoolean(autoReloginKey, false).commit()
        clearStoredFallback()
        return stored
    }

    fun forgetLogin() {
        loginPrefs.edit().remove("slot").commit()
        login.delete()
    }

    private fun readLoginRecord(slot: String): NiuKqiStoredLogin? {
        if (login.baseFile.length() !in 29L..65536L) return null
        return try {
            val sealed = login.readFully()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, sealed, 0, 12))
            cipher.updateAAD(("niu-login-v1:" + slot).toByteArray())
            val bytes = cipher.doFinal(sealed, 12, sealed.size - 12)
            NiuKqiLoginRecordCodec.decode(bytes)
        } catch (_: Exception) {
            null
        }
    }

    private fun writeLoginRecord(slot: String, record: NiuKqiStoredLogin): Boolean {
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key(true))
            cipher.updateAAD(("niu-login-v1:" + slot).toByteArray())
            val sealed = cipher.iv + cipher.doFinal(NiuKqiLoginRecordCodec.encode(record))
            val stream = login.startWrite()
            try {
                stream.write(sealed)
                login.finishWrite(stream)
            } catch (error: Exception) {
                login.failWrite(stream)
                throw error
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun clearStoredFallback() {
        if (!keepLogin()) return
        val slot = loginPrefs.getString("slot", null) ?: return
        if (login.baseFile.length() !in 29L..65536L) return
        val record = readLoginRecord(slot)
        if (record == null) {
            forgetLogin()
            return
        }
        if (record.fallbackAccount == null && record.fallbackPasswordHash == null) return
        val updated = record.copy(fallbackAccount = null, fallbackPasswordHash = null)
        if (!writeLoginRecord(slot, updated)) forgetLogin()
    }

    fun saveLogin(session: NiuKqiCloudSession, sn: String, mac: String): Boolean {
        forgetLogin()
        if (!keepLogin() || sn.isBlank() || !session.isUsable()) return false
        val slot = java.util.UUID.randomUUID().toString()
        val allowFallback = autoRelogin()
        val record = NiuKqiStoredLogin(
            mac = mac,
            sn = sn,
            region = session.region,
            appId = session.appId,
            token = session.token,
            expiresAt = session.expiresAt,
            refreshToken = session.refreshToken,
            fallbackAccount = session.passwordFallbackAccount.takeIf { allowFallback },
            fallbackPasswordHash = session.passwordFallbackHash.takeIf { allowFallback },
        )
        if (!writeLoginRecord(slot, record)) return false
        if (!loginPrefs.edit().putString("slot", slot).commit()) {
            forgetLogin()
            return false
        }
        return true
    }

    fun restoreLogin(mac: String): Pair<NiuKqiCloudSession, String>? {
        if (!keepLogin()) {
            loginPrefs.edit().putBoolean(autoReloginKey, false).commit()
            forgetLogin()
            return null
        }
        val slot = loginPrefs.getString("slot", null) ?: return null
        val record = readLoginRecord(slot)
        if (record == null) {
            forgetLogin()
            return null
        }
        if (record.mac != mac || record.sn.isBlank()) {
            forgetLogin()
            return null
        }
        val allowFallback = autoRelogin()
        val session = NiuKqiCloudSession(
            record.token,
            record.region,
            record.appId,
            record.expiresAt,
            refreshToken = record.refreshToken,
            fallbackAccount = record.fallbackAccount.takeIf { allowFallback },
            fallbackPasswordHash = record.fallbackPasswordHash.takeIf { allowFallback },
        )
        if (!session.isUsable()) {
            forgetLogin()
            return null
        }
        return session to record.sn
    }

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun key(create: Boolean): SecretKey {
        (keyStore().getKey(alias, null) as? SecretKey)?.let { return it }
        check(create)
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(spec)
            generateKey()
        }
    }

    fun save(value: NiuKqiCredentials, refresh: Boolean = false) {
        try {
            val ciphertext = NiuVehicleEnvelope.seal(value, key(true))
            val stream = storage.startWrite()
            try {
                stream.write(ciphertext)
                storage.finishWrite(stream)
            } catch (error: Exception) {
                storage.failWrite(stream)
                throw error
            }
            check(load() == value)
        } finally {
            if (!refresh) NiuDashCloud.invalidate()
        }
    }

    fun load(): NiuKqiCredentials? {
        if (!storage.baseFile.exists()) return null
        require(storage.baseFile.length() in 29L..65536L)
        return NiuVehicleEnvelope.open(storage.readFully(), key(false))
    }

    fun remove() {
        try {
            storage.delete()
            val keys = keyStore()
            if (keys.containsAlias(alias)) keys.deleteEntry(alias)
            check(!storage.baseFile.exists() && !keys.containsAlias(alias))
        } finally {
            NiuDashCloud.invalidate()
        }
    }
}
