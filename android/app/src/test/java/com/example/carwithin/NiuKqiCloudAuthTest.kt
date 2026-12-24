package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.IOException
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

class NiuKqiCloudAuthTest {
    private val nowBase = 1_700_000_000_000L
    private val hash = NiuKqiCloud.passwordHash("synthetic-password")

    private class FakeTransport(
        private val handler: (NiuKqiCloudRequest) -> JSONObject,
    ) : NiuKqiCloudTransport {
        val requests: MutableList<NiuKqiCloudRequest> =
            Collections.synchronizedList(mutableListOf())
        override fun execute(request: NiuKqiCloudRequest): JSONObject {
            requests += request
            return handler(request)
        }
    }

    private class RecordingHooks : NiuKqiCloudAuthHooks {
        val renewed = CopyOnWriteArrayList<String>()
        val rejected = CopyOnWriteArrayList<String>()
        val manual = CopyOnWriteArrayList<String>()
        override fun sessionRenewed(session: NiuKqiCloudSession) {
            renewed += session.token
        }
        override fun passwordRejected(session: NiuKqiCloudSession) {
            rejected += session.token
        }
        override fun manualLoginRequired(session: NiuKqiCloudSession) {
            manual += session.token
        }
    }

    private fun tokenData(
        access: String,
        refresh: String? = null,
        expiresIn: Any? = null,
    ): JSONObject {
        val info = JSONObject().put("access_token", access)
        if (refresh != null) info.put("refresh_token", refresh)
        if (expiresIn != null) info.put("expires_in", expiresIn)
        return JSONObject().put("token", info)
    }

    private fun readRequest(session: NiuKqiCloudSession) = NiuKqiCloudRequest(
        method = "GET",
        url = session.region.apiHost + "v5/scooter/list",
        token = session.token,
    )

    private fun assertManual(t: Throwable) {
        val error = t as? NiuKqiCloudError
        assertNotNull("expected NiuKqiCloudError", error)
        assertTrue("expected authRequired", error!!.authRequired)
        assertFalse(error.message.orEmpty().contains(hash))
        assertFalse(error.message.orEmpty().contains("private-body"))
    }

    private fun failure(block: () -> Unit): Throwable {
        try {
            block()
        } catch (t: Throwable) {
            return t
        }
        fail("expected failure")
        throw AssertionError("unreachable")
    }

    @Test
    fun loginParsingKeepsRefreshAndMissingOrZeroExpiryDoesNotExpireImmediately() {
        val zero = NiuKqiCloud.parseLoginSession(
            tokenData("access", "refresh", expiresIn = 0),
            NiuKqiRegion.DOMESTIC,
            "app",
            nowBase,
        )
        assertNotNull(zero)
        assertEquals("refresh", zero!!.refreshToken)
        assertEquals(Long.MAX_VALUE, zero.expiresAt)
        assertTrue(zero.isUsable(nowBase + 10L * 365L * 86400_000L))

        val missing = NiuKqiCloud.parseLoginSession(
            tokenData("access", null, expiresIn = null),
            NiuKqiRegion.OVERSEAS,
            "app",
            nowBase,
        )
        assertNotNull(missing)
        assertNull(missing!!.refreshToken)
        assertEquals(Long.MAX_VALUE, missing.expiresAt)

        val positive = NiuKqiCloud.parseLoginSession(
            tokenData("access", "refresh", expiresIn = "3600"),
            NiuKqiRegion.DOMESTIC,
            "app",
            nowBase,
        )
        assertEquals(nowBase + 3_600_000L, positive!!.expiresAt)

        val invalid = NiuKqiCloud.parseLoginSession(
            JSONObject().put("token", JSONObject()),
            NiuKqiRegion.DOMESTIC,
            "app",
            nowBase,
        )
        assertNull(invalid)
    }

