package com.oposicontrol.backend

import io.ktor.http.ContentType
import io.ktor.http.content.OutgoingContent
import io.ktor.serialization.ContentConverter
import io.ktor.serialization.kotlinx.KotlinxSerializationConverter
import io.ktor.server.application.ApplicationCallPipeline
import io.ktor.server.routing.Route
import io.ktor.server.routing.RoutingNode
import io.ktor.util.reflect.TypeInfo
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.charsets.Charset
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * C4: marca de corrutina "esta peticion es del plano admin". La pone [strictAdminJsonBodies] alrededor de todo lo que va
 * detras de `gateway-auth`; [AdminAwareJsonConverter] la lee al DECODIFICAR un cuerpo.
 *
 * Por que asi y no un ContentNegotiation propio en la ruta: Ktor no admite instalar el mismo plugin en la aplicacion y en
 * una ruta (DuplicatePluginException), y el conversor no recibe la llamada, pero si corre en su corrutina.
 */
internal object AdminStrictJsonBodies : AbstractCoroutineContextElement(Key) {
    object Key : CoroutineContext.Key<AdminStrictJsonBodies>
}

/** Envuelve la ruta (y sus hijas) para que sus cuerpos JSON se decodifiquen con [AdminStrictRequestJson]. */
internal fun Route.strictAdminJsonBodies() {
    // Ktor 3: `Route` es una interfaz; el nodo real (RoutingNode) es la pipeline que admite interceptores.
    val node = this as? RoutingNode ?: error("strictAdminJsonBodies necesita un RoutingNode")
    node.intercept(ApplicationCallPipeline.Plugins) {
        withContext(AdminStrictJsonBodies) { proceed() }
    }
}

/**
 * El conversor JSON del servidor: codifica SIEMPRE con el Json de la aplicacion (respuestas identicas a las de antes) y
 * decodifica con el estricto solo dentro de [strictAdminJsonBodies]; fuera (app, auth, publico) sigue el laxo.
 */
internal class AdminAwareJsonConverter(lenient: Json, strict: Json = AdminStrictRequestJson) : ContentConverter {
    private val lenientConverter = KotlinxSerializationConverter(lenient)
    private val strictConverter = KotlinxSerializationConverter(strict)

    override suspend fun serialize(contentType: ContentType, charset: Charset, typeInfo: TypeInfo, value: Any?): OutgoingContent? =
        lenientConverter.serialize(contentType, charset, typeInfo, value)

    override suspend fun deserialize(charset: Charset, typeInfo: TypeInfo, content: ByteReadChannel): Any? {
        val strict = currentCoroutineContext()[AdminStrictJsonBodies.Key] != null
        return (if (strict) strictConverter else lenientConverter).deserialize(charset, typeInfo, content)
    }
}
