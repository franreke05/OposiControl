package com.oposicontrol.backend

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.put
import kotlinx.serialization.serializer

// =====================================================================
// Pasarela del runtime de examen (SLICE 3: D2-03, D2-07..D2-12, D2-65). PostgREST con la clave de servicio.
//
// - ESCRITURAS: solo las cuatro RPC atomicas de `20261008100100_slice3_attempt_command_rpcs.sql`, endurecidas por
//   `20261008100200_slice3_attempt_hardening.sql` (SECURITY DEFINER, EXECUTE solo `service_role`). Devuelven `{outcome: ...}`; traducirlo al sobre canonico es de [AttemptService].
// - LECTURAS: SIEMPRE con `usuario_id = <sub del JWT>` en el filtro del intento (un intento ajeno no existe), y siempre
//   ACOTADAS (un intento tiene como mucho [MAX_ATTEMPT_QUESTIONS] preguntas). Ninguna regla de negocio aqui.
// - SEC-004: la solucion (`revisiones_pregunta.solucion`, o `soluciones_pregunta` en un intento legacy sin revision) solo
//   se lee en [reviewPage] y [resultQuestions], que el servicio llama UNICAMENTE con el intento ya `finalizado`, y solo su
//   `opcion_correcta_id`. [questionPage] (D2-08) pide `contenido` y nada mas; `razonamiento` no se lee en ningun sitio.
// - VERSIONADO P0 (20261022100000): las lecturas de contenido van a la revision INMUTABLE ligada al empezar; las rutas y
//   buckets de los recursos que guarda son internos y solo [AttemptService.resourceAccess] los usa (para firmar).
// - DEC-015 (decidida 2026-10-13): la correccion que se ensena con el intento ABIERTO sale SOLO de la fila propia del
//   usuario en `respuestas_intento` (`es_correcta`, `opcion_correcta_id`, que `app_record_attempt_answer` escribe al
//   responder). Una pregunta sin tocar no tiene fila y una saltada las tiene a `null`: no hay nada que leer de mas.
// =====================================================================

/** Puerto bloqueante hacia Supabase para los intentos. */
internal interface AttemptUpstream {
    fun get(path: String): String

    fun rpc(function: String, body: String): String

    /** URL firmada y temporal de un objeto de un bucket PRIVADO (Storage sirve los bytes; nunca se persiste). */
    fun signedUrl(bucket: String, objectPath: String, expiresInSeconds: Int): String =
        throw CanonicalErrorCode.INTERNAL.exception()
}

internal class TransportAttemptUpstream(private val transport: SupabaseRequestTransport) : AttemptUpstream {
    override fun get(path: String): String = transport.get(path)

    override fun rpc(function: String, body: String): String = transport.rpc(function, body)

    override fun signedUrl(bucket: String, objectPath: String, expiresInSeconds: Int): String =
        transport.storageSignedUrl(bucket, objectPath, expiresInSeconds)

    companion object {
        fun fromEnvironment(environment: (String) -> String? = System::getenv): TransportAttemptUpstream? =
            SupabaseRequestTransport.fromEnvironment(environment)?.let(::TransportAttemptUpstream)
    }
}

// ---------- filas (snake_case, tal cual vive en la base) ----------

