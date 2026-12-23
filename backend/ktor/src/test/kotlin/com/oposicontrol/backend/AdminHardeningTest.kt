package com.oposicontrol.backend

import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.server.application.install
import io.ktor.server.auth.Authentication
import io.ktor.server.auth.UserIdPrincipal
import io.ktor.server.auth.authenticate
import io.ktor.server.auth.bearer
import io.ktor.server.plugins.contentnegotiation.ContentNegotiation
import io.ktor.server.request.receive
import io.ktor.server.response.respond
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.routing
import io.ktor.server.testing.ApplicationTestBuilder
import io.ktor.server.testing.testApplication
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** C4: blindaje del plano admin sin MFA (lista de IPs opcional y JSON estricto en las escrituras). */
class AdminHardeningTest {
    @Serializable
    data class Body(val nombre: String, val nota: String? = null)

    /** Mismo montaje que produccion: Json laxo de la aplicacion y, en `gateway-auth`, IPs + Json estricto. */
    private fun ApplicationTestBuilder.adminApp(allowlist: AdminIpAllowlist = AdminIpAllowlist.DISABLED) {
        application {
            install(ContentNegotiation) { register(ContentType.Application.Json, AdminAwareJsonConverter(Json { ignoreUnknownKeys = true; explicitNulls = false })) }
            installRequestCorrelation()
            installBackendStatusPages()
            install(Authentication) { bearer("gateway-auth") { authenticate { UserIdPrincipal(it.token) } } }
            routing {
                post("/api/v1/app/eco") { call.respond(call.receive<Body>()) }
                authenticate("gateway-auth") {
                    install(AdminIpAllowlistPlugin) { this.allowlist = allowlist }
                    strictAdminJsonBodies()
                    post("/api/v1/admin/eco") { call.respond(call.receive<Body>()) }
                    get("/api/v1/admin/ping") { call.respond(Body("pong")) }
                }
            }
        }
    }

    @Test
    fun anAdminWriteWithAnUnknownFieldIs400ValidationNamingTheField() = testApplication {
        adminApp()
        val strict = client.post("/api/v1/admin/eco") {
            header(HttpHeaders.Authorization, "Bearer admin")
            contentType(ContentType.Application.Json)
            setBody("""{"nombre":"x","es_admin":true}""")
        }
        assertEquals(HttpStatusCode.BadRequest, strict.status, strict.bodyAsText())
        val body = strict.bodyAsText()
        assertTrue("VALIDATION" in body && "UNKNOWN_FIELD" in body && "es_admin" in body, body)

        // Lo declarado sigue pasando, y la respuesta se codifica igual (sin nulos explicitos).
        val ok = client.post("/api/v1/admin/eco") {
            header(HttpHeaders.Authorization, "Bearer admin")
            contentType(ContentType.Application.Json)
            setBody("""{"nombre":"x"}""")
        }
        assertEquals(HttpStatusCode.OK, ok.status)
        assertEquals("""{"nombre":"x"}""", ok.bodyAsText())

        // Fuera del plano admin el Json sigue siendo laxo (la app no cambia).
        val app = client.post("/api/v1/app/eco") {
            contentType(ContentType.Application.Json)
            setBody("""{"nombre":"x","extra":1}""")
        }
        assertEquals(HttpStatusCode.OK, app.status)

        // Un nombre de campo raro no se repite tal cual.
        val weird = client.post("/api/v1/admin/eco") {
            header(HttpHeaders.Authorization, "Bearer admin")
            contentType(ContentType.Application.Json)
            setBody("""{"nombre":"x","<script>":1}""")
        }
        assertEquals(HttpStatusCode.BadRequest, weird.status)
        assertFalse("<script>" in weird.bodyAsText(), weird.bodyAsText())
    }

    @Test
    fun theAllowlistParsesIpsAndCidrsAndFailsTheStartOnGarbage() {
        val allow = AdminIpAllowlist.fromEnvironment(
            mapOf(ADMIN_IP_ALLOWLIST_ENV to "203.0.113.4, 198.51.100.0/24 ,2001:db8::/32", ADMIN_TRUSTED_PROXY_HOSTS_ENV to "172.18.0.1")::get,
        )
        assertTrue(allow.enabled)
        assertTrue(allow.allows("203.0.113.4"))
        assertFalse(allow.allows("203.0.113.5"))
        assertTrue(allow.allows("198.51.100.200"))
        assertFalse(allow.allows("198.51.101.1"))
        assertTrue(allow.allows("2001:db8:abcd::1"))
        assertFalse(allow.allows("2001:db9::1"))
        assertTrue(allow.allows("::ffff:198.51.100.7"), "IPv4 mapeada = su IPv4")
        assertFalse(allow.allows("not-an-ip"))
        assertFalse(AdminIpAllowlist.fromEnvironment(emptyMap<String, String>()::get).enabled)
        assertFalse(AdminIpAllowlist.fromEnvironment(mapOf(ADMIN_IP_ALLOWLIST_ENV to "  ")::get).enabled)
        listOf("10.0.0.0/33", "example.com", "10.0.0.1/x", "1.2.3").forEach { bad ->
            assertFailsWith<IllegalStateException>(bad) { AdminIpAllowlist.fromEnvironment(mapOf(ADMIN_IP_ALLOWLIST_ENV to bad)::get) }
        }
    }

    @Test
    fun forwardedForIsOnlyTrustedFromTheConfiguredProxy() {
        val allow = AdminIpAllowlist.fromEnvironment(mapOf(ADMIN_IP_ALLOWLIST_ENV to "203.0.113.4", ADMIN_TRUSTED_PROXY_HOSTS_ENV to "172.18.0.1")::get)
        assertEquals("203.0.113.4", allow.clientIp("172.18.0.1", "1.1.1.1, 203.0.113.4"))
        assertEquals("10.9.9.9", allow.clientIp("10.9.9.9", "203.0.113.4"), "un par cualquiera no puede elegir su IP")
        assertEquals("172.18.0.1", allow.clientIp("172.18.0.1", "basura"))
    }

    @Test
    fun aDisabledAllowlistLetsEverythingThroughAndAnEnabledOneRejectsWith403() = testApplication {
        // El motor de pruebas reporta el par como `localhost`/127.0.0.1: la lista activa sin el loopback lo rechaza.
        val blocking = AdminIpAllowlist.fromEnvironment(mapOf(ADMIN_IP_ALLOWLIST_ENV to "203.0.113.4")::get)
        adminApp(blocking)
        val denied = client.get("/api/v1/admin/ping") { header(HttpHeaders.Authorization, "Bearer admin") }
        assertEquals(HttpStatusCode.Forbidden, denied.status, denied.bodyAsText())
        assertTrue("ADMIN_IP_NOT_ALLOWED" in denied.bodyAsText(), denied.bodyAsText())
        // Fuera del plano admin no aplica.
        assertEquals(HttpStatusCode.OK, client.post("/api/v1/app/eco") { contentType(ContentType.Application.Json); setBody("""{"nombre":"x"}""") }.status)
    }

    @Test
    fun aDisabledAllowlistChangesNothing() = testApplication {
        adminApp()
        assertEquals(HttpStatusCode.OK, client.get("/api/v1/admin/ping") { header(HttpHeaders.Authorization, "Bearer admin") }.status)
    }
}
