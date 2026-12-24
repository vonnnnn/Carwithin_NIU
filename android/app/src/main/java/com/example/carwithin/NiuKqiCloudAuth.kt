package com.example.carwithin

import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.CountDownLatch

/** One raw cloud HTTP request. OAuth requests never carry an access token. */
internal data class NiuKqiCloudRequest(
    val method: String,
    val url: String,
    val token: String? = null,
    val form: Map<String, String>? = null,
    val keepEnvelope: Boolean = false,
    val timeout: Int = 15_000,
    val strictEnvelopeStatus: Boolean = false,
) {
    override fun toString() = "NiuKqiCloudRequest(method=$method)"
}

internal interface NiuKqiCloudTransport {
    fun execute(request: NiuKqiCloudRequest): JSONObject
}

internal data class NiuKqiCloudSessionCredentials(
    val token: String,
    val refreshToken: String?,
    val expiresAt: Long,
    val fallbackAccount: String?,
    val fallbackPasswordHash: String?,
) {
    override fun toString() = "NiuKqiCloudSessionCredentials(expiresAt=$expiresAt)"
}

internal data class NiuKqiCloudOAuthToken(
    val token: String,
    val refreshToken: String?,
    val expiresAt: Long,
) {
    override fun toString() = "NiuKqiCloudOAuthToken(expiresAt=$expiresAt)"
}

internal fun normalizeNiuKqiFallback(
    account: String?,
    hash: String?,
): Pair<String?, String?> {
    val normalizedAccount = account?.trim().orEmpty()
    val normalizedHash = hash?.trim()?.lowercase().orEmpty()
    val validHash = normalizedHash.length == 32 && normalizedHash.all {
        it in '0'..'9' || it in 'a'..'f'
    }
    return if (normalizedAccount.isNotEmpty() && validHash) {
        normalizedAccount to normalizedHash
    } else {
        null to null
    }
}

internal class NiuKqiCloudAuthState(
    initialToken: String,
    initialExpiresAt: Long,
    initialRefreshToken: String?,
    initialFallbackAccount: String?,
    initialFallbackPasswordHash: String?,
) {
    val lock = Any()
    val sessionID: String = UUID.randomUUID().toString()
    private var tokenValue = initialToken
    private var expiresAtValue = initialExpiresAt
    private var refreshTokenValue = initialRefreshToken?.takeIf { it.isNotBlank() }
    private var fallbackAccountValue = initialFallbackAccount?.takeIf { it.isNotBlank() }
    private var fallbackHashValue = initialFallbackPasswordHash?.takeIf { it.isNotBlank() }
    internal var flight: NiuKqiCloudFlight? = null

    fun token(): String = synchronized(lock) { tokenValue }
    fun expiresAt(): Long = synchronized(lock) { expiresAtValue }
    fun refreshToken(): String? = synchronized(lock) { refreshTokenValue }
    fun fallbackAccount(): String? = synchronized(lock) { fallbackAccountValue }
    fun fallbackPasswordHash(): String? = synchronized(lock) { fallbackHashValue }

    fun snapshot(): NiuKqiCloudSessionCredentials = synchronized(lock) { snapshotLocked() }

    fun snapshotLocked(): NiuKqiCloudSessionCredentials = NiuKqiCloudSessionCredentials(
        token = tokenValue,
        refreshToken = refreshTokenValue,
        expiresAt = expiresAtValue,
        fallbackAccount = fallbackAccountValue,
        fallbackPasswordHash = fallbackHashValue,
    )

    fun hasPasswordFallback(): Boolean = synchronized(lock) {
        !fallbackAccountValue.isNullOrBlank() && !fallbackHashValue.isNullOrBlank()
    }

    fun hasRenewalMaterial(): Boolean = synchronized(lock) {
        !refreshTokenValue.isNullOrBlank() ||
            (!fallbackAccountValue.isNullOrBlank() && !fallbackHashValue.isNullOrBlank())
    }

    fun clearFallback() {
        synchronized(lock) {
            fallbackAccountValue = null
            fallbackHashValue = null
        }
    }

    fun clearRenewalMaterial() {
        synchronized(lock) {
            refreshTokenValue = null
            fallbackAccountValue = null
            fallbackHashValue = null
        }
    }

    fun applyRenewal(
        expectedToken: String,
        token: String,
        refreshToken: String?,
        replaceRefreshToken: Boolean,
        expiresAt: Long,
    ): Boolean = synchronized(lock) {
        if (tokenValue != expectedToken || token.isBlank()) return@synchronized false
        tokenValue = token
        if (replaceRefreshToken) {
            refreshTokenValue = refreshToken?.takeIf { it.isNotBlank() }
        } else {
            refreshToken?.takeIf { it.isNotBlank() }?.let { refreshTokenValue = it }
        }
        expiresAtValue = expiresAt
        true
    }
}

