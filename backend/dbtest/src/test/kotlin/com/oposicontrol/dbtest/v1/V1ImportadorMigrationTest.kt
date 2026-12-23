package com.oposicontrol.dbtest.v1

import com.oposicontrol.dbtest.ejecutar
import com.oposicontrol.dbtest.slice0.Slice0Db
import com.oposicontrol.dbtest.slice0.filas
import com.oposicontrol.dbtest.unico
import java.sql.Connection
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * Importer petitions of 2026-12-22, through the REAL import RPC:
 * `20261222100000` more annulled than reserves is a warning; `20261222100100` duplicates ignore meaningless punctuation; `20261222100200` link them all at once;
 * `20261222100300` choose which annulled question a reserve replaces; `20261222100400` the joint community "Ceuta y Melilla";
 * `20261222100500` the same question twice on purpose; `20261222100600` questions with three options; `20261222100700` the statement image.
 */
class V1ImportadorMigrationTest {
    private val annulled = "20261222100000_v1_anuladas_sin_reserva"
    private val duplicates = "20261222100100_v1_duplicadas_puntuacion"
    private val linkAll = "20261222100200_v1_vincular_duplicadas"
    private val reserveTarget = "20261222100300_v1_reserva_asignada"
    private val joint = "20261222100400_v1_ceuta_y_melilla"
    private val repeat = "20261222100500_v1_repeticion_a_proposito"
    private val three = "20261222100600_v1_tres_opciones"
    private val image = "20261222100700_v1_imagen_enunciado"

    /** Migrations that need the first three: left out with them in the negative controls. */
    private val later = setOf(reserveTarget, repeat, three, image)
    private val esp = "e1000000-0000-0000-0000-000000222001"
    private val com = "c1000000-0000-0000-0000-000000222001"
    private val u = "a0000000-0000-0000-0000-000000222001"

    private fun ex(n: Int) = "e2220000-0000-0000-0000-" + n.toString().padStart(12, '0')
    private fun lot(n: Int) = "b2220000-0000-0000-0000-" + n.toString().padStart(12, '0')

    private fun Connection.world() = ejecutar(
        """
        insert into auth.users (id, email, aud, role) values ('$u', 'imp@test.local', 'authenticated', 'authenticated');
        insert into public.especialidades (id, codigo, nombre, slug, activa) values ('$esp', 'IMPD', 'IMPD', 'impd', true);
        insert into public.comunidades_autonomas (id, codigo, nombre, slug) values ('$com', 'IMPD', 'Com IMPD', 'com-impd');
        insert into public.perfiles_usuario (usuario_id, nombre_mostrar, username, onboarding_completado, estado_cuenta, especialidad_principal_id)
          values ('$u', 'imp', 'impd_user', true, 'activa', '$esp') on conflict (usuario_id) do update set especialidad_principal_id = excluded.especialidad_principal_id;
        insert into public.examenes (id, codigo_examen, especialidad_id, comunidad_id, titulo, tipo_examen, tipo_acceso, activo, es_oficial)
          select ('e2220000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid, 'IMPD-' || n, '$esp', '$com', 'Import ' || n, 'rafaga', 'gratuito', false, true from generate_series(1, 5) n;
        """.trimIndent(),
    )

    private fun Connection.lote(n: Int, exam: Int) = ejecutar(
        "insert into public.lotes_importacion_preguntas (id, examen_id, nombre_archivo_original, tipo_examen, estado, total_detectadas) values ('${lot(n)}', '${ex(exam)}', 'f$n.pdf', 'rafaga', 'parseado', 0)",
    )

    private fun Connection.fila(
        lote: Int, pos: Int, titulo: String, a: String = "Uno", b: String = "Dos", c: String = "Tres", d: String = "Cuatro", correcta: String = "A",
        estado: String = "ok", bloque: String = "PRINCIPAL", anulada: Boolean = false, motivo: String? = if (anulada) "tribunal" else null,
        extra: Map<String, Any?> = emptyMap(),
    ) = prepareStatement(
        "insert into public.preguntas_parseadas_staging (lote_id, posicion, bloque_original, titulo, opcion_a, opcion_b, opcion_c, opcion_d, respuesta_correcta, estado_parseo, bloque, anulada, motivo_anulacion${extra.keys.joinToString("") { ", $it" }}) " +
            "values (?::uuid, ?, 'raw', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?${", ?".repeat(extra.size)})",
    ).use { s ->
        listOf(lot(lote), pos, titulo, a, b, c, d, correcta, estado, bloque, anulada, motivo).plus(extra.values).forEachIndexed { i, v -> s.setObject(i + 1, v) }
        s.executeUpdate()
        Unit
    }

