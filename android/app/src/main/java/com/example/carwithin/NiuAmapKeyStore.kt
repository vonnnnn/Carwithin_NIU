package com.example.carwithin

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal fun niuNormalizeAmapKey(raw: String): String = raw.trim().take(128)

internal sealed interface NiuAmapKeyLoadResult {
    data object Missing : NiuAmapKeyLoadResult
    data class Restored(val key: String) : NiuAmapKeyLoadResult
    data object Failed : NiuAmapKeyLoadResult
}

/**
 * Pure encrypted-key persistence. The plaintext key exists only transiently in memory and
 * is never written or logged; storage only ever receives ciphertext.
 */
internal class NiuAmapKeyPersistence(
    private val hasStoredBlob: () -> Boolean,
    private val readBlob: () -> ByteArray?,
    private val writeBlob: (ByteArray) -> Unit,
    private val deleteBlob: () -> Unit,
    private val encrypt: (ByteArray) -> ByteArray,
    private val decrypt: (ByteArray) -> ByteArray,
) {
    fun save(rawKey: String): Boolean {
        val normalized = niuNormalizeAmapKey(rawKey)
        if (normalized.isEmpty()) return delete()
        val plain = normalized.toByteArray(Charsets.UTF_8)
        return try {
            val ciphertext = encrypt(plain)
            writeBlob(ciphertext)
            true
        } catch (_: Exception) {
            false
        } finally {
            plain.fill(0)
        }
    }

    fun load(): NiuAmapKeyLoadResult {
        if (!runCatching { hasStoredBlob() }.getOrDefault(false)) return NiuAmapKeyLoadResult.Missing
        val ciphertext = runCatching { readBlob() }.getOrNull() ?: return NiuAmapKeyLoadResult.Failed
        if (ciphertext.isEmpty()) return NiuAmapKeyLoadResult.Failed
        val plain = runCatching { decrypt(ciphertext) }.getOrNull() ?: return NiuAmapKeyLoadResult.Failed
        return try {
            val key = niuNormalizeAmapKey(plain.toString(Charsets.UTF_8))
            if (key.isEmpty()) NiuAmapKeyLoadResult.Failed else NiuAmapKeyLoadResult.Restored(key)
        } catch (_: Exception) {
            NiuAmapKeyLoadResult.Failed
        } finally {
            plain.fill(0)
        }
    }

    fun delete(): Boolean = try {
        deleteBlob()
        true
    } catch (_: Exception) {
        false
    }
}

internal class NiuAmapAtomicBlobStore(directory: File, fileName: String) {
    private val base = File(directory, fileName)
    private val backup = File(directory, "$fileName.bak")
    private val atomic = AtomicFile(base)

    fun hasStoredBlob(): Boolean = base.exists() || backup.exists()

    fun read(): ByteArray? = atomic.openRead().use { it.readBytes() }

    fun write(bytes: ByteArray) {
        val out = atomic.startWrite()
        try {
            out.write(bytes)
            atomic.finishWrite(out)
        } catch (failure: Exception) {
            runCatching { atomic.failWrite(out) }
            throw failure
        }
    }

    fun delete() {
        atomic.delete()
    }
}

/** AndroidKeyStore AES-256-GCM cipher; only IV + ciphertext/tag leaves the cipher. */
private class AndroidNiuAmapKeyCrypto(private val alias: String) {
    private val KEYSTORE = "AndroidKeyStore"
    private val TRANSFORMATION = "AES/GCM/NoPadding"
    private val IV_BYTES = 12
    private val TAG_BITS = 128

    private fun secretKey(): SecretKey {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    fun encrypt(plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val iv = cipher.iv
        require(iv.size == IV_BYTES)
        return iv + cipher.doFinal(plain)
    }

    fun decrypt(blob: ByteArray): ByteArray {
        require(blob.size > IV_BYTES + TAG_BITS / 8)
        val iv = blob.copyOfRange(0, IV_BYTES)
        val ciphertext = blob.copyOfRange(IV_BYTES, blob.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(TAG_BITS, iv))
        return cipher.doFinal(ciphertext)
    }
}

/** Serializes persistence off the main thread and lets the latest edit/delete win. */
internal class NiuAmapKeyAsyncStore<T>(
    private val executor: java.util.concurrent.Executor,
    private val persistence: (T) -> NiuAmapKeyPersistence,
) {
    private val latestRevision = AtomicLong(0L)

    fun saveAsync(scope: T, rawKey: String, onResult: (Boolean) -> Unit) {
        val normalized = niuNormalizeAmapKey(rawKey)
        if (normalized.isEmpty()) {
            deleteAsync(scope, onResult)
            return
        }
        val revision = latestRevision.incrementAndGet()
        executor.execute {
            if (revision != latestRevision.get()) return@execute
            val ok = runCatching { persistence(scope).save(normalized) }.getOrDefault(false)
            if (revision == latestRevision.get()) onResult(ok)
        }
    }

    fun deleteAsync(scope: T, onResult: (Boolean) -> Unit) {
        val revision = latestRevision.incrementAndGet()
        executor.execute {
            if (revision != latestRevision.get()) return@execute
            val ok = runCatching { persistence(scope).delete() }.getOrDefault(false)
            if (revision == latestRevision.get()) onResult(ok)
        }
    }
}

internal val NiuAmapKeyStore = NiuMapSecretStore("niu_amap_key_v1.enc", "carwithin_niu_amap_key_v1")
internal val NiuMotorPlateStore = NiuMapSecretStore("niu_motor_plate_v1.enc", "carwithin_niu_motor_plate_v1")

internal class NiuMapSecretStore(private val fileName: String, alias: String) {
    private val crypto = AndroidNiuAmapKeyCrypto(alias)
    private val executor = Executors.newSingleThreadExecutor { task ->
        Thread(task, fileName).apply { isDaemon = true }
    }

    private fun persistence(context: Context): NiuAmapKeyPersistence {
        val app = context.applicationContext
        val blobs = NiuAmapAtomicBlobStore(app.noBackupFilesDir, fileName)
        return NiuAmapKeyPersistence(
            hasStoredBlob = blobs::hasStoredBlob,
            readBlob = blobs::read,
            writeBlob = blobs::write,
            deleteBlob = blobs::delete,
            encrypt = crypto::encrypt,
            decrypt = crypto::decrypt,
        )
    }

    private val asyncStore = NiuAmapKeyAsyncStore<Context>(executor, ::persistence)

    /**
     * Reads are serialized on the same single-thread executor behind pending saves/deletes,
     * so a quick delete followed by a page return can never read the old ciphertext.
     */
    fun load(context: Context): NiuAmapKeyLoadResult {
        val app = context.applicationContext
        return runCatching {
            if (Thread.currentThread().name == fileName) {
                persistence(app).load()
            } else {
                executor.submit(java.util.concurrent.Callable { persistence(app).load() }).get()
            }
        }.getOrDefault(NiuAmapKeyLoadResult.Failed)
    }

    /** Latest edit/delete wins; superseded queued operations never run or report. */
    fun saveAsync(context: Context, rawKey: String, onResult: (Boolean) -> Unit) {
        asyncStore.saveAsync(context.applicationContext, rawKey, onResult)
    }

    fun deleteAsync(context: Context, onResult: (Boolean) -> Unit) {
        asyncStore.deleteAsync(context.applicationContext, onResult)
    }
}
