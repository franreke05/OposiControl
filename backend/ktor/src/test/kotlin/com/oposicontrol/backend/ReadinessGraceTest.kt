package com.oposicontrol.backend

import kotlin.test.Test
import kotlin.test.assertEquals

/** Margen de gracia de /health/ready: solo un TIMEOUT reciente se tolera; todo lo demas se comporta como antes. */
class ReadinessGraceTest {
    private var now = 0L
    private var next = "UP"
    private var probes = 0
    private val grace = ReadinessGrace(probe = { probes++; next }, graceMillis = 30_000, cacheMillis = 0, nowMillis = { now })

    @Test
    fun aTimeoutRightAfterAGoodProbeIsTolerated() {
        assertEquals("UP", grace.check())
        next = READINESS_TRANSIENT
        now = 29_000
        assertEquals("UP", grace.check())
    }

    @Test
    fun aSustainedTimeoutGoesDownOnceTheGraceIsOver() {
        assertEquals("UP", grace.check())
        next = READINESS_TRANSIENT
        now = 30_001
        assertEquals("DOWN", grace.check())
    }

    @Test
    fun aTimeoutWithNoPreviousGoodProbeIsDown() {
        next = READINESS_TRANSIENT
        assertEquals("DOWN", grace.check())
    }

    @Test
    fun aRejectedCredentialOrRefusedConnectionIsDownImmediately() {
        assertEquals("UP", grace.check())
        next = "DOWN"
        now = 1
        assertEquals("DOWN", grace.check())
        next = "UNKNOWN"
        assertEquals("UNKNOWN", grace.check())
    }

    @Test
    fun theGraceWindowRestartsWithEveryGoodProbe() {
        assertEquals("UP", grace.check())
        now = 25_000
        assertEquals("UP", grace.check())
        next = READINESS_TRANSIENT
        now = 50_000
        assertEquals("UP", grace.check())
    }

    @Test
    fun withinTheCacheWindowTheDependencyIsAskedOnlyOnce() {
        val cached = ReadinessGrace(probe = { probes++; next }, graceMillis = 90_000, cacheMillis = 30_000, nowMillis = { now })
        repeat(50) { assertEquals("UP", cached.check()) }
        now = 29_999
        next = "DOWN"
        assertEquals("UP", cached.check(), "dentro de la ventana se reutiliza la ultima respuesta")
        assertEquals(1, probes)
        now = 30_000
        assertEquals("DOWN", cached.check(), "pasada la ventana se vuelve a preguntar")
        assertEquals(2, probes)
    }

    @Test
    fun theProbeWithTheOldContractStillMapsATimeoutToDown() {
        assertEquals("UNKNOWN", checkSupabaseReachable(url = null, apiKey = "k"))
    }

    /** PS/B2: lo que lee `upstream_supabase_up` nunca sondea en el hilo que pregunta. */
    @Test
    fun theCachedAnswerNeverProbesInlineAndAsksForOneBackgroundRefreshWhenStale() {
        val launched = mutableListOf<Runnable>()
        val cached = ReadinessGrace(probe = { probes++; next }, graceMillis = 90_000, cacheMillis = 30_000, nowMillis = { now })

        // Sin sonda previa: UNKNOWN, cero sondas en linea y UNA sola sonda pedida aunque se pregunte muchas veces.
        repeat(5) { assertEquals("UNKNOWN", cached.cachedAnswer { launched += it }) }
        assertEquals(0, probes)
        assertEquals(1, launched.size)

        launched.single().run()
        assertEquals(1, probes)
        assertEquals("UP", cached.cachedAnswer { launched += it })
        assertEquals(1, launched.size, "dentro de la ventana no se pide otra sonda")

        now = 30_000
        next = "DOWN"
        assertEquals("UP", cached.cachedAnswer { launched += it }, "caducada: se publica la anterior mientras se refresca")
        assertEquals(2, launched.size)
        assertEquals(1, probes)
        launched.last().run()
        assertEquals("DOWN", cached.cachedAnswer { launched += it })
    }
}
