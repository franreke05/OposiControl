package com.oposicontrol.backend

import io.lettuce.core.ClientOptions
import io.lettuce.core.RedisClient
import io.lettuce.core.SetArgs
import io.lettuce.core.SocketOptions
import io.lettuce.core.TimeoutOptions
import io.lettuce.core.protocol.ProtocolVersion
import io.micrometer.core.instrument.Counter
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/**
 * SEC-V1-10: lista de sesiones revocadas (deny-list) compartida por todas las replicas en Valkey.
 *
 * Un access token de Supabase vive hasta su `exp` (1 h por defecto) aunque GoTrue ya haya cerrado la sesion: el cierre de
 * sesion, el cambio de contrasena y la baja de una cuenta solo matan los refresh tokens. Esta lista cierra esa ventana:
 *
 * - `oposibots:revoked:session:<session_id>` = la sesion (claim `session_id`) esta revocada. TTL = vida restante del token.
 * - `oposibots:revoked:user:<sub>` = epoch (s) de corte: se rechaza cualquier token de ese usuario con `iat` ANTERIOR al
 *   corte. Cubre los eventos que afectan a TODAS las sesiones del usuario (logout `scope=global`, contrasena cambiada,
 *   baja por un administrador), donde no se conocen los `session_id` del resto de dispositivos. TTL = vida maxima de un
 *   access token ([JWT_MAX_LIFETIME_SECONDS_ENV], 3600 por defecto, el `JWT expiry` de Supabase).
 *
 * POLITICA ANTE FALLO (decision documentada): FALLA CERRADO, igual que el limitador de auth
 * ([ValkeyOposiBotsAuthRateLimiter]). Si Valkey no responde, [isRevoked] lanza [java.io.IOException] y el verificador lo
 * propaga; todos sus llamadores ya traducen esa excepcion a 503 UPSTREAM_UNAVAILABLE con `Retry-After` (nunca 401, que
 * cerraria la sesion del cliente). No cambia la disponibilidad real: toda ruta canonica ya pasa por el limitador, que ya
 * falla cerrado contra el mismo Valkey.
 *
 * Riesgos residuales (documentados en el acta SS): Valkey corre sin persistencia (`--save ""`), asi que un reinicio de
 * Valkey olvida las revocaciones vivas (como mucho la vida de un token: la situacion previa a este cambio); y su politica
 * `volatile-ttl` desaloja primero las claves con TTL mas corto (los contadores de 60 s del limitador) antes que estas.
 */
internal interface SessionRevocationStore : AutoCloseable {
    /**
     * `true` si el token esta revocado. BLOQUEA (lo llama el verificador, ya en el pool IO). Lanza [java.io.IOException] si
     * no se puede comprobar (fail closed -> 503).
     */
    fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?): Boolean

    /** Revoca una sesion concreta durante [ttlSeconds]. Lanza [java.io.IOException] si no se pudo escribir. */
    fun revokeSession(sessionId: String, ttlSeconds: Long)

    /** Revoca todo token de [subject] emitido antes de [cutoffEpochSeconds]. Lanza [java.io.IOException] si no se pudo escribir. */
    fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long)

    override fun close() = Unit
}

internal const val JWT_MAX_LIFETIME_SECONDS_ENV = "JWT_MAX_LIFETIME_SECONDS"
internal const val DEFAULT_JWT_MAX_LIFETIME_SECONDS = 3_600L

/** Margen sobre la vida restante del token (relojes de replica ligeramente desfasados). */
private const val REVOCATION_TTL_SKEW_SECONDS = 60L

internal fun jwtMaxLifetimeSeconds(environment: (String) -> String? = System::getenv): Long =
    environment(JWT_MAX_LIFETIME_SECONDS_ENV)?.trim()?.toLongOrNull()?.takeIf { it in 60..604_800 } ?: DEFAULT_JWT_MAX_LIFETIME_SECONDS

/** Prometheus: `session_revocation_failures_total{op="check|write"}`. */
internal const val SESSION_REVOCATION_FAILURES_METRIC = "session.revocation.failures"
private val revocationFailureCounters = ConcurrentHashMap<String, Counter>()

internal fun recordSessionRevocationFailure(op: String) {
    revocationFailureCounters.computeIfAbsent(op) {
        Counter.builder(SESSION_REVOCATION_FAILURES_METRIC)
            .description("Fallos de la lista de sesiones revocadas (check = 503 fail-closed; write = revocacion no guardada)")
            .tag("op", it)
            .register(BackendPrometheusMetrics.registry)
    }.increment()
}

