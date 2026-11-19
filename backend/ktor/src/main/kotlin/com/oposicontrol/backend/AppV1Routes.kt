package com.oposicontrol.backend

import com.auth0.jwt.JWT
import com.auth0.jwt.algorithms.Algorithm
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.call
import io.ktor.server.request.receive
import io.ktor.server.response.respond
import io.ktor.server.routing.Route
import io.ktor.server.routing.get
import io.ktor.server.routing.post
import io.ktor.server.routing.route
import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.math.BigInteger
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.time.Instant
import java.util.Base64

class AppUnauthorized(message: String) : RuntimeException(message)

class AppForbidden(message: String) : RuntimeException(message)

/**
 * MASTER-API-010: un intento ajeno o inexistente es 404 ATTEMPT_NOT_FOUND (no revela si existe), nunca 401: la sesion
 * del llamador es valida y un 401 hacia que el cliente la diera por caducada y cerrara sesion.
 */
internal fun attemptNotOwned(): BackendDomainException = CanonicalErrorCode.ATTEMPT_NOT_FOUND.exception()

/**
 * GATE SLICE 3 (F-01 / F-02): rechazo de `POST /examenes/{id}/iniciar` y `POST /intentos/{id}/responder`. No recibe el
 * gateway, el verificador ni la llamada: por construccion no puede autenticar contra upstream, leer el cuerpo ni escribir.
 * `iniciar` insertaba `intentos_examen` comprobando solo activo/publicado (nunca EntitlementPolicy, D7-25) y `responder`
 * devolvia `esCorrecta`/`opcionCorrectaId` al momento contra el examen vivo. Las sucesoras aplican la politica, congelan el
 * conjunto y ocultan la correccion hasta finalizar.
 */
internal fun rejectLegacyAttemptRoute(): Nothing {
    throw BackendDomainException(
        "LEGACY_ATTEMPT_ROUTE_RETIRED",
        HttpStatusCode.Gone,
        "Esta ruta de examen antigua esta retirada. Usa POST /api/v1/app/examenes/{examId}/intentos para empezar o reanudar " +
            "un intento y PUT /api/v1/app/intentos/{attemptId}/respuestas/{preguntaId} para responder.",
    )
}

/** MASTER6-API-006: vocabulario del CHECK vivo `feedback_pregunta_tipo_feedback_check` (baseline). */
internal val FEEDBACK_TYPES: Set<String> =
    setOf("mal_redactada", "respuesta_incorrecta", "explicacion_insuficiente", "fuente_dudosa", "recurso_roto", "otro")

/** MASTER6-API-006: tope de `descripcion` del feedback de pregunta, en puntos de codigo (el valor que fijo la auditoria). */
internal const val FEEDBACK_DESCRIPTION_MAX = 2_000

/** PS/B8: columnas de `examenes` que lee la lista de la app (`toExamenDto` + `comunidadCodigos`); comprobadas en MAIN. */
private const val APP_EXAMEN_LIST_COLUMNS = "id,titulo,descripcion,tipo_examen,tipo_acceso,total_preguntas,anio,comunidad_id"

/** MASTER-SEC-007: limites de `POST /api/v1/app/eventos`. */
internal const val EVENT_TEXT_MAX = 100
internal const val EVENT_IDEMPOTENCY_KEY_MAX = 200
internal const val EVENT_PROPERTIES_MAX_BYTES = 8 * 1_024

/**
 * [identityResolver] (SLICE 1, obligacion de corte de SLICE 0): con el, toda ruta legacy de `/api/v1/app` con JWT pasa
 * por `activeIdentity` (deny-by-default): solo una cuenta `activa` explicita opera; bloqueada / eliminacion pendiente /
 * desconocida / sin perfil -> 403. Para una cuenta activa la respuesta no cambia. `null` solo en pruebas aisladas.
 */
internal fun Route.appV1Routes(
    gateway: AppV1Gateway,
    verifier: SupabaseJwtVerifier,
    allowDevUser: Boolean,
    identityResolver: CanonicalIdentityResolver? = null,
    /** V1: almacen de idempotencia de `POST /feedback/pregunta` (D5-15). `null` = sin deduplicacion (pruebas aisladas); en produccion lo cablea Application. */
    idempotency: IdempotencyStore? = null,
    /** V1 (E2-V1-R01): limitador por usuario de `POST /feedback/pregunta`. `null` = sin limite (pruebas aisladas). */
    limiter: OposiBotsAuthRateLimiter? = null,
) {
    route("/api/v1/app") {
        get("/home") {
            call.respond(gateway.home(call.usuarioId(verifier, allowDevUser, identityResolver)))
        }.legacyRoute(LegacyEndpoints.APP_HOME)
        // SLICE 2: `GET /examenes` (D2-01) y `GET /examenes/{examId}` (D2-02) viven ahora en [catalogRoutes] con el cable
        // canonico (paginado, sin cuerpos de pregunta). Los metodos del gateway `listExamenes` / `examenDetalle` se
        // conservan: `home` y los flujos de intento de SLICE 3 aun los usan.
        // GATE SLICE 3 (F-01 / F-02): RETIRADAS. 410 antes de autenticar, leer el cuerpo o tocar upstream; siguen montadas y
        // contadas (`legacyRoute`) hasta tener cero trafico. Sucesoras: D2-03 y D2-09 en [attemptRoutes].
        post("/examenes/{id}/iniciar") { rejectLegacyAttemptRoute() }.legacyRoute(LegacyEndpoints.APP_INICIAR)
        post("/intentos/{id}/responder") { rejectLegacyAttemptRoute() }.legacyRoute(LegacyEndpoints.APP_RESPONDER)
        // SLICE 3: `POST /intentos/{attemptId}/finalizar` (D2-10) vive ahora en [attemptRoutes] con el cable canonico
        // (`AttemptResult`) y una RPC atomica. La URL es la misma, asi que la ruta legacy no puede convivir con ella.
        get("/estadisticas") {
            call.respond(AppEstadisticasResponse(gateway.estadisticas(call.usuarioId(verifier, allowDevUser, identityResolver))))
        }.legacyRoute(LegacyEndpoints.APP_ESTADISTICAS)
        get("/commercial/catalog") {
            call.usuarioId(verifier, allowDevUser, identityResolver)
            call.respond(gateway.commercialCatalog())
        }.legacyRoute(LegacyEndpoints.APP_COMMERCIAL_CATALOG)
        get("/commercial/purchases") {
            call.respond(gateway.commercialPurchases(call.usuarioId(verifier, allowDevUser, identityResolver)))
        }.legacyRoute(LegacyEndpoints.APP_COMMERCIAL_PURCHASES)
        get("/commercial/subscriptions") {
            call.respond(gateway.commercialSubscriptions(call.usuarioId(verifier, allowDevUser, identityResolver)))
        }.legacyRoute(LegacyEndpoints.APP_COMMERCIAL_SUBSCRIPTIONS)
        // D2-05, DEPRECATED (FA29: superseded by D3-16 `GET /retos/hoy`; no live caller in OposiBot or OC). Kept for an installed old build: the row is the
        // caller's row of TODAY in the server zone (configuracion_v1.zona_horaria) and segment, read by the database (app_legacy_daily_challenge), never the JVM date.
        get("/reto-diario") {
            call.respond(AppRetoResponse(gateway.retoDiario(call.usuarioId(verifier, allowDevUser, identityResolver))))
        }
        // V1 (E3, Reportar): una repeticion tras un resultado desconocido NO crea un segundo reporte. Con `Idempotency-Key` (UUID, opcional para no romper a los clientes
        // sin ella): misma clave + mismo cuerpo = el mismo resultado (el mismo id, `Idempotent-Replayed: true`); misma clave + otro cuerpo = 422 IDEMPOTENCY_KEY_REUSED.
        // La ruta sigue VIVA (el 410 de develop solo cubre iniciar y responder). Sin lista de motivos inventada: `tipoFeedback` sigue siendo el vocabulario del CHECK vivo.
        val feedbackUser = io.ktor.util.AttributeKey<String>("oc-feedback-user")
        post("/feedback/pregunta") {
            val uid = call.attributes.getOrNull(feedbackUser) ?: call.usuarioId(verifier, allowDevUser, identityResolver).also { call.feedbackLimits(limiter, it) }
            val request: AppFeedbackRequest = if (idempotency != null) {
                // el plugin de idempotencia ya leyo el cuerpo (cacheado): se decodifica de ahi, igual de permisivo que antes
                Json { ignoreUnknownKeys = true }.decodeFromString(AppFeedbackRequest.serializer(), String(call.canonicalRawBody(), Charsets.UTF_8))
            } else {
                call.receive()
            }
            call.respond(io.ktor.http.HttpStatusCode.Created, OkResponse(id = gateway.crearFeedback(uid, request)))
        }.also { route ->
            if (idempotency != null) {
                route.install(CanonicalIdempotency) {
                    routeTemplate = "/api/v1/app/feedback/pregunta"
                    required = false
                    this.store = idempotency
                    before = { call -> if (call.attributes.getOrNull(feedbackUser) == null) call.attributes.put(feedbackUser, call.usuarioId(verifier, allowDevUser, identityResolver).also { call.feedbackLimits(limiter, it) }) }
                    actor = { call -> call.attributes[feedbackUser] }
                }
            }
        }
        post("/eventos") {
            val uid = call.usuarioId(verifier, allowDevUser, identityResolver)
            call.respond(io.ktor.http.HttpStatusCode.Created, OkResponse(id = gateway.registrarEvento(uid, call.receive())))
        }.legacyRoute(LegacyEndpoints.APP_EVENTOS)
    }
}

/** E2-V1-R01: 10 por minuto y tope diario por usuario (429 RATE_LIMITED con Retry-After), antes de leer el cuerpo o tocar la base. */
private suspend fun ApplicationCall.feedbackLimits(limiter: OposiBotsAuthRateLimiter?, userId: String) {
    if (limiter == null) return
    for (operation in listOf(OposiBotsAuthOperation.FEEDBACK_REPORT, OposiBotsAuthOperation.FEEDBACK_REPORT_DAILY)) {
        val decision = limiter.checkSubject(operation, userId)
        if (!decision.allowed) throw CanonicalErrorCode.RATE_LIMITED.exception(retryAfterSeconds = decision.retryAfterSeconds.coerceIn(1, 86_400).toInt())
    }
}

