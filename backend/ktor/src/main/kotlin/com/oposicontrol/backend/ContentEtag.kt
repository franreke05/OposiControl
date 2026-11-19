package com.oposicontrol.backend

import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.response.header
import io.ktor.server.response.respond
import kotlinx.serialization.json.Json
import java.security.MessageDigest

/**
 * PS/B8 (FA59): ETag FUERTE de contenido para lecturas de la app que se repiten mucho (lista del catalogo D2-01 y feed de
 * noticias D4-18). El hash se calcula sobre la serializacion del cuerpo tal como se le serviria a ESTE usuario (estado de
 * acceso y URLs firmadas incluidos), asi que dos usuarios distintos no comparten ETag salvo que vean exactamente lo mismo.
 * Con `If-None-Match` igual se responde 304 sin cuerpo: el servidor ya hizo las lecturas, lo que se ahorra es la
 * transferencia y el trabajo del cliente (y con `max-age=60` la app ni siquiera pregunta durante un minuto).
 */
internal val ContentEtagJson = Json { encodeDefaults = true }

internal fun contentEtag(serialized: String): String {
    val digest = MessageDigest.getInstance("SHA-256").digest(serialized.toByteArray(Charsets.UTF_8))
    return "\"c-" + digest.joinToString("") { "%02x".format(it) }.take(32) + "\""
}

/** Responde [body] con `Cache-Control: [cacheControl]` y su ETag de contenido, o 304 si `If-None-Match` coincide. */
internal suspend inline fun <reified T : Any> ApplicationCall.respondWithContentEtag(body: T, cacheControl: String) {
    val etag = contentEtag(ContentEtagJson.encodeToString(body))
    response.header(HttpHeaders.CacheControl, cacheControl)
    response.header(HttpHeaders.ETag, etag)
    if (ifNoneMatchMatches(request.header(HttpHeaders.IfNoneMatch), etag)) {
        respond(HttpStatusCode.NotModified)
    } else {
        respond(body)
    }
}

internal const val PRIVATE_MAX_AGE_60 = "private, max-age=60"