internal class NiuKqiCloudFlight {
    val latch = CountDownLatch(1)
    @Volatile var outcome: NiuKqiCloudRenewOutcome? = null
}

internal sealed interface NiuKqiCloudRenewOutcome {
    data object Renewed : NiuKqiCloudRenewOutcome
    data class Transient(val error: NiuKqiCloudError) : NiuKqiCloudRenewOutcome
    data class Manual(val error: NiuKqiCloudError) : NiuKqiCloudRenewOutcome
}

internal interface NiuKqiCloudAuthHooks {
    fun sessionRenewed(session: NiuKqiCloudSession)
    fun passwordRejected(session: NiuKqiCloudSession)
    fun manualLoginRequired(session: NiuKqiCloudSession)
}

internal object NiuKqiCloudAuthIntegration : NiuKqiCloudAuthHooks {
    override fun sessionRenewed(session: NiuKqiCloudSession) =
        NiuKqiCredentialVault.onSessionRenewed(session)

    override fun passwordRejected(session: NiuKqiCloudSession) =
        NiuKqiCredentialVault.onPasswordRejected(session)

    override fun manualLoginRequired(session: NiuKqiCloudSession) =
        NiuKqiCredentialVault.onManualLoginRequired(session)
}

internal object NiuKqiCloudTokens {
    private const val MAX_TTL_SECONDS = 31_536_000.0
    private val expiryKeys = listOf("expires_in", "expiresIn", "expire_in")

    private fun firstNonBlank(vararg values: String?): String? =
        values.firstOrNull { !it.isNullOrBlank() }

    private fun positiveSeconds(raw: Any?): Double? {
        val value = when (raw) {
            is Number -> raw.toDouble()
            is String -> raw.trim().toDoubleOrNull()
            else -> null
        } ?: return null
        if (!value.isFinite() || value <= 0.0) return null
        return value
    }

    fun expiryAt(tokenInfo: JSONObject, fallback: JSONObject?, now: Long): Long {
        for (source in listOfNotNull(tokenInfo, fallback)) {
            for (key in expiryKeys) {
                if (!source.has(key) || source.isNull(key)) continue
                val seconds = positiveSeconds(source.opt(key)) ?: continue
                val milliseconds = (minOf(seconds, MAX_TTL_SECONDS) * 1000.0).toLong()
                if (milliseconds <= 0L) continue
                return if (now > Long.MAX_VALUE - milliseconds) Long.MAX_VALUE
                else now + milliseconds
            }
        }
        return Long.MAX_VALUE
    }

    fun parseTokenData(
        data: JSONObject,
        previousRefreshToken: String?,
        now: Long,
    ): NiuKqiCloudOAuthToken? {
        val info = data.optJSONObject("token") ?: data
        val token = info.optString("access_token").takeIf { it.isNotBlank() } ?: return null
        val returnedRefresh = firstNonBlank(
            info.optString("refresh_token"),
            info.optString("refreshToken"),
            data.optString("refresh_token"),
        )
        val refresh = returnedRefresh ?: previousRefreshToken?.takeIf { it.isNotBlank() }
        return NiuKqiCloudOAuthToken(
            token = token,
            refreshToken = refresh,
            expiresAt = expiryAt(info, data.takeIf { it !== info }, now),
        )
    }
}

internal object NiuKqiCloudAuth {
    internal const val REFRESH_LEEWAY_MS = 60_000L

    fun manualError(): NiuKqiCloudError =
        NiuKqiCloudError("小牛云登录已失效，请重新登录账号。", authRequired = true)

    fun transientError(): NiuKqiCloudError =
        NiuKqiCloudError("暂时无法刷新小牛云登录，原凭据已保留。")

    fun isAuthLoss(error: Throwable): Boolean {
        val cloud = error as? NiuKqiCloudError ?: return false
        return cloud.httpCode == 401 || cloud.cloudStatus == 1131
    }

    private fun isPasswordRejection(error: Throwable): Boolean {
        val cloud = error as? NiuKqiCloudError ?: return false
        return cloud.cloudStatus == 20014 || cloud.cloudStatus == 1131 || cloud.httpCode == 401
    }

    fun needsProactiveRefresh(session: NiuKqiCloudSession, now: Long, leewayMs: Long): Boolean {
        val expires = session.expiresAt
        if (expires == Long.MAX_VALUE) return false
        if (expires <= now) return true
        return expires - now <= leewayMs
    }