@Serializable
internal data class AttemptRow(
    val id: String,
    @SerialName("examen_id") val examenId: String? = null,
    val estado: String,
    @SerialName("motivo_fin") val motivoFin: String? = null,
    @SerialName("iniciado_en") val iniciadoEn: String,
    @SerialName("finalizado_en") val finalizadoEn: String? = null,
    @SerialName("duracion_segundos") val duracionSegundos: Int? = null,
    @SerialName("total_preguntas") val totalPreguntas: Int = 0,
    @SerialName("total_respondidas") val totalRespondidas: Int = 0,
    @SerialName("total_correctas") val totalCorrectas: Int = 0,
    @SerialName("total_falladas") val totalFalladas: Int = 0,
    @SerialName("total_sin_responder") val totalSinResponder: Int = 0,
    @SerialName("tipo_examen_snapshot") val tipoExamenSnapshot: String? = null,
    @SerialName("especialidad_snapshot_id") val especialidadSnapshotId: String? = null,
    @SerialName("ultima_pregunta_posicion") val ultimaPreguntaPosicion: Int? = null,
    @SerialName("es_demo") val esDemo: Boolean = false,
    /** FA47: intento de practica (OposiQuizzes rapidos): sin examen, siempre `es_demo` en la base (nunca cuenta). */
    @SerialName("es_practica") val esPractica: Boolean = false,
    /** FA31: la regla de anuladas congelada al EMPEZAR; `null` = intento anterior (regla viva M10, nota con la formula DEC-013). */
    @SerialName("regla_anuladas") val reglaAnuladas: String? = null,
    @SerialName("penalizacion_num") val penalizacionNum: Int? = null,
    @SerialName("penalizacion_den") val penalizacionDen: Int? = null,
    /** FA36: penalizacion racional congelada al empezar (`null` = intento anterior). */
    @SerialName("penalizacion_racional") val penalizacionRacional: Boolean? = null,
    @SerialName("penalizacion_descuento") val penalizacionDescuento: Double? = null,
    /** FA31: la calcula la base al finalizar (una sola implementacion); `null` = intento anterior o sin evaluables. */
    val nota: Double? = null,
    @SerialName("total_evaluables") val totalEvaluables: Int? = null,
    @SerialName("total_anuladas") val totalAnuladas: Int? = null,
    @SerialName("reservas_usadas") val reservasUsadas: Int? = null,
    @SerialName("anuladas_sin_reserva") val anuladasSinReserva: Int? = null,
)

@Serializable
internal data class AttemptAnswerRow(
    @SerialName("pregunta_id") val preguntaId: String,
    @SerialName("opcion_seleccionada_id") val opcionSeleccionadaId: String? = null,
    @SerialName("es_correcta") val esCorrecta: Boolean? = null,
    /** La opcion correcta copiada en la fila al responder (FK `ON DELETE SET NULL`: puede faltar con `es_correcta` presente). */
    @SerialName("opcion_correcta_id") val opcionCorrectaId: String? = null,
    val revision: Int = 1,
    @SerialName("respondida_en") val respondidaEn: String? = null,
    @SerialName("actualizada_en") val actualizadaEn: String? = null,
    @SerialName("creada_en") val creadaEn: String? = null,
    @SerialName("tiempo_respuesta_ms") val tiempoRespuestaMs: Int? = null,
    @SerialName("tiempo_respuesta_segundos") val tiempoRespuestaSegundos: Int? = null,
    @SerialName("primera_opcion_id") val primeraOpcionId: String? = null,
    @SerialName("primera_es_correcta") val primeraEsCorrecta: Boolean? = null,
    @SerialName("cambio_respuesta") val cambioRespuesta: Boolean = false,
    @SerialName("es_primer_intento_pregunta") val esPrimerIntentoPregunta: Boolean = false,
)

@Serializable
internal data class OptionRow(val id: String, val letra: String, @SerialName("texto_opcion") val textoOpcion: String, val posicion: Int = 0)

@Serializable
internal data class TagRef(val id: String, val nombre: String)

@Serializable
internal data class QuestionTagRow(val etiquetas: TagRef? = null)

@Serializable
private data class SolutionRef(@SerialName("opcion_correcta_id") val opcionCorrectaId: String? = null)

/** El agregado de pregunta embebido. [soluciones] llega como objeto (FK unica) o lista segun PostgREST: se lee con [correctOptionId]. */
@Serializable
internal data class QuestionRef(
    @SerialName("codigo_pregunta") val codigoPregunta: String? = null,
    @SerialName("tipo_pregunta") val tipoPregunta: String? = null,
    val titulo: String? = null,
    @SerialName("opciones_pregunta") val opciones: List<OptionRow> = emptyList(),
    @SerialName("soluciones_pregunta") val soluciones: JsonElement? = null,
    @SerialName("etiquetas_pregunta") val etiquetas: List<QuestionTagRow> = emptyList(),
)

@Serializable
internal data class FrozenQuestionRow(
    val posicion: Int,
    @SerialName("pregunta_id") val preguntaId: String,
    @SerialName("estado_final") val estadoFinal: String? = null,
    /** 20261022100000: la revision INMUTABLE a la que el intento quedo ligado al empezar. `null` = intento anterior (legacy, contenido vivo). */
    @SerialName("revision_pregunta_id") val revisionId: String? = null,
    @SerialName("revisiones_pregunta") val revision: RevisionRef? = null,
    val preguntas: QuestionRef? = null,
    /** FA31: PRINCIPAL | RESERVA_ACTIVA | RESERVA_NO_USADA, congelado al empezar; `null` = intento anterior. */
    val rol: String? = null,
    @SerialName("anulada_al_inicio") val anuladaAlInicio: Boolean? = null,
    @SerialName("sustituye_a_posicion") val sustituyeAPosicion: Int? = null,
)

