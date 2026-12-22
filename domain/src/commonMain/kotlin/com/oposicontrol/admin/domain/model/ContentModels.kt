package com.oposicontrol.admin.domain.model

import kotlinx.datetime.Instant

data class Specialty(
    val id: String,
    val name: String,
    val description: String,
    val isActive: Boolean,
    val sortOrder: Int,
    val linkedExams: Int,
    val createdAt: Instant,
    val updatedAt: Instant,
)

data class Exam(
    val id: String,
    val code: String = "",
    val specialtyId: String,
    val specialtyName: String,
    val communityId: String? = null,
    val title: String,
    val description: String,
    val typeExam: String = "inmersivo",
    val typeAccess: String = "premium",
    val priceTickets: Int,
    val status: ExamStatus,
    val publishFrom: Instant?,
    val publishedAt: Instant?,
    val sortOrder: Int,
    val questionCount: Int,
    val durationMinutes: Int? = null,
    val year: Int? = null,
    /** FA45 (F15): turno de la convocatoria (`examenes.turno_acceso`: libre, promocion_interna, estabilizacion, discapacidad); `null` = sin indicar. */
    val accessRoute: String? = null,
    val isOfficial: Boolean = false,
    val coverUrl: String? = null,
    val coverStoragePath: String? = null,
    val coverMimeType: String? = null,
    val createdAt: Instant,
    val updatedAt: Instant,
    val deletedAt: Instant? = null,
)

val Exam.isRafaga: Boolean get() = typeExam == "rafaga"
val Exam.isInmersivo: Boolean get() = typeExam == "inmersivo"

data class Rafaga(
    val id: String,
    val specialtyId: String,
    val specialtyName: String,
    val title: String,
    val priceTickets: Int,
    val status: ExamStatus,
    val publishFrom: Instant?,
    val publishedAt: Instant?,
    val questionCount: Int,
    val createdAt: Instant,
    val updatedAt: Instant,
    val deletedAt: Instant? = null,
)

enum class ExamStatus {
    DRAFT,
    PUBLISHED,
    ARCHIVED,
}

data class ExamQuestion(
    val id: String,
    val examId: String,
    val title: String,
    val statement: String,
    val sortOrder: Int,
    /**
     * El tipo canónico de la pregunta, o `null` si el valor recibido no es
     * ninguno de los tres.
     *
     * **Límite del contrato, verificado — no se puede sortear desde aquí.** El
     * DTO del backend declara `tipo_pregunta` con valor por defecto `"rafaga"` y
     * el JSON del servidor no fija `encodeDefaults`, así que una pregunta que no
     * traiga el campo llega exactamente igual que una Ráfaga real: **`null` NO
     * significa «el campo venía ausente»**, significa «vino un valor que no
     * reconocemos». Distinguir ausencia de Ráfaga exigiría un cambio de
     * contrato; inventar una detección aquí sería fabricar un dato.
     *
     * Por eso ninguna superficie puede leer un `RAFAGA` como prueba de que
     * alguien eligió Ráfaga, y un `null` se enseña como tipo sin identificar y
     * nunca disfrazado de Ráfaga.
     */
    val type: QuestionType? = null,
    val options: List<QuestionOption>,
    val resources: List<QuestionResource>,
    val createdAt: Instant,
    val updatedAt: Instant,
    /**
     * La pregunta va ANULADA en ESTE examen (M10): es propiedad de la relación
     * examen↔pregunta, no de la pregunta. La posición se mantiene; el tribunal la
     * anuló pero sigue ocupando su sitio.
     */
    val annulled: Boolean = false,
    /** Sólo con [annulled]; `null` = sin motivo registrado. */
    val annulmentReason: String? = null,
)

data class RafagaQuestion(
    val id: String,
    val rafagaId: String,
    val statement: String,
    val sortOrder: Int,
    val createdAt: Instant,
    val updatedAt: Instant,
    val deletedAt: Instant? = null,
)

data class QuestionOption(
    val id: String,
    val questionId: String,
    val label: String,
    val content: String,
    val isCorrect: Boolean,
    val sortOrder: Int,
)

data class QuestionResource(
    val id: String,
    val questionId: String,
    val type: QuestionResourceType,
    val title: String,
    /**
     * El pie del recurso.
     *
     * El formulario lo pide y el backend lo guarda desde siempre, pero el modelo
     * no lo traía: se escribía y no se veía en ninguna parte. Nulable porque es
     * opcional de verdad —un recurso puede sostenerse con su título—, no para
     * disimular que falta el dato.
     */
    val description: String? = null,
    val textBody: String?,
    val storagePath: String?,
    val publicUrl: String?,
    val mimeType: String?,
    val sortOrder: Int,
    /** La imagen del enunciado: vale para cualquier tipo y su [description] es el texto alternativo. */
    val isStatementImage: Boolean = false,
)

/** El material de apoyo de una inmersiva, sin la imagen del enunciado. */
fun List<QuestionResource>.supportResources(): List<QuestionResource> = filterNot { it.isStatementImage }

fun List<QuestionResource>.statementImage(): QuestionResource? = firstOrNull { it.isStatementImage }

data class ExamResourceAudit(
    val summary: ExamResourceSummary,
    val questions: List<QuestionResourceAudit>,
    val unlinkedResources: List<UnlinkedResource>,
)

data class ExamResourceSummary(
    val totalQuestions: Int,
    val questionsWithResources: Int,
    val questionsWithoutResources: Int,
    val linkedResources: Int,
    val pendingResources: Int,
    val unlinkedResources: Int,
)

data class QuestionResourceAudit(
    val questionId: String,
    val questionTitle: String,
    val resourceCount: Int,
    val pendingResourceCount: Int,
    val hasLinkedResources: Boolean,
)

data class UnlinkedResource(
    val id: String,
    val path: String,
    val type: QuestionResourceType,
    val reason: UnlinkedResourceReason,
    val suggestedQuestionId: String?,
)

enum class UnlinkedResourceReason {
    STORAGE_WITHOUT_DATABASE_ROW,
    DATABASE_ROW_WITHOUT_QUESTION,
    LOCAL_PENDING_NOT_SAVED,
}

enum class QuestionResourceType {
    IMAGE,
    AUDIO,
    VIDEO,
    TEXT,
    DOCUMENT,
}

enum class QuestionMoveDirection {
    UP,
    DOWN,
}