    private fun oauthRequest(session: NiuKqiCloudSession, form: Map<String, String>) =
        NiuKqiCloudRequest(
            method = "POST",
            url = session.region.accountHost + "v3/api/oauth2/token",
            form = form,
            keepEnvelope = false,
            strictEnvelopeStatus = true,
        )

    private fun renewBlocking(
        session: NiuKqiCloudSession,
        failedToken: String?,
        transport: NiuKqiCloudTransport,
        now: () -> Long,
        leewayMs: Long,
        hooks: NiuKqiCloudAuthHooks,
    ): NiuKqiCloudRenewOutcome {
        val state = session.authState
        var flight: NiuKqiCloudFlight? = null
        var leader = false
        var snapshot: NiuKqiCloudSessionCredentials? = null
        synchronized(state.lock) {
            if (failedToken != null && state.token() != failedToken) {
                return NiuKqiCloudRenewOutcome.Renewed
            }
            if (failedToken == null && !needsProactiveRefresh(session, now(), leewayMs)) {
                return NiuKqiCloudRenewOutcome.Renewed
            }
            val existing = state.flight
            if (existing != null) {
                flight = existing
            } else if (!state.hasRenewalMaterial()) {
                flight = null
            } else {
                val created = NiuKqiCloudFlight()
                state.flight = created
                flight = created
                snapshot = state.snapshotLocked()
                leader = true
            }
        }
        val activeFlight = flight
        if (activeFlight == null) {
            hooks.manualLoginRequired(session)
            return NiuKqiCloudRenewOutcome.Manual(manualError())
        }
        if (!leader) {
            try {
                activeFlight.latch.await()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return NiuKqiCloudRenewOutcome.Transient(transientError())
            }
            if (failedToken != null && session.token != failedToken) {
                return NiuKqiCloudRenewOutcome.Renewed
            }
            if (failedToken == null && !needsProactiveRefresh(session, now(), leewayMs)) {
                return NiuKqiCloudRenewOutcome.Renewed
            }
            return activeFlight.outcome ?: NiuKqiCloudRenewOutcome.Transient(transientError())
        }
        val starting = snapshot ?: state.snapshot()
        var outcome: NiuKqiCloudRenewOutcome = NiuKqiCloudRenewOutcome.Transient(transientError())
        try {
            outcome = performRenewal(session, starting, transport, now, hooks)
        } catch (_: Throwable) {
            outcome = NiuKqiCloudRenewOutcome.Transient(transientError())
        } finally {
            activeFlight.outcome = outcome
            activeFlight.latch.countDown()
            synchronized(state.lock) {
                if (state.flight === activeFlight) state.flight = null
            }
        }
        return outcome
    }

    private fun performRenewal(
        session: NiuKqiCloudSession,
        snapshot: NiuKqiCloudSessionCredentials,
        transport: NiuKqiCloudTransport,
        now: () -> Long,
        hooks: NiuKqiCloudAuthHooks,
    ): NiuKqiCloudRenewOutcome {
        var refreshRejected = false
        val refresh = snapshot.refreshToken?.takeIf { it.isNotBlank() }
        if (refresh != null) {
            try {
                val data = transport.execute(
                    oauthRequest(
                        session,
                        linkedMapOf(
                            "grant_type" to "refresh_token",
                            "scope" to "base",
                            "refresh_token" to refresh,
                            "app_id" to session.appId,
                        ),
                    ),
                )
                val parsed = NiuKqiCloudTokens.parseTokenData(data, refresh, now())
                    ?: return NiuKqiCloudRenewOutcome.Transient(transientError())
                val applied = session.authState.applyRenewal(
                    expectedToken = snapshot.token,
                    token = parsed.token,
                    refreshToken = parsed.refreshToken,
                    replaceRefreshToken = false,
                    expiresAt = parsed.expiresAt,
                )
                if (!applied) {
                    return if (session.token.isNotBlank()) NiuKqiCloudRenewOutcome.Renewed
                    else NiuKqiCloudRenewOutcome.Transient(transientError())
                }
                hooks.sessionRenewed(session)
                return NiuKqiCloudRenewOutcome.Renewed
            } catch (error: NiuKqiCloudError) {
                if (isAuthLoss(error)) refreshRejected = true
                else return NiuKqiCloudRenewOutcome.Transient(transientError())
            } catch (_: Exception) {
                return NiuKqiCloudRenewOutcome.Transient(transientError())
            }
        }
        val account = snapshot.fallbackAccount?.takeIf { it.isNotBlank() }
        val hash = snapshot.fallbackPasswordHash?.takeIf { it.isNotBlank() }
        if ((refresh == null || refreshRejected) && account != null && hash != null &&
            session.hasPasswordFallback
        ) {
            try {
                val data = transport.execute(
                    oauthRequest(
                        session,
                        linkedMapOf(
                            "grant_type" to "password",
                            "account" to account,
                            "password" to hash,
                            "scope" to "base",
                            "app_id" to session.appId,
                        ),
                    ),
                )
                val parsed = NiuKqiCloudTokens.parseTokenData(data, null, now())
                    ?: return NiuKqiCloudRenewOutcome.Transient(transientError())
                val applied = session.authState.applyRenewal(
                    expectedToken = snapshot.token,
                    token = parsed.token,
                    refreshToken = parsed.refreshToken,
                    replaceRefreshToken = true,
                    expiresAt = parsed.expiresAt,
                )
                if (!applied) {
                    return if (session.token.isNotBlank()) NiuKqiCloudRenewOutcome.Renewed
                    else NiuKqiCloudRenewOutcome.Transient(transientError())
                }
                hooks.sessionRenewed(session)
                return NiuKqiCloudRenewOutcome.Renewed
            } catch (error: NiuKqiCloudError) {
                if (isPasswordRejection(error)) {
                    session.clearRenewalMaterial()
                    hooks.passwordRejected(session)
                    return NiuKqiCloudRenewOutcome.Manual(manualError())
                }
                return NiuKqiCloudRenewOutcome.Transient(transientError())
            } catch (_: Exception) {
                return NiuKqiCloudRenewOutcome.Transient(transientError())
            }
        }
        session.clearRenewalMaterial()
        hooks.manualLoginRequired(session)
        return NiuKqiCloudRenewOutcome.Manual(manualError())
    }

