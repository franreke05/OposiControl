package com.oposicontrol.backend

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** FA37: header `CODIGO_EXAMEN` and the `--- BLOQUE: PRINCIPAL|RESERVA ---` markers of an official exam file. */
class RafagaParserReservesTest {
    private fun q(n: Int, extra: String = "") = """
--- PREGUNTA ---
TITULO: Pregunta $n
A: a$n
B: b$n
C: c$n
D: d$n
RESPUESTA: A
$extra""".trimIndent()

    @Test
    fun theHeaderAndTheBlocksAreRead() {
        val text = "Examen oficial 2026\nCODIGO_EXAMEN: IMP-1\n\n" + q(1) + "\n" + q(2, "ESTADO: ANULADA\nMOTIVO_ANULACION: tribunal") +
            "\n--- BLOQUE: RESERVA ---\n" + q(3) + "\n" + q(4)
        val r = parseQuestionBlocks(text, "rafaga")
        assertEquals(listOf("IMP-1"), r.codigosExamen)
        assertEquals(listOf(BLOQUE_PRINCIPAL, BLOQUE_PRINCIPAL, BLOQUE_RESERVA, BLOQUE_RESERVA), r.preguntas.map { it.bloque })
        assertEquals(listOf(1, 2, 3, 4), r.preguntas.map { it.numero })
        assertTrue(r.preguntas[1].anulada)
        assertTrue(r.bloquesConError.isEmpty())
        assertTrue(r.preguntas.none { it.advertencia != null }, "markers and header produce no warnings")
    }

    @Test
    fun threeOptionsOnlyWhenTheFileSaysSo() {
        fun three(n: Int) = q(n).lines().filterNot { it.startsWith("D:") }.joinToString("\n")
        val ok = parseQuestionBlocks("OPCIONES: 3\n" + three(1) + "\n" + three(2), "rafaga")
        assertEquals(3, ok.numOpciones)
        assertEquals(listOf("ABC", "ABC"), ok.preguntas.map { p -> p.opciones.joinToString("") { it.first } })
        assertTrue(ok.bloquesConError.isEmpty(), ok.errores.toString())
        val undeclared = parseQuestionBlocks(three(1), "rafaga")
        assertEquals(listOf("D"), undeclared.errores.map { it.campo })
        assertEquals(4, undeclared.numOpciones)
        assertEquals(listOf("D"), parseQuestionBlocks("OPCIONES: 3\n" + q(1), "rafaga").errores.map { it.campo }, "a D that should not be there")
        assertEquals(listOf("RESPUESTA"), parseQuestionBlocks("OPCIONES: 3\n" + three(1).replace("RESPUESTA: A", "RESPUESTA: D"), "rafaga").errores.map { it.campo })
        assertEquals(listOf("3", "5"), parseQuestionBlocks("OPCIONES: 3\nOPCIONES: 5\n" + q(1), "rafaga").cabecerasOpciones)
    }

    @Test
    fun withoutMarkersEverythingIsMain() {
        val r = parseQuestionBlocks(q(1) + "\n" + q(2), "rafaga")
        assertEquals(emptyList(), r.codigosExamen)
        assertTrue(r.preguntas.all { it.bloque == BLOQUE_PRINCIPAL })
    }

    @Test
    fun theMainMarkerCanComeBackAfterTheReserves() {
        val r = parseQuestionBlocks(q(1) + "\n--- BLOQUE: RESERVA ---\n" + q(2) + "\n--- BLOQUE: PRINCIPAL ---\n" + q(3), "rafaga")
        assertEquals(listOf(BLOQUE_PRINCIPAL, BLOQUE_RESERVA, BLOQUE_PRINCIPAL), r.preguntas.map { it.bloque })
    }

    @Test
    fun aNearMissMarkerIsAnErrorBlockNeverASilentMainOrReserve() {
        for (bad in listOf("--- BLOQUE: RESERVAS ---", "-- bloque reserva --", "--- BLOQUE RESERVA ---", "--- BLOQUE: reserva ---")) {
            val r = parseQuestionBlocks(q(1) + "\n" + bad + "\n" + q(2), "rafaga")
            assertEquals(2, r.bloquesConError.size, "'$bad' opens an error block and the question after it is uncertain too")
            assertTrue(r.bloquesConError.first().detalle.contains(INVALID_BLOQUE_DETAIL), bad)
            assertEquals(1, r.preguntas.size, "only the question before the bad marker is fine: $bad")
        }
    }

    @Test
    fun twoDifferentHeadersAreBothReportedSoTheCallerCanRejectTheFile() {
        val r = parseQuestionBlocks("CODIGO_EXAMEN: A-1\nCODIGO_EXAMEN: B-2\n" + q(1), "rafaga")
        assertEquals(listOf("A-1", "B-2"), r.codigosExamen)
    }

    @Test
    fun theHeaderIsOnlyReadBeforeTheFirstQuestion() {
        val r = parseQuestionBlocks(q(1, "FUENTE: x\nCODIGO_EXAMEN: SNEAK-9"), "rafaga")
        assertEquals(emptyList(), r.codigosExamen)
    }

    private fun withTarget(block: String, target: String) = block.trimEnd() + "\nSUSTITUYE_A: $target\n"

    @Test
    fun aReserveNamesTheQuestionItReplacesByItsPlaceInTheFile() {
        val annulled = q(2).trimEnd() + "\nESTADO: ANULADA\nMOTIVO_ANULACION: tribunal\n"
        val r = parseQuestionBlocks(q(1) + "\n" + annulled + "\n--- BLOQUE: RESERVA ---\n" + withTarget(q(3), "2") + "\n" + q(4), "rafaga")
        assertEquals(emptyList(), r.errores)
        assertEquals(listOf(null, null, 2, null), r.preguntas.map { it.sustituyeA })
        assertEquals(null, r.preguntas[2].advertencia)
        val notAnnulled = parseQuestionBlocks(q(1) + "\n--- BLOQUE: RESERVA ---\n" + withTarget(q(2), "1"), "rafaga")
        assertEquals(reserveTargetNotAnnulledWarning(1), notAnnulled.preguntas[1].advertencia)
    }

    @Test
    fun aTargetThatCannotBeReplacedIsAnErrorOfThatRowOnly() {
        for (bad in listOf("9", "3", "0", "-1", "veinte", "")) {
            val r = parseQuestionBlocks(q(1) + "\n--- BLOQUE: RESERVA ---\n" + withTarget(q(2), bad) + "\n" + q(3), "rafaga")
            assertEquals(listOf("SUSTITUYE_A"), r.errores.map { it.campo }, bad)
            assertEquals(2, r.preguntas.size, bad)
        }
        assertEquals("SUSTITUYE_A", parseQuestionBlocks(withTarget(q(1), "1"), "rafaga").errores.single().campo, "a main question")
        val twice = parseQuestionBlocks(q(1) + "\n--- BLOQUE: RESERVA ---\n" + withTarget(q(2), "1") + "\n" + withTarget(q(3), "1"), "rafaga")
        assertEquals(listOf(2, 3), twice.errores.map { it.numero })
    }
}
