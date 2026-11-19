package com.oposicontrol.backend

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** PS/B5: caches locales (TTL corto, acotadas) y memoria de URLs firmadas. */
class LocalCachesTest {
    private var nowMillis = 0L
    private var now: Instant = Instant.parse("2026-11-19T10:00:00Z")

    @Test
    fun aTtlCacheServesTheValueUntilItExpiresAndKeepsNullAsAValue() {
        val cache = LocalTtlCache<String, String?>(ttlMillis = 60_000, maxEntries = 10, nowMillis = { nowMillis })
        var loads = 0
        assertNull(cache.getOrLoad("k") { loads++; null })
        assertNull(cache.getOrLoad("k") { loads++; "otro" })
        assertEquals(1, loads, "un null guardado es un acierto, no un fallo")
        nowMillis = 60_000
        assertEquals("otro", cache.getOrLoad("k") { loads++; "otro" })
        assertEquals(2, loads)
    }

    @Test
    fun aFailedLoadIsNeverCached() {
        val cache = LocalTtlCache<String, Int>(ttlMillis = 60_000, maxEntries = 10, nowMillis = { nowMillis })
        assertFailsWith<IllegalStateException> { cache.getOrLoad("k") { error("upstream") } }
        assertEquals(7, cache.getOrLoad("k") { 7 })
    }

    @Test
    fun aTtlCacheStaysBounded() {
        val cache = LocalTtlCache<Int, Int>(ttlMillis = 60_000, maxEntries = 3, nowMillis = { nowMillis })
        repeat(10) { cache.put(it, it) }
        assertTrue(cache.size() <= 3)
    }

    @Test
    fun aSignedUrlIsReusedWhileEnoughOfItsLifeRemainsAndOnlyMissingPathsAreSigned() {
        val memo = SignedUrlMemo(minRemainingFraction = 1.0 / 6.0, clock = { now })
        val signedBatches = mutableListOf<Collection<String>>()
        val sign = { paths: Collection<String> -> signedBatches += paths.toList(); paths.associateWith { "url:$it@$now" } }

        val first = memo.signAll("b", listOf("a.png", "b.png"), 3600, sign)
        now = now.plusSeconds(49 * 60L) // quedan 11 min > 10 min: se reutiliza
        val second = memo.signAll("b", listOf("a.png", "b.png", "c.png"), 3600, sign)

        assertEquals(first["a.png"], second["a.png"])
        assertEquals<List<Collection<String>>>(listOf(listOf("a.png", "b.png"), listOf("c.png")), signedBatches.toList())
        assertEquals(Instant.parse("2026-11-19T11:00:00Z"), second["a.png"]?.expiresAt, "la caducidad es la real, no now + ttl")

        now = now.plusSeconds(60L + 1) // quedan < 10 min: se vuelve a firmar
        val third = memo.signAll("b", listOf("a.png"), 3600, sign)
        assertTrue(third["a.png"] != first["a.png"])
        assertEquals(3, signedBatches.size)
    }

    @Test
    fun aPathStorageCouldNotSignIsNullAndNotCached() {
        val memo = SignedUrlMemo(minRemainingFraction = 0.5, clock = { now })
        var calls = 0
        val result = memo.signAll("b", listOf("x"), 300) { calls++; emptyMap() }
        assertNull(result["x"])
        memo.signAll("b", listOf("x"), 300) { calls++; emptyMap() }
        assertEquals(2, calls)
    }

    @Test
    fun theTtlIsPartOfTheKey() {
        val memo = SignedUrlMemo(minRemainingFraction = 0.5, clock = { now })
        var calls = 0
        memo.signOne("b", "p", 300) { calls++; "u300" }
        assertEquals("u3600", memo.signOne("b", "p", 3600) { calls++; "u3600" }.url)
        assertEquals("u300", memo.signOne("b", "p", 300) { calls++; "nuevo" }.url)
        assertEquals(2, calls)
    }
}
