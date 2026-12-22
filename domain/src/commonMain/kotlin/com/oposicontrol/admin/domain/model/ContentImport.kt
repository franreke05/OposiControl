package com.oposicontrol.admin.domain.model

data class ContentImportBatch(
    val id: String,
    val examId: String,
    val fileName: String,
    val examType: String,
    val status: String,
    val detectedCount: Int,
    val importedCount: Int,
    val staging: List<ContentImportStagingItem> = emptyList(),
    /**
     * `false` cuando la detección de duplicados NO se pudo ejecutar (falta IM3): la
     * pantalla lo dice tal cual. Sin este dato, un lote sin comprobar se vería igual
     * que uno comprobado y limpio, y el revisor publicaría repetidas.
     */
    val duplicatesChecked: Boolean = true,
    /**
     * El recuento que calcula el SERVIDOR sobre el staging del lote. `null` cuando no
     * viene (backend antiguo): no se inventa a partir de un `staging` vacío, que es lo
     * que llega en el listado de lotes.
     */
    val summary: ContentImportSummary? = null,
    /** `CODIGO_EXAMEN` de la cabecera del PDF, o `null` si no la traía. El servidor lo compara con el examen elegido. */
    val examCode: String? = null,
    /** Huella del contenido del lote (solo en un lote aún sin importar). */
    val fingerprint: String? = null,
    /** Lote YA importado en este examen con el mismo contenido, o `null`. Con valor, publicar daría `IMPORT_LOT_DUPLICATE`. */
    val duplicateOfBatchId: String? = null,
    /** Lo que hizo la última publicación de este lote (solo justo después de publicar). */
    val publishResult: ContentImportPublishResult? = null,
)

/**
 * `resumen` del lote tal y como lo cuenta el servidor. Cada cifra puede faltar por
 * separado en una respuesta recortada, así que ninguna se rellena con un 0 falso.
 */
data class ContentImportSummary(
    val ready: Int? = null,
    val withErrors: Int? = null,
    val warnings: Int? = null,
    val skipped: Int? = null,
    val imported: Int? = null,
)

/**
 * Una coincidencia detectada para una fila (KI3-2). [origin] es `banco` (ya existe
 * publicada: se puede vincular) o `lote` (el PDF la trae dos veces: hay que omitir una).
 */
data class ContentImportDuplicate(
    val origin: String,
    val questionId: String? = null,
    val questionCode: String = "",
    val stagingOriginalId: String? = null,
    /** El texto es el mismo pero la respuesta correcta es otra: hay que mirarla antes de vincular. */
    val differentAnswer: Boolean = false,
)

/** Lo que hizo «Vincular todas»: el lote releído, cuántas filas vinculó y cuáles dejó para una persona (posición y motivo). */
data class ContentImportLinkAllResult(
    val batch: ContentImportBatch,
    val linked: Int,
    val skipped: List<ContentImportLinkSkipped>,
)

data class ContentImportLinkSkipped(val position: Int, val reason: String)

data class ContentImportStagingItem(
    val id: String,
    val position: Int,
    val title: String,
    val optionA: String,
    val optionB: String,
    val optionC: String,
    val optionD: String,
    val correctAnswer: String,
    val reasoning: String,
    val sourceText: String,
    val tagText: String,
    val originalBlock: String,
    val parseStatus: String,
    val parseError: String? = null,
    val questionId: String? = null,
    /** La pregunta existente con la que el revisor decide vincular esta fila (IM2). `null` = crear. */
    val linkQuestionId: String? = null,
    /** Lectura: la coincidencia detectada, o `null`. */
    val duplicate: ContentImportDuplicate? = null,
    /**
     * La pregunta va ANULADA por el tribunal en el examen destino. Es un dato de la
     * pregunta EN EL EXAMEN, no del parseo: `parseStatus = ok` + `annulled = true` es
     * un estado válido y no se mezclan.
     */
    val annulled: Boolean = false,
    /** Sólo tiene sentido con [annulled]; `null` = sin motivo (o borrar el que hubiera). */
    val annulmentReason: String? = null,
    /** Bloque del examen oficial: [IMPORT_BLOCK_MAIN] o [IMPORT_BLOCK_RESERVE]. Editable hasta que el lote se importa. */
    val block: String = IMPORT_BLOCK_MAIN,
    /** Solo en una reserva: la posición, en este lote, de la principal a la que sustituye. `null` = entra por orden. */
    val replacesPosition: Int? = null,
    /** El revisor ha decidido mantenerla aunque ya exista otra igual: creará una pregunta propia. */
    val deliberateRepeat: Boolean = false,
    /** 4 (A–D) o 3 (A–C, sin opción D). */
    val optionCount: Int = 4,
    /** FA38, solo lectura: la estructura con estilo que derivó el servidor del texto fuente (`reasoning`); `null` = sin estilo. Nunca se reenvía. */
    val reasoningRich: RazonadoMarkup.Doc? = null,
)

