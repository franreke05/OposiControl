package com.oposicontrol.backend

import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SentryIssuesTest {
    private val body = """[
        {"title":"IOException: fallo de ana@example.com","level":"error","count":"12","lastSeen":"2026-12-23T10:00:00Z","project":{"slug":"oposicontrol-backend"}},
        {"level":"error"}
    ]"""

    @Test
    fun issuesAreSummarizedAndPersonalDataIsRedacted() {
        val issue = parseSentryIssues(body)!!.single()
        assertEquals("IOException: fallo de [redacted-email]", issue.titulo)
        assertEquals(12, issue.veces)
        assertEquals("oposicontrol-backend", issue.proyecto)
        assertEquals("2026-12-23T10:00:00Z", issue.ultimaVez)
        assertEquals(emptyList(), parseSentryIssues("[]"))
        assertNull(parseSentryIssues("""{"detail":"Invalid token"}"""), "un error de Sentry no es una lista vacia")
    }

    @Test
    fun theTokenTravelsInTheHeaderAndTheReadingIsCached() = withServer(200) { url, hits, seen ->
        var now = 0L
        val gateway = SentryIssuesGateway(url, "org-prueba", "token-sintetico", nowMillis = { now })
        assertEquals(1, gateway.read().issues?.size)
        gateway.read()
        assertEquals(1, hits.get())
        now = 60_000
        gateway.read()
        assertEquals(2, hits.get())
        assertEquals("Bearer token-sintetico", seen.first().second)
        assertFalse("token-sintetico" in seen.first().first)
        assertTrue(seen.first().first.startsWith("/api/0/organizations/org-prueba/issues/?project=-1&query=is%3Aunresolved"))
    }

    @Test
    fun aRejectedTokenIsNoReadingNotZeroErrors() = withServer(401) { url, _, _ ->
        assertEquals(SentryReading(configured = true, issues = null), SentryIssuesGateway(url, "org-prueba", "x").read())
    }

    @Test
    fun aStalledBodyDoesNotHangTheScreen() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val release = java.util.concurrent.CountDownLatch(1)
        server.createContext("/") { exchange ->
            exchange.sendResponseHeaders(200, 1_000)
            exchange.responseBody.write('['.code)
            exchange.responseBody.flush()
            release.await()
        }
        server.start()
        try {
            val started = System.nanoTime()
            val url = "http://127.0.0.1:${server.address.port}"
            assertNull(SentryIssuesGateway(url, "org-prueba", "x", requestTimeout = java.time.Duration.ofMillis(200)).read().issues)
            assertTrue(System.nanoTime() - started < 5_000_000_000)
        } finally {
            release.countDown()
            server.stop(0)
        }
    }

    @Test
    fun withoutCompleteConfigurationItSaysSo() {
        fun configured(vararg env: Pair<String, String>) = SentryIssuesGateway.fromEnvironment(env.toMap()::get) is SentryIssuesGateway
        assertFalse(configured())
        assertFalse(configured("SENTRY_API_TOKEN" to "x"))
        assertFalse(configured("SENTRY_API_TOKEN" to "x", "SENTRY_ORG" to "../otra"))
        assertFalse(configured("SENTRY_API_TOKEN" to "x", "SENTRY_ORG" to "org", "SENTRY_API_URL" to "http://sentry.io"))
        assertTrue(configured("SENTRY_API_TOKEN" to "x", "SENTRY_ORG" to "org", "SENTRY_API_URL" to "https://de.sentry.io"))
        assertEquals(SentryReading(configured = false), SentryIssuesGateway.fromEnvironment { null }.read())
    }

    private fun withServer(status: Int, test: (String, AtomicInteger, List<Pair<String, String?>>) -> Unit) {
        val hits = AtomicInteger()
        val seen = mutableListOf<Pair<String, String?>>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { exchange ->
            hits.incrementAndGet()
            seen += exchange.requestURI.toString() to exchange.requestHeaders.getFirst("Authorization")
            val bytes = body.toByteArray()
            exchange.sendResponseHeaders(status, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            test("http://127.0.0.1:${server.address.port}", hits, seen)
        } finally {
            server.stop(0)
        }
    }
}