private val RevocationLogger = org.slf4j.LoggerFactory.getLogger("OC-KTOR-SESSION-REVOCATION")

/** Los datos de revocacion de un access token YA verificado por el [SupabaseJwtVerifier] ([VerifiedJwtClaims]). */
internal data class AccessTokenRevocationClaims(val subject: String, val sessionId: String?, val expiresAtEpochSeconds: Long?)

/**
 * Revoca la sesion del token y, si [userWide], todos los tokens del usuario emitidos hasta ahora (logout global).
 * BLOQUEA. Lanza [java.io.IOException] si Valkey no respondio.
 */
internal fun SessionRevocationStore.revokeAccessToken(
    claims: AccessTokenRevocationClaims,
    userWide: Boolean,
    nowEpochSeconds: Long = System.currentTimeMillis() / 1_000,
    maxLifetimeSeconds: Long = jwtMaxLifetimeSeconds(),
) {
    val remaining = (claims.expiresAtEpochSeconds?.minus(nowEpochSeconds) ?: maxLifetimeSeconds).coerceAtLeast(1)
    claims.sessionId?.let { revokeSession(it, remaining + REVOCATION_TTL_SKEW_SECONDS) }
    if (userWide) {
        revokeUserTokensIssuedBefore(claims.subject, nowEpochSeconds, maxOf(remaining, maxLifetimeSeconds) + REVOCATION_TTL_SKEW_SECONDS)
    }
}

/** Revoca todos los tokens de [subject] emitidos hasta ahora (baja, contrasena cambiada). BLOQUEA; lanza [java.io.IOException]. */
internal fun SessionRevocationStore.revokeAllUserTokens(
    subject: String,
    nowEpochSeconds: Long = System.currentTimeMillis() / 1_000,
    maxLifetimeSeconds: Long = jwtMaxLifetimeSeconds(),
) = revokeUserTokensIssuedBefore(subject, nowEpochSeconds, maxLifetimeSeconds + REVOCATION_TTL_SKEW_SECONDS)

/** Solo desarrollo y pruebas (modo `memory` de los limitadores). Una replica: no se comparte. */
internal class InMemorySessionRevocationStore(
    private val nowMillis: () -> Long = System::currentTimeMillis,
) : SessionRevocationStore {
    private val sessions = ConcurrentHashMap<String, Long>()
    private val userCutoffs = ConcurrentHashMap<String, Pair<Long, Long>>()

    override fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?): Boolean {
        val now = nowMillis()
        if (sessionId != null && (sessions[sessionId] ?: 0L) > now) return true
        val (cutoff, expiresAt) = userCutoffs[subject] ?: return false
        if (expiresAt <= now) return false
        return issuedAtEpochSeconds == null || issuedAtEpochSeconds < cutoff
    }

    override fun revokeSession(sessionId: String, ttlSeconds: Long) {
        sessions[sessionId] = nowMillis() + ttlSeconds * 1_000
    }

    override fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long) {
        userCutoffs[subject] = cutoffEpochSeconds to nowMillis() + ttlSeconds * 1_000
    }
}

/**
 * Valkey real. Mismos topes que el limitador (conexion 1 s, comando 2 s, RESP2). Conecta al construirse: Valkey caido en
 * el arranque = arranque fallido (fail closed, igual que el limitador).
 */