// ---------- revision inmutable (public.revisiones_pregunta, 20261022100000) ----------

@Serializable
internal data class RevisionOption(val id: String, val letra: String, val texto: String, val posicion: Int = 0)

/** Recurso V1 congelado en la revision. `ruta` / `bucket` son internos: Ktor NUNCA los serializa al cliente. */
@Serializable
internal data class RevisionResource(
    val id: String,
    val tipo: String,
    val titulo: String? = null,
    val posicion: Int = 0,
    val bucket: String? = null,
    val ruta: String? = null,
    val mime: JsonElement? = null,
    val bytes: JsonElement? = null,
    val durationMs: JsonElement? = null,
    val envelope: JsonElement? = null,
    /** Solo la imagen del enunciado (petición 6 de contenido) lleva estas dos claves. */
    val enunciado: Boolean = false,
    val alt: String? = null,
)

@Serializable
internal data class RevisionContent(
    val codigo: String? = null,
    val tipo: String? = null,
    val titulo: String? = null,
    val opciones: List<RevisionOption> = emptyList(),
    val recursos: List<RevisionResource> = emptyList(),
    val etiquetas: List<TagRef> = emptyList(),
)

/**
 * FA38: la politica de explicaciones (DEC-025 / DEC-040 abiertas). Por defecto NO se lee `razonamiento` (todo sigue como antes); con `EXPLANATIONS_VISIBLE=true` el
 * review (D2-65) y el resultado (D2-12) de un intento FINALIZADO devuelven la explicacion de la revision congelada: texto plano en `razonamiento` y, si tiene estilo, la
 * estructura en `razonamientoRico`. Es una decision del dueno, no de la ingenieria: aqui solo se prepara el campo.
 */
internal object ExplanationPolicy {
    @Volatile var visible: Boolean = System.getenv("EXPLANATIONS_VISIBLE") == "true"
}

@Serializable
internal data class RevisionSolution(
    @SerialName("opcion_correcta_id") val opcionCorrectaId: String? = null,
    /** FA38: solo si [ExplanationPolicy.visible]. */
    val razonamiento: String? = null,
    @SerialName("razonamiento_rico") val razonamientoRico: JsonObject? = null,
)

/**
 * `revisiones_pregunta` embebida. [solucion] SOLO se pide con el intento finalizado (D2-12 / D2-65) y solo su opcion
 * correcta: D2-08 pide [contenido] y nada mas (SEC-004). `razonamiento` no se pide nunca (DEC-025 sin cambios).
 */
@Serializable
internal data class RevisionRef(val contenido: RevisionContent? = null, val solucion: RevisionSolution? = null)

@Serializable
private data class ResourceLookupRow(@SerialName("revisiones_pregunta") val revision: ResourceLookupRef? = null)

@Serializable
private data class ResourceLookupRef(val recursos: List<RevisionResource> = emptyList())

@Serializable
private data class AnnulledRow(@SerialName("pregunta_id") val preguntaId: String)

@Serializable
internal data class TagSummaryRow(
    @SerialName("etiqueta_id") val etiquetaId: String,
    val correctas: Int = 0,
    val falladas: Int = 0,
    @SerialName("sin_responder") val sinResponder: Int = 0,
    @SerialName("tiempo_total_segundos") val tiempoTotalSegundos: Int = 0,
    val etiquetas: TagNameRef? = null,
)

@Serializable
internal data class TagNameRef(val nombre: String? = null)