/** Resuelve el usuario: JWT de Supabase (produccion) o cabecera X-Usuario-Id (solo dev). */
private suspend fun ApplicationCall.usuarioId(
    verifier: SupabaseJwtVerifier,
    allowDevUser: Boolean,
    identityResolver: CanonicalIdentityResolver?,
): String {
    val bearer = request.headers["Authorization"]?.removePrefix("Bearer ")?.trim()
    if (!bearer.isNullOrBlank() && bearer.count { it == '.' } == 2) {
        if (identityResolver != null) return identityResolver.activeIdentity(this).userId.value
        return try {
            verifier.subFrom(bearer)
        } catch (unavailable: java.io.IOException) {
            // MASTER6-AUTH-009: JWKS no disponible = 503 reintentable, igual que el camino canonico; nunca 401.
            JwtVerificationLogger.warn("JWKS unavailable on legacy-app ({}): mapped to 503", unavailable::class.simpleName)
            throw CanonicalErrorCode.UPSTREAM_UNAVAILABLE.exception(cause = unavailable)
        } catch (error: Exception) {
            logJwtRejected("legacy-app", error)
            // MASTER6-AUTH-009: mensaje fijo; el detalle del verificador solo va al log ([logJwtRejected]).
            throw AppUnauthorized("JWT invalido.")
        }
    }
    if (allowDevUser) {
        request.headers["X-Usuario-Id"]?.takeIf { it.isNotBlank() }?.let { return it }
    }
    throw AppUnauthorized("Falta identidad: envia un JWT de Supabase (Authorization: Bearer) o, en dev, X-Usuario-Id.")
}

// ---------- Verificador JWT (ES256 contra el JWKS publico de Supabase) ----------

private const val JWKS_MIN_REFETCH_MS = 5_000L

/** MASTER-SEC-004: edad maxima de la cache del JWKS antes de volver a descargarlo. */
internal const val JWKS_MAX_AGE_MS = 10 * 60 * 1_000L

/** MASTER2-AUTH-004: timeout de la descarga del JWKS (documento pequeno y estatico; no necesita ~20 s). */
internal val JWKS_FETCH_TIMEOUT: java.time.Duration = java.time.Duration.ofSeconds(4)

/**
 * MASTER3-AUTH-006: espera tras un refresco POR CADUCIDAD fallido antes de volver a intentarlo en el camino de una
 * peticion (fail-soft: mientras tanto se sirven las claves en cache). No afecta al refresco por `kid` desconocido.
 */
internal const val JWKS_STALE_REFRESH_BACKOFF_MS = 60_000L

/**
 * MASTER5-SEC-001: espera maxima de un hilo que necesita el refresco por `kid` desconocido / cache vacia mientras
 * OTRO hilo ya descarga el JWKS. Cubre una descarga sana (el documento es pequeno) sin dejar que peticiones sin
 * autenticar aparquen hilos de IO durante toda una descarga lenta ([JWKS_FETCH_TIMEOUT]); agotada, 503 reintentable.
 */
internal const val JWKS_REFRESH_LOCK_WAIT_MS = 250L

/**
 * MASTER6-AUTH-008 (cierre loop 6): cuantas peticiones con EL MISMO `kid` que esta descargando otro hilo pueden esperar
 * a que esa descarga termine (acotada por [JWKS_FETCH_TIMEOUT]) en vez de salir con 503 tras
 * [JWKS_REFRESH_LOCK_WAIT_MS]. Es una rotacion de claves: una sola descarga las resuelve a todas. El tope es la cuarta
 * parte de los 64 hilos por defecto de `Dispatchers.IO` (donde corre [withUpstreamIo]) para que una avalancha con un
 * `kid` inventado repetido no aparque el pool entero (MASTER5-SEC-001); por encima del tope, 503 reintentable como antes.
 */
internal const val JWKS_SAME_KID_WAITERS_MAX = 16

/**
 * Rechazo ESPERADO de un token (sin `kid`, `kid` desconocido con un JWKS sano, sin `sub`). Extiende
 * [IllegalStateException] como el `error()` al que sustituye, para que el tipo visible no cambie.
 */
internal class JwtRejectedException(message: String) : IllegalStateException(message)

internal val JwtVerificationLogger: org.slf4j.Logger = org.slf4j.LoggerFactory.getLogger("OC-KTOR-JWT")

/**
 * C3: descargas del JWKS fallidas (red, HTTP no 2xx, cuerpo ilegible). En Prometheus `jwks_refresh_failures_total`; alerta
 * `JwksRefreshFailing`. Una por intento real (el anti-tormenta de 5 s no cuenta los fallos servidos desde la cache negativa).
 */
internal const val JWKS_REFRESH_FAILURES_METRIC = "jwks.refresh.failures"
private val jwksRefreshFailures: io.micrometer.core.instrument.Counter by lazy {
    io.micrometer.core.instrument.Counter.builder(JWKS_REFRESH_FAILURES_METRIC)
        .description("Descargas del JWKS de Supabase fallidas")
        .register(BackendPrometheusMetrics.registry)
}

internal fun recordJwksRefreshFailure() = jwksRefreshFailures.increment()

/**
 * MASTER5-OBS-002: un token rechazado acaba en 401 en [surface]. Un rechazo esperado (firma, emisor, caducidad,
 * formato: [com.auth0.jwt.exceptions.JWTVerificationException] o [JwtRejectedException]) lo provoca cualquiera sin
 * autenticar: DEBUG, solo la clase. Cualquier otra excepcion es un fallo del verificador (un bug o una clave del JWKS
 * que no se puede usar) que antes se convertia en 401 sin rastro: WARN con la clase y el mensaje redactado.
 */
internal fun logJwtRejected(surface: String, failure: Throwable) {
    if (failure is com.auth0.jwt.exceptions.JWTVerificationException || failure is JwtRejectedException) {
        JwtVerificationLogger.debug("JWT rejected on {}: {}", surface, failure::class.simpleName)
    } else {
        JwtVerificationLogger.warn(
            "JWT verifier failure on {} mapped to 401 ({}): {}",
            surface,
            failure::class.simpleName,
            failure.redactedMessage("JWT verifier failure", 200),
        )
    }
}

/**
 * Verifica la firma ES256 contra el JWKS público y devuelve el `sub`.
 *
 * [subFrom] BLOQUEA cuando tiene que descargar el JWKS (arranque, `kid` nuevo o
 * rotación): en el pipeline se llama dentro de [withUpstreamIo] vía
 * [verifiedJwtPrincipalOrNull] (F-03), nunca en el hilo de Netty. Usa el cliente
 * compartido: un `HttpClient` propio era un pool y un executor más contra el
 * mismo host sin ninguna ganancia.
 */