internal class ValkeySessionRevocationStore(
    url: String,
    connectTimeout: Duration = ValkeyOposiBotsAuthRateLimiter.DEFAULT_CONNECT_TIMEOUT,
    private val commandTimeout: Duration = ValkeyOposiBotsAuthRateLimiter.DEFAULT_COMMAND_TIMEOUT,
) : SessionRevocationStore {
    private val client = RedisClient.create(url).apply {
        setDefaultTimeout(commandTimeout)
        options = ClientOptions.builder()
            .protocolVersion(ProtocolVersion.RESP2)
            .socketOptions(SocketOptions.builder().connectTimeout(connectTimeout).build())
            .timeoutOptions(TimeoutOptions.enabled(commandTimeout))
            .build()
    }
    private val connection = client.connect()

    override fun isRevoked(sessionId: String?, subject: String, issuedAtEpochSeconds: Long?): Boolean {
        val keys = listOfNotNull(sessionId?.let(::sessionKey), userKey(subject))
        val values = guarded("check") {
            connection.async().mget(*keys.toTypedArray()).get(commandTimeout.toMillis(), TimeUnit.MILLISECONDS)
        }
        val byKey = values.associate { it.key to it.getValueOrElse(null) }
        if (sessionId != null && byKey[sessionKey(sessionId)] != null) return true
        val cutoff = byKey[userKey(subject)]?.toLongOrNull() ?: return false
        return issuedAtEpochSeconds == null || issuedAtEpochSeconds < cutoff
    }

    override fun revokeSession(sessionId: String, ttlSeconds: Long) {
        guarded("write") {
            connection.async().set(sessionKey(sessionId), "1", SetArgs.Builder.ex(ttlSeconds.coerceAtLeast(1)))
                .get(commandTimeout.toMillis(), TimeUnit.MILLISECONDS)
        }
    }

    override fun revokeUserTokensIssuedBefore(subject: String, cutoffEpochSeconds: Long, ttlSeconds: Long) {
        guarded("write") {
            connection.async().set(userKey(subject), cutoffEpochSeconds.toString(), SetArgs.Builder.ex(ttlSeconds.coerceAtLeast(1)))
                .get(commandTimeout.toMillis(), TimeUnit.MILLISECONDS)
        }
    }

    private fun <T> guarded(op: String, block: () -> T): T = try {
        block()
    } catch (interrupted: InterruptedException) {
        Thread.currentThread().interrupt()
        recordSessionRevocationFailure(op)
        throw java.io.InterruptedIOException("session revocation $op interrupted").apply { initCause(interrupted) }
    } catch (failure: Exception) {
        // RedisException, TimeoutException, ExecutionException: Valkey no disponible -> fail closed.
        recordSessionRevocationFailure(op)
        RevocationLogger.warn("session revocation store unavailable op={} type={}", op, failure::class.simpleName)
        throw java.io.IOException("session revocation store unavailable ($op)", failure)
    }

    override fun close() {
        connection.close()
        client.shutdown()
    }

    private fun sessionKey(sessionId: String) = "$KEY_PREFIX:session:$sessionId"
    private fun userKey(subject: String) = "$KEY_PREFIX:user:$subject"

    companion object {
        const val KEY_PREFIX = "oposibots:revoked"
    }
}

/**
 * El almacen de revocaciones de este proceso, con el MISMO Valkey (y modo) que su limitador: `bot`/`consumer`/`combined`
 * usan `AUTH_RATE_LIMIT_MODE` + `VALKEY_URL`; `control`, `ADMIN_RATE_LIMIT_MODE` + `ADMIN_RATE_LIMIT_VALKEY_URL`. En
 * produccion ambos apuntan al mismo servicio `valkey` (compose), asi que una baja hecha en control la ven las replicas bot.
 * `memory` (solo desarrollo) = en memoria; sin modo = sin lista (solo pruebas/desarrollo sin limitador).
 */
internal fun sessionRevocationStoreFromEnvironment(
    serverProfile: ServerProfile,
    environment: (String) -> String? = System::getenv,
    valkey: (String) -> SessionRevocationStore = ::ValkeySessionRevocationStore,
): SessionRevocationStore? {
    fun env(name: String) = environment(name)?.trim()?.takeIf(String::isNotBlank)
    val (mode, url) = if (serverProfile == ServerProfile.CONTROL) {
        env(ADMIN_RATE_LIMIT_MODE_ENV) to env(ADMIN_RATE_LIMIT_VALKEY_URL_ENV)
    } else {
        (env("AUTH_RATE_LIMIT_MODE") ?: env(ADMIN_RATE_LIMIT_MODE_ENV)) to (env("VALKEY_URL") ?: env(ADMIN_RATE_LIMIT_VALKEY_URL_ENV))
    }
    return when (mode?.lowercase()) {
        // SI-1.4: modo valkey sin URL es una configuracion rota. Arrancar sin deny-list (logout, contrasena y baja sin efecto
        // hasta que caduque el token) seria fallar en abierto y en silencio: se corta el arranque, como el limitador.
        "valkey" -> valkey(
            url ?: error(
                if (serverProfile == ServerProfile.CONTROL) {
                    "SESSION_REVOCATION: ADMIN_RATE_LIMIT_MODE=valkey requires ADMIN_RATE_LIMIT_VALKEY_URL"
                } else {
                    "SESSION_REVOCATION: rate limit mode valkey requires VALKEY_URL (or ADMIN_RATE_LIMIT_VALKEY_URL)"
                },
            ),
        )
        "memory" -> InMemorySessionRevocationStore()
        else -> null
    }
}