/** Resultado de una RPC de comando: `outcome` + lo que cada una anade. */
@Serializable
internal data class AttemptCommandOutcome(
    val outcome: String,
    @SerialName("intento_id") val intentoId: String? = null,
    val estado: String? = null,
    val revision: Int? = null,
    @SerialName("current_revision") val currentRevision: Int? = null,
    @SerialName("es_primera_respuesta") val esPrimeraRespuesta: Boolean? = null,
    val respondidas: Int? = null,
    val already: Boolean? = null,
    /** 20261022100000: la revelacion DEC-015 sale de la propia RPC (una sola llamada por respuesta). */
    @SerialName("es_correcta") val esCorrecta: Boolean? = null,
    @SerialName("opcion_correcta_id") val opcionCorrectaId: String? = null,
    /** Access v2: estado de acceso que devuelve el arranque DEMO denegado (`EXAM_LOCKED`). */
    val state: String? = null,
    /** Limitador diario: segundos hasta que la ventana libera hueco. */
    @SerialName("retry_after_seconds") val retryAfterSeconds: Int? = null,
)

/** FA47 / FA47b: lo que devuelve `app_practice_availability`. */
internal data class PracticeAvailabilityRow(val preguntas: Int, val examenesAdquiridos: Int)

internal class AttemptGateway(
    private val upstream: AttemptUpstream,
    private val json: Json = Json { ignoreUnknownKeys = true },
) {
    private inline fun <reified T> decodeList(body: String): List<T> =
        json.decodeFromString(ListSerializer(serializer<T>()), body)

    /** PostgREST devuelve el jsonb de la funcion tal cual (objeto); se admite tambien la lista de una fila. */
    private fun decodeOutcome(body: String): AttemptCommandOutcome {
        val element = json.parseToJsonElement(body)
        val row = when (element) {
            is JsonObject -> element
            is JsonArray -> element.singleOrNull() as? JsonObject
            else -> null
        } ?: throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception()
        return json.decodeFromJsonElement<AttemptCommandOutcome>(row)
    }

    // ---------- comandos (RPC) ----------

    fun start(userId: String, examId: String, demo: Boolean = false): AttemptCommandOutcome {
        require(userId.isUuid() && examId.isUuid()) { "ids" }
        return decodeOutcome(
            upstream.rpc(
                "app_start_exam_attempt",
                buildJsonObject { put("p_usuario_id", userId); put("p_examen_id", examId); put("p_modo", if (demo) "DEMO" else "NORMAL") }.toString(),
            ),
        )
    }

    /**
     * FA47 D2-68: practica nueva de [size] preguntas (`app_start_practice_attempt`, 20261109100100). FA47b (20261114200100): con [examIds] solo de esos examenes
     * (ya validados: 1..50 uuids distintos); sin ellos no se envia `p_examen_ids` (mismo comportamiento que antes).
     */
    fun startPractice(userId: String, size: Int, examIds: List<String>? = null): AttemptCommandOutcome {
        require(userId.isUuid() && (examIds == null || examIds.all { it.isUuid() })) { "ids" }
        val body = buildJsonObject {
            put("p_usuario_id", userId)
            put("p_preguntas", size)
            if (examIds != null) put("p_examen_ids", kotlinx.serialization.json.buildJsonArray { examIds.forEach { add(JsonPrimitive(it)) } })
        }
        return decodeOutcome(upstream.rpc("app_start_practice_attempt", body.toString()))
    }

    /**
     * FA47 D2-67: preguntas que una practica puede sortear ahora (`app_practice_availability`, acotado a 200 en la base) y, FA47b (20261114200100), cuantos examenes
     * distintos tiene adquiridos el usuario (el conjunto de D2-13 `vista=ADQUIRIDOS`).
     */
    fun practiceAvailability(userId: String): PracticeAvailabilityRow {
        require(userId.isUuid()) { "ids" }
        val element = json.parseToJsonElement(upstream.rpc("app_practice_availability", buildJsonObject { put("p_usuario_id", userId) }.toString()))
        val row = when (element) {
            is JsonObject -> element
            is JsonArray -> element.singleOrNull() as? JsonObject
            else -> null
        } ?: throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception()
        fun count(key: String) = (row[key] as? JsonPrimitive)?.takeIf { !it.isString }?.content?.toIntOrNull()?.takeIf { it >= 0 }
            ?: throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception()
        return PracticeAvailabilityRow(preguntas = count("preguntas"), examenesAdquiridos = count("examenes_adquiridos"))
    }

    /** Limitador diario (C-L1): registra las preguntas que una pagina va a revelar; `DAILY_LIMIT_REACHED` si la ventana no da. */
    fun reveal(userId: String, attemptId: String, questionIds: List<String>): AttemptCommandOutcome {
        require(userId.isUuid() && attemptId.isUuid() && questionIds.all { it.isUuid() }) { "ids" }
        return decodeOutcome(
            upstream.rpc(
                "app_reveal_attempt_questions",
                buildJsonObject {
                    put("p_usuario", userId)
                    put("p_intento", attemptId)
                    put("p_preguntas", kotlinx.serialization.json.buildJsonArray { questionIds.forEach { add(JsonPrimitive(it)) } })
                }.toString(),
            ),
        )
    }

    fun answer(
        userId: String,
        attemptId: String,
        questionId: String,
        optionId: String?,
        timeMs: Int,
        baseRevision: Int,
        confidence: Int?,
    ): AttemptCommandOutcome {
        require(userId.isUuid() && attemptId.isUuid() && questionId.isUuid() && (optionId == null || optionId.isUuid())) { "ids" }
        val body = buildJsonObject {
            put("p_usuario_id", userId)
            put("p_intento_id", attemptId)
            put("p_pregunta_id", questionId)
            put("p_opcion_id", optionId?.let(::JsonPrimitive) ?: JsonNull)
            put("p_tiempo_respuesta_ms", timeMs)
            put("p_base_revision", baseRevision)
            put("p_nivel_confianza", confidence?.let(::JsonPrimitive) ?: JsonNull)
        }
        return decodeOutcome(upstream.rpc("app_record_attempt_answer", body.toString()))
    }

    fun finish(userId: String, attemptId: String): AttemptCommandOutcome {
        require(userId.isUuid() && attemptId.isUuid()) { "ids" }
        return decodeOutcome(
            upstream.rpc(
                "app_finish_exam_attempt",
                buildJsonObject { put("p_usuario_id", userId); put("p_intento_id", attemptId) }.toString(),
            ),
        )
    }

    fun abandon(userId: String, attemptId: String, position: Int, reason: String): AttemptCommandOutcome {
        require(userId.isUuid() && attemptId.isUuid()) { "ids" }
        val body = buildJsonObject {
            put("p_usuario_id", userId)
            put("p_intento_id", attemptId)
            put("p_posicion", position)
            put("p_motivo", reason)
        }
        return decodeOutcome(upstream.rpc("app_abandon_exam_attempt", body.toString()))
    }

    // ---------- lecturas ----------

    /**
     * El intento de EXAMEN de ese usuario creado por el comando canonico, o `null` (inexistente, ajeno, de otro origen o sin
     * el marcador `creado_por_comando` de `app_start_exam_attempt`: indistinguibles a proposito). Un intento que no paso por
     * D2-03 no paso por EntitlementPolicy: para D2-07 / D2-08 / D2-12 / D2-65 no existe (20261008100200, F-01).
     */
    fun attempt(userId: String, attemptId: String): AttemptRow? {
        require(userId.isUuid() && attemptId.isUuid()) { "ids" }
        val query = "/rest/v1/intentos_examen?select=$ATTEMPT_COLUMNS&id=eq.$attemptId&usuario_id=eq.$userId" +
            "&origen_intento=eq.examen&creado_por_comando=not.is.null&limit=1"
        return decodeList<AttemptRow>(upstream.get(query)).firstOrNull()
    }

    /** El conjunto congelado (posicion, pregunta, estado al finalizar), SIN contenido. Pide un maximo + 1. */
    fun frozenSet(attemptId: String, open: Boolean = false): List<FrozenQuestionRow> {
        require(attemptId.isUuid()) { "attemptId" }
        return decodeList(
            upstream.get(
                "/rest/v1/preguntas_intento?select=posicion,pregunta_id,estado_final,$ROLE_COLUMNS&intento_id=eq.$attemptId" +
                    (if (open) OPEN_SERVIBLE_FILTER else "") + "&order=posicion.asc&limit=${MAX_ATTEMPT_QUESTIONS + 1}",
            ),
        )
    }

    /**
     * D2-08: una pagina del conjunto congelado con el contenido de SU revision (20261022100000). NUNCA la solucion (la
     * correccion de lo ya respondido sale de [answers]). Las filas sin revision (intento congelado antes de la migracion)
     * se completan con [legacyContent]: una segunda lectura SOLO si hace falta.
     */
    fun questionPage(attemptId: String, afterPosition: Int, fetchLimit: Int, open: Boolean = false): List<FrozenQuestionRow> {
        require(attemptId.isUuid()) { "attemptId" }
        val rows = decodeList<FrozenQuestionRow>(
            upstream.get(
                "/rest/v1/preguntas_intento?select=posicion,pregunta_id,estado_final,$ROLE_COLUMNS,revision_pregunta_id,revisiones_pregunta(contenido)" +
                    "&intento_id=eq.$attemptId" + (if (open) OPEN_SERVIBLE_FILTER else "") + "&posicion=gt.$afterPosition&order=posicion.asc&limit=$fetchLimit",
            ),
        )
        return legacyContent(attemptId, rows, "preguntas($QUESTION_COLUMNS)")
    }

    /** D2-65: una pagina de la revision (intento YA finalizado): contenido + opcion correcta de SU revision. */
    fun reviewPage(attemptId: String, afterPosition: Int, fetchLimit: Int): List<FrozenQuestionRow> {
        require(attemptId.isUuid()) { "attemptId" }
        val rows = decodeList<FrozenQuestionRow>(
            wrapSolution(
                upstream.get(
                    "/rest/v1/preguntas_intento?select=posicion,pregunta_id,estado_final,$ROLE_COLUMNS,revision_pregunta_id," +
                        "revisiones_pregunta(contenido,${solutionSelect()})" +
                        "&intento_id=eq.$attemptId&posicion=gt.$afterPosition&order=posicion.asc&limit=$fetchLimit",
                ),
            ),
        )
        return legacyContent(
            attemptId,
            rows,
            "preguntas($QUESTION_COLUMNS,soluciones_pregunta(opcion_correcta_id),etiquetas_pregunta(etiquetas(id,nombre)))",
        )
    }

    /** D2-12: el conjunto congelado con la opcion correcta de SU revision (intento YA finalizado). Pide un maximo + 1. */
    fun resultQuestions(attemptId: String): List<FrozenQuestionRow> {
        require(attemptId.isUuid()) { "attemptId" }
        val rows = decodeList<FrozenQuestionRow>(
            wrapSolution(
                upstream.get(
                    "/rest/v1/preguntas_intento?select=posicion,pregunta_id,estado_final,$ROLE_COLUMNS,revision_pregunta_id," +
                        "revisiones_pregunta(${solutionSelect()})" +
                        "&intento_id=eq.$attemptId&order=posicion.asc&limit=${MAX_ATTEMPT_QUESTIONS + 1}",
                ),
            ),
        )
        return legacyContent(attemptId, rows, "preguntas(soluciones_pregunta(opcion_correcta_id))")
    }

    /**
     * El recurso [resourceId] tal como quedo congelado en una revision ligada a ESTE intento, o `null` (no es de este
     * intento). Filtro de contencion jsonb sobre la revision embebida (`!inner`): una lectura, como mucho una fila.
     */
    fun frozenResource(attemptId: String, resourceId: String, open: Boolean = false): RevisionResource? {
        require(attemptId.isUuid() && resourceId.isUuid()) { "ids" }
        val containment = java.net.URLEncoder.encode("""{"recursos":[{"id":"$resourceId"}]}""", Charsets.UTF_8)
        val rows = decodeList<ResourceLookupRow>(
            upstream.get(
                "/rest/v1/preguntas_intento?select=revisiones_pregunta!inner(recursos:contenido-%3Erecursos)" +
                    "&intento_id=eq.$attemptId" + (if (open) OPEN_SERVIBLE_FILTER else "") + "&revisiones_pregunta.contenido=cs.$containment&limit=1",
            ),
        )
        return rows.firstOrNull()?.revision?.recursos?.firstOrNull { it.id == resourceId }
    }

    /**
     * PostgREST devuelve `solucion:solucion->opcion_correcta_id` (la flecha va codificada `-%3E` en la URL) como el valor suelto (`"uuid"` o `null`); se envuelve en
     * `{opcion_correcta_id: ...}` para leerlo con [RevisionSolution]. Solo se pide la opcion correcta, nunca `razonamiento`.
     */
    /** `solucion:solucion->opcion_correcta_id` y, solo con la politica de explicaciones activa, el texto plano y la estructura (alias `razonamiento` / `rico`). */
    private fun solutionSelect(): String = "solucion:solucion-%3Eopcion_correcta_id" +
        if (ExplanationPolicy.visible) ",razonamiento:solucion-%3E%3Erazonamiento,rico:solucion-%3Erazonamiento_rico" else ""

    private fun wrapSolution(body: String): String {
        val rows = json.parseToJsonElement(body) as? JsonArray ?: throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception()
        return JsonArray(
            rows.map { row ->
                val obj = row as? JsonObject ?: return@map row
                val revision = obj["revisiones_pregunta"] as? JsonObject ?: return@map row
                val correct = revision["solucion"] ?: JsonNull
                val solution = buildMap<String, JsonElement> {
                    put("opcion_correcta_id", correct)
                    (revision["razonamiento"] as? JsonPrimitive)?.takeIf { it.isString }?.let { put("razonamiento", it) }
                    (revision["rico"] as? JsonObject)?.let { put("razonamiento_rico", it) }
                }
                val wrapped = JsonObject(revision - "razonamiento" - "rico" + ("solucion" to JsonObject(solution)))
                JsonObject(obj + ("revisiones_pregunta" to wrapped))
            },
        ).toString()
    }

    /** Filas sin revision (intento congelado antes de 20261022100000): su contenido VIVO, en una segunda lectura acotada. */
    private fun legacyContent(attemptId: String, rows: List<FrozenQuestionRow>, embed: String): List<FrozenQuestionRow> {
        val missing = rows.filter { it.revisionId == null || it.revision == null }.mapTo(LinkedHashSet()) { it.posicion }
        if (missing.isEmpty()) return rows
        val live = decodeList<FrozenQuestionRow>(
            upstream.get(
                "/rest/v1/preguntas_intento?select=posicion,pregunta_id,estado_final,$embed&intento_id=eq.$attemptId" +
                    "&posicion=in.(${missing.joinToString(",")})&order=posicion.asc&limit=${missing.size}",
            ),
        ).associateBy { it.posicion }
        return rows.map { row ->
            if (row.posicion in missing) live[row.posicion] ?: throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception() else row
        }
    }

    /** URL firmada de un objeto de recurso (ver [AttemptService.resourceAccess], que valida bucket y ruta antes). */
    fun signedUrl(bucket: String, objectPath: String, expiresInSeconds: Int): String =
        upstream.signedUrl(bucket, objectPath, expiresInSeconds)

    /**
     * Respuestas del intento; con [questionIds] solo las de esa pagina (como mucho 50 ids ya validados).
     * [graded] = false (intento ABIERTO, D2-08 o la revelacion de D2-09): la respuesta propia con SU correccion (`es_correcta`,
     * `opcion_correcta_id` de la misma fila, DEC-015), sin la primera respuesta ni los tiempos. Nunca `soluciones_pregunta` (SEC-004).
     * [ownerId] (la revelacion de D2-09, que no lee antes el intento): ademas `usuario_id=eq.`, defensa en profundidad para que
     * esa lectura no dependa solo de que la RPC haya validado al dueno del intento.
     */
    fun answers(
        attemptId: String,
        graded: Boolean,
        questionIds: Collection<String>? = null,
        ownerId: String? = null,
    ): Map<String, AttemptAnswerRow> {
        require(attemptId.isUuid()) { "attemptId" }
        require(ownerId == null || ownerId.isUuid()) { "ownerId" }
        if (questionIds != null && questionIds.isEmpty()) return emptyMap()
        val owner = ownerId?.let { "&usuario_id=eq.$it" }.orEmpty()
        val filter = questionIds?.let { ids ->
            require(ids.size <= MAX_PAGE_IDS && ids.all(String::isUuid)) { "questionIds" }
            "&pregunta_id=in.(${ids.joinToString(",")})"
        }.orEmpty()
        val columns = if (graded) GRADED_ANSWER_COLUMNS else OPEN_ANSWER_COLUMNS
        val query = "/rest/v1/respuestas_intento?select=$columns&intento_id=eq.$attemptId$owner$filter" +
            "&order=pregunta_id.asc&limit=${MAX_ATTEMPT_QUESTIONS + 1}"
        return decodeList<AttemptAnswerRow>(upstream.get(query)).associateBy { it.preguntaId }
    }

    /** Preguntas ANULADAS ahora mismo en el examen (un examen tiene como mucho 200 vinculos). Pide un maximo + 1. */
    fun annulledNow(examId: String): Set<String> {
        require(examId.isUuid()) { "examId" }
        val rows = decodeList<AnnulledRow>(
            upstream.get(
                "/rest/v1/preguntas_examen?select=pregunta_id&examen_id=eq.$examId&anulada=eq.true" +
                    "&order=pregunta_id.asc&limit=${MAX_ATTEMPT_QUESTIONS + 1}",
            ),
        )
        // Un conjunto truncado marcaria como evaluable una pregunta anulada: falla cerrado.
        if (rows.size > MAX_ATTEMPT_QUESTIONS) throw CanonicalErrorCode.UPSTREAM_CONTRACT_ERROR.exception()
        return rows.mapTo(HashSet()) { it.preguntaId }
    }

    /** D2-12: el resumen por etiqueta congelado al finalizar. Pide un maximo + 1. */
    fun tagSummary(attemptId: String): List<TagSummaryRow> {
        require(attemptId.isUuid()) { "attemptId" }
        return decodeList(
            upstream.get(
                "/rest/v1/resumen_intento_etiqueta?select=etiqueta_id,correctas,falladas,sin_responder,tiempo_total_segundos,etiquetas(nombre)" +
                    "&intento_id=eq.$attemptId&order=etiqueta_id.asc&limit=${MAX_ATTEMPT_QUESTIONS + 1}",
            ),
        )
    }

    /** `soluciones_pregunta` embebida: objeto (relacion 1:1 por la FK unica) o lista de una fila. */
    fun correctOptionId(question: QuestionRef?): String? {
        val solution = when (val raw = question?.soluciones) {
            is JsonObject -> raw
            is JsonArray -> raw.firstOrNull() as? JsonObject
            else -> null
        } ?: return null
        return json.decodeFromJsonElement<SolutionRef>(solution).opcionCorrectaId
    }

    companion object {
        /** `preguntas_examen_posicion_check` (1..200) y `maxItems: 200` del contrato. */
        const val MAX_ATTEMPT_QUESTIONS = 200
        const val MAX_PAGE_IDS = 50

        /** FA31 / C-O1: mientras el intento esta abierto, una reserva NO utilizada no existe (ni en la rejilla, ni en las paginas, ni sus recursos). Lo decide la consulta a la base, no el DTO. */
        internal const val OPEN_SERVIBLE_FILTER = "&or=(rol.is.null,rol.neq.RESERVA_NO_USADA)"

        private const val ROLE_COLUMNS = "rol,anulada_al_inicio,sustituye_a_posicion"

        internal const val ATTEMPT_COLUMNS =
            "id,examen_id,estado,motivo_fin,iniciado_en,finalizado_en,duracion_segundos,total_preguntas,total_respondidas," +
                "total_correctas,total_falladas,total_sin_responder,tipo_examen_snapshot,especialidad_snapshot_id,ultima_pregunta_posicion,es_demo,es_practica," +
                "regla_anuladas,penalizacion_num,penalizacion_den,penalizacion_racional,penalizacion_descuento,nota,total_evaluables,total_anuladas,reservas_usadas,anuladas_sin_reserva"

        /** Contenido de pregunta que ve el opositor DURANTE el intento. Sin soluciones (SEC-004). */
        internal const val QUESTION_COLUMNS = "codigo_pregunta,tipo_pregunta,titulo,opciones_pregunta(id,letra,texto_opcion,posicion)"

        /**
         * Lo que el opositor ya sabe de su propia respuesta con el intento abierto: que marco, cuando y (DEC-015, decidida
         * 2026-10-13) si acerto y cual era la correcta, tal como quedo en SU fila al responder.
         */
        internal const val OPEN_ANSWER_COLUMNS = "pregunta_id,opcion_seleccionada_id,es_correcta,opcion_correcta_id,revision,respondida_en,creada_en"

        /** Con el intento FINALIZADO (D2-07 grid, D2-12, D2-65): ademas la correccion y la primera respuesta. */
        internal const val GRADED_ANSWER_COLUMNS =
            "pregunta_id,opcion_seleccionada_id,es_correcta,revision,respondida_en,actualizada_en,creada_en,tiempo_respuesta_ms," +
                "tiempo_respuesta_segundos,primera_opcion_id,primera_es_correcta,cambio_respuesta,es_primer_intento_pregunta"
    }
}
