package com.oposicontrol.backend

import com.auth0.jwt.JWT
import com.auth0.jwt.algorithms.Algorithm
import com.sun.net.httpserver.HttpServer
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.serialization.kotlinx.json.json
import io.ktor.server.application.install
import io.ktor.server.auth.Authentication
import io.ktor.server.auth.UserIdPrincipal
import io.ktor.server.auth.authenticate
import io.ktor.server.auth.bearer
import io.ktor.server.plugins.contentnegotiation.ContentNegotiation
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import kotlinx.serialization.json.Json
import java.math.BigInteger
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.Date
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * SEC-V1-10: deny-list de sesiones. Un access token revocado (logout, contrasena cambiada, baja) deja de verificar en el
 * acto (401); si la lista no responde, el verificador falla CERRADO (IOException -> 503), igual que el limitador.
 */
class SessionRevocationTest {
    private val uid = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private val json = Json { ignoreUnknownKeys = true }
    private val key: KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()

    private val server: HttpServer = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0).apply {
        createContext("/auth/v1/.well-known/jwks.json") { exchange ->
            val w = (key.public as ECPublicKey).w
            val bytes = """{"keys":[{"kty":"EC","crv":"P-256","kid":"k1","x":"${b64(w.affineX)}","y":"${b64(w.affineY)}"}]}""".toByteArray()
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
            exchange.close()
        }
        start()
    }
    private val baseUrl = "http://${server.address.address.hostAddress}:${server.address.port}"

    @AfterTest
    fun stop() = server.stop(0)

    private fun b64(v: BigInteger): String {
        val raw = v.toByteArray().let { if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else it }
        val padded = ByteArray(32).also { raw.copyInto(it, 32 - raw.size) }
        return Base64.getUrlEncoder().withoutPadding().encodeToString(padded)
    }

    private fun token(sessionId: String?, issuedAtSeconds: Long, subject: String = uid): String =
        JWT.create().withKeyId("k1").withIssuer("$baseUrl/auth/v1").withAudience("authenticated").withSubject(subject)
            .withIssuedAt(Date(issuedAtSeconds * 1_000))
            .withExpiresAt(Date(System.currentTimeMillis() + 3_600_000))
            .apply { if (sessionId != null) withClaim("session_id", sessionId) }
            .sign(Algorithm.ECDSA256(key.public as ECPublicKey, key.private as ECPrivateKey))

    private fun verifier(store: SessionRevocationStore?) =
        SupabaseJwtVerifier(baseUrl, json, HttpClient.newHttpClient(), revocationCheck = store?.let { it::isRevoked })

    private val nowSeconds get() = System.currentTimeMillis() / 1_000

    @Test
    fun aRevokedSessionIsRejectedAndOtherSessionsOfTheSameUserAreNot() {
        val store = InMemorySessionRevocationStore()
        val verifier = verifier(store)
        val mine = token("s-1", nowSeconds - 10)
        val other = token("s-2", nowSeconds - 10)
        assertEquals(uid, verifier.subFrom(mine))
        assertEquals("s-1", verifier.claimsFrom(mine).sessionId)

        store.revokeSession("s-1", ttlSeconds = 600)

        assertIs<JwtRejectedException>(assertFailsWith<IllegalStateException> { verifier.subFrom(mine) })
        assertEquals(uid, verifier.subFrom(other))
    }

    @Test
    fun aUserCutoffRejectsEveryTokenIssuedBeforeItAndAcceptsNewOnes() {
        val store = InMemorySessionRevocationStore()
        val verifier = verifier(store)
        val cutoff = nowSeconds
        store.revokeUserTokensIssuedBefore(uid, cutoff, ttlSeconds = 600)

        assertFailsWith<JwtRejectedException> { verifier.claimsFrom(token("s-1", cutoff - 5)) }
        assertFailsWith<JwtRejectedException> { verifier.claimsFrom(token(null, cutoff - 5)) }
        assertEquals(uid, verifier.subFrom(token("s-3", cutoff)))
        // Otro usuario no se ve afectado.
        val someoneElse = "11111111-2222-4333-8444-555555555555"
        assertEquals(someoneElse, verifier.subFrom(token("s-9", cutoff - 5, subject = someoneElse)))
    }

    @Test
    fun anUnavailableListFailsClosedAsIOExceptionNever401() {
        val down = object : SessionRevocationStore {
            override fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?): Boolean =
                throw java.io.IOException("session revocation store unavailable (check)")
            override fun revokeSession(sessionId: String, ttlSeconds: Long) = Unit
            override fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long) = Unit
        }
        assertFailsWith<java.io.IOException> { verifier(down).claimsFrom(token("s-1", nowSeconds)) }
    }

    @Test
    fun aForgedTokenNeverReachesTheList() {
        var checks = 0
        val counting = object : SessionRevocationStore {
            override fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?): Boolean { checks++; return false }
            override fun revokeSession(sessionId: String, ttlSeconds: Long) = Unit
            override fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long) = Unit
        }
        val other = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val forged = JWT.create().withKeyId("k1").withIssuer("$baseUrl/auth/v1").withAudience("authenticated").withSubject(uid)
            .withExpiresAt(Date(System.currentTimeMillis() + 60_000)).withClaim("session_id", "s-1")
            .sign(Algorithm.ECDSA256(other.public as ECPublicKey, other.private as ECPrivateKey))
        assertFailsWith<Exception> { verifier(counting).claimsFrom(forged) }
        assertEquals(0, checks)
    }

    @Test
    fun revokeAccessTokenUsesTheRemainingLifetimeAndTheUserWideCutoff() {
        var clock = 1_000_000_000L
        val store = InMemorySessionRevocationStore { clock }
        val now = clock / 1_000
        store.revokeAccessToken(AccessTokenRevocationClaims(uid, "s-1", now + 120), userWide = true, nowEpochSeconds = now, maxLifetimeSeconds = 3_600)

        assertTrue(store.isRevoked("s-1", uid, now + 1))
        assertTrue(store.isRevoked("s-other", uid, now - 1), "logout global: tokens anteriores del usuario")
        assertFalse(store.isRevoked("s-other", uid, now), "un login posterior vale")
        // La sesion caduca con el token (+ margen); el corte de usuario dura la vida maxima de un token.
        clock += (120 + 61) * 1_000L
        assertFalse(store.isRevoked("s-1", uid, now + 1))
        assertTrue(store.isRevoked("s-other", uid, now - 1))
        clock += 3_600 * 1_000L
        assertFalse(store.isRevoked("s-other", uid, now - 1))
    }

    @Test
    fun theStoreFollowsTheLimiterModeOfEachProfile() {
        val urls = mutableListOf<String>()
        val fake: (String) -> SessionRevocationStore = { url -> urls += url; InMemorySessionRevocationStore() }
        val botEnv = mapOf("AUTH_RATE_LIMIT_MODE" to "valkey", "VALKEY_URL" to "redis://bot")
        val controlEnv = mapOf("ADMIN_RATE_LIMIT_MODE" to "valkey", "ADMIN_RATE_LIMIT_VALKEY_URL" to "redis://control")
        sessionRevocationStoreFromEnvironment(ServerProfile.BOT, botEnv::get, fake)
        sessionRevocationStoreFromEnvironment(ServerProfile.CONTROL, controlEnv::get, fake)
        assertEquals(listOf("redis://bot", "redis://control"), urls)
        assertIs<InMemorySessionRevocationStore>(sessionRevocationStoreFromEnvironment(ServerProfile.BOT, mapOf("AUTH_RATE_LIMIT_MODE" to "memory")::get, fake))
        assertNull(sessionRevocationStoreFromEnvironment(ServerProfile.CONTROL, emptyMap<String, String>()::get, fake))
        assertEquals(DEFAULT_JWT_MAX_LIFETIME_SECONDS, jwtMaxLifetimeSeconds(emptyMap<String, String>()::get))
        assertEquals(7_200, jwtMaxLifetimeSeconds(mapOf(JWT_MAX_LIFETIME_SECONDS_ENV to "7200")::get))
    }

    /** SI-1.4: modo valkey sin URL no arranca sin deny-list en silencio (antes devolvia null). */
    @Test
    fun valkeyModeWithoutUrlFailsInsteadOfReturningNoStore() {
        val fake: (String) -> SessionRevocationStore = { error("must not be built without a URL") }
        val control = assertFailsWith<IllegalStateException> {
            sessionRevocationStoreFromEnvironment(ServerProfile.CONTROL, mapOf("ADMIN_RATE_LIMIT_MODE" to "valkey")::get, fake)
        }
        assertTrue(control.message.orEmpty().contains("ADMIN_RATE_LIMIT_VALKEY_URL"), control.message)
        val bot = assertFailsWith<IllegalStateException> {
            sessionRevocationStoreFromEnvironment(ServerProfile.BOT, mapOf("AUTH_RATE_LIMIT_MODE" to "valkey", "VALKEY_URL" to "  ")::get, fake)
        }
        assertTrue(bot.message.orEmpty().contains("VALKEY_URL"), bot.message)
    }

    // ---------------- logout ----------------

    private class LogoutGateway : OposiBotsAuthGateway by NoAuthGateway {
        var logouts = 0
        override suspend fun logout(accessToken: String, context: OposiBotsAuthContext) { logouts++ }
    }

    private fun logoutRuntime(store: SessionRevocationStore, gateway: OposiBotsAuthGateway): OposiBotsAuthRuntime {
        val env = CanonicalTestEnv()
        val v = verifier(store)
        val resolver = CanonicalIdentityResolver(v::subFrom, { id -> CanonicalUserIdentity(id, AccountStatus.ACTIVA, true) }, v::claimsFrom)
        return OposiBotsAuthRuntime(
            configuration = testCanonicalConfiguration(),
            gateway = gateway,
            rateLimiter = TestAllowAllLimiter,
            json = testJson,
            canonical = CanonicalProfileRuntime(resolver, env.profiles, env.deletion, LegacyProfileAdapter(env.profiles, null, env.specialties), null),
            accessRequestMailGuard = NoAccessRequestsMailGuard,
            sessionRevocations = store,
        )
    }

    @Test
    fun logoutRevokesTheSessionBeforeGoTrueAndTheTokenStopsVerifying() = testApplication {
        val store = InMemorySessionRevocationStore()
        val gateway = LogoutGateway()
        val runtime = logoutRuntime(store, gateway)
        application {
            install(ContentNegotiation) { json(testJson) }
            installRequestCorrelation()
            installBackendStatusPages()
            routing { oposiBotsAuthRoutes(runtime) }
        }
        val access = token("s-logout", nowSeconds - 1)
        val response = client.post("/v1/auth/logout") { header(HttpHeaders.Authorization, "Bearer $access") }

        assertEquals(HttpStatusCode.NoContent, response.status, response.bodyAsText())
        assertEquals(1, gateway.logouts)
        assertFailsWith<JwtRejectedException> { verifier(store).claimsFrom(access) }
        // Repetir el logout con el token ya revocado no falla: sigue a GoTrue como siempre.
        assertEquals(HttpStatusCode.NoContent, client.post("/v1/auth/logout") { header(HttpHeaders.Authorization, "Bearer $access") }.status)
    }

    @Test
    fun logoutWithTheListDownIs503AndGoTrueIsNotCalled() = testApplication {
        val down = object : SessionRevocationStore {
            override fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?) = false
            override fun revokeSession(sessionId: String, ttlSeconds: Long) = throw java.io.IOException("down")
            override fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long) = throw java.io.IOException("down")
        }
        val gateway = LogoutGateway()
        val runtime = logoutRuntime(down, gateway)
        application {
            install(ContentNegotiation) { json(testJson) }
            installRequestCorrelation()
            installBackendStatusPages()
            routing { oposiBotsAuthRoutes(runtime) }
        }
        val response = client.post("/v1/auth/logout") { header(HttpHeaders.Authorization, "Bearer ${token("s-1", nowSeconds)}") }
        assertEquals(HttpStatusCode.ServiceUnavailable, response.status)
        assertEquals(0, gateway.logouts)
    }

    // ---------------- baja de cuenta (control) ----------------

    private val superActor = "5a5a5a5a-0000-4000-8000-000000000001"
    private val target = "5a5a5a5a-0000-4000-8000-000000000003"
    private val roleSuper = "aaaaaaaa-0000-4000-8000-00000000000a"

    private fun adminGateway(sent: MutableList<HttpRequest>) = AdminV1Gateway.forTesting(
        supabaseUrl = "https://stub.supabase.test",
        serviceRoleKey = "stub-key",
        json = Json { ignoreUnknownKeys = true },
        client = V1StubHttpClient(sent::add) { uri ->
            when {
                "/rest/v1/roles_app" in uri -> V1StubResponse(200, """[{"id":"$roleSuper","codigo":"superadmin","nombre":"Superadmin"}]""")
                "/rest/v1/roles_usuario" in uri ->
                    V1StubResponse(200, if ("usuario_id=eq.$superActor" in uri) """[{"rol_id":"$roleSuper"}]""" else "[]")
                "/rest/v1/auditoria_log" in uri -> V1StubResponse(201, "")
                "/rest/v1/perfiles_usuario" in uri -> V1StubResponse(200, """[{"usuario_id":"$target","estado_cuenta":"activa"}]""")
                else -> V1StubResponse(200, "[]")
            }
        },
    )

    @Test
    fun blockingAnAccountRevokesItsLiveTokens() = testApplication {
        val store = InMemorySessionRevocationStore()
        val sent = CopyOnWriteArrayList<HttpRequest>()
        application {
            install(ContentNegotiation) { json(Json { ignoreUnknownKeys = true; explicitNulls = false }) }
            installRequestCorrelation()
            installBackendStatusPages()
            install(Authentication) { bearer("gateway-auth") { authenticate { UserIdPrincipal(it.token) } } }
            routing { authenticate("gateway-auth") { installAdminAuditActor(); adminV1Routes(adminGateway(sent), null, store) } }
        }
        val response = client.post("/api/v1/admin/usuarios/$target/estado-cuenta") {
            header(HttpHeaders.Authorization, "Bearer $superActor")
            contentType(ContentType.Application.Json)
            setBody("""{"estado":"bloqueada","motivo":"Uso indebido."}""")
        }
        assertEquals(HttpStatusCode.OK, response.status, response.bodyAsText())
        assertTrue(store.isRevoked(null, target, nowSeconds - 1))
        assertFalse(store.isRevoked(null, superActor, nowSeconds - 1))
    }
}