    private fun Connection.importar(n: Int) = unico("select public.admin_import_lote_preguntas('${lot(n)}')::text")!!
    private fun Connection.json(j: String, path: String) = prepareStatement("select ?::jsonb #>> ?::text[]").use { s ->
        s.setString(1, j); s.setString(2, path); s.executeQuery().use { it.next(); it.getString(1) }
    }
    private fun Connection.key(t: String) = prepareStatement("select private.clave_duplicado_pregunta(?)").use { s ->
        s.setString(1, t); s.executeQuery().use { it.next(); it.getString(1) }
    }
    private fun Connection.dups(n: Int) = filas("select s.posicion::text, d.origen, d.respuesta_distinta::text from public.admin_import_lote_duplicados('${lot(n)}') d join public.preguntas_parseadas_staging s on s.id = d.staging_id order by s.posicion, d.origen")
    private fun error(block: () -> Unit) = runCatching(block).exceptionOrNull()?.message.orEmpty()

    // ---- petition 2 ----

    private fun Connection.threeAnnulledOneReserve(n: Int, exam: Int) {
        lote(n, exam)
        (1..5).forEach { fila(n, it, "Anuladas $n-$it", anulada = it <= 3) }
        fila(n, 6, "Anuladas $n-6", bloque = "RESERVA")
    }

    @Test
    fun moreAnnulledThanReservesImportsPublishesAndTheTopMarkIsReachable() = V1Db.escenario { c ->
        c.world(); c.threeAnnulledOneReserve(1, 1)
        val r = c.importar(1)
        assertEquals("[\"ANNULLED_WITHOUT_RESERVE\"]", c.json(r, "{avisos}"), r)
        c.ejecutar("update public.examenes set activo = true, publicado_en = now() - interval '1 minute' where id = '${ex(1)}'")
        val attempt = c.json(c.unico("select public.app_start_exam_attempt('$u', '${ex(1)}')::text")!!, "{intento_id}")!!
        assertEquals(listOf("1", "3", "2"), c.filas("select reservas_usadas::text, total_anuladas::text, anuladas_sin_reserva::text from public.intentos_examen where id = '$attempt'").single())
        val questions = c.filas(
            "select pi.pregunta_id::text, s.opcion_correcta_id::text from public.preguntas_intento pi join public.soluciones_pregunta s on s.pregunta_id = pi.pregunta_id " +
                "where pi.intento_id = '$attempt' and pi.rol in ('PRINCIPAL', 'RESERVA_ACTIVA') and not pi.anulada_al_inicio order by pi.posicion",
        )
        assertEquals(3, questions.size, "2 valid main questions + 1 active reserve")
        questions.forEach { (q, o) -> c.unico("select public.app_record_attempt_answer('$u', '$attempt', '$q', '$o', 0, 0, null)::text") }
        c.unico("select public.app_finish_exam_attempt('$u', '$attempt')::text")
        assertEquals(listOf("10.00", "3"), c.filas("select nota::text, total_correctas::text from public.intentos_examen where id = '$attempt'").single())
    }

    @Test
    fun beforeTheMigrationItWasRefusedAndTheOtherProblemsStillBlock() {
        V1Db.escenario(sin = setOf(annulled) + later) { c ->
            c.world(); c.threeAnnulledOneReserve(1, 1)
            assertTrue(error { c.importar(1) }.contains("IMPORT_OFFICIAL_RULES_INVALID"))
        }
        V1Db.escenario { c ->
            c.world(); c.lote(1, 1)
            c.fila(1, 1, "Hueco 1"); c.fila(1, 2, "Hueco 2", bloque = "RESERVA"); c.importar(1)
            c.ejecutar("update public.examenes set activo = true, publicado_en = now() where id = '${ex(1)}'")
            assertTrue(error { c.ejecutar("update public.preguntas_examen set orden_reserva = 9 where examen_id = '${ex(1)}' and es_reserva") }.contains("OFFICIAL_RULES_INVALID"), "reserve order gap")
        }
    }

    // ---- petition 10 ----

    @Test
    fun theKeyIgnoresPunctuationButNeverChangesANumberOrASymbol() = V1Db.escenario { c ->
        listOf(
            "Paciente febril, con tos." to "paciente  febril con tos",
            "¿Qué es la EPOC?" to "Qué es la EPOC",
            "Según «la norma»: señale" to "Según la norma señale",
            "Dosis: 5 mg." to "Dosis 5 mg",
            "pH 7,4." to "pH 7,4",
            "Hola\u00a0mundo" to "Hola mundo",
        ).forEach { (a, b) -> assertEquals(c.key(a), c.key(b), "$a = $b") }
        listOf(
            "1,5 mg" to "15 mg", "1.5 mg" to "15 mg", "-5" to "5", "< 5" to "> 5", "5 %" to "5", "1:2" to "12", "5'" to "5", "5!" to "5", ".5" to "5",
            "10 mg" to "10 ml", "a+b" to "a-b", "." to ",", "Na+" to "Na", "año" to "ano",
        ).forEach { (a, b) -> assertTrue(c.key(a) != c.key(b), "$a <> $b") }
    }

