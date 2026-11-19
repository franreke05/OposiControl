package com.oposicontrol.backend

import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.statement.bodyAsText
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.serialization.kotlinx.json.json
import io.ktor.server.application.install
import io.ktor.server.plugins.contentnegotiation.ContentNegotiation
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import kotlinx.serialization.Serializable
import java.net.http.HttpRequest
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** PS/B8 (FA59): ETag de contenido y 304 en las lecturas repetidas de la app; `immutable` en las subidas con ruta de contenido. */
class ContentEtagTest {
    @Serializable
    private data class Page(val items: List<String>, val nextCursor: String? = null)

    @Test
    fun theSamePageAnswers304WithTheEtagAndADifferentPageA200() = testApplication {
        var items = listOf("a", "b")
        application {
            install(ContentNegotiation) { json() }
            routing { get("/p") { call.respondWithContentEtag(Page(items), PRIVATE_MAX_AGE_60) } }
        }

        val first = client.get("/p")
        val etag = first.headers[HttpHeaders.ETag]
        assertEquals(HttpStatusCode.OK, first.status)
        assertEquals("private, max-age=60", first.headers[HttpHeaders.CacheControl])
        assertTrue(etag != null && etag.startsWith("\"c-") && etag.endsWith("\""), "ETag fuerte entre comillas: $etag")

        val again = client.get("/p") { header(HttpHeaders.IfNoneMatch, etag) }
        assertEquals(HttpStatusCode.NotModified, again.status)
        assertEquals("", again.bodyAsText())
        assertEquals(etag, again.headers[HttpHeaders.ETag])

        // W/ y listas valen (RFC 9110, misma regla que ifNoneMatchMatches).
        assertEquals(HttpStatusCode.NotModified, client.get("/p") { header(HttpHeaders.IfNoneMatch, "\"x\", W/$etag") }.status)

        items = listOf("a", "c")
        val changed = client.get("/p") { header(HttpHeaders.IfNoneMatch, etag) }
        assertEquals(HttpStatusCode.OK, changed.status)
        assertNotEquals(etag, changed.headers[HttpHeaders.ETag])
        assertTrue("\"c\"" in changed.bodyAsText())
    }

    @Test
    fun theEtagChangesWithTheContentAndOnlyWithIt() {
        assertEquals(contentEtag("{\"a\":1}"), contentEtag("{\"a\":1}"))
        assertNotEquals(contentEtag("{\"a\":1}"), contentEtag("{\"a\":2}"))
    }

    @Test
    fun anImmutableUploadSendsTheCacheControlAndANormalOneDoesNot() {
        val sent = CopyOnWriteArrayList<HttpRequest>()
        val transport = SupabaseRequestTransport.forTesting(
            baseUrl = "https://stub.supabase.test",
            secretKey = "stub-key",
            client = V1StubHttpClient(sent::add) { V1StubResponse(200, "{}") },
        )

        transport.storagePut("avatars", "u/abc.jpg", byteArrayOf(1), "image/jpeg", upsert = true, cacheControl = IMMUTABLE_OBJECT_CACHE_CONTROL)
        transport.storagePut("b", "p.txt", byteArrayOf(1), "text/plain")

        assertEquals("max-age=31536000, immutable", sent[0].headers().firstValue("cache-control").orElse(null))
        assertNull(sent[1].headers().firstValue("cache-control").orElse(null))
    }
}
