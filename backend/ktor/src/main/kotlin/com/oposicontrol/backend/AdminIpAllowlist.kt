package com.oposicontrol.backend

import io.ktor.http.HttpStatusCode
import io.ktor.server.application.createRouteScopedPlugin
import io.ktor.server.plugins.origin
import java.net.InetAddress

/**
 * C4 (seguridad sin MFA, plan 2026-11-19): lista OPCIONAL de IPs/redes desde las que se admite el plano de administracion
 * (todo lo que va detras de `gateway-auth` en [installControlRoutes]).
 *
 * - `ADMIN_IP_ALLOWLIST`: IPs o CIDR separados por comas (`203.0.113.4, 198.51.100.0/24, 2001:db8::/32`). VACIA o ausente =
 *   desactivada (el comportamiento de siempre). Una entrada invalida hace fallar el ARRANQUE (nunca se ignora en silencio).
 * - `ADMIN_TRUSTED_PROXY_HOSTS` (mismo formato que TRUSTED_PROXY_HOSTS de bot; nombre propio porque cada variable vive en UN solo env): IPs literales del proxy cuyo `X-Forwarded-For` se cree. Solo
 *   si el par TCP es uno de ellos se usa el ULTIMO valor de `X-Forwarded-For` (el que escribe nuestro Caddy con
 *   `header_up X-Forwarded-For {remote_host}`, que REEMPLAZA la cabecera del cliente). Sin proxy de confianza se usa el par.
 *
 * Limite de Caddy 2.6 (el del host): no tiene `trusted_proxies` ni `{client_ip}` (2.7+), asi que `{remote_host}` es el par
 * TCP de Caddy. Es la IP real del cliente mientras NADA vaya delante de Caddy (hoy: sin Cloudflare). Si algun dia se pone un
 * CDN delante, la lista veria las IPs del CDN: entonces hay que pasar a Caddy >= 2.7 con `trusted_proxies` antes de usarla.
 *
 * Rechazo: 403 ADMIN_IP_NOT_ALLOWED antes de verificar el JWT ni tocar Supabase.
 */
internal const val ADMIN_IP_ALLOWLIST_ENV = "ADMIN_IP_ALLOWLIST"
internal const val ADMIN_TRUSTED_PROXY_HOSTS_ENV = "ADMIN_TRUSTED_PROXY_HOSTS"

internal class IpCidr private constructor(private val network: ByteArray, private val prefix: Int) {
    fun contains(address: ByteArray): Boolean {
        if (address.size != network.size) return false
        var bits = prefix
        for (i in network.indices) {
            if (bits <= 0) return true
            val mask = if (bits >= 8) 0xFF else (0xFF shl (8 - bits)) and 0xFF
            if ((address[i].toInt() and mask) != (network[i].toInt() and mask)) return false
            bits -= 8
        }
        return true
    }

    companion object {
        /** `null` si [raw] no es una IP literal o un CIDR valido (sin DNS: solo literales). */
        fun parse(raw: String): IpCidr? {
            val text = raw.trim()
            val ip = text.substringBefore('/')
            val literal = normalizePeerAddress(ip)
            if (!isIpLiteral(literal)) return null
            val bytes = literalBytes(literal) ?: return null
            val maxPrefix = bytes.size * 8
            val prefix = if ('/' in text) text.substringAfter('/').toIntOrNull()?.takeIf { it in 0..maxPrefix } ?: return null else maxPrefix
            return IpCidr(bytes, prefix)
        }

        /** Bytes de una IP literal; una IPv4 mapeada en IPv6 (`::ffff:a.b.c.d`) cuenta como su IPv4. */
        fun literalBytes(literal: String): ByteArray? {
            val normalized = normalizePeerAddress(literal)
            if (!isIpLiteral(normalized)) return null
            return runCatching { InetAddress.getByName(normalized).address }.getOrNull()
        }
    }
}

internal class AdminIpAllowlist(
    private val ranges: List<IpCidr>,
    private val trustedProxyHosts: Set<String>,
) {
    val enabled: Boolean get() = ranges.isNotEmpty()

    fun clientIp(peer: String, forwardedFor: String?): String {
        val normalizedPeer = normalizePeerAddress(peer)
        if (trustedProxyHosts.none { normalizePeerAddress(it) == normalizedPeer }) return normalizedPeer
        return forwardedFor?.substringAfterLast(',')?.trim()?.let(::normalizePeerAddress)?.takeIf(::isIpLiteral) ?: normalizedPeer
    }

    fun allows(ip: String): Boolean {
        if (!enabled) return true
        val bytes = IpCidr.literalBytes(ip) ?: return false
        return ranges.any { it.contains(bytes) }
    }

    companion object {
        val DISABLED = AdminIpAllowlist(emptyList(), emptySet())

        fun fromEnvironment(environment: (String) -> String? = System::getenv): AdminIpAllowlist {
            val entries = environment(ADMIN_IP_ALLOWLIST_ENV).orEmpty().split(',').map(String::trim).filter(String::isNotEmpty)
            if (entries.isEmpty()) return DISABLED
            val ranges = entries.map { entry ->
                IpCidr.parse(entry) ?: error("$ADMIN_IP_ALLOWLIST_ENV: entrada no valida (se esperan IPs o CIDR literales separados por comas).")
            }
            val proxies = environment(ADMIN_TRUSTED_PROXY_HOSTS_ENV).orEmpty().split(',').map(String::trim).filter(String::isNotEmpty).toSet()
            if (proxies.isEmpty()) {
                AllowlistLogger.warn(
                    "{} activa sin {}: se usa la IP del par TCP (detras de Caddy/Docker seria la del proxy y bloquearia todo)",
                    ADMIN_IP_ALLOWLIST_ENV,
                    ADMIN_TRUSTED_PROXY_HOSTS_ENV,
                )
            }
            AllowlistLogger.info("{} activa: {} entradas", ADMIN_IP_ALLOWLIST_ENV, ranges.size)
            return AdminIpAllowlist(ranges, proxies)
        }
    }
}

private val AllowlistLogger = org.slf4j.LoggerFactory.getLogger("OC-KTOR-ADMIN-IP")

internal class AdminIpAllowlistConfig {
    var allowlist: AdminIpAllowlist = AdminIpAllowlist.DISABLED
}

internal val AdminIpAllowlistPlugin = createRouteScopedPlugin("AdminIpAllowlist", ::AdminIpAllowlistConfig) {
    val allowlist = pluginConfig.allowlist
    onCall { call ->
        if (!allowlist.enabled) return@onCall
        // remoteAddress (literal del socket), nunca remoteHost (DNS inverso controlado por quien conecta).
        val ip = allowlist.clientIp(call.request.origin.remoteAddress, call.request.headers["X-Forwarded-For"])
        if (!allowlist.allows(ip)) {
            AllowlistLogger.warn("admin request rejected: address not in {} ip={}", ADMIN_IP_ALLOWLIST_ENV, ip)
            throw BackendDomainException(
                "ADMIN_IP_NOT_ALLOWED",
                HttpStatusCode.Forbidden,
                "El panel de administración no admite conexiones desde esta red.",
            )
        }
    }
}