class SupabaseJwtVerifier(
    supabaseUrl: String,
    private val json: Json,
    private val client: HttpClient = sharedUpstreamHttpClient,
    /** MASTER2-AUTH-004: timeout propio y corto del JWKS (antes UPSTREAM_REQUEST_TIMEOUT, ~20 s). */
    private val fetchTimeout: java.time.Duration = JWKS_FETCH_TIMEOUT,
    /**
     * SEC-V1-10: `(session_id, sub, iat) -> revocado?` (deny-list de Valkey, `SessionRevocationStore.isRevoked`). Un token
     * revocado es [JwtRejectedException] (401); si la lista no responde, [java.io.IOException] (503, fail closed).
     * `null` = sin lista (pruebas y desarrollo sin limitador).
     */
    private val revocationCheck: ((sessionId: String?, subject: String, issuedAtEpochSeconds: Long?) -> Boolean)? = null,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val issuer = "$supabaseUrl/auth/v1"
    private val jwksUrl = "$issuer/.well-known/jwks.json"

    /**
     * MASTER2-AUTH-004: sustituye a `@Synchronized`. El refresco por caducidad usa `tryLock` (nunca espera: si otro
     * hilo ya esta refrescando, se sirven las claves en cache); solo el camino sin clave (`kid` desconocido o cache
     * vacia) espera al lock, porque sin clave no hay nada que servir, y como mucho [JWKS_REFRESH_LOCK_WAIT_MS]
     * (MASTER5-SEC-001).
     */
    private val refreshLock = java.util.concurrent.locks.ReentrantLock()

    @Volatile private var keys: Map<String, ECPublicKey> = emptyMap()
    @Volatile private var fetchedAt = 0L
    @Volatile private var lastAttemptAt = 0L
    @Volatile private var lastFailure: java.io.IOException? = null

    /** MASTER3-AUTH-006: hasta cuando se salta el refresco POR CADUCIDAD tras un fallo (el de `kid` desconocido no). */
    @Volatile private var staleRefreshBackoffUntil = 0L

    /**
     * RB-1-06: un JWKS que no se puede obtener o leer (red, timeout, HTTP no 2xx, cuerpo que no es
     * un JWKS, sin claves) lanza [java.io.IOException]: el llamador canonico lo traduce a 503
     * reintentable. Un token que no verifica (firma, emisor, `kid` desconocido con un JWKS sano)
     * lanza otra excepcion: 401.
     */
    fun subFrom(token: String): String = claimsFrom(token).subject

    /**
     * Misma verificacion que [subFrom], devolviendo ademas `iat` y las marcas de
     * `amr` (SLICE 1, reautenticacion OAuth del borrado de cuenta).
     */
    fun claimsFrom(token: String): VerifiedJwtClaims {
        val decoded = JWT.decode(token)
        val kid = decoded.keyId ?: throw JwtRejectedException("token sin kid")
        refreshIfStale()
        val key = keys[kid] ?: run { refresh(kid); keys[kid] } ?: run {
            // Sin ninguna clave no se puede afirmar que el kid sea desconocido: JWKS no disponible.
            if (keys.isEmpty()) throw java.io.IOException("JWKS sin claves")
            throw JwtRejectedException("kid no encontrado en JWKS")
        }
        // DEBT-095(a): Supabase siempre emite `aud=authenticated` y `exp`; sin ellos el token se rechaza (401).
        val verified = JWT.require(Algorithm.ECDSA256(key, null)).withIssuer(issuer).withAudience("authenticated").build().verify(token)
        if (verified.expiresAt == null) throw JwtRejectedException("token sin exp")
        val subject = verified.subject ?: throw JwtRejectedException("token sin sub")
        val issuedAt = verified.issuedAt?.toInstant()?.epochSecond
        val sessionId = verified.getClaim("session_id").asString()?.takeIf(String::isNotBlank)
        // SEC-V1-10: DESPUES de la firma (un token falso no consulta Valkey). IOException = lista caida -> 503.
        if (revocationCheck?.invoke(sessionId, subject, issuedAt) == true) throw JwtRejectedException("sesion revocada")
        return VerifiedJwtClaims(
            subject = subject,
            issuedAt = issuedAt,
            authTimes = amrTimestamps(verified.payload),
            sessionId = sessionId,
            expiresAt = verified.expiresAt.toInstant().epochSecond,
        )
    }

    /** `amr: [{method, timestamp}]` del payload (base64url JSON). Cualquier forma inesperada = sin marcas. */
    private fun amrTimestamps(payloadB64: String): List<Long> = runCatching {
        val payload = json.parseToJsonElement(String(Base64.getUrlDecoder().decode(payloadB64), Charsets.UTF_8)).jsonObject
        payload["amr"]?.jsonArray.orEmpty().mapNotNull { (it as? JsonObject)?.get("timestamp")?.jsonPrimitive?.longOrNull }
    }.getOrDefault(emptyList())

    /**
     * MASTER-SEC-004: la cache del JWKS caduca a los [JWKS_MAX_AGE_MS]. Antes solo se refrescaba ante un `kid`
     * desconocido, asi que una clave retirada o revocada por Supabase seguia verificando tokens hasta reiniciar.
     * El refresco sustituye el mapa entero (las claves retiradas desaparecen). Fail-soft: si el JWKS no responde se
     * conservan las claves en cache (un JWKS caido no convierte tokens validos en 503/401); el anti-tormenta de
     * [refresh] limita los reintentos a uno cada [JWKS_MIN_REFETCH_MS].
     */
    private fun refreshIfStale() {
        if (fetchedAt == 0L || clock() - fetchedAt < JWKS_MAX_AGE_MS) return
        // MASTER3-AUTH-006: tras un refresco por caducidad fallido no se vuelve a intentar hasta pasado el backoff;
        // antes, con el JWKS caido, una peticion de usuario cada JWKS_MIN_REFETCH_MS pagaba hasta fetchTimeout.
        if (clock() < staleRefreshBackoffUntil) return
        // MASTER2-AUTH-004: no bloquear peticiones con token valido detras de un refresco en curso.
        if (!refreshLock.tryLock()) return
        try {
            refreshLocked()
        } catch (failure: java.io.IOException) {
            // Fail-soft: se siguen usando las claves ya verificadas.
            staleRefreshBackoffUntil = clock() + JWKS_STALE_REFRESH_BACKOFF_MS
            // MASTER5-OBS-002: antes silencioso; una rotacion/revocacion que deja de aplicarse no dejaba rastro. Como
            // mucho una linea por backoff ([JWKS_STALE_REFRESH_BACKOFF_MS]); sin cuerpo ni token.
            JwtVerificationLogger.warn(
                "JWKS stale refresh failed ({}): {}; serving cached keys, next attempt in {} ms",
                failure::class.simpleName,
                failure.redactedMessage("JWKS unavailable"),
                JWKS_STALE_REFRESH_BACKOFF_MS,
            )
        } finally {
            refreshLock.unlock()
        }
    }

    /**
     * Refresco por `kid` desconocido o cache vacia (no hay clave que servir mientras tanto).
     *
     * MASTER5-SEC-001: un token con un `kid` inventado lo puede mandar cualquiera sin autenticar. Antes cada uno hacia
     * `refreshLock.lock()` sin limite: con un JWKS lento, N peticiones aparcaban N hilos de IO durante toda la descarga
     * (hasta [fetchTimeout]) en cada ventana anti-tormenta. Ahora:
     * - la ventana anti-tormenta se comprueba ANTES del lock: dentro de ella se responde al instante (el fallo cacheado
     *   -> 503, o nada -> el llamador da 401 por `kid` desconocido) sin tocar el lock;
     * - si otro hilo ya esta descargando, se espera como mucho [JWKS_REFRESH_LOCK_WAIT_MS] y despues se responde
     *   JWKS no disponible ([java.io.IOException] -> 503 con `Retry-After`, reintentable). Solo el hilo que descarga
     *   espera la red, y esa espera la acota [fetchTimeout].
     */
    private fun refresh(kid: String) {
        if (withinAntiStormWindow()) return
        val acquired = try {
            refreshLock.tryLock(JWKS_REFRESH_LOCK_WAIT_MS, java.util.concurrent.TimeUnit.MILLISECONDS)
        } catch (interrupted: InterruptedException) {
            Thread.currentThread().interrupt()
            throw java.io.InterruptedIOException("espera del refresco del JWKS interrumpida").apply { initCause(interrupted) }
        }
        if (!acquired) {
            // MASTER6-AUTH-008: la descarga ajena pudo publicar ya la clave (las claves se publican ANTES de soltar el
            // lock): si esta en cache, se sirve en vez de un 503.
            // MASTER7-AUTH-004: la cache se vuelve a leer DESPUES de mirar la descarga en curso. Con el orden anterior
            // (cache -> inFlight) una descarga que publicaba la clave y limpiaba `inFlight` entre ambas lecturas dejaba
            // un 503 con la clave ya verificada en cache. Solo se sirve una clave publicada por el JWKS (deny-by-default).
            if (awaitInFlightFetchOf(kid) || keys[kid] != null) return
            throw java.io.IOException("JWKS: refresco en curso")
        }
        try {
            // MASTER6-AUTH-008: quien esperaba al lock vuelve a mirar la cache antes de descargar otra vez.
            if (keys[kid] != null) return
            val fetch = InFlightFetch(kid)
            inFlight = fetch
            try {
                refreshLocked()
            } finally {
                inFlight = null
                fetch.done.countDown()
            }
        } finally {
            refreshLock.unlock()
        }
    }

    /** MASTER6-AUTH-008: la descarga por `kid` desconocido en curso (si hay) y la senal de que termino. */
    private class InFlightFetch(val kid: String) {
        val done = java.util.concurrent.CountDownLatch(1)
    }

    @Volatile private var inFlight: InFlightFetch? = null

    /**
     * MASTER7-AUTH-004: punto de prueba para fijar de forma determinista la intercalacion "la descarga ajena publica la
     * clave y limpia `inFlight` justo antes de que el que espera lo lea". `null` en produccion (sin efecto).
     */
    @Volatile internal var beforeInFlightReadForTesting: (() -> Unit)? = null
    private val sameKidWaiters = java.util.concurrent.Semaphore(JWKS_SAME_KID_WAITERS_MAX)

    /**
     * MASTER6-AUTH-008 (rotacion): si la descarga en curso es por ESTE mismo `kid`, se espera a que termine (como mucho
     * [fetchTimeout], que ya acota esa descarga) en vez de 503: una sola descarga resuelve toda la rafaga de la clave
     * nueva. Un `kid` distinto, o el cupo [JWKS_SAME_KID_WAITERS_MAX] agotado, devuelve `false` (503 como antes,
     * MASTER5-SEC-001). Si la descarga fallo y la clave no esta, se relanza ese fallo (503), no un 401.
     */
    private fun awaitInFlightFetchOf(kid: String): Boolean {
        beforeInFlightReadForTesting?.invoke()
        val fetch = inFlight ?: return false
        if (fetch.kid != kid) return false
        if (!sameKidWaiters.tryAcquire()) return false
        try {
            val finished = try {
                fetch.done.await(fetchTimeout.toMillis(), java.util.concurrent.TimeUnit.MILLISECONDS)
            } catch (interrupted: InterruptedException) {
                Thread.currentThread().interrupt()
                throw java.io.InterruptedIOException("espera del refresco del JWKS interrumpida").apply { initCause(interrupted) }
            }
            if (!finished) return false
            if (keys[kid] == null) lastFailure?.let { throw java.io.IOException(it.message, it) }
            return true
        } finally {
            sameKidWaiters.release()
        }
    }

    /**
     * MASTER6-AUTH-008: precarga de mejor esfuerzo al arrancar, para que la primera rafaga de peticiones no encuentre la
     * cache vacia (sin claves no hay nada que servir y los que esperan al lock salen con 503 tras
     * [JWKS_REFRESH_LOCK_WAIT_MS]). Un fallo solo deja una linea WARN con la clase: la cache se rellena en la primera
     * peticion como antes. Devuelve si quedo alguna clave.
     */
    fun warmUp(): Boolean {
        if (keys.isNotEmpty()) return true
        try {
            if (refreshLock.tryLock()) {
                try {
                    if (keys.isEmpty()) refreshLocked()
                } finally {
                    refreshLock.unlock()
                }
            }
        } catch (failure: java.io.IOException) {
            JwtVerificationLogger.warn("JWKS warm-up failed ({}); keys will load on first request", failure::class.simpleName)
        }
        return keys.isNotEmpty()
    }

    /**
     * `true` si se esta dentro de la ventana anti-tormenta tras un intento con EXITO (el llamador sigue con las claves
     * actuales); relanza el ultimo fallo si el intento fallo; `false` si toca descargar. Lectura sin lock: los campos
     * son `@Volatile` y [refreshLocked] publica claves / fallo ANTES de [lastAttemptAt].
     */
    private fun withinAntiStormWindow(): Boolean {
        val attemptedAt = lastAttemptAt
        if (attemptedAt == 0L || clock() - attemptedAt >= JWKS_MIN_REFETCH_MS) return false
        lastFailure?.let { throw java.io.IOException(it.message, it) }
        return true
    }

    /**
     * PF3-3-04: el anti-tormenta cubre TAMBIEN los intentos fallidos (cache negativa). Con el JWKS caido
     * o la cache vacia, [fetchedAt] nunca avanzaba y cada peticion volvia a bloquear hasta
     * UPSTREAM_REQUEST_TIMEOUT dentro del lock, agotando el pool de IO. Dentro de la ventana se reutiliza
     * el ultimo fallo (un [java.io.IOException] -> 503) sin tocar la red.
     */
    private fun refreshLocked() {
        // Anti-tormenta corto (no 60s): una rotacion de claves no debe dejar 401 durante un minuto.
        if (withinAntiStormWindow()) return
        try {
            val parsed = try {
                fetchJwks()
            } catch (io: java.io.IOException) {
                lastFailure = io
                recordJwksRefreshFailure()
                throw io
            } catch (bad: Exception) {
                val wrapped = java.io.IOException(bad.message ?: "JWKS no disponible", bad)
                lastFailure = wrapped
                recordJwksRefreshFailure()
                throw wrapped
            }
            // MASTER5-SEC-001: claves y fallo se publican ANTES de [lastAttemptAt]: un lector sin lock
            // ([withinAntiStormWindow]) que ya ve la ventana nueva ve tambien su resultado, nunca el del intento anterior.
            keys = parsed
            fetchedAt = clock()
            lastFailure = null
        } finally {
            // MASTER2-AUTH-004: la ventana anti-tormenta empieza al TERMINAR el intento; con el inicio, un fallo lento
            // (timeout) dejaba la ventana ya vencida y cada hilo en espera repetia su propia descarga en serie.
            lastAttemptAt = clock()
        }
    }

    private fun fetchJwks(): Map<String, ECPublicKey> {
        val response = client.send(
            HttpRequest.newBuilder(URI.create(jwksUrl)).timeout(fetchTimeout).GET().build(),
            HttpResponse.BodyHandlers.ofString(),
        )
        if (response.statusCode() !in 200..299) throw java.io.IOException("JWKS HTTP ${response.statusCode()}")
        return try {
            val array = json.parseToJsonElement(response.body()).jsonObject["keys"]?.jsonArray
                ?: throw java.io.IOException("JWKS malformado")
            array.mapNotNull { el ->
                val k = el.jsonObject
                if (k["kty"]?.jsonPrimitive?.contentOrNull != "EC") return@mapNotNull null
                val kid = k["kid"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
                kid to ecPublicKey(
                    k["x"]!!.jsonPrimitive.content,
                    k["y"]!!.jsonPrimitive.content,
                )
            }.toMap()
        } catch (io: java.io.IOException) {
            throw io
        } catch (bad: Exception) {
            throw java.io.IOException("JWKS malformado", bad)
        }
    }

    private fun ecPublicKey(xB64Url: String, yB64Url: String): ECPublicKey {
        val x = BigInteger(1, Base64.getUrlDecoder().decode(xB64Url))
        val y = BigInteger(1, Base64.getUrlDecoder().decode(yB64Url))
        val params = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
        val spec = params.getParameterSpec(ECParameterSpec::class.java)
        return KeyFactory.getInstance("EC")
            .generatePublic(ECPublicKeySpec(ECPoint(x, y), spec)) as ECPublicKey
    }
}

// ---------- DTOs ----------

@Serializable data class AppPerfilDto(val usuarioId: String, val nombreMostrar: String? = null, val username: String? = null, val esInvitado: Boolean = false, val onboardingCompletado: Boolean = false)
@Serializable data class AppExamenDto(val id: String, val titulo: String, val descripcion: String = "", val tipoExamen: String = "", val tipoAcceso: String = "", val totalPreguntas: Int = 0, val anio: Int? = null, val comunidadCodigo: String? = null)
@Serializable data class AppOpcionDto(val id: String, val letra: String, val texto: String)
/**
 * Una pregunta servida. [anulada] = el tribunal la anulo EN ESTE examen (propiedad de la relacion
 * pregunta-examen): se muestra en su posicion original pero NO puntua y no admite respuesta que cuente.
 * [motivoAnulacion] es opcional y solo viene con `anulada = true`.
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class AppPreguntaDto(
    val id: String,
    val titulo: String,
    val posicion: Int,
    val opciones: List<AppOpcionDto>,
    @EncodeDefault val anulada: Boolean = false,
    val motivoAnulacion: String? = null,
)
@Serializable data class AppRetoDto(val id: String, val fecha: String, val titulo: String, val descripcion: String = "", val objetivoPreguntas: Int = 0, val recompensaPuntos: Int = 0)
@Serializable data class AppEstadisticasDto(val usuarioId: String, val examenesFinalizados: Int = 0, val preguntasRespondidas: Int = 0, val respuestasCorrectas: Int = 0, val porcentajeAcierto: Double = 0.0, val puntosTotales: Int = 0, val nivel: Int = 1)
@Serializable data class AppIntentoDto(val id: String, val examenId: String, val estado: String, val totalPreguntas: Int = 0, val totalRespondidas: Int = 0, val totalCorrectas: Int = 0, val porcentajeAcierto: Double = 0.0)

@Serializable data class AppHomeResponse(val perfil: AppPerfilDto? = null, val retoDiario: AppRetoDto? = null, val examenes: List<AppExamenDto> = emptyList())
@Serializable data class AppExamenesResponse(val data: List<AppExamenDto>)
/**
 * [preguntas] son TODAS las activas en su posicion original (las anuladas incluidas, con `anulada = true`);
 * [totalEvaluables] = las servidas activas y NO anuladas: el denominador real del intento.
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class AppExamenDetalleResponse(
    val examen: AppExamenDto,
    val preguntas: List<AppPreguntaDto>,
    @EncodeDefault val totalEvaluables: Int = 0,
)
@Serializable data class AppIntentoResponse(val data: AppIntentoDto)
@Serializable data class AppEstadisticasResponse(val data: AppEstadisticasDto? = null)
@Serializable data class AppRetoResponse(val data: AppRetoDto? = null)
@Serializable data class OkResponse(val ok: Boolean = true, val id: String? = null)

@Serializable
data class CommercialCatalogResponse(
    val products: List<CommercialProductDto> = emptyList(),
    val plans: List<CommercialPlanDto> = emptyList(),
)

@Serializable
data class CommercialProductDto(
    val id: String,
    val code: String,
    val productType: String,
    val name: String,
    val description: String? = null,
    val planId: String? = null,
    val tariffs: List<CommercialTariffDto> = emptyList(),
)

@Serializable
data class CommercialTariffDto(
    val id: String,
    val billingPeriod: String,
    val pricePhase: String,
    val priceCents: Int,
    val currency: String,
    val active: Boolean,
    val visible: Boolean,
    val position: Int,
)

@Serializable
data class CommercialPlanDto(
    val id: String,
    val code: String,
    val name: String,
    val description: String? = null,
    val level: Int,
    val benefits: List<CommercialBenefitDto> = emptyList(),
)

@Serializable
data class CommercialBenefitDto(
    val id: String,
    val code: String,
    val booleanValue: Boolean? = null,
    val integerValue: Int? = null,
    val numericValue: Double? = null,
    val textValue: String? = null,
)

@Serializable data class CommercialPurchasesResponse(val data: List<CommercialPurchaseDto>)
@Serializable data class CommercialSubscriptionsResponse(val data: List<CommercialSubscriptionDto>)
@Serializable
data class CommercialPurchaseDto(
    val id: String,
    val provider: String,
    val productCode: String,
    val productType: String,
    val status: String,
    val priceCents: Int? = null,
    val currency: String,
    val externalTransactionId: String? = null,
    val purchasedAt: String? = null,
)

@Serializable
data class CommercialSubscriptionDto(
    val id: String,
    val provider: String,
    val productCode: String,
    val status: String,
    val startedAt: String,
    val endedAt: String? = null,
    val renewsAt: String? = null,
    val externalId: String? = null,
)

@Serializable data class ResponderRequest(val preguntaId: String, val opcionSeleccionadaId: String)
/**
 * La respuesta a `POST /intentos/{id}/responder`.
 *
 * [anulada] = la pregunta esta anulada en el examen del intento: NO se guarda respuesta, [esCorrecta] es
 * `false` (sin significado: ni acierto ni fallo) y [opcionCorrectaId] viene igualmente para poder
 * ensenarla. Sin error: la app no puede tratarla como un fallo de red.
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class ResponderResponse(
    val esCorrecta: Boolean,
    val opcionCorrectaId: String? = null,
    @EncodeDefault val anulada: Boolean = false,
)
@Serializable data class AppFeedbackRequest(val preguntaId: String, val tipoFeedback: String = "otro", val descripcion: String = "", val intentoId: String? = null)
@Serializable data class AppEventoRequest(
    val nombreEvento: String,
    val pantalla: String? = null,
    val entidadTipo: String? = null,
    val entidadId: String? = null,
    val propiedades: JsonObject = JsonObject(emptyMap()),
    val eventVersion: Int = 1,
    val occurredEn: String? = null,
    val especialidadId: String? = null,
    val intentoId: String? = null,
    val preguntaId: String? = null,
    val idempotencyKey: String? = null,
)

// ---------- Gateway Supabase (service role; SIEMPRE filtra por usuarioId) ----------

class AppV1Gateway private constructor(
    supabaseUrl: String,
    serviceRoleKey: String,
    private val json: Json,
    client: HttpClient = sharedUpstreamHttpClient,
    /**
     * Reloj de la caché de rol. Parámetro y no `System.currentTimeMillis()` directo
     * sólo para poder probar el TTL sin dormir: "acierta a los 45 s y vuelve a
     * preguntar pasado el TTL" es contrato (F-17), no un detalle de implementación.
     */
    private val clock: () -> Long = System::currentTimeMillis,
) {
    /**
     * Migrado a [SupabaseRequestTransport] (F-02).
     *
     * Este gateway firmaba a mano `apikey` + `Authorization: Bearer <clave>` sin
     * mirar la forma de la clave, con un `HttpClient` propio y sin capturar los
     * fallos de red. Y no es un gateway cualquiera: su [hasAdminRole] decide CADA
     * petición a `/api/v1/admin/…`, así que las cuatro verticales ya migradas
     * seguían autorizándose por el camino legacy. Con una `sb_secret_...` eso era
     * mandarla como `Bearer`, y un `IOException` de red salía como 500
     * `UNCAUGHT_EXCEPTION` en vez de como fallo del servicio de datos.
     *
     * Ahora la credencial la decide [SupabaseRequestAuthPolicy], el cliente es el
     * compartido y cualquier fallo —de red o de PostgREST— pasa por el mismo
     * `failOnError` que el resto del backend.
     */
    private val transport = SupabaseRequestTransport(
        baseUrl = supabaseUrl,
        auth = SupabaseRequestAuthPolicy(serviceRoleKey),
        client = client,
    )

    /** Caché de decisiones de rol admin. Concurrente: la consultan varias peticiones a la vez. */
    private val adminRoleCache = java.util.concurrent.ConcurrentHashMap<String, CachedRoleDecision>()

    /**
     * ¿Tiene rol admin?
     *
     * Se consulta en cada petición administrativa (la autorización se aplica en
     * el hook `AuthenticationChecked`), así que sin caché cada carga de pantalla
     * costaba dos viajes secuenciales a Supabase, y cualquiera con un JWT válido
     * podía amplificar una petición en dos llamadas upstream indefinidamente.
     *
     * TTL corto a propósito: revocar un rol debe surtir efecto en segundos, no en
     * la siguiente sesión. Sólo se cachea el resultado positivo o negativo ya
     * calculado; un fallo de lectura no se cachea, para que un Supabase caído no
     * deje congelada una respuesta equivocada.
     *
     * Bloquea (lectura upstream en caso de fallo de caché): quien lo llame desde
     * el pipeline tiene que hacerlo dentro de [withUpstreamIo], como hace
     * [authorizeAdminCall] (F-03).
     */
    fun hasAdminRole(usuarioId: String): Boolean {
        usuarioId.validatedUuid("usuarioId")
        val now = clock()
        adminRoleCache[usuarioId]?.let { cached ->
            if (now < cached.expiresAtMillis) return cached.hasRole
        }
        val hasRole = hasAnyCanonicalRole(usuarioId, CanonicalAuthorization.adminRoleCodes)
        adminRoleCache[usuarioId] = CachedRoleDecision(hasRole, now + ADMIN_ROLE_CACHE_TTL_MILLIS)
        // Poda barata: sin ella el mapa crece con cada usuario que pasa por aquí.
        if (adminRoleCache.size > ADMIN_ROLE_CACHE_MAX_ENTRIES) {
            adminRoleCache.entries.removeAll { it.value.expiresAtMillis <= now }
        }
        return hasRole
    }

    private data class CachedRoleDecision(val hasRole: Boolean, val expiresAtMillis: Long)

    /** Caché del estado de cuenta de los administradores (mismo TTL que la del rol). */
    private val adminAccountStatusCache = java.util.concurrent.ConcurrentHashMap<String, CachedRoleDecision>()

    /**
     * MASTER-AUTH-002: la decisión que usa `AdminAuthorizationPlugin`. Rol admin **y** cuenta `activa` explícita
     * en `perfiles_usuario` (deny-by-default: bloqueada, eliminación pendiente, desconocida o sin perfil → `false`
     * → 403). Antes bastaba el rol: un admin bloqueado o con borrado pendiente conservaba el panel hasta que su
     * JWT caducaba.
     *
     * Misma regla de fallos que [hasAdminRole]: una lectura que falla PROPAGA (500 con referencia), nunca se
     * convierte en `false`, y no se cachea. Residual documentado: la caché (TTL [ADMIN_ROLE_CACHE_TTL_MILLIS])
     * puede sostener la decisión positiva unos segundos tras el bloqueo.
     */
    fun hasActiveAdminRole(usuarioId: String): Boolean {
        if (!hasAdminRole(usuarioId)) return false
        return hasActiveAccount(usuarioId)
    }

    /** Caché del rol `moderador` (mismo TTL y misma regla de fallos que la del rol admin). */
    private val moderatorRoleCache = java.util.concurrent.ConcurrentHashMap<String, CachedRoleDecision>()

    /**
     * Decisión del propietario 2026-10-20: el rol `moderador` entra en el panel SOLO para moderar el foro (las rutas las
     * fija [isModeratorAdminPath]). Rol `moderador` **y** cuenta `activa` (un moderador bloqueado → `false` → 403).
     * Misma regla de fallos que [hasAdminRole]: una lectura que falla propaga, nunca se convierte en `false`.
     */
    fun hasActiveModeratorRole(usuarioId: String): Boolean {
        usuarioId.validatedUuid("usuarioId")
        val now = clock()
        val hasRole = moderatorRoleCache[usuarioId]?.takeIf { now < it.expiresAtMillis }?.hasRole
            ?: hasAnyCanonicalRole(usuarioId, setOf(CanonicalRole.MODERADOR.code)).also { decided ->
                moderatorRoleCache[usuarioId] = CachedRoleDecision(decided, now + ADMIN_ROLE_CACHE_TTL_MILLIS)
                if (moderatorRoleCache.size > ADMIN_ROLE_CACHE_MAX_ENTRIES) {
                    moderatorRoleCache.entries.removeAll { it.value.expiresAtMillis <= now }
                }
            }
        return hasRole && hasActiveAccount(usuarioId)
    }

    /** `perfiles_usuario.estado_cuenta` = `activa` explícita (deny-by-default), con la caché de [hasActiveAdminRole]. */
    private fun hasActiveAccount(usuarioId: String): Boolean {
        val now = clock()
        adminAccountStatusCache[usuarioId]?.let { cached ->
            if (now < cached.expiresAtMillis) return cached.hasRole
        }
        val estado = get("/rest/v1/perfiles_usuario?select=estado_cuenta&usuario_id=eq.$usuarioId&limit=1")
            .firstOrNull()?.str("estado_cuenta")
        val active = AccountStatus.fromWire(estado) == AccountStatus.ACTIVA
        adminAccountStatusCache[usuarioId] = CachedRoleDecision(active, now + ADMIN_ROLE_CACHE_TTL_MILLIS)
        if (adminAccountStatusCache.size > ADMIN_ROLE_CACHE_MAX_ENTRIES) {
            adminAccountStatusCache.entries.removeAll { it.value.expiresAtMillis <= now }
        }
        return active
    }

    /**
     * ¿Tiene el usuario alguno de [roleCodes]? UNA lectura (F-17), no dos.
     *
     * Antes eran dos viajes secuenciales —`roles_usuario` y después `roles_app`—
     * por cada fallo de caché. Ahora es un embed de la FK
     * `roles_usuario_rol_id_fkey → roles_app(id)`, verificada en vivo.
     *
     * **`!inner` es la regla, no un detalle de sintaxis.** Sin él, PostgREST
     * aplica el filtro `roles_app.codigo=in.(…)` sólo al recurso EMBEBIDO: devuelve
     * igualmente la fila de `roles_usuario` con `"roles_app": null`, y una lista no
     * vacía se leería como "es admin" para cualquier usuario con cualquier rol. Por
     * eso, además, la decisión se toma leyendo el `codigo` que viene en la fila y no
     * sólo "¿hay filas?": si alguien quitara el `!inner`, la respuesta seguiría
     * siendo la correcta.
     */
    private fun hasAnyCanonicalRole(usuarioId: String, roleCodes: Set<String>): Boolean {
        val roleFilter = roleCodes.joinToString(",")
        val rows = get(
            "/rest/v1/roles_usuario?select=rol_id,roles_app!inner(codigo)" +
                "&usuario_id=eq.$usuarioId&roles_app.codigo=in.($roleFilter)&limit=1",
        )
        return rows.any { row ->
            val codigo = (row["roles_app"] as? JsonObject)?.str("codigo")?.trim()?.lowercase()
            codigo != null && codigo in roleCodes
        }
    }

    fun home(usuarioId: String): AppHomeResponse {
        usuarioId.validatedUuid("usuarioId")
        return AppHomeResponse(
            perfil = perfil(usuarioId),
            retoDiario = retoDiario(usuarioId),
            examenes = listExamenes().take(5),
        )
    }

    fun listExamenes(): List<AppExamenDto> {
        // PS/B8: solo las columnas de [toExamenDto] y [comunidadCodigos] (antes `select=*`, ~25 columnas por examen).
        val rows = get("/rest/v1/examenes?select=$APP_EXAMEN_LIST_COLUMNS&activo=eq.true${publishedByNow()}&order=anio.desc.nullslast,titulo.asc")
        val codigos = rows.comunidadCodigos()
        return rows.map { it.toExamenDto(codigos) }
    }

    /**
     * El examen con TODAS sus preguntas activas, cada una en su posición original.
     *
     * ### Contrato que consume la app móvil externa (M10, pregunta anulada)
     *
     * - Cada pregunta trae `anulada` (boolean, siempre presente) y, sólo si está anulada, un
     *   `motivoAnulacion` opcional. Es propiedad de la RELACIÓN pregunta↔examen: la misma pregunta
     *   puede estar anulada en este examen y ser normal en otro.
     * - Una pregunta anulada se ENSEÑA en su sitio (para que la numeración del examen oficial
     *   coincida con la del papel) pero NO puntúa: ni acierta, ni falla, ni cuenta como sin responder.
     * - `totalEvaluables` = preguntas servidas activas y NO anuladas. Es el denominador real del
     *   examen y coincide con `total_preguntas` del intento que abre [iniciar].
     * - `examen.totalPreguntas` NO cambia de significado: son las posiciones activas (visibles),
     *   anuladas incluidas.
     * - Al responder una anulada (`POST /intentos/{id}/responder`) la respuesta es
     *   `{ "esCorrecta": false, "anulada": true, "opcionCorrectaId": "…" }` sin error: la app
     *   enseña la opción correcta y no suma nada. Ver [responder].
     */
    fun examenDetalle(examenId: String): AppExamenDetalleResponse? {
        examenId.validatedUuid("examenId")
        val examen = get("/rest/v1/examenes?select=*&id=eq.$examenId&activo=eq.true${publishedByNow()}&limit=1").firstOrNull() ?: return null
        val comunidadCodigos = listOf(examen).comunidadCodigos()
        val asociaciones = get("/rest/v1/preguntas_examen?select=*&examen_id=eq.$examenId&order=posicion.asc")
        val preguntaIds = asociaciones.mapNotNull { it.str("pregunta_id") }
        if (preguntaIds.isEmpty()) return AppExamenDetalleResponse(examen.toExamenDto(comunidadCodigos), emptyList())
        val inList = preguntaIds.joinToString(",")
        val preguntasById = get("/rest/v1/preguntas?select=*&id=in.($inList)&activa=eq.true").associateBy { it.str("id") }
        val opcionesByPregunta = get("/rest/v1/opciones_pregunta?select=*&pregunta_id=in.($inList)&order=posicion.asc")
            .groupBy { it.str("pregunta_id") }
        val preguntas = asociaciones.mapNotNull { a ->
            val pid = a.str("pregunta_id"); val p = preguntasById[pid] ?: return@mapNotNull null
            AppPreguntaDto(
                id = pid!!,
                titulo = p.str("titulo").orEmpty(),
                posicion = a.int("posicion") ?: 0,
                anulada = a.bool("anulada") == true,
                motivoAnulacion = a.str("motivo_anulacion")?.takeIf { a.bool("anulada") == true },
                opciones = opcionesByPregunta[pid].orEmpty().map {
                    AppOpcionDto(it.str("id")!!, it.str("letra").orEmpty(), it.str("texto_opcion").orEmpty())
                },
            )
        }
        return AppExamenDetalleResponse(examen.toExamenDto(comunidadCodigos), preguntas, totalEvaluables = preguntas.count { !it.anulada })
    }

    /**
     * Abre un intento y lo dimensiona CONTANDO las preguntas que la app va a
     * servir, no leyendo `examenes.total_preguntas`.
     *
     * ### Por qué se dejó de leer esa columna (EXAM-002)
     *
     * Cuando se escribió esto, `examenes.total_preguntas` **no tenía escritor**:
     * la cifra que se leía aquí era, para casi cualquier examen, falsa, y este era
     * el único lector que la convertía en daño real —un intento nace con esa cifra,
     * y es la fila de un usuario final—.
     *
     * Desde M1 (`exams_total_preguntas_maintained`) la mantiene la base con triggers
     * y significa exactamente lo mismo que este recuento (preguntas ACTIVAS
     * vinculadas). Se sigue contando en vivo igualmente: son las mismas dos
     * consultas que sirven las preguntas, así que no pueden discrepar de la entrega
     * aunque un trigger fallara o se desactivara.
     *
     * ### Por qué se cuenta con ESTAS dos consultas y no con otras
     *
     * Son exactamente las que usa [examenDetalle] para servir las preguntas del
     * examen, incluido el filtro `activa=eq.true`. Esa igualdad es el punto: si
     * el recuento usara otra definición —por ejemplo contar `preguntas_examen` a
     * secas—, un examen con preguntas archivadas crearía intentos que esperan más
     * preguntas de las que la app va a entregar, y el intento no podría
     * completarse nunca. El recuento tiene que significar lo mismo que la
     * entrega, y la única forma de garantizarlo es preguntarlo igual.
     *
     * Coste: +1 petición por `iniciar`. Es lo que vale no dimensionar el examen
     * de alguien con una columna que nadie mantiene.
     *
     * ### Lo que M1 cerró después
     *
     * Los DOS catálogos que exponen la columna (`AppV1Routes` y el público de
     * `SupabaseV1Gateway`) la servían podrida. M1 la mantiene con triggers sobre
     * `preguntas_examen` **y** sobre `preguntas.activa` —archivar una pregunta
     * cambia el recuento sin tocar la tabla de pertenencia—, así que esos catálogos
     * ya dicen la verdad sin tocar su código.
     *
     * ### Las anuladas no cuentan (M10)
     *
     * `total_preguntas` del intento = preguntas EVALUABLES: servidas (activas) y NO anuladas en
     * este examen (`preguntas_examen.anulada`). La anulada se enseña en su posición pero no puntúa,
     * así que no puede estar en el denominador: si lo estuviera, el intento esperaría respuestas
     * que `record_answer` no guarda y nunca cuadraría. Igual que con las archivadas, el recuento
     * usa la MISMA definición que [examenDetalle] (`totalEvaluables`).
     *
     * Techo conocido y heredado: `id=in.(…)` crece con el número de preguntas y
     * un examen muy largo puede topar con el límite de longitud de URL. Es el
     * mismo techo que ya tiene [examenDetalle]; no se introduce aquí.
     */
    fun iniciar(usuarioId: String, examenId: String): AppIntentoDto {
        usuarioId.validatedUuid("usuarioId")
        examenId.validatedUuid("examenId")
        // Precondición: el examen existe, está activo y está publicado. Sólo se
        // pide el `id` porque lo único que se necesita saber es si la fila está.
        val existe = get(
            "/rest/v1/examenes?select=id&id=eq.$examenId&activo=eq.true${publishedByNow()}&limit=1",
        ).isNotEmpty()
        // K0-6 (EX-15): 404 y no 500. `error(...)` salía como `IllegalStateException`,
        // es decir, un 500 redactado indistinguible de un Supabase caído. Mismo
        // mensaje para «no existe» y «existe pero es un borrador»: la app no puede
        // saber qué borradores hay (EXAM-009).
        if (!existe) throw BackendDomainException("EXAM_NOT_FOUND", HttpStatusCode.NotFound, "Examen no encontrado.")
        val body = buildJsonObject {
            put("usuario_id", usuarioId)
            put("examen_id", examenId)
            put("estado", "en_progreso")
            put("iniciado_en", Instant.now().toString())
            put("total_preguntas", contarPreguntasEvaluables(examenId))
        }
        return post("/rest/v1/intentos_examen", body).first().toIntentoDto()
    }

    /**
     * Cuántas preguntas EVALUABLES va a entregar la app para este examen: servidas (activas) y no
     * anuladas. Ver [iniciar].
     *
     * Devuelve 0 sólo cuando el examen de verdad no tiene ninguna pregunta
     * evaluable: un fallo de lectura lanza y `iniciar` no llega a crear el
     * intento, que es lo correcto — un intento mal dimensionado es peor que un
     * intento que no se abre.
     *
     * Se lee `select=*` (y no `pregunta_id,anulada`) a propósito, igual que [examenDetalle]: si el
     * backend se despliega antes que la migración M10, una columna inexistente en el `select`
     * sería un 400 que impide iniciar CUALQUIER examen, mientras que con `*` la ausencia de
     * `anulada` se lee como «no anulada».
     */
    private fun contarPreguntasEvaluables(
        examenId: String,
        asociaciones: List<JsonObject> = get("/rest/v1/preguntas_examen?select=*&examen_id=eq.$examenId"),
    ): Int {
        val preguntaIds = asociaciones
            .filter { it.bool("anulada") != true }
            .mapNotNull { it.str("pregunta_id") }
        if (preguntaIds.isEmpty()) return 0
        return get("/rest/v1/preguntas?select=id&id=in.(${preguntaIds.joinToString(",")})&activa=eq.true").size
    }

    /**
     * Responde una pregunta del intento.
     *
     * ### Contrato que consume la app móvil externa (M10, pregunta anulada)
     *
     * Respuesta normal: `{ "esCorrecta": true|false, "opcionCorrectaId": "…", "anulada": false }`.
     *
     * Pregunta ANULADA por el tribunal en el examen del intento: `{ "esCorrecta": false,
     * "opcionCorrectaId": "…", "anulada": true }` con un 200, SIN error y sin guardar nada. La app
     * debe tratarla como «sin puntuar»: no marca acierto ni fallo y enseña la opción correcta como
     * cualquier corrección. `esCorrecta = false` con `anulada = true` NO es un fallo.
     *
     * Se decide como anulada si la RELACIÓN pregunta↔examen lo dice (`preguntas_examen.anulada`)
     * O si `record_answer` devuelve `es_correcta = NULL` (su señal de «no puntúa»). Con cualquiera de
     * las dos basta: si la relación está anulada pero una versión anterior de la RPC sí guardó la
     * respuesta, [finalizar] la excluye igualmente del total.
     *
     * Se conservan todas las validaciones: el intento existe, es del usuario y está en curso; la
     * pregunta pertenece al examen; la opción pertenece a la pregunta.
     */
    fun responder(usuarioId: String, intentoId: String, req: ResponderRequest): ResponderResponse {
        usuarioId.validatedUuid("usuarioId")
        intentoId.validatedUuid("intentoId")
        req.preguntaId.validatedUuid("preguntaId")
        req.opcionSeleccionadaId.validatedUuid("opcionSeleccionadaId")
        val intento = get("/rest/v1/intentos_examen?select=*&id=eq.$intentoId&usuario_id=eq.$usuarioId&limit=1").firstOrNull()
            ?: throw attemptNotOwned()
        require(intento.str("estado") == "en_progreso") { "El intento ya no admite respuestas." }
        val examenId = intento.str("examen_id") ?: error("El intento no tiene examen asociado.")
        val relacion = get("/rest/v1/preguntas_examen?select=*&examen_id=eq.$examenId&pregunta_id=eq.${req.preguntaId}&limit=1")
            .firstOrNull()
        require(relacion != null) { "La pregunta no pertenece al examen del intento." }
        require(
            get("/rest/v1/opciones_pregunta?select=id&id=eq.${req.opcionSeleccionadaId}&pregunta_id=eq.${req.preguntaId}&limit=1").isNotEmpty(),
        ) { "La opcion no pertenece a la pregunta." }
        val result = rpc("record_answer", buildJsonObject {
            put("p_usuario_id", usuarioId)
            put("p_intento_id", intentoId)
            put("p_pregunta_id", req.preguntaId)
            put("p_opcion_seleccionada_id", req.opcionSeleccionadaId)
        }).firstOrNull() ?: error("La respuesta no fue registrada.")
        val correcta = result.bool("es_correcta")
        val anulada = relacion.bool("anulada") == true || correcta == null
        return ResponderResponse(
            esCorrecta = !anulada && correcta == true,
            opcionCorrectaId = result.str("opcion_correcta_id"),
            anulada = anulada,
        )
    }

    /**
     * Cierra el intento y calcula sus totales.
     *
     * ### Fórmula (sin cambios) y qué pasa con las anuladas
     *
     * `total_respondidas` = respuestas EVALUABLES; `total_correctas` = las acertadas;
     * `total_falladas` = respondidas − correctas; `porcentaje_acierto` = correctas / respondidas;
     * `puntuacion` = correctas. Una pregunta ANULADA en el examen del intento ni suma ni resta ni
     * cuenta como «sin responder»: no está en `total_preguntas` (que son las evaluables, ver
     * [iniciar]) y sus respuestas se EXCLUYEN aquí aunque existan (defensa por si la anulación llegó
     * DESPUÉS de responder, o una versión anterior de `record_answer` la guardó).
     *
     * `total_sin_responder` = max(0, evaluables − respondidas), con las evaluables recalculadas al
     * cerrar (activas y no anuladas ahora mismo). Es una columna `integer not null default 0` de
     * `intentos_examen`.
     *
     * ### Contrato que consume la app móvil externa
     *
     * El intento devuelto lleva `totalPreguntas` (evaluables al abrir), `totalRespondidas`,
     * `totalCorrectas` y `porcentajeAcierto`, todos SIN anuladas. La app no debe restarlas ni
     * sumarlas por su cuenta: los totales ya vienen excluyéndolas.
     */
    fun finalizar(usuarioId: String, intentoId: String): AppIntentoDto {
        usuarioId.validatedUuid("usuarioId")
        intentoId.validatedUuid("intentoId")
        val intento = get("/rest/v1/intentos_examen?select=id,estado,examen_id&id=eq.$intentoId&usuario_id=eq.$usuarioId&limit=1").firstOrNull()
            ?: throw attemptNotOwned()
        require(intento.str("estado") == "en_progreso") { "El intento ya esta finalizado." }
        val examenId = intento.str("examen_id")?.validatedUuid("examenId")
        val asociaciones = examenId
            ?.let { get("/rest/v1/preguntas_examen?select=*&examen_id=eq.$it") }
            .orEmpty()
        val anuladas = asociaciones.filter { it.bool("anulada") == true }.mapNotNull { it.str("pregunta_id") }.toSet()
        val respuestas = get("/rest/v1/respuestas_intento?select=es_correcta,pregunta_id&intento_id=eq.$intentoId")
            .filter { it.str("pregunta_id") !in anuladas }
        val total = respuestas.size
        val correctas = respuestas.count { it.bool("es_correcta") == true }
        val porcentaje = if (total > 0) correctas * 100.0 / total else 0.0
        val sinResponder = if (examenId == null) 0 else maxOf(0, contarPreguntasEvaluables(examenId, asociaciones) - total)
        val body = buildJsonObject {
            put("estado", "finalizado")
            put("finalizado_en", Instant.now().toString())
            put("total_respondidas", total)
            put("total_correctas", correctas)
            put("total_falladas", total - correctas)
            put("total_sin_responder", sinResponder)
            put("porcentaje_acierto", porcentaje)
            put("puntuacion", correctas)
        }
        return patch("/rest/v1/intentos_examen?id=eq.$intentoId&usuario_id=eq.$usuarioId&estado=eq.en_progreso", body)
            .firstOrNull()?.toIntentoDto() ?: error("El intento cambio mientras se finalizaba.")
    }

    fun estadisticas(usuarioId: String): AppEstadisticasDto? {
        usuarioId.validatedUuid("usuarioId")
        return get("/rest/v1/estadisticas_usuario?select=*&usuario_id=eq.$usuarioId&limit=1").firstOrNull()?.let {
            AppEstadisticasDto(
                usuarioId = usuarioId,
                examenesFinalizados = it.int("examenes_finalizados") ?: 0,
                preguntasRespondidas = it.int("preguntas_respondidas") ?: 0,
                respuestasCorrectas = it.int("respuestas_correctas") ?: 0,
                porcentajeAcierto = it.dbl("porcentaje_acierto") ?: 0.0,
                puntosTotales = it.int("puntos_totales") ?: 0,
                nivel = it.int("nivel") ?: 1,
            )
        }
    }

    /**
     * Legacy reto of TODAY for [usuarioId] (D2-05 and `/home.retoDiario`). The database decides the day in the configured zone and the segment (the
     * row frozen at the first open, or the most specific eligible one) and creates nothing; `null` when the user has no row today. It used to read
     * the latest row of ANY segment with the JVM date (CERT-STREAKS-QUESTIONS-2026-10-21, migration 20261022103500).
     */
    fun retoDiario(usuarioId: String): AppRetoDto? =
        rpc("app_legacy_daily_challenge", buildJsonObject { put("p_usuario", usuarioId.validatedUuid("usuarioId")) })
            .firstOrNull()?.let {
                AppRetoDto(
                    id = it.str("id")!!,
                    fecha = it.str("fecha").orEmpty(),
                    titulo = it.str("titulo").orEmpty(),
                    descripcion = it.str("descripcion").orEmpty(),
                    objetivoPreguntas = it.int("objetivo_preguntas") ?: 0,
                    recompensaPuntos = it.int("recompensa_puntos") ?: 0,
                )
            }

    fun crearFeedback(usuarioId: String, req: AppFeedbackRequest): String {
        usuarioId.validatedUuid("usuarioId")
        req.preguntaId.validatedUuid("preguntaId")
        // MASTER6-API-006: campos acotados ANTES de cualquier lectura o escritura. `tipoFeedback` solo admite el
        // vocabulario del CHECK vivo `feedback_pregunta_tipo_feedback_check`; `descripcion`, como mucho
        // [FEEDBACK_DESCRIPTION_MAX] puntos de codigo (antes solo la acotaba el tope global de cuerpo, ~2 MB por fila).
        val tipoFeedback = req.tipoFeedback.ifBlank { "otro" }
        if (tipoFeedback !in FEEDBACK_TYPES) throw validationError(ErrorIssue("tipoFeedback", CanonicalIssue.INVALID_FORMAT))
        if (req.descripcion.codePointCount(0, req.descripcion.length) > FEEDBACK_DESCRIPTION_MAX) {
            throw validationError(ErrorIssue("descripcion", CanonicalIssue.OUT_OF_RANGE))
        }
        // E2-V1-R02: sin `intentoId` cualquiera reportaria cualquier pregunta sin comprobar acceso: es OBLIGATORIO (el intento solo existe si el usuario tuvo acceso al examen).
        val intentoRef = req.intentoId?.takeIf { it.isNotBlank() } ?: throw validationError(ErrorIssue("intentoId", CanonicalIssue.REQUIRED))
        intentoRef.let { intentoId ->
            intentoId.validatedUuid("intentoId")
            val examenId = get("/rest/v1/intentos_examen?select=examen_id&id=eq.$intentoId&usuario_id=eq.$usuarioId&limit=1")
                .firstOrNull()?.str("examen_id")
                ?: throw attemptNotOwned()
            if (get("/rest/v1/preguntas_examen?select=pregunta_id&examen_id=eq.$examenId&pregunta_id=eq.${req.preguntaId}&limit=1").isEmpty()) {
                throw CanonicalErrorCode.QUESTION_NOT_IN_ATTEMPT.exception()
            }
        }
        val body = buildJsonObject {
            put("usuario_id", usuarioId)
            put("pregunta_id", req.preguntaId)
            put("intento_id", intentoRef)
            put("tipo_feedback", tipoFeedback)
            if (req.descripcion.isNotBlank()) put("descripcion", req.descripcion)
            put("estado", "pendiente")
        }
        return post("/rest/v1/feedback_pregunta", body).first().str("id").orEmpty()
    }

    fun registrarEvento(usuarioId: String, req: AppEventoRequest): String {
        usuarioId.validatedUuid("usuarioId")
        require(req.eventVersion > 0) { "eventVersion debe ser mayor que cero." }
        require(!req.idempotencyKey.isNullOrBlank()) { "idempotencyKey es obligatoria para evitar duplicados por retry." }
        // MASTER-SEC-007: tamaños acotados. El tope de cuerpo real es `RequestBodyLimit` (413 por Content-Length > 2 MB) mas el
        // `max_size` de Caddy (ops/caddy/body-limit.caddy); aqui se acota cada campo (MASTER2-SEC-002).
        require(req.nombreEvento.isNotBlank() && req.nombreEvento.length <= EVENT_TEXT_MAX) { "nombreEvento invalido." }
        require(req.idempotencyKey.trim().length <= EVENT_IDEMPOTENCY_KEY_MAX) { "idempotencyKey demasiado larga." }
        listOf(req.pantalla, req.entidadTipo, req.entidadId).forEach { value ->
            require(value == null || value.length <= EVENT_TEXT_MAX) { "Campo de texto del evento demasiado largo." }
        }
        req.occurredEn?.let { occurred ->
            require(occurred.length <= EVENT_TEXT_MAX && runCatching { java.time.OffsetDateTime.parse(occurred) }.isSuccess) {
                "occurredEn debe ser una fecha-hora ISO-8601."
            }
        }
        req.especialidadId?.validatedUuid("especialidadId")
        // MASTER3-API-005: `p_entidad_id` es uuid en la RPC; un no-UUID llegaria a Postgres (22P02 -> 422) en vez de 400.
        req.entidadId?.validatedUuid("entidadId")
        require(req.propiedades.toString().toByteArray(Charsets.UTF_8).size <= EVENT_PROPERTIES_MAX_BYTES) {
            "propiedades supera el tamaño maximo."
        }
        // MASTER-SEC-007: un intento referenciado tiene que ser del llamador (como en crearFeedback), y una
        // pregunta referenciada junto a un intento tiene que pertenecer a su examen.
        req.intentoId?.let { intentoId ->
            intentoId.validatedUuid("intentoId")
            val examenId = get("/rest/v1/intentos_examen?select=examen_id&id=eq.$intentoId&usuario_id=eq.$usuarioId&limit=1")
                .firstOrNull()?.str("examen_id")
                ?: throw attemptNotOwned()
            req.preguntaId?.let { preguntaId ->
                preguntaId.validatedUuid("preguntaId")
                require(
                    get("/rest/v1/preguntas_examen?select=pregunta_id&examen_id=eq.$examenId&pregunta_id=eq.$preguntaId&limit=1").isNotEmpty(),
                ) { "La pregunta no pertenece al examen del intento." }
            }
        }
        req.preguntaId?.validatedUuid("preguntaId")
        val body = buildJsonObject {
            put("p_usuario_id", usuarioId)
            put("p_nombre_evento", req.nombreEvento)
            if (req.pantalla != null) put("p_pantalla", req.pantalla)
            if (req.entidadTipo != null) put("p_entidad_tipo", req.entidadTipo)
            if (req.entidadId != null) put("p_entidad_id", req.entidadId)
            put("p_propiedades", req.propiedades)
            put("p_event_version", req.eventVersion)
            put("p_occurred_en", req.occurredEn ?: Instant.now().toString())
            if (req.especialidadId != null) put("p_especialidad_id", req.especialidadId)
            if (req.intentoId != null) put("p_intento_id", req.intentoId)
            if (req.preguntaId != null) put("p_pregunta_id", req.preguntaId)
            put("p_idempotency_key", req.idempotencyKey.trim())
        }
        return rpc("record_event", body).firstOrNull()?.str("event_id")
            ?: error("El evento no fue registrado.")
    }

    fun commercialCatalog(): CommercialCatalogResponse {
        val products = get(
            "/rest/v1/productos_comerciales?select=id,codigo,tipo_producto,nombre,descripcion,plan_id&activo=eq.true&visible=eq.true&order=posicion.asc,codigo.asc",
        )
        val productIds = products.mapNotNull { it.str("id") }
        val tariffs = if (productIds.isEmpty()) {
            emptyList()
        } else {
            get("/rest/v1/tarifas_producto_comercial?select=*&producto_id=in.(${productIds.joinToString(",")})&activo=eq.true&visible=eq.true&order=posicion.asc")
        }
        val plans = get(
            "/rest/v1/planes_suscripcion?select=id,codigo,nombre,descripcion,nivel&activo=eq.true&visible=eq.true&order=posicion.asc,codigo.asc",
        )
        val planIds = plans.mapNotNull { it.str("id") }
        val benefits = if (planIds.isEmpty()) {
            emptyList()
        } else {
            get("/rest/v1/beneficios_plan?select=*&plan_id=in.(${planIds.joinToString(",")})&order=codigo_beneficio.asc")
        }
        val tariffsByProduct = tariffs.groupBy { it.str("producto_id") }
        val benefitsByPlan = benefits.groupBy { it.str("plan_id") }
        return CommercialCatalogResponse(
            products = products.map { product ->
                CommercialProductDto(
                    id = product.str("id")!!,
                    code = product.str("codigo").orEmpty(),
                    productType = product.str("tipo_producto").orEmpty(),
                    name = product.str("nombre").orEmpty(),
                    description = product.str("descripcion"),
                    planId = product.str("plan_id"),
                    tariffs = tariffsByProduct[product.str("id")].orEmpty().map { it.toCommercialTariff() },
                )
            },
            plans = plans.map { plan ->
                CommercialPlanDto(
                    id = plan.str("id")!!,
                    code = plan.str("codigo").orEmpty(),
                    name = plan.str("nombre").orEmpty(),
                    description = plan.str("descripcion"),
                    level = plan.int("nivel") ?: 0,
                    benefits = benefitsByPlan[plan.str("id")].orEmpty().map { it.toCommercialBenefit() },
                )
            },
        )
    }

    fun commercialPurchases(usuarioId: String): List<CommercialPurchaseDto> {
        usuarioId.validatedUuid("usuarioId")
        return get("/rest/v1/compras_usuario?select=*&usuario_id=eq.$usuarioId&order=comprada_en.desc.nullslast,creado_en.desc")
            .map { it.toCommercialPurchase() }
    }

    fun commercialSubscriptions(usuarioId: String): List<CommercialSubscriptionDto> {
        usuarioId.validatedUuid("usuarioId")
        return get("/rest/v1/suscripciones?select=*&usuario_id=eq.$usuarioId&order=inicio_en.desc")
            .map { it.toCommercialSubscription() }
    }

    private fun perfil(usuarioId: String): AppPerfilDto? =
        // PS/B8: solo lo que se publica en [AppPerfilDto].
        get("/rest/v1/perfiles_usuario?select=nombre_mostrar,username,es_invitado,onboarding_completado&usuario_id=eq.$usuarioId&limit=1").firstOrNull()?.let {
            AppPerfilDto(
                usuarioId = usuarioId,
                nombreMostrar = it.str("nombre_mostrar"),
                username = it.str("username"),
                esInvitado = it.bool("es_invitado") ?: false,
                onboardingCompletado = it.bool("onboarding_completado") ?: false,
            )
        }

    private fun JsonObject.toExamenDto(comunidadCodigos: Map<String, String> = emptyMap()) = AppExamenDto(
        id = str("id")!!,
        titulo = str("titulo").orEmpty(),
        descripcion = str("descripcion").orEmpty(),
        tipoExamen = str("tipo_examen").orEmpty(),
        tipoAcceso = str("tipo_acceso").orEmpty(),
        totalPreguntas = int("total_preguntas") ?: 0,
        anio = int("anio"),
        comunidadCodigo = str("comunidad_id")?.let(comunidadCodigos::get),
    )

    /**
     * `comunidad_id` → código ISO 3166-2:ES (`ES-MD`) de las comunidades que usan estos exámenes.
     *
     * La portada de un examen se resuelve en el cliente a partir de (tipo + comunidad) y necesita
     * un identificador ESTABLE de la comunidad: el uuid cambia entre entornos, el código no (es la
     * clave de unión con los vectores, ver la siembra de `comunidades_autonomas`). Una sola lectura
     * de una tabla de 19 filas, y sólo si algún examen tiene comunidad.
     *
     * Un fallo aquí NUNCA rompe el catálogo: los exámenes salen sin `comunidadCodigo` y el cliente
     * cae a su portada genérica.
     */
    private fun List<JsonObject>.comunidadCodigos(): Map<String, String> {
        if (none { it.str("comunidad_id") != null }) return emptyMap()
        return runCatching {
            get("/rest/v1/comunidades_autonomas?select=id,codigo").mapNotNull { row ->
                val id = row.str("id") ?: return@mapNotNull null
                val codigo = row.str("codigo")?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                id to codigo
            }.toMap()
        }.getOrDefault(emptyMap())
    }

    private fun JsonObject.toIntentoDto() = AppIntentoDto(
        id = str("id")!!,
        examenId = str("examen_id").orEmpty(),
        estado = str("estado").orEmpty(),
        totalPreguntas = int("total_preguntas") ?: 0,
        totalRespondidas = int("total_respondidas") ?: 0,
        totalCorrectas = int("total_correctas") ?: 0,
        porcentajeAcierto = dbl("porcentaje_acierto") ?: 0.0,
    )

    private fun JsonObject.toCommercialTariff() = CommercialTariffDto(
        id = str("id")!!,
        billingPeriod = str("periodo_facturacion").orEmpty(),
        pricePhase = str("fase_precio").orEmpty(),
        priceCents = int("precio_centimos") ?: 0,
        currency = str("moneda").orEmpty(),
        active = bool("activo") ?: false,
        visible = bool("visible") ?: false,
        position = int("posicion") ?: 0,
    )

    private fun JsonObject.toCommercialBenefit() = CommercialBenefitDto(
        id = str("id")!!,
        code = str("codigo_beneficio").orEmpty(),
        booleanValue = bool("valor_boolean"),
        integerValue = int("valor_integer"),
        numericValue = dbl("valor_numeric"),
        textValue = str("valor_text"),
    )

    private fun JsonObject.toCommercialPurchase() = CommercialPurchaseDto(
        id = str("id")!!,
        provider = str("proveedor").orEmpty(),
        productCode = str("producto_codigo").orEmpty(),
        productType = str("tipo_producto").orEmpty(),
        status = str("estado").orEmpty(),
        priceCents = int("precio_centimos"),
        currency = str("moneda").orEmpty(),
        externalTransactionId = str("identificador_transaccion"),
        purchasedAt = str("comprada_en"),
    )

    private fun JsonObject.toCommercialSubscription() = CommercialSubscriptionDto(
        id = str("id")!!,
        provider = str("proveedor").orEmpty(),
        productCode = str("producto_codigo").orEmpty(),
        status = str("estado").orEmpty(),
        startedAt = str("inicio_en").orEmpty(),
        endedAt = str("fin_en"),
        renewsAt = str("renovacion_en"),
        externalId = str("identificador_externo"),
    )

    // --- helpers REST ---
    // Todo sale por [transport]: credencial por la política, cliente compartido y
    // un único `failOnError` (dominio → [BackendDomainException]; el resto,
    // incluidos los fallos de red, → `IllegalStateException` que StatusPages redacta).
    private fun get(path: String): List<JsonObject> = transport.get(path).toJsonObjects()
    private fun rpc(function: String, body: JsonObject): List<JsonObject> =
        transport.rpc(function, json.encodeToString(body)).toJsonObjects()
    private fun post(path: String, body: JsonObject): List<JsonObject> =
        transport.send(
            method = "POST",
            path = path,
            body = json.encodeToString(buildJsonArray { add(body) }),
            prefer = "return=representation",
        ).toJsonObjects()
    private fun patch(path: String, body: JsonObject): List<JsonObject> =
        transport.send(
            method = "PATCH",
            path = path,
            body = json.encodeToString(body),
            prefer = "return=representation",
        ).toJsonObjects()

    /**
     * Objeto o array, porque PostgREST devuelve las dos formas: `record_event`
     * responde un objeto y `record_answer` un array. Un cuerpo vacío (un 201 sin
     * representación) es una lista vacía, no un error.
     */
    private fun String.toJsonObjects(): List<JsonObject> {
        if (isBlank()) return emptyList()
        val element = json.parseToJsonElement(this)
        return if (element is kotlinx.serialization.json.JsonArray) element.map { it.jsonObject } else listOf(element.jsonObject)
    }

    companion object {
        /**
         * Revocar un rol debe surtir efecto en segundos, no en la siguiente sesión.
         *
         * C4 (seguridad, plan 2026-11-19, sin MFA): 30 s. Antes 90 s (F-17) para que el refresco de 60 s de la franja SYSTEM
         * no pagara una lectura de rol cada vez; sin segundo factor, que un rol retirado (o una cuenta dada de baja) siga
         * operando minuto y medio pesa mas que una lectura de rol (con embed, una sola peticion) cada 30 s por administrador
         * activo. Una revocacion tarda como mucho 30 s en aplicarse.
         */
        internal const val ADMIN_ROLE_CACHE_TTL_MILLIS = 30_000L
        private const val ADMIN_ROLE_CACHE_MAX_ENTRIES = 1_000

        /**
         * `null` si falta `SUPABASE_URL` o la clave de servidor.
         *
         * La clave la resuelve [SupabaseRequestAuthPolicy.secretFromEnvironment]
         * (F-01): leía SÓLO `SUPABASE_SERVICE_ROLE_KEY`, así que con la
         * configuración canónica —sólo `SUPABASE_SECRET_KEY`— devolvía `null` y
         * `Application.module()` no arrancaba. [environment] existe para poder
         * probarlo sin tocar el entorno del proceso.
         */
        fun fromEnvironment(json: Json, environment: (String) -> String? = System::getenv): AppV1Gateway? {
            val url = environment("SUPABASE_URL")?.trimEnd('/').orEmpty()
            val key = SupabaseRequestAuthPolicy.secretFromEnvironment(environment)
            return if (url.isBlank() || key.isBlank()) null else AppV1Gateway(url, key, json)
        }

        /**
         * Sólo para tests: inyecta el `HttpClient` para poder observar lo que
         * sale de verdad hacia el upstream.
         *
         * Mismo patrón y mismo motivo que en `AdminV1Gateway.forTesting`. Se
         * añade ahora porque `iniciar` dimensiona la fila de un usuario final y
         * **qué consulta usa para contar** es parte del contrato, no un detalle:
         * sin esta costura no hay forma de fijar que el recuento significa lo
         * mismo que la entrega.
         */
        internal fun forTesting(
            supabaseUrl: String,
            serviceRoleKey: String,
            json: Json,
            client: HttpClient,
            clock: () -> Long = System::currentTimeMillis,
        ): AppV1Gateway = AppV1Gateway(supabaseUrl, serviceRoleKey, json, client, clock)
    }
}

private fun JsonObject.str(key: String): String? = this[key]?.jsonPrimitive?.contentOrNull
private fun JsonObject.int(key: String): Int? = this[key]?.jsonPrimitive?.intOrNull
private fun JsonObject.bool(key: String): Boolean? = this[key]?.jsonPrimitive?.booleanOrNull
private fun JsonObject.dbl(key: String): Double? = this[key]?.jsonPrimitive?.doubleOrNull
