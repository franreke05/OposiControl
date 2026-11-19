package com.oposicontrol.backend

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Host del trabajo periodico del reto diario (W2): llama a `app_generate_daily_challenges()` cada `CHALLENGE_JOB_SECONDS` (por defecto 900; 0 = apagado).
 * La funcion toma un cerrojo consultivo propio (`reto-job`): varias instancias pueden tener el bucle y solo una genera a la vez (lider unico por transaccion), y
 * la creacion es idempotente. Si el trabajo falla o esta apagado, el primer acceso del dia crea las filas que falten (`app_get_daily_challenge`), asi que
 * este bucle es una optimizacion, no un punto de fallo. Sin PII en los logs.
 */
internal object DailyChallengeJob {
    fun start(scope: CoroutineScope, upstream: EconomyUpstream, intervalSeconds: Long, log: (String) -> Unit = {}, after: suspend () -> Unit = {}): Job? {
        if (intervalSeconds <= 0) return null
        return scope.launch(kotlinx.coroutines.Dispatchers.IO) {
            delay(5_000)  // deja arrancar el servidor
            while (isActive) {
                for (function in listOf("app_generate_daily_challenges", "app_retry_deferred_free_ot", "app_job_dificultad", "app_job_ranking", "app_job_referidos", "app_job_foro")) {
                    runCatching { upstream.rpc(function, "{}") }
                        .onSuccess { if (!it.ok) log("daily challenge job $function: HTTP ${it.status}") }
                        .onFailure { log("daily challenge job $function failed: ${it::class.simpleName}") }
                }
                runCatching { after() }.onFailure { log("daily challenge job follow-up failed: ${it::class.simpleName}") }
                delay(intervalSeconds * 1_000)
            }
        }
    }

    fun intervalFrom(environment: (String) -> String? = System::getenv): Long = environment("CHALLENGE_JOB_SECONDS")?.trim()?.toLongOrNull() ?: 900L

    /**
     * PS/B7: DONDE corre el bucle. Por defecto SOLO en `control` (y en `combined`, desarrollo): antes corria en las dos
     * replicas bot con su timeout de 10 s, que cortaba RPC de mantenimiento que pueden durar ~30 s, y competia con el
     * trafico de la app. `CHALLENGE_JOB_ENABLED=true|false` lo fuerza en cualquier perfil (compose lo fija explicito:
     * bots `false`, control `true`); `consumer` nunca lo arranca por defecto.
     */
    fun runsOn(profile: ServerProfile, environment: (String) -> String? = System::getenv): Boolean =
        when (environment("CHALLENGE_JOB_ENABLED")?.trim()?.lowercase()) {
            "true" -> true
            "false" -> false
            else -> profile == ServerProfile.CONTROL || profile == ServerProfile.COMBINED
        }

    /** PS/B7: timeout propio de cada RPC del bucle (`CHALLENGE_JOB_UPSTREAM_TIMEOUT_MS`, por defecto 40 s; nunca menos de 35 s). */
    fun requestTimeoutFrom(environment: (String) -> String? = System::getenv): java.time.Duration =
        java.time.Duration.ofMillis(
            (environment("CHALLENGE_JOB_UPSTREAM_TIMEOUT_MS")?.trim()?.toLongOrNull() ?: DEFAULT_JOB_TIMEOUT_MS).coerceAtLeast(MIN_JOB_TIMEOUT_MS),
        )

    const val DEFAULT_JOB_TIMEOUT_MS = 40_000L
    const val MIN_JOB_TIMEOUT_MS = 35_000L
}
