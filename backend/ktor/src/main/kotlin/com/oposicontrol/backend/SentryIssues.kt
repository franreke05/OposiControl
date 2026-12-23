package com.oposicontrol.backend

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.time.Duration
import java.util.concurrent.TimeUnit

/** Lo que Sentry dice ahora. [issues] `null` = no se ha podido leer; lista vacía = ningún error sin resolver. */
internal data class SentryReading(val configured: Boolean, val issues: List<AdminSentryIssueDto>? = null)

internal fun interface SentryIssuesProvider {
    fun read(): SentryReading
}

/**
 * Los errores sin resolver de Sentry, para la pantalla «Sistema».
 *
 * Los pregunta Ktor y no el panel: el token de Sentry vive solo en el servidor y el panel recibe un resumen. El token
 * necesita un único permiso, leer (`event:read`), y no aparece en la URL, en los logs ni en los errores.
 */
internal class SentryIssuesGateway(
    apiUrl: String,
    organization: String,
    private val token: String,
    private val client: HttpClient = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(2)).build(),
    private val requestTimeout: Duration = Duration.ofSeconds(3),
    /** También se recuerda un fallo: con Sentry caído, cada refresco del panel no puede esperar el timeout entero. */
    private val cacheMillis: Long = 60_000L,
    private val nowMillis: () -> Long = { System.nanoTime() / 1_000_000 },
) : SentryIssuesProvider {
    private val endpoint = URI.create(
        "${apiUrl.trimEnd('/')}/api/0/organizations/$organization/issues/" +
            // project=-1: todos los proyectos. Sin ello Sentry solo mira los del equipo de quien creó el token y puede contestar [].
            "?project=-1&query=${URLEncoder.encode("is:unresolved", StandardCharsets.UTF_8)}&statsPeriod=14d&sort=date&limit=$SENTRY_ISSUES_LIMIT",
    )
    private var cachedAtMillis: Long? = null
    private var cached = SentryReading(configured = true)

    @Synchronized
    override fun read(): SentryReading {
        val at = cachedAtMillis
        if (at == null || nowMillis() - at >= cacheMillis) {
            cached = SentryReading(configured = true, issues = fetch())
            cachedAtMillis = nowMillis()
        }
        return cached
    }

    private fun fetch(): List<AdminSentryIssueDto>? = runCatching {
        val request = HttpRequest.newBuilder(endpoint)
            .timeout(requestTimeout)
            .header("Authorization", "Bearer $token")
            .header("Accept", "application/json")
            .GET()
            .build()
        // El timeout de la petición no cubre la lectura del cuerpo: el tope de verdad es este `get`.
        val pending = client.sendAsync(request, HttpResponse.BodyHandlers.ofString())
        val response = try {
            pending.get(requestTimeout.toMillis() + 1_000, TimeUnit.MILLISECONDS)
        } finally {
            pending.cancel(true)
        }
        if (response.statusCode() !in 200..299) null else parseSentryIssues(response.body())
    }.getOrNull()

    companion object {
        /** Sin token o sin organización no hay lectura: se dice «sin configurar», no es un error de arranque. */
        fun fromEnvironment(environment: (String) -> String? = System::getenv): SentryIssuesProvider {
            val token = environment("SENTRY_API_TOKEN")?.trim().orEmpty()
            val organization = environment("SENTRY_ORG")?.trim().orEmpty()
            val apiUrl = environment("SENTRY_API_URL")?.trim().orEmpty().ifBlank { "https://sentry.io" }
            // El token viaja en una cabecera: nunca por http ni con una organización que altere la ruta.
            val usable = token.isNotEmpty() && organization.matches(Regex("[a-z0-9-]+")) && apiUrl.startsWith("https://")
            return if (usable) SentryIssuesGateway(apiUrl, organization, token) else SentryIssuesProvider { SentryReading(configured = false) }
        }
    }
}

internal const val SENTRY_ISSUES_LIMIT = 10

/** `null` = el cuerpo no es la lista que se espera. Una fila sin título se descarta; el resto se conserva. */
internal fun parseSentryIssues(body: String): List<AdminSentryIssueDto>? = runCatching {
    Json.parseToJsonElement(body).jsonArray.mapNotNull { element ->
        val issue = element.jsonObject
        fun JsonObject.text(key: String) = this[key]?.let { runCatching { it.jsonPrimitive.contentOrNull }.getOrNull() }?.takeIf(String::isNotBlank)
        AdminSentryIssueDto(
            // El título puede arrastrar el mensaje de la excepción: se depura igual que lo que se envía a Sentry.
            titulo = issue.text("title")?.redactSensitiveText()?.take(300) ?: return@mapNotNull null,
            proyecto = runCatching { issue["project"]?.jsonObject?.text("slug") }.getOrNull(),
            nivel = issue.text("level"),
            veces = issue.text("count")?.toLongOrNull(),
            ultimaVez = issue.text("lastSeen"),
        )
    }.take(SENTRY_ISSUES_LIMIT)
}.getOrNull()