    @Test
    fun aCommaNoLongerHidesADuplicateAndTheOfferedLinkIsAccepted() {
        fun Connection.commaLot() {
            world(); lote(1, 1); fila(1, 1, "Paciente febril, con tos.", a = "Uno."); importar(1)
            lote(2, 2); fila(2, 1, "Paciente febril con tos"); fila(2, 2, "Dosis de 1,5 mg"); fila(2, 3, "Dosis de 15 mg")
        }
        V1Db.escenario(sin = setOf(duplicates, linkAll) + later) { c ->
            c.commaLot()
            assertEquals("0", c.unico("select count(*)::text from public.admin_import_lote_duplicados('${lot(2)}')"), "negative control")
        }
        V1Db.escenario { c ->
            c.commaLot()
            assertEquals(listOf(listOf<String?>("1", "banco", "false")), c.dups(2))
            assertTrue(error { c.importar(2) }.contains("IMPORT_DUPLICATES_UNRESOLVED"), "the publish check sees it too")
            c.ejecutar("update public.preguntas_parseadas_staging s set estado_parseo = 'aprobada', vincular_pregunta_id = d.pregunta_id from public.admin_import_lote_duplicados('${lot(2)}') d where s.id = d.staging_id")
            val r = c.importar(2)
            assertEquals(listOf("1", "2"), listOf(c.json(r, "{vinculadas}"), c.json(r, "{nuevas}")), r)
            c.lote(3, 3); c.fila(3, 1, "Otra pregunta"); c.fila(3, 2, "¡Otra pregunta!", correcta = "B")
            assertEquals(listOf(listOf<String?>("2", "lote", "true")), c.dups(3), "inside the lot, with another correct answer")
        }
    }

    @Test
    fun theDetectionStaysFastAgainstABigBank() = V1Db.escenario { c ->
        c.world()
        c.ejecutar(
            """
            begin; set local session_replication_role = replica;
            insert into public.preguntas (id, codigo_pregunta, tipo_pregunta, titulo, activa) select gen_random_uuid(), 'BIG-' || n, 'rafaga', 'Pregunta grande, numero ' || n || ': ' || repeat('texto largo, ', 15), true from generate_series(1, 20000) n;
            insert into public.opciones_pregunta (pregunta_id, letra, texto_opcion, posicion) select p.id, l.letra, 'Opcion ' || l.letra, l.pos from public.preguntas p cross join (values ('A', 1), ('B', 2), ('C', 3), ('D', 4)) l(letra, pos);
            commit; analyze public.preguntas; analyze public.opciones_pregunta;
            """.trimIndent(),
        )
        c.lote(1, 1)
        (1..200).forEach { c.fila(1, it, "Pregunta grande numero $it " + "texto largo ".repeat(15), a = "Opcion A", b = "Opcion B", c = "Opcion C", d = "Opcion D") }
        val t0 = System.nanoTime()
        assertEquals(200, c.dups(1).size)
        val ms = (System.nanoTime() - t0) / 1_000_000
        println("duplicate detection: 200 rows against 20000 questions in $ms ms")
        assertTrue(ms < 5_000, "took $ms ms")
    }

    // ---- petition 1 ----

    private fun Connection.vincular(n: Int) = unico("select public.admin_import_lote_vincular_duplicadas('${lot(n)}')::text")!!

    @Test
    fun seventyFiveRowsAreLinkedInOneCallKeepingAnnulmentsAndReserves() = V1Db.escenario { c ->
        c.world(); c.lote(1, 1); (1..75).forEach { c.fila(1, it, "Banco numero $it.") }; c.importar(1)
        c.lote(2, 2)
        (1..75).forEach { c.fila(2, it, "Banco, numero $it", bloque = if (it > 73) "RESERVA" else "PRINCIPAL", anulada = it <= 2, estado = if (it == 5) "advertencia" else "ok") }
        val before = c.filas("select posicion::text, anulada::text, motivo_anulacion, bloque from public.preguntas_parseadas_staging where lote_id = '${lot(2)}' order by posicion")
        val r = c.vincular(2)
        assertEquals("75", c.json(r, "{vinculadas}"), r); assertEquals("[]", c.json(r, "{saltadas}"))
        assertEquals(before, c.filas("select posicion::text, anulada::text, motivo_anulacion, bloque from public.preguntas_parseadas_staging where lote_id = '${lot(2)}' order by posicion"))
        assertEquals("0", c.json(c.vincular(2), "{vinculadas}"), "repeating links nothing")
        assertEquals("75", c.json(c.importar(2), "{vinculadas}"))
        assertTrue(error { c.vincular(2) }.contains("IMPORT_LOTE_STATE_INVALID"), "an imported lot is refused")
        assertTrue(error { c.vincular(9) }.contains("IMPORT_LOTE_NOT_FOUND"))
    }