    fun authenticatedRead(
        session: NiuKqiCloudSession,
        request: NiuKqiCloudRequest,
        transport: NiuKqiCloudTransport,
        now: () -> Long = System::currentTimeMillis,
        leewayMs: Long = REFRESH_LEEWAY_MS,
        hooks: NiuKqiCloudAuthHooks = NiuKqiCloudAuthIntegration,
    ): JSONObject {
        if (!request.method.equals("GET", ignoreCase = true)) {
            // Never replay commands or writes. This path is reserved for read-only GETs.
            return transport.execute(request.copy(token = session.token))
        }
        var renewalAttempted = false
        var proactiveTransient: NiuKqiCloudError? = null
        if (needsProactiveRefresh(session, now(), leewayMs)) {
            if (session.hasRenewalMaterial) {
                renewalAttempted = true
                when (
                    val outcome = renewBlocking(
                        session, null, transport, now, leewayMs, hooks
                    )
                ) {
                    NiuKqiCloudRenewOutcome.Renewed -> Unit
                    is NiuKqiCloudRenewOutcome.Transient -> {
                        proactiveTransient = outcome.error
                        if (session.isExpired(now())) throw outcome.error
                    }
                    is NiuKqiCloudRenewOutcome.Manual -> throw outcome.error
                }
            } else if (session.isExpired(now())) {
                hooks.manualLoginRequired(session)
                throw manualError()
            }
        }
        val tokenUsed = session.token
        try {
            return transport.execute(request.copy(token = tokenUsed))
        } catch (error: NiuKqiCloudError) {
            if (isAuthLoss(error) && !renewalAttempted && session.hasRenewalMaterial) {
                val outcome = renewBlocking(
                    session, tokenUsed, transport, now, leewayMs, hooks
                )
                when (outcome) {
                    NiuKqiCloudRenewOutcome.Renewed -> {
                        try {
                            return transport.execute(request.copy(token = session.token))
                        } catch (retryError: NiuKqiCloudError) {
                            if (isAuthLoss(retryError)) {
                                session.clearRenewalMaterial()
                                hooks.manualLoginRequired(session)
                                throw manualError()
                            }
                            throw retryError
                        }
                    }
                    is NiuKqiCloudRenewOutcome.Transient -> throw outcome.error
                    is NiuKqiCloudRenewOutcome.Manual -> throw outcome.error
                }
            }
            if (isAuthLoss(error)) {
                proactiveTransient?.let { throw it }
                if (!renewalAttempted && !session.hasRenewalMaterial) {
                    hooks.manualLoginRequired(session)
                    throw manualError()
                }
                if (renewalAttempted) {
                    session.clearRenewalMaterial()
                    hooks.manualLoginRequired(session)
                    throw manualError()
                }
            }
            throw error
        }
    }
}
