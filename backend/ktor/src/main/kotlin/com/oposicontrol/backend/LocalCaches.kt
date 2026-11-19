package com.oposicontrol.backend

import java.time.Instant
import java.util.concurrent.ConcurrentHashMap

/**
 * PS/B5: caches LOCALES de proceso (una por replica, acotadas) para lecturas comunes que cambian poco. No son una fuente de
 * verdad: un fallo de lectura NUNCA se guarda (se reintenta en la siguiente peticion) y al superar [maxEntries] se tiran las
 * caducadas y, si no basta, todo. Que cada replica tenga la suya es aceptable porque el TTL es corto (30-60 s).
 */
internal class LocalTtlCache<K : Any, V>(
    private val ttlMillis: Long,
    private val maxEntries: Int,
    private val nowMillis: () -> Long = System::currentTimeMillis,
) {
    /** Envoltorio para poder guardar `null` como valor legitimo (p. ej. "sin fila" o "facetas desbordadas"). */
    class Present<V>(val value: V)

    private class Entry<V>(val value: V, val expiresAtMillis: Long)

    private val entries = ConcurrentHashMap<K, Entry<V>>()

    fun peek(key: K): Present<V>? {
        val entry = entries[key] ?: return null
        return if (nowMillis() < entry.expiresAtMillis) Present(entry.value) else null
    }

    fun put(key: K, value: V) {
        val now = nowMillis()
        if (entries.size >= maxEntries) {
            entries.entries.removeIf { it.value.expiresAtMillis <= now }
            if (entries.size >= maxEntries) entries.clear()
        }
        entries[key] = Entry(value, now + ttlMillis)
    }

    /** El valor fresco o el de [load] (que se guarda). Si [load] lanza, no se guarda nada y la excepcion sale tal cual. */
    fun getOrLoad(key: K, load: () -> V): V {
        peek(key)?.let { return it.value }
        return load().also { put(key, it) }
    }

    internal fun size(): Int = entries.size
}

/**
 * PS/B5: URLs firmadas de Storage memorizadas por (TTL, bucket, ruta), mismo patron que [AvatarUrlSigner]. Una URL se
 * reutiliza mientras le quede al menos [minRemainingFraction] de su vida: asi la respuesta es ESTABLE durante ese rato
 * (el ETag del catalogo no cambia en cada peticion y la app no re-descarga la portada) y Storage no firma otra vez lo
 * mismo. Quien devuelve un `expiresAt` al cliente DEBE usar el de [Signed], no `now + ttl`.
 */
internal class SignedUrlMemo(
    private val minRemainingFraction: Double,
    private val maxEntries: Int = DEFAULT_MAX_ENTRIES,
    private val clock: () -> Instant = Instant::now,
) {
    data class Signed(val url: String, val expiresAt: Instant)

    private val cache = ConcurrentHashMap<String, Signed>()

    private fun key(bucket: String, path: String, ttlSeconds: Int) = "$ttlSeconds|$bucket|$path"

    private fun Signed.reusable(now: Instant, ttlSeconds: Int): Boolean =
        expiresAt.isAfter(now.plusMillis((ttlSeconds * 1000L * minRemainingFraction).toLong()))

    /**
     * Firma en UN lote solo las rutas que no tienen una URL reutilizable. Una ruta que Storage no firma sale `null` y no se
     * guarda; si [sign] lanza, la excepcion sale (el llamante decide como degradar) y no se guarda nada.
     */
    fun signAll(
        bucket: String,
        paths: Collection<String>,
        ttlSeconds: Int,
        sign: (Collection<String>) -> Map<String, String?>,
    ): Map<String, Signed?> {
        if (paths.isEmpty()) return emptyMap()
        val now = clock()
        val result = LinkedHashMap<String, Signed?>()
        val missing = LinkedHashSet<String>()
        paths.forEach { path ->
            val hit = cache[key(bucket, path, ttlSeconds)]
            if (hit != null && hit.reusable(now, ttlSeconds)) result[path] = hit else missing += path
        }
        if (missing.isNotEmpty()) {
            val expiresAt = now.plusSeconds(ttlSeconds.toLong())
            val signed = sign(missing)
            trim(now)
            missing.forEach { path ->
                val entry = signed[path]?.let { Signed(it, expiresAt) }
                if (entry != null) cache[key(bucket, path, ttlSeconds)] = entry
                result[path] = entry
            }
        }
        return result
    }

    fun signOne(bucket: String, path: String, ttlSeconds: Int, sign: () -> String): Signed {
        val now = clock()
        cache[key(bucket, path, ttlSeconds)]?.takeIf { it.reusable(now, ttlSeconds) }?.let { return it }
        val entry = Signed(sign(), now.plusSeconds(ttlSeconds.toLong()))
        trim(now)
        cache[key(bucket, path, ttlSeconds)] = entry
        return entry
    }

    private fun trim(now: Instant) {
        if (cache.size < maxEntries) return
        cache.entries.removeIf { !it.value.expiresAt.isAfter(now) }
        if (cache.size >= maxEntries) cache.clear()
    }

    internal fun size(): Int = cache.size

    companion object {
        const val DEFAULT_MAX_ENTRIES = 4096
    }
}