    @Test
    fun whatNeedsAPersonIsSkippedWithItsReason() = V1Db.escenario { c ->
        c.world(); c.lote(1, 1); (1..7).forEach { c.fila(1, it, "Base $it") }; c.importar(1)
        // a second bank question with the same content (inserted directly): two candidates for "Base 4"
        c.ejecutar(
            """
            with p as (insert into public.preguntas (codigo_pregunta, tipo_pregunta, titulo, activa) values ('DOBLE', 'rafaga', 'Base 4', true) returning id)
            insert into public.opciones_pregunta (pregunta_id, letra, texto_opcion, posicion) select p.id, l.a, l.b, l.c from p, (values ('A', 'Uno', 1), ('B', 'Dos', 2), ('C', 'Tres', 3), ('D', 'Cuatro', 4)) l(a, b, c)
            """.trimIndent(),
        )
        c.lote(2, 2)
        c.fila(2, 1, "Base 1", estado = "error")
        c.fila(2, 2, "Base 2", anulada = true, motivo = null)
        c.fila(2, 3, "Base 3", correcta = "B")
        c.fila(2, 4, "Base 4")
        c.fila(2, 5, "Base 5", estado = "omitida")
        c.fila(2, 6, "Base 6")
        c.fila(2, 7, "Base 6.")
        c.fila(2, 8, "Nueva")
        val r = c.vincular(2)
        assertEquals("1", c.json(r, "{vinculadas}"), r)
        val skipped = c.filas("select x ->> 'posicion', x ->> 'motivo' from jsonb_array_elements('$r'::jsonb -> 'saltadas') x")
        // a warning about the text stops the bulk link; one about tags does not
        c.lote(3, 3); c.fila(3, 1, "Base 1", estado = "advertencia"); c.fila(3, 2, "Base 2", estado = "advertencia")
        c.ejecutar("update public.preguntas_parseadas_staging set error_parseo = case posicion when 1 then 'La línea «Estado: x» parece una clave, pero' else 'ETIQUETA: no existen en el catálogo' end where lote_id = '${lot(3)}'")
        val warned = c.vincular(3)
        assertEquals("1", c.json(warned, "{vinculadas}"), warned); assertEquals("CON_ADVERTENCIA", c.json(warned, "{saltadas,0,motivo}"))
        assertEquals(
            listOf("1" to "CON_ERROR", "2" to "ANULADA_SIN_MOTIVO", "3" to "RESPUESTA_DISTINTA", "4" to "VARIAS_CANDIDATAS", "7" to "REPETIDA_EN_LOTE"),
            skipped.map { it[0] to it[1] },
        )
        assertEquals(
            listOf("error", "ok", "ok", "ok", "omitida", "aprobada", "ok", "ok"),
            c.filas("select estado_parseo from public.preguntas_parseadas_staging where lote_id = '${lot(2)}' order by posicion").map { it[0] },
        )
    }

    // ---- petition 4 ----

    /** Six main questions and three reserves; `targets` = reserve position to replaced position (SUSTITUYE_A). */
    private fun Connection.reserveLot(annulled: Set<Int>, targets: Map<Int, Int> = emptyMap(), annulledReserves: Set<Int> = emptySet()) {
        world(); lote(1, 1)
        (1..6).forEach { fila(1, it, "Reserva p$it", anulada = it in annulled) }
        (7..9).forEach { fila(1, it, "Reserva p$it", bloque = "RESERVA", anulada = it in annulledReserves, extra = mapOf("sustituye_a_posicion" to targets[it])) }
    }

    private fun Connection.publishAndStart(): String {
        ejecutar("update public.examenes set activo = true, publicado_en = now() - interval '1 minute' where id = '${ex(1)}'")
        return json(unico("select public.app_start_exam_attempt('$u', '${ex(1)}')::text")!!, "{intento_id}")!!
    }

