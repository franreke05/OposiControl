package com.oposicontrol.backend

import io.ktor.utils.io.ByteReadChannel
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Cabecera minima valida de cada formato admitido (para que las pruebas de subida pasen la comprobacion de bytes). */
internal fun magicHeaderFor(mime: String): ByteArray = when (mime.substringBefore(';').trim().lowercase()) {
    "image/png" -> byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D)
    "image/jpeg" -> byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 0, 0x10)
    "image/gif" -> "GIF89a\u0001\u0000".encodeToByteArray()
    "image/webp" -> "RIFF\u0000\u0000\u0000\u0000WEBPVP8 ".encodeToByteArray()
    "audio/wav" -> "RIFF\u0000\u0000\u0000\u0000WAVEfmt ".encodeToByteArray()
    "audio/mpeg" -> "ID3\u0004\u0000\u0000\u0000\u0000\u0000\u0000".encodeToByteArray()
    "audio/mp4" -> "\u0000\u0000\u0000\u0018ftypM4A ".encodeToByteArray()
    "video/mp4" -> "\u0000\u0000\u0000\u0018ftypisom".encodeToByteArray()
    "application/pdf" -> "%PDF-1.4\n".encodeToByteArray()
    else -> byteArrayOf(1, 2, 3)
}

class UploadGuardsTest {
    private val admitted = listOf("image/png", "image/jpeg", "image/gif", "image/webp", "audio/wav", "audio/mpeg", "audio/mp4", "video/mp4", "application/pdf")

    @Test
    fun everyAdmittedTypeIsRecognisedByItsSignatureAndOnlyByIt() {
        admitted.forEach { mime -> assertTrue(UploadMagic.matches(mime, magicHeaderFor(mime)), mime) }
        // Un PNG declarado como JPEG (y al reves) no pasa.
        assertFalse(UploadMagic.matches("image/jpeg", magicHeaderFor("image/png")))
        assertFalse(UploadMagic.matches("image/png", magicHeaderFor("image/jpeg")))
        assertFalse(UploadMagic.matches("image/webp", magicHeaderFor("audio/wav")))
        // Un ejecutable, HTML o SVG con cualquier tipo declarado no pasa.
        listOf("MZ\u0090\u0000", "<html><script>", "<svg xmlns=", "").forEach { fake ->
            admitted.forEach { mime -> assertFalse(UploadMagic.matches(mime, fake.encodeToByteArray()), "$mime <- $fake") }
        }
        // MIME con parametros y mayusculas: se normaliza.
        assertTrue(UploadMagic.matches("IMAGE/PNG; charset=binary", magicHeaderFor("image/png")))
        // Un tipo sin firma conocida nunca pasa.
        assertFalse(UploadMagic.matches("image/svg+xml", "<svg".encodeToByteArray()))
    }

    @Test
    fun aPdfMayCarryJunkBeforeTheHeaderButOnlyWithinTheFirstKilobyte() {
        assertTrue(UploadMagic.isPdf("﻿   %PDF-1.7".encodeToByteArray()))
        assertTrue(UploadMagic.isPdf(ByteArray(1_000) + "%PDF-".encodeToByteArray()))
        assertFalse(UploadMagic.isPdf(ByteArray(1_100) + "%PDF-".encodeToByteArray()))
        assertFalse(UploadMagic.isPdf("%PD".encodeToByteArray()))
    }

    @Test
    fun theTempFileCopyStreamsUpToTheLimitAndDeletesTheFileWhenItIsExceeded() = runBlocking {
        val data = ByteArray(200_000) { (it % 251).toByte() }
        val file = ByteReadChannel(data).copyToTempFileLimited(maxBytes = 200_000, prefix = "oc-test-", tooLarge = { IllegalStateException("big") }, chunkBytes = 4_096)
        try {
            assertContentEquals(data, Files.readAllBytes(file))
            assertEquals(UploadMagic.HEAD_BYTES, file.readUploadHead().size)
        } finally {
            Files.deleteIfExists(file)
        }
        val before = Files.list(java.nio.file.Paths.get(System.getProperty("java.io.tmpdir"))).use { s -> s.filter { it.fileName.toString().startsWith("oc-limit-") }.count() }
        assertFailsWith<IllegalStateException> {
            ByteReadChannel(data).copyToTempFileLimited(maxBytes = 199_999, prefix = "oc-limit-", tooLarge = { IllegalStateException("big") }, chunkBytes = 4_096)
        }
        val after = Files.list(java.nio.file.Paths.get(System.getProperty("java.io.tmpdir"))).use { s -> s.filter { it.fileName.toString().startsWith("oc-limit-") }.count() }
        assertEquals(before, after, "el fichero temporal de una subida rechazada se borra")
    }

    @Test
    fun thePdfReaderRejectsNonPdfsAndHonoursItsDeadline() {
        assertFailsWith<IllegalArgumentException> { extractTextFromPdf("hola".encodeToByteArray()) }
        // Un plazo ya vencido (reloj que avanza 1 s por lectura, plazo de 0 ms): rechazado aunque el PDF sea valido.
        val pdf = java.io.ByteArrayOutputStream().also { out ->
            org.apache.pdfbox.pdmodel.PDDocument().use { doc -> doc.addPage(org.apache.pdfbox.pdmodel.PDPage()); doc.save(out) }
        }.toByteArray()
        assertEquals("", extractTextFromPdf(pdf).trim())
        var t = 0L
        assertFailsWith<IllegalStateException> { extractTextFromPdf(pdf, nowMillis = { t += 1_000; t }, maxMillis = 0) }
    }
}