val ContentImportStagingItem.isReserve: Boolean get() = block.equals(IMPORT_BLOCK_RESERVE, ignoreCase = true)

/** Tope del motivo de anulación que acepta el servidor (CHECK de la base). */
const val IMPORT_ANNULMENT_REASON_MAX_LENGTH: Int = 500

/** Bloques de una fila de staging en el servidor (`bloque`). */
const val IMPORT_BLOCK_MAIN: String = "PRINCIPAL"
const val IMPORT_BLOCK_RESERVE: String = "RESERVA"

/**
 * Lo que respondió el servidor al publicar un lote (`resultado`). Los avisos no bloquean; un [problem] distinto de `null`
 * en un examen aún en borrador significa «falta completar el examen» (por ejemplo, llegan las principales y faltan las reservas).
 */
data class ContentImportPublishResult(
    val executed: Boolean,
    val created: Int,
    val linked: Int,
    val skipped: Int,
    val annulled: Int,
    val reserves: Int,
    val fingerprint: String?,
    val problem: String?,
    val warnings: List<String>,
)

/**
 * Número de reserva que tendría la fila al publicar: su lugar entre las filas RESERVA del lote, en el orden del fichero.
 * `null` si la fila no es una reserva. Las omitidas no cuentan: no se publican.
 */
fun reserveOrderOf(staging: List<ContentImportStagingItem>, item: ContentImportStagingItem): Int? {
    if (!item.isReserve) return null
    val reserves = staging.filter { it.isReserve && !it.parseStatus.equals("omitida", ignoreCase = true) }.sortedBy { it.position }
    val index = reserves.indexOfFirst { it.id == item.id }
    return if (index >= 0) index + 1 else null
}

/**
 * Las principales que esta reserva puede sustituir: las no omitidas del lote que no tenga ya otra reserva, con las anuladas
 * primero (son las que hacen falta). El servidor vuelve a comprobarlo al publicar.
 */
fun reserveTargetsFor(staging: List<ContentImportStagingItem>, item: ContentImportStagingItem): List<ContentImportStagingItem> {
    fun skipped(it: ContentImportStagingItem) = it.parseStatus.equals("omitida", ignoreCase = true)
    val taken = staging.filter { it.isReserve && it.id != item.id && !skipped(it) }.mapNotNull { it.replacesPosition }.toSet()
    return staging.filter { !it.isReserve && !skipped(it) && it.position !in taken }.sortedWith(compareBy({ !it.annulled }, { it.position }))
}

/** Las letras de una pregunta de [count] opciones: siempre A, B y C, y D sólo si son cuatro. */
fun optionLetters(count: Int): List<String> = listOf("A", "B", "C", "D").take(count)

/** Aviso del panel mientras la app instalada no se haya comprobado con una pregunta de tres opciones. */
const val THREE_OPTIONS_NOTICE: String =
    "Pregunta de tres opciones: no la publiques hasta comprobar en la app OposiBot que se ve y se responde bien."

/**
 * Lo que falta para que una fila se pueda GUARDAR o APROBAR, o `null` si está completa.
 *
 * Es la regla de completitud del cliente (título, sus tres o cuatro opciones, respuesta). No
 * aplica a omitir: una fila en error tiene que poder descartarse tal cual está.
 */
fun stagingCompletenessProblem(item: ContentImportStagingItem): String? = when {
    item.title.isBlank() -> "La pregunta necesita título."
    listOf(item.optionA, item.optionB, item.optionC, item.optionD).take(item.optionCount).any { it.isBlank() } ->
        if (item.optionCount == 3) "Las tres opciones deben tener contenido." else "Las cuatro opciones deben tener contenido."
    item.correctAnswer.trim().uppercase() !in optionLetters(item.optionCount) ->
        if (item.optionCount == 3) "La respuesta correcta debe ser A, B o C." else "La respuesta correcta debe ser A, B, C o D."
    else -> null
}

enum class ContentExamType(val apiValue: String, val questionApiValue: String, val label: String) {
    RAFAGA("rafaga", "rafaga", "Ráfaga"),
    RAZONADO("razonado", "razonada", "Razonado"),
    INMERSIVO("inmersivo", "inmersiva", "Inmersivo"),
    ;

    companion object {
        fun fromApiValue(value: String): ContentExamType = when (value.lowercase()) {
            "razonado", "guiado" -> RAZONADO
            "inmersivo" -> INMERSIVO
            else -> RAFAGA
        }
    }
}

fun canonicalExamType(value: String): String = ContentExamType.fromApiValue(value).apiValue

fun canonicalQuestionType(value: String): String =
    ContentExamType.fromApiValue(value).questionApiValue