    private fun Connection.replaced(attempt: String) =
        filas("select posicion::text, sustituye_a_posicion::text from public.preguntas_intento where intento_id = '$attempt' and rol = 'RESERVA_ACTIVA' order by posicion").associate { it[0] to it[1] }

    @Test
    fun anAssignedReserveReplacesItsQuestionAndTheRestGoInOrder() {
        // no assignment: exactly as before
        V1Db.escenario { c ->
            c.reserveLot(setOf(2, 5)); c.importar(1)
            assertEquals(mapOf<String?, String?>("7" to "2", "8" to "5"), c.replaced(c.publishAndStart()))
        }
        // 9 replaces 2; 5 has none and takes the first free reserve
        V1Db.escenario { c ->
            c.reserveLot(setOf(2, 5), mapOf(9 to 2)); c.importar(1)
            val attempt = c.publishAndStart()
            assertEquals(mapOf<String?, String?>("7" to "5", "9" to "2"), c.replaced(attempt))
            assertEquals(listOf("2", "2", "0"), c.filas("select reservas_usadas::text, total_anuladas::text, anuladas_sin_reserva::text from public.intentos_examen where id = '$attempt'").single())
            // a started attempt keeps its snapshot when the assignment changes
            c.ejecutar("update public.preguntas_examen set sustituye_a_pregunta_id = null where examen_id = '${ex(1)}'")
            assertEquals(mapOf<String?, String?>("7" to "5", "9" to "2"), c.replaced(attempt))
        }
        // 7 waits for 3, which is not annulled: it is not used for another one, and it is warned
        V1Db.escenario { c ->
            c.reserveLot(setOf(2, 5), mapOf(7 to 3), annulledReserves = setOf(9))
            val r = c.importar(1)
            assertEquals("[\"ANNULLED_RESERVE_SKIPPED\", \"ANNULLED_WITHOUT_RESERVE\", \"RESERVE_TARGET_NOT_ANNULLED\"]", c.json(r, "{avisos}"), r)
            val attempt = c.publishAndStart()
            assertEquals(mapOf<String?, String?>("8" to "2"), c.replaced(attempt))
            assertEquals("1", c.unico("select anuladas_sin_reserva::text from public.intentos_examen where id = '$attempt'"))
        }
    }

    @Test
    fun aBadAssignmentIsRefusedAndWritesNothing() {
        mapOf("a reserve" to mapOf(7 to 8), "not in the file" to mapOf(7 to 40), "repeated" to mapOf(7 to 2, 8 to 2)).forEach { (name, targets) ->
            V1Db.escenario { c ->
                c.reserveLot(setOf(2, 5), targets)
                assertTrue(error { c.importar(1) }.contains("IMPORT_RESERVE_TARGET_INVALID"), name)
            }
        }
        V1Db.escenario { c ->
            c.reserveLot(setOf(2, 5), mapOf(7 to 1)); c.ejecutar("update public.preguntas_parseadas_staging set estado_parseo = 'omitida' where posicion = 1")
            assertTrue(error { c.importar(1) }.contains("IMPORT_RESERVE_TARGET_INVALID"), "a skipped question")
        }
    }

    @Test
    fun thePanelAssignsClearsAndTheAssignmentFollowsTheRoles() = V1Db.escenario { c ->
        c.reserveLot(setOf(2, 5)); c.importar(1)
        c.ejecutar(
            "insert into public.roles_app (codigo, nombre) select 'admin', 'Admin' where not exists (select 1 from public.roles_app where codigo = 'admin');" +
                "insert into public.roles_usuario (usuario_id, rol_id) select '$u', id from public.roles_app where codigo = 'admin';",
        )
        fun q(p: Int) = c.unico("select pregunta_id::text from public.preguntas_parseadas_staging where lote_id = '${lot(1)}' and posicion = $p")!!
        fun set(p: Int, reserve: Boolean, order: Int?, target: Int?, annulled: Boolean = false) = c.unico(
            "select public.admin_set_exam_question_flags('$u', '${ex(1)}', '${q(p)}', $annulled, ${if (annulled) "'tribunal'" else "null"}, $reserve, ${order ?: "null"}, ${target?.let { "'${q(it)}'" } ?: "null"}::uuid)::text",
        )!!
        fun target(p: Int) = c.unico("select sustituye_a_pregunta_id::text from public.preguntas_examen where examen_id = '${ex(1)}' and pregunta_id = '${q(p)}'")
        assertEquals("true", c.json(set(9, true, 3, 5), "{changed}"))
        assertEquals(q(5), target(9))
        assertEquals("false", c.json(set(9, true, 3, 5), "{changed}"), "repeating changes nothing")
        c.unico("select public.admin_set_exam_question_flags('$u', '${ex(1)}', '${q(9)}', false, null, true, 1)::text")
        assertEquals(q(5), target(9), "the 7-argument call of the current server keeps the assignment")
        // each refusal aborts the transaction: a savepoint keeps the scenario usable
        listOf("FLAGS_TARGET_TAKEN" to { set(8, true, 3, 5) }, "FLAGS_TARGET_INVALID" to { set(8, true, 3, 7) }, "FLAGS_TARGET_INVALID" to { set(1, false, null, 5) }).forEach { (code, call) ->
            assertTrue(error { call() }.contains(code), code)
        }
        set(9, false, null, null)
        assertEquals(null, target(9), "a reserve that becomes a main question loses it")
        assertEquals("1", c.unico("select count(*)::text from public.auditoria_log where accion = 'pregunta_examen_reserva_asignada'"))
    }

