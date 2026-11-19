package com.oposicontrol.backend

import io.ktor.http.HttpStatusCode
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.readRemaining
import kotlinx.io.readByteArray
import java.nio.file.Files
import java.nio.file.Path

/**
 * C2 (seguridad de subidas de admin): el tipo de un archivo se decide por sus BYTES, no solo por el `Content-Type` que
 * declara el cliente. Cada formato admitido tiene su firma ("numero magico"); un archivo cuyo comienzo no casa con el tipo
 * declarado es 415 UPLOAD_CONTENT_MISMATCH y no llega ni a la compresion ni a Storage.
 *
 * Solo se comprueban los formatos que ya se admiten (la politica de admision sigue en cada ruta): un tipo NO admitido sigue
 * dando su 422 de siempre.
 */
internal object UploadMagic {
    /** Bytes que bastan para reconocer cualquiera de las firmas (un PDF puede llevar basura antes de `%PDF-`). */
    const val HEAD_BYTES = 1_024

    /** `true` si [head] (el comienzo del archivo) es del tipo [declaredMime]. Un MIME sin firma conocida = `false`. */
    fun matches(declaredMime: String, head: ByteArray): Boolean = when (declaredMime.substringBefore(';').trim().lowercase()) {
        "image/png" -> head.startsWith(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        "image/jpeg" -> head.startsWith(0xFF, 0xD8, 0xFF)
        "image/gif" -> head.asciiAt(0, "GIF87a") || head.asciiAt(0, "GIF89a")
        "image/webp" -> head.asciiAt(0, "RIFF") && head.asciiAt(8, "WEBP")
        "audio/wav" -> head.asciiAt(0, "RIFF") && head.asciiAt(8, "WAVE")
        // MP3: etiqueta ID3v2 o una cabecera de trama MPEG (11 bits de sincronia).
        "audio/mpeg" -> head.asciiAt(0, "ID3") || (head.size >= 2 && head[0] == 0xFF.toByte() && (head[1].toInt() and 0xE0) == 0xE0)
        // ISO BMFF (MP4/M4A): la caja `ftyp` va en el byte 4.
        "audio/mp4", "video/mp4" -> head.asciiAt(4, "ftyp")
        "application/pdf" -> isPdf(head)
        else -> false
    }

    /** `%PDF-` al principio o, como admiten los lectores, dentro de los primeros [HEAD_BYTES] bytes. */
    fun isPdf(head: ByteArray): Boolean {
        val limit = minOf(head.size, HEAD_BYTES) - 5
        for (i in 0..limit) if (head.asciiAt(i, "%PDF-")) return true
        return false
    }

    private fun ByteArray.startsWith(vararg signature: Int): Boolean =
        size >= signature.size && signature.indices.all { this[it] == signature[it].toByte() }

    private fun ByteArray.asciiAt(offset: Int, ascii: String): Boolean =
        offset >= 0 && size >= offset + ascii.length && ascii.indices.all { this[offset + it] == ascii[it].code.toByte() }
}

/** 415 con el sobre de dominio: el contenido no es del tipo declarado. Mensaje fijo (no repite lo que mando el cliente). */
internal fun uploadContentMismatch(): BackendDomainException = BackendDomainException(
    "UPLOAD_CONTENT_MISMATCH",
    HttpStatusCode.UnsupportedMediaType,
    "El contenido del archivo no corresponde a su tipo. Sube el archivo original sin renombrarlo.",
)

/** Lanza [uploadContentMismatch] si [head] no es del tipo [declaredMime]. */
internal fun requireUploadMagic(declaredMime: String, head: ByteArray) {
    if (!UploadMagic.matches(declaredMime, head)) throw uploadContentMismatch()
}

/**
 * Copia una parte multipart a un fichero temporal en trozos de [chunkBytes], sin tener nunca el archivo entero en memoria
 * mientras llega. Si supera [maxBytes] se borra el fichero y se lanza [tooLarge] (nunca se lee mas de `maxBytes + chunk`).
 * El llamador es dueno del fichero devuelto y lo borra (`Files.deleteIfExists`) en un `finally`.
 */
internal suspend fun ByteReadChannel.copyToTempFileLimited(
    maxBytes: Long,
    prefix: String,
    tooLarge: () -> Throwable,
    chunkBytes: Long = 64L * 1024,
): Path {
    val file = Files.createTempFile(prefix, ".upload")
    try {
        var total = 0L
        Files.newOutputStream(file).use { out ->
            while (true) {
                val chunk = readRemaining(chunkBytes).readByteArray()
                if (chunk.isEmpty()) break
                total += chunk.size
                if (total > maxBytes) throw tooLarge()
                out.write(chunk)
            }
        }
        return file
    } catch (failure: Throwable) {
        runCatching { Files.deleteIfExists(file) }
        throw failure
    }
}

/** Los primeros [UploadMagic.HEAD_BYTES] bytes del fichero (o menos si es mas corto). */
internal fun Path.readUploadHead(): ByteArray = Files.newInputStream(this).use { it.readNBytes(UploadMagic.HEAD_BYTES) }