    @Test
    fun sessionToStringAndFormatHideTokenAndDigestAndExpiredSessionNeedsRenewal() {
        val session = NiuKqiCloudSession(
            "secret-access-token",
            NiuKqiRegion.DOMESTIC,
            "app",
            nowBase - 1L,
            refreshToken = "secret-refresh-token",
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val text = session.toString()
        assertFalse(text.contains("secret-access-token"))
        assertFalse(text.contains("secret-refresh-token"))
        assertFalse(text.contains("owner@example.test"))
        assertFalse(text.contains(hash))
        assertTrue(session.isExpired(nowBase))
        assertTrue(session.isUsable(nowBase))
        assertTrue(session.hasPasswordFallback)
        assertEquals(hash, session.passwordFallbackHash)

        val noRenewal = NiuKqiCloudSession("t", NiuKqiRegion.DOMESTIC, "app", nowBase - 1L)
        assertFalse(noRenewal.isUsable(nowBase))
        val invalidFallback = NiuKqiCloudSession(
            "t", NiuKqiRegion.DOMESTIC, "app", nowBase,
            fallbackAccount = "owner", fallbackPasswordHash = "not-a-digest",
        )
        assertFalse(invalidFallback.hasPasswordFallback)
    }

    @Test
    fun reactiveUnauthorizedRefreshesRetainsOrRotatesRefreshAndRetriesOnce() {
        var refreshCalls = 0
        var getCalls = 0
        val transport = FakeTransport { request ->
            if (request.form?.get("grant_type") == "refresh_token") {
                refreshCalls++
                assertEquals("POST", request.method)
                assertEquals("https://account.niu.com/v3/api/oauth2/token", request.url)
                assertEquals("refresh_token", request.form?.get("grant_type"))
                assertEquals("base", request.form?.get("scope"))
                assertEquals("old-refresh", request.form?.get("refresh_token"))
                assertEquals("test-app", request.form?.get("app_id"))
                assertNull(request.token)
                assertTrue(request.strictEnvelopeStatus)
                tokenData("new-access", "rotated-refresh", expiresIn = 3600)
            } else {
                getCalls++
                if (request.token == "new-access") {
                    JSONObject().put("data", JSONObject().put("ok", true))
                } else {
                    throw NiuKqiCloudError("unauthorized", httpCode = 401, cloudStatus = 1131)
                }
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
            refreshToken = "old-refresh",
        )
        val hooks = RecordingHooks()
        val result = NiuKqiCloudAuth.authenticatedRead(
            session = session,
            request = readRequest(session),
            transport = transport,
            now = { nowBase },
            hooks = hooks,
        )
        assertTrue(result.getJSONObject("data").getBoolean("ok"))
        assertEquals(1, refreshCalls)
        assertEquals(2, getCalls)
        assertEquals("new-access", session.token)
        assertEquals("rotated-refresh", session.refreshToken)
        assertEquals(nowBase + 3_600_000L, session.expiresAt)
        assertEquals(listOf("new-access"), hooks.renewed)
        assertTrue(hooks.rejected.isEmpty() && hooks.manual.isEmpty())
    }

    @Test
    fun refreshResponseWithoutRotatedTokenRetainsOldRefreshAndMissingExpiryStaysOpen() {
        var refreshCalls = 0
        var getCalls = 0
        val transport = FakeTransport { request ->
            if (request.form?.get("grant_type") == "refresh_token") {
                refreshCalls++
                tokenData("new-access", refresh = null, expiresIn = 0)
            } else {
                getCalls++
                if (request.token == "old-access" && getCalls == 1) {
                    throw NiuKqiCloudError("unauthorized", httpCode = 1131, cloudStatus = 1131)
                }
                JSONObject().put("ok", true)
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.OVERSEAS, "test-app", nowBase + 100_000L,
            refreshToken = "keep-refresh",
        )
        val hooks = RecordingHooks()
        NiuKqiCloudAuth.authenticatedRead(
            session, readRequest(session), transport, { nowBase }, hooks = hooks,
        )
        assertEquals(1, refreshCalls)
        assertEquals(2, getCalls)
        assertEquals("new-access", session.token)
        assertEquals("keep-refresh", session.refreshToken)
        assertEquals(Long.MAX_VALUE, session.expiresAt)
        assertEquals(1, hooks.renewed.size)
    }

    @Test
    fun definitiveRefreshRejectionUsesPasswordFallbackOnce() {
        var refreshCalls = 0
        var passwordCalls = 0
        var getCalls = 0
        val transport = FakeTransport { request ->
            when (request.form?.get("grant_type")) {
                "refresh_token" -> {
                    refreshCalls++
                    throw NiuKqiCloudError("expired refresh body private-body",
                        httpCode = 200, cloudStatus = 1131)
                }
                "password" -> {
                    passwordCalls++
                    assertEquals("owner@example.test", request.form?.get("account"))
                    assertEquals(hash, request.form?.get("password"))
                    assertEquals("base", request.form?.get("scope"))
                    assertEquals("test-app", request.form?.get("app_id"))
                    assertNull(request.token)
                    tokenData("password-access", "password-refresh", expiresIn = 3600)
                }
                else -> {
                    getCalls++
                    if (request.token == "password-access") {
                        JSONObject().put("ok", true)
                    } else {
                        throw NiuKqiCloudError("unauthorized", httpCode = 401)
                    }
                }
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.OVERSEAS, "test-app", nowBase + 3_600_000L,
            refreshToken = "bad-refresh",
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val hooks = RecordingHooks()
        val result = NiuKqiCloudAuth.authenticatedRead(
            session, readRequest(session), transport, { nowBase }, hooks = hooks,
        )
        assertTrue(result.getBoolean("ok"))
        assertEquals(1, refreshCalls)
        assertEquals(1, passwordCalls)
        assertEquals(2, getCalls)
        assertEquals("password-access", session.token)
        assertEquals("password-refresh", session.refreshToken)
        assertTrue(session.hasPasswordFallback)
        assertEquals(listOf("password-access"), hooks.renewed)
        assertTrue(hooks.rejected.isEmpty() && hooks.manual.isEmpty())
    }

    @Test
    fun passwordRejectionClearsMaterialAndDoesNotRepeatAutomatically() {
        var refreshCalls = 0
        var passwordCalls = 0
        var getCalls = 0
        val transport = FakeTransport { request ->
            when (request.form?.get("grant_type")) {
                "refresh_token" -> {
                    refreshCalls++
                    throw NiuKqiCloudError("revoked private-body", httpCode = 401, cloudStatus = 1131)
                }
                "password" -> {
                    passwordCalls++
                    throw NiuKqiCloudError("bad password private-body", cloudStatus = 20014)
                }
                else -> {
                    getCalls++
                    throw NiuKqiCloudError("unauthorized", httpCode = 401, cloudStatus = 1131)
                }
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
            refreshToken = "revoked-refresh",
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val hooks = RecordingHooks()
        val error = failure {
            NiuKqiCloudAuth.authenticatedRead(
                session, readRequest(session), transport, { nowBase }, hooks = hooks,
            )
        }
        assertManual(error)
        assertEquals(1, refreshCalls)
        assertEquals(1, passwordCalls)
        assertEquals(1, getCalls)
        assertEquals(1, hooks.rejected.size)
        assertTrue(hooks.renewed.isEmpty())
        assertFalse(session.hasPasswordFallback)
        assertFalse(session.hasRenewalMaterial)

        val second = failure {
            NiuKqiCloudAuth.authenticatedRead(
                session, readRequest(session), transport, { nowBase }, hooks = hooks,
            )
        }
        assertManual(second)
        assertEquals("password must not repeat or refresh after definitive failure", 0, passwordCalls - 1)
        assertTrue("definitive failure must not repeat refresh either", refreshCalls == 1)
    }

    @Test
    fun transientRefreshErrorsRetainSessionAndNeverUsePasswordFallback() {
        val failures: List<() -> Throwable> = listOf(
            { IOException("private-body") },
            { NiuKqiCloudError("rate limited private-body", httpCode = 200, cloudStatus = 20021) },
            { NiuKqiCloudError("server private-body", httpCode = 503) },
        )
        for (makeFailure in failures) {
            var passwordCalls = 0
            var getCalls = 0
            val transport = FakeTransport { request ->
                when (request.form?.get("grant_type")) {
                    "refresh_token" -> throw makeFailure()
                    "password" -> {
                        passwordCalls++
                        tokenData("should-not-happen")
                    }
                    else -> {
                        getCalls++
                        throw NiuKqiCloudError("unauthorized", httpCode = 401, cloudStatus = 1131)
                    }
                }
            }
            val session = NiuKqiCloudSession(
                "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
                refreshToken = "old-refresh",
                fallbackAccount = "owner@example.test",
                fallbackPasswordHash = hash,
            )
            val hooks = RecordingHooks()
            val error = failure {
                NiuKqiCloudAuth.authenticatedRead(
                    session, readRequest(session), transport, { nowBase }, hooks = hooks,
                )
            }
            val cloud = error as NiuKqiCloudError
            assertFalse(cloud.authRequired)
            assertFalse(cloud.message.orEmpty().contains("private-body"))
            assertEquals(0, passwordCalls)
            assertEquals(1, getCalls)
            assertEquals("old-access", session.token)
            assertEquals("old-refresh", session.refreshToken)
            assertTrue(session.hasPasswordFallback)
            assertTrue(hooks.renewed.isEmpty() && hooks.rejected.isEmpty() && hooks.manual.isEmpty())
        }
    }

    @Test
    fun transientProactiveRefreshPreservesValidTokenAndExpiredTokenOutage() {
        var now = nowBase
        var refreshCalls = 0
        val transport = FakeTransport { request ->
            if (request.form?.get("grant_type") == "refresh_token") {
                refreshCalls++
                throw IOException("offline private-body")
            }
            if (request.token == "old-access") JSONObject().put("ok", true)
            else throw NiuKqiCloudError("unexpected")
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", now + 10_000L,
            refreshToken = "old-refresh",
        )
        val hooks = RecordingHooks()
        val result = NiuKqiCloudAuth.authenticatedRead(
            session, readRequest(session), transport, { now }, hooks = hooks,
        )
        assertTrue(result.getBoolean("ok"))
        assertEquals(1, refreshCalls)
        assertEquals("old-access", session.token)
        assertEquals("old-refresh", session.refreshToken)
        assertTrue(hooks.renewed.isEmpty() && hooks.manual.isEmpty())

        now += 20_000L
        val expiredError = failure {
            NiuKqiCloudAuth.authenticatedRead(
                session, readRequest(session), transport, { now }, hooks = hooks,
            )
        }
        val expiredCloud = expiredError as NiuKqiCloudError
        assertFalse(expiredCloud.authRequired)
        assertFalse(expiredCloud.message.orEmpty().contains("private-body"))
        assertTrue(session.hasRenewalMaterial)
        assertTrue(hooks.manual.isEmpty())
    }

    @Test
    fun expiredAccessWithoutRefreshUsesPasswordFallbackOnceAndWithoutMaterialRequiresManual() {
        var passwordCalls = 0
        var getCalls = 0
        val transport = FakeTransport { request ->
            when (request.form?.get("grant_type")) {
                "password" -> {
                    passwordCalls++
                    tokenData("password-access", null, expiresIn = null)
                }
                null -> {
                    getCalls++
                    if (request.token == "password-access") JSONObject().put("ok", true)
                    else throw NiuKqiCloudError("unauthorized", httpCode = 401)
                }
                else -> throw AssertionError("unexpected refresh")
            }
        }
        val session = NiuKqiCloudSession(
            "expired-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase - 1L,
            refreshToken = null,
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val hooks = RecordingHooks()
        val result = NiuKqiCloudAuth.authenticatedRead(
            session, readRequest(session), transport, { nowBase }, hooks = hooks,
        )
        assertTrue(result.getBoolean("ok"))
        assertEquals(1, passwordCalls)
        assertEquals(1, getCalls)
        assertEquals("password-access", session.token)
        assertNull(session.refreshToken)
        assertEquals(Long.MAX_VALUE, session.expiresAt)
        assertTrue(session.hasPasswordFallback)
        assertEquals(1, hooks.renewed.size)

        val noRenewalTransport = FakeTransport { throw AssertionError("network must not run") }
        val manualHooks = RecordingHooks()
        val expired = NiuKqiCloudSession(
            "expired", NiuKqiRegion.OVERSEAS, "test-app", nowBase - 1L,
        )
        val error = failure {
            NiuKqiCloudAuth.authenticatedRead(
                expired, readRequest(expired), noRenewalTransport, { nowBase }, hooks = manualHooks,
            )
        }
        assertManual(error)
        assertTrue(noRenewalTransport.requests.isEmpty())
        assertEquals(1, manualHooks.manual.size)
        assertFalse(expired.hasRenewalMaterial)
    }

    @Test
    fun concurrentProactiveRequestsCoalesceOneRefresh() {
        val refreshCalls = AtomicInteger(0)
        val getCalls = AtomicInteger(0)
        val refreshStarted = CountDownLatch(1)
        val allowRefresh = CountDownLatch(1)
        val transport = FakeTransport { request ->
            if (request.form?.get("grant_type") == "refresh_token") {
                if (refreshCalls.incrementAndGet() == 1) {
                    refreshStarted.countDown()
                    assertTrue(allowRefresh.await(5, TimeUnit.SECONDS))
                }
                tokenData("new-access", "new-refresh", expiresIn = 3600)
            } else {
                getCalls.incrementAndGet()
                if (request.token == "new-access") JSONObject().put("ok", true)
                else throw NiuKqiCloudError("unauthorized", httpCode = 401)
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 10_000L,
            refreshToken = "old-refresh",
        )
        val hooks = RecordingHooks()
        val errors = CopyOnWriteArrayList<Throwable>()
        val results = AtomicInteger(0)
        val threads = List(2) {
            Thread {
                try {
                    val result = NiuKqiCloudAuth.authenticatedRead(
                        session, readRequest(session), transport, { nowBase }, hooks = hooks,
                    )
                    if (result.getBoolean("ok")) results.incrementAndGet()
                } catch (t: Throwable) {
                    errors += t
                }
            }.also { it.start() }
        }
        assertTrue(refreshStarted.await(5, TimeUnit.SECONDS))
        Thread.sleep(150)
        allowRefresh.countDown()
        threads.forEach { it.join(5_000) }
        assertTrue(errors.toString(), errors.isEmpty())
        assertEquals(2, results.get())
        assertEquals(1, refreshCalls.get())
        assertEquals(2, getCalls.get())
        assertEquals(1, hooks.renewed.size)
        assertEquals("new-access", session.token)
    }

    @Test
    fun concurrentUnauthorizedResponsesCoalesceOneRefreshAndRetry() {
        val refreshCalls = AtomicInteger(0)
        val oldGetArrivals = CountDownLatch(2)
        val newGetCalls = AtomicInteger(0)
        val transport = FakeTransport { request ->
            if (request.form?.get("grant_type") == "refresh_token") {
                refreshCalls.incrementAndGet()
                tokenData("new-access", "new-refresh", expiresIn = 3600)
            } else if (request.token == "old-access") {
                oldGetArrivals.countDown()
                assertTrue(oldGetArrivals.await(5, TimeUnit.SECONDS))
                throw NiuKqiCloudError("unauthorized", httpCode = 401)
            } else {
                newGetCalls.incrementAndGet()
                JSONObject().put("ok", true)
            }
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
            refreshToken = "old-refresh",
        )
        val hooks = RecordingHooks()
        val errors = CopyOnWriteArrayList<Throwable>()
        val results = AtomicInteger(0)
        val threads = List(2) {
            Thread {
                try {
                    val result = NiuKqiCloudAuth.authenticatedRead(
                        session, readRequest(session), transport, { nowBase }, hooks = hooks,
                    )
                    if (result.getBoolean("ok")) results.incrementAndGet()
                } catch (t: Throwable) {
                    errors += t
                }
            }.also { it.start() }
        }
        threads.forEach { it.join(5_000) }
        assertTrue(errors.toString(), errors.isEmpty())
        assertEquals(2, results.get())
        assertEquals(1, refreshCalls.get())
        assertEquals(2, newGetCalls.get())
        assertEquals(1, hooks.renewed.size)
    }

    @Test
    fun staleTokenResponsesDoNotOverwriteCurrentCredentialsOrIdentity() {
        val session = NiuKqiCloudSession(
            "current-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
            refreshToken = "refresh",
        )
        val state = session.authState
        assertFalse(
            state.applyRenewal(
                expectedToken = "stale-access",
                token = "stale-response",
                refreshToken = "stale-refresh",
                replaceRefreshToken = false,
                expiresAt = nowBase,
            ),
        )
        assertEquals("current-access", session.token)
        assertEquals("refresh", session.refreshToken)
    }

    @Test
    fun baseRequestTokenIsIgnoredAndCurrentTokenUsedWithoutRefresh() {
        val session = NiuKqiCloudSession(
            "new-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase + 3_600_000L,
            refreshToken = "refresh",
        )
        val transport = FakeTransport { request ->
            assertEquals("new-access", request.token)
            JSONObject().put("ok", true)
        }
        val hooks = RecordingHooks()
        val outcome = NiuKqiCloudAuth.authenticatedRead(
            session,
            readRequest(session).copy(token = "old-access"),
            transport,
            { nowBase },
            hooks = hooks,
        )
        assertTrue(outcome.getBoolean("ok"))
        assertEquals(1, transport.requests.size)
        assertEquals("new-access", transport.requests.single().token)
        assertTrue(hooks.renewed.isEmpty())
    }

    @Test
    fun activeSessionIdentityIsStableAcrossRenewalAndUniquePerLogin() {
        val first = NiuKqiCloudSession("a", NiuKqiRegion.DOMESTIC, "app", nowBase + 10_000L)
        val second = NiuKqiCloudSession("a", NiuKqiRegion.DOMESTIC, "app", nowBase + 10_000L)
        assertNotEquals(first, second)
        assertNotEquals(first.sessionID, second.sessionID)
        assertTrue(
            first.authState.applyRenewal(
                expectedToken = "a",
                token = "b",
                refreshToken = null,
                replaceRefreshToken = false,
                expiresAt = Long.MAX_VALUE,
            ),
        )
        assertEquals(first, first)
        assertNotEquals(first, second)
        assertEquals("b", first.token)
        val rebound = first.copyForNewBinding()
        assertNotEquals(first, rebound)
        assertEquals("b", rebound.token)
        assertTrue(
            first.authState.applyRenewal(
                expectedToken = "b",
                token = "c",
                refreshToken = "new-refresh",
                replaceRefreshToken = true,
                expiresAt = Long.MAX_VALUE,
            ),
        )
        assertEquals("c", first.token)
        assertEquals("b", rebound.token)
    }

    @Test
    fun internalAuthDataClassesRedactSensitiveFieldsInToString() {
        val request = NiuKqiCloudRequest(
            method = "POST",
            url = "https://account.niu.com/v3/api/oauth2/token?sn=TEST0001",
            token = "secret-access-token",
            form = linkedMapOf(
                "refresh_token" to "secret-refresh-token",
                "password" to hash,
                "account" to "owner@example.test",
            ),
        )
        val credentials = NiuKqiCloudSessionCredentials(
            token = "secret-access-token",
            refreshToken = "secret-refresh-token",
            expiresAt = nowBase,
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val oauth = NiuKqiCloudOAuthToken(
            token = "secret-access-token",
            refreshToken = "secret-refresh-token",
            expiresAt = nowBase,
        )
        val stored = NiuKqiStoredLogin(
            mac = "aabbccddeeff",
            sn = "PRIVATE-SN",
            region = NiuKqiRegion.DOMESTIC,
            appId = "test-app",
            token = "secret-access-token",
            expiresAt = nowBase,
            refreshToken = "secret-refresh-token",
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        val texts = listOf(request, credentials, oauth, stored).map { it.toString() }
        val secrets = listOf(
            "secret-access-token", "secret-refresh-token", hash,
            "owner@example.test", "aabbccddeeff", "PRIVATE-SN", "TEST0001",
        )
        for (text in texts) {
            for (secret in secrets) {
                assertFalse("$text leaked $secret", text.contains(secret))
            }
        }
        assertTrue(texts[0].startsWith("NiuKqiCloudRequest("))
        assertTrue(texts[1].startsWith("NiuKqiCloudSessionCredentials("))
        assertTrue(texts[2].startsWith("NiuKqiCloudOAuthToken("))
        assertTrue(texts[3].startsWith("NiuKqiStoredLogin("))
    }

    @Test
    fun nonGetRequestIsNeverReplayedOrRenewed() {
        val transport = FakeTransport { request ->
            assertEquals("POST", request.method)
            JSONObject().put("ok", true)
        }
        val session = NiuKqiCloudSession(
            "old-access", NiuKqiRegion.DOMESTIC, "test-app", nowBase - 1L,
            refreshToken = "refresh",
        )
        val hooks = RecordingHooks()
        val result = NiuKqiCloudAuth.authenticatedRead(
            session,
            NiuKqiCloudRequest(method = "POST", url = "https://app-api.niu.com/v5/write"),
            transport,
            { nowBase },
            hooks = hooks,
        )
        assertTrue(result.getBoolean("ok"))
        assertEquals(1, transport.requests.size)
        assertEquals("old-access", transport.requests.single().token)
        assertEquals("old-access", session.token)
        assertTrue(hooks.renewed.isEmpty())
    }

    @Test
    fun loginRecordCodecReadsLegacyAndRoundTripsOptionalRenewalMaterial() {
        val legacy = ByteArrayOutputStream()
        DataOutputStream(legacy).use { stream ->
            stream.writeUTF("aabbccddeeff")
            stream.writeUTF("TEST0001")
            stream.writeUTF("DOMESTIC")
            stream.writeUTF("test-app")
            stream.writeUTF("legacy-token")
            stream.writeLong(nowBase + 60_000L)
        }
        val old = NiuKqiLoginRecordCodec.decode(legacy.toByteArray())
        assertNotNull(old)
        assertEquals("legacy-token", old!!.token)
        assertNull(old.refreshToken)
        assertNull(old.fallbackAccount)
        assertNull(old.fallbackPasswordHash)

        val record = NiuKqiStoredLogin(
            mac = "aabbccddeeff",
            sn = "TEST0001",
            region = NiuKqiRegion.OVERSEAS,
            appId = "test-app",
            token = "access",
            expiresAt = Long.MAX_VALUE,
            refreshToken = "refresh",
            fallbackAccount = "owner@example.test",
            fallbackPasswordHash = hash,
        )
        assertEquals(record, NiuKqiLoginRecordCodec.decode(NiuKqiLoginRecordCodec.encode(record)))
        val withoutFallback = record.copy(fallbackAccount = null, fallbackPasswordHash = null)
        val decoded = NiuKqiLoginRecordCodec.decode(NiuKqiLoginRecordCodec.encode(withoutFallback))
        assertEquals(withoutFallback, decoded)
        assertNull(decoded!!.fallbackAccount)
        assertNull(NiuKqiLoginRecordCodec.decode(ByteArray(0)))
        assertNull(NiuKqiLoginRecordCodec.decode(byteArrayOf(1, 2, 3)))
    }
}