    // ---- petition 5 ----

    @Test
    fun theJointCommunityIsForExamsAndBothCityFiltersIncludeIt() = V1Db.escenario { c ->
        c.world()
        c.ejecutar("insert into public.comunidades_autonomas (codigo, nombre, slug) values ('ES-CE', 'Ceuta', 'ceuta'), ('ES-ML', 'Melilla', 'melilla'), ('ES-MD', 'Madrid', 'madrid') on conflict (codigo) do nothing")
        fun id(code: String) = c.unico("select id::text from public.comunidades_autonomas where codigo = '$code'")!!
        mapOf(1 to "ES-CE-ML", 2 to "ES-CE", 3 to "ES-MD").forEach { (n, code) ->
            c.ejecutar(
                "update public.examenes set comunidad_id = '${id(code)}' where id = '${ex(n)}'; " +
                    "insert into public.contenido_desbloqueado_usuario (usuario_id, examen_id, motivo, valido_hasta) values ('$u', '${ex(n)}', 'admin', now() + interval '1 day')",
            )
        }
        c.ejecutar("set local session_replication_role = replica; update public.examenes set activo = true, publicado_en = now() where id in ('${ex(1)}', '${ex(2)}', '${ex(3)}'); set local session_replication_role = origin")
        fun by(code: String?) = c.filas(
            "select i -> 'examenes' ->> 'id' from jsonb_array_elements(public.app_my_exams_collection('$u', null, ${code?.let { "'${id(it)}'" } ?: "null"}, null, null, null, 21, false, null) -> 'items') i order by 1",
        ).map { it[0] }
        assertEquals(listOf<String?>(ex(1), ex(2)), by("ES-CE"))
        assertEquals(listOf<String?>(ex(1)), by("ES-ML"))
        assertEquals(listOf<String?>(ex(3)), by("ES-MD"))
        assertEquals(3, by(null).size)
        listOf(
            "update public.perfiles_usuario set comunidad_principal_id = '${id("ES-CE-ML")}' where usuario_id = '$u'",
            "insert into public.comunidades_objetivo_usuario (usuario_id, comunidad_id) values ('$u', '${id("ES-CE-ML")}')",
        ).forEach { sql -> assertTrue(error { c.ejecutar(sql) }.contains("UNKNOWN_COMMUNITY"), sql) }
        c.ejecutar("update public.perfiles_usuario set comunidad_principal_id = '${id("ES-ML")}' where usuario_id = '$u'")
    }

    // ---- petition 8 ----

    @Test
    fun theSameQuestionTwiceOnPurposeCreatesTwoAndLaterImportsStillFindOne() = V1Db.escenario { c ->
        c.world(); c.lote(1, 1)
        val mark = mapOf<String, Any?>("repetida_a_proposito" to true)
        c.fila(1, 1, "Repetida"); c.fila(1, 2, "Otra"); c.fila(1, 3, "Repetida.")
        assertTrue(error { c.importar(1) }.contains("IMPORT_DUPLICATES_UNRESOLVED"))
        c.ejecutar("update public.preguntas_parseadas_staging set repetida_a_proposito = true where lote_id = '${lot(1)}' and posicion = 3")
        assertEquals(emptyList(), c.dups(1), "the decision resolves the row")
        assertEquals("3", c.json(c.importar(1), "{nuevas}"))
        assertEquals("3", c.unico("select count(distinct pregunta_id)::text from public.preguntas_examen where examen_id = '${ex(1)}'"))
        assertEquals("1", c.unico("select count(*)::text from public.preguntas where repetida_a_proposito"))
        // a later file: ONE candidate, so "link all" can resolve it
        c.lote(2, 2); c.fila(2, 1, "Repetida")
        assertEquals(1, c.dups(2).size)
        assertEquals("1", c.json(c.unico("select public.admin_import_lote_vincular_duplicadas('${lot(2)}')::text")!!, "{vinculadas}"))
        // the original is retired: the copy is found instead of creating a third one
        c.ejecutar("update public.preguntas set activa = false where titulo = 'Repetida' and not repetida_a_proposito")
        c.lote(5, 2); c.fila(5, 1, "Repetida")
        assertEquals(1, c.dups(5).size)
        // marked but alone (its original was skipped): an ordinary question, still detectable
        c.lote(3, 3); c.fila(3, 1, "Sola", estado = "omitida"); c.fila(3, 2, "Sola", extra = mark); c.importar(3)
        assertEquals("1", c.unico("select count(*)::text from public.preguntas where repetida_a_proposito"))
        c.lote(4, 4); c.fila(4, 1, "Sola")
        assertEquals(1, c.dups(4).size)
        assertTrue(error { c.ejecutar("update public.preguntas_parseadas_staging set repetida_a_proposito = true, vincular_pregunta_id = (select id from public.preguntas limit 1) where lote_id = '${lot(4)}'") }.contains("staging_repetida_sin_vinculo"))
    }

    // ---- petition 3 ----

    private fun options(vararg letters: String, correct: String = "A") =
        letters.joinToString(",", "[", "]") { """{"letra":"$it","texto":"Texto $it","es_correcta":${it == correct}}""" }

    @Test
    fun threeOptionsAreImportedAnsweredAndNeverRewriteHistory() = V1Db.escenario { c ->
        c.world(); c.lote(1, 1)
        c.fila(1, 1, "De tres", d = "", correcta = "C", extra = mapOf("num_opciones" to 3)); c.fila(1, 2, "De cuatro")
        assertEquals("2", c.json(c.importar(1), "{nuevas}"))
        fun q(title: String) = c.unico("select id::text from public.preguntas where titulo = '$title'")!!
        fun letters(id: String) = c.unico("select string_agg(letra, '' order by posicion) from public.opciones_pregunta where pregunta_id = '$id'")
        assertEquals("ABC", letters(q("De tres"))); assertEquals("ABCD", letters(q("De cuatro")))
        // a later file finds it, and a missing D without the mark is still an error (as is a D in a three-option row)
        c.lote(2, 2); c.fila(2, 1, "De tres", d = "", correcta = "C", extra = mapOf("num_opciones" to 3))
        assertEquals(listOf("false"), c.dups(2).map { it[2] })
        listOf(Triple("", 4, "A"), Triple("Sobra", 3, "A"), Triple("", 3, "D")).forEachIndexed { i, (d, n, right) ->
            c.lote(10 + i, 3); c.fila(10 + i, 1, "Mal $i", d = d, correcta = right, extra = mapOf("num_opciones" to n))
            assertTrue(error { c.importar(10 + i) }.contains("IMPORT_ROW_INCOMPLETE"), "case $i")
        }
        // editing: 4 -> 3 while nobody has seen it, and back
        fun apply(id: String, json: String) = c.unico("select private.aplicar_opciones_pregunta('$id', '$json'::jsonb, null)::text")
        apply(q("De cuatro"), options("A", "B", "C")); assertEquals("ABC", letters(q("De cuatro")))
        apply(q("De cuatro"), options("A", "B", "C", "D")); assertEquals("ABCD", letters(q("De cuatro")))
        listOf(options("A", "B", "D"), options("A", "B")).forEach { bad -> assertTrue(error { apply(q("De cuatro"), bad) }.contains("QUESTION_OPTIONS_INVALID"), bad) }
        // a daily-challenge answer waiting for its retry also keeps D
        c.ejecutar("set session_replication_role = replica")
        c.ejecutar("insert into public.reto_oportunidades_pendientes (usuario_id, reto_id, pregunta_id, opcion_id) values ('$u', gen_random_uuid(), '${q("De cuatro")}', gen_random_uuid())")
        c.ejecutar("set session_replication_role = default")
        assertTrue(error { apply(q("De cuatro"), options("A", "B", "C")) }.contains("QUESTION_OPTION_IN_USE"))
        c.ejecutar("delete from public.reto_oportunidades_pendientes")
        // an attempt answers it, and from then on D cannot go
        c.ejecutar("update public.examenes set activo = true, publicado_en = now() - interval '1 minute' where id = '${ex(1)}'")
        val attempt = c.json(c.unico("select public.app_start_exam_attempt('$u', '${ex(1)}')::text")!!, "{intento_id}")!!
        listOf("De tres", "De cuatro").forEach { t ->
            val right = c.unico("select opcion_correcta_id::text from public.soluciones_pregunta where pregunta_id = '${q(t)}'")
            c.unico("select public.app_record_attempt_answer('$u', '$attempt', '${q(t)}', '$right', 0, 0, null)::text")
        }
        c.unico("select public.app_finish_exam_attempt('$u', '$attempt')::text")
        assertEquals("10.00", c.unico("select nota::text from public.intentos_examen where id = '$attempt'"))
        assertTrue(error { apply(q("De cuatro"), options("A", "B", "C")) }.contains("QUESTION_OPTION_IN_USE"))
        assertEquals("ABCD", letters(q("De cuatro")))
    }

    // ---- petition 6 ----

    @Test
    fun theStatementImageIsForAnyTypeOnlyOneAndFrozenInTheAttempt() = V1Db.escenario { c ->
        c.world(); c.lote(1, 1); c.fila(1, 1, "Con imagen"); c.fila(1, 2, "Sin imagen"); c.importar(1)
        fun q(title: String) = c.unico("select id::text from public.preguntas where titulo = '$title'")!!
        val with = q("Con imagen")
        fun resource(n: Int, statement: Boolean, alt: String? = "Un corazón", tipo: String = "imagen") {
            val id = "d2220000-0000-0000-0000-" + n.toString().padStart(12, '0')
            c.ejecutar(
                "insert into public.recursos_pregunta (id, pregunta_id, codigo_recurso, tipo_recurso, titulo, descripcion, ruta_storage, es_enunciado) values " +
                    "('$id', '$with', 'R-IMPD-$n', '$tipo', 'Imagen', ${alt?.let { "'$it'" } ?: "null"}, 'preguntas/$with/$id.png', $statement)",
            )
        }
        assertTrue(error { resource(1, statement = false) }.contains("inmersivas"), "ordinary resources still need an immersive question")
        assertTrue(error { resource(1, statement = true, alt = null) }.contains("recursos_pregunta_enunciado_chk"))
        assertTrue(error { resource(1, statement = true, tipo = "audio") }.contains("recursos_pregunta_enunciado_chk"))
        val before = c.unico("select private.app_revision_pregunta_contenido('${q("Sin imagen")}')::text")!!
        assertTrue("enunciado" !in before, "other questions keep the same revision")
        resource(1, statement = true); resource(2, statement = true, alt = "Otro corazón")
        assertEquals("1", c.unico("select count(*)::text from public.recursos_pregunta where pregunta_id = '$with' and activo"))
        c.ejecutar("update public.examenes set activo = true, publicado_en = now() - interval '1 minute' where id = '${ex(1)}'")
        val attempt = c.json(c.unico("select public.app_start_exam_attempt('$u', '${ex(1)}')::text")!!, "{intento_id}")!!
        c.ejecutar("update public.recursos_pregunta set activo = false where pregunta_id = '$with'")
        val frozen = c.unico("select r.contenido::text from public.preguntas_intento pi join public.revisiones_pregunta r on r.id = pi.revision_pregunta_id where pi.intento_id = '$attempt' and pi.pregunta_id = '$with'")!!
        assertEquals("Otro corazón", c.json(frozen, "{recursos,0,alt}"))
        assertEquals("true", c.json(frozen, "{recursos,0,enunciado}"))
    }

    // ---- the files ----

    @Test
    fun verifyIsGreenAndRollbackThenApplyRoundTrips() = V1Db.escenario { c ->
        val files = listOf(annulled, duplicates, linkAll, reserveTarget, joint, repeat, three, image).map { "supabase/migrations/$it.sql" }
        files.forEach { f -> assertEquals(emptyList(), c.filas(Slice0Db.verifyDe(f)).filter { it[1] != "0" }, f) }
        files.reversed().forEach { c.ejecutar(Slice0Db.rollbackDe(it)) }
        assertEquals("0", c.unico("select count(*)::text from pg_proc where proname like 'clave_duplicado%' or proname in ('admin_import_lote_vincular_duplicadas', 'reservas_aplicables')"))
        c.world(); c.threeAnnulledOneReserve(1, 1)
        assertTrue(error { c.importar(1) }.contains("IMPORT_OFFICIAL_RULES_INVALID"), "the previous behaviour is back")
        c.ejecutar("insert into public.comunidades_autonomas (codigo, nombre, slug) values ('ES-CE', 'Ceuta', 'ceuta'), ('ES-ML', 'Melilla', 'melilla') on conflict (codigo) do nothing")
        files.forEach { f -> c.ejecutar(Slice0Db.leer(f)); assertEquals(emptyList(), c.filas(Slice0Db.verifyDe(f)).filter { it[1] != "0" }, f) }
        assertEquals("6", c.json(c.importar(1), "{nuevas}"), "imports again")
    }
}
