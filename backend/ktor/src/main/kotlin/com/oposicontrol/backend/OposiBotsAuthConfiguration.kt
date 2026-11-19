package com.oposicontrol.backend

import kotlinx.serialization.json.Json

internal data class OposiBotsAuthConfiguration(
    val supabaseUrl: String,
    val publishableKey: String,
    val secretKey: String,
    val appEnvironment: String,
    val passwordRecoveryRedirectUrl: String?,
    val appleClientId: String?,
    val appleClientSecret: String?,
    val captchaRequired: Boolean,
    val trustProxyHeaders: Boolean,
    val trustedProxyHosts: Set<String>,
    val forwardClientIpToSupabase: Boolean,
    val rateLimitMode: String,
    val rateLimitHmacSecret: String,
    val valkeyUrl: String?,
    /**
     * B2 (2026-10-13): `redirect_to` del correo de CONFIRMACION (signup y resend), como [passwordRecoveryRedirectUrl] lo es
     * del de recuperacion. `null` (variable ausente o vacia) = no se envia `redirect_to`, el comportamiento de siempre.
     */
    val emailConfirmRedirectUrl: String? = null,
    /** FA39 (`AUTH_PKCE_MODE`): off | optional (default) | required. See EmailCodeBinding.kt. */
    val pkceMode: PkceMode = PkceMode.OPTIONAL,
    /**
     * SEC-V1-11 (`AUTH_OAUTH_NONCE_REQUIRED`, default false): Google/Apple sign-in must carry the raw `nonce` whose SHA-256 (hex)
     * the client gave the provider; the ID token's `nonce` claim must equal it (checked here before GoTrue mints anything, and
     * again by GoTrue). Turn on once every shipped client sends it.
     */
    val oauthNonceRequired: Boolean = false,
    /**
     * FA53 (`AVATAR_PHOTO_UPLOADS_ENABLED`, default false): D1-14 with a raw image body (photo upload, FA42). Off = the route stays but
     * answers 415 UNSUPPORTED_MEDIA_TYPE to an image body; the preset body `{"avatarId":1..10}` always works.
     */
    val avatarPhotoUploadsEnabled: Boolean = false,
) {
    val development: Boolean
        get() = AppEnvironment.isDevelopment(appEnvironment)

    companion object {
        fun fromEnvironment(required: Boolean): OposiBotsAuthConfiguration? {
            val enabled = required ||
                System.getenv("OPOSIBOTS_AUTH_ENABLED")?.toBooleanStrictOrNull() == true
            if (!enabled) return null

            // MASTER2-SEC-001: el mismo resolvedor fail-closed que el resto (vacio/ausente -> production).
            val environment = AppEnvironment.fromSystemEnvironment()
            val serviceKey = System.getenv("SUPABASE_SECRET_KEY")
                ?.trim()
                ?.takeIf(String::isNotBlank)
                ?: System.getenv("SUPABASE_SERVICE_ROLE_KEY")
                    ?.trim()
                    ?.takeIf(String::isNotBlank)
                ?: error("SUPABASE_SECRET_KEY es obligatorio para Auth consumer.")
            val publishableKey = System.getenv("SUPABASE_PUBLISHABLE_KEY")
                ?.trim()
                ?.takeIf(String::isNotBlank)
                ?: System.getenv("SUPABASE_ANON_KEY")
                    ?.trim()
                    ?.takeIf(String::isNotBlank)
                ?: if (AppEnvironment.isDevelopment(environment)) {
                    serviceKey
                } else {
                    error("SUPABASE_PUBLISHABLE_KEY es obligatorio fuera de desarrollo.")
                }
            val rateLimitMode = System.getenv("AUTH_RATE_LIMIT_MODE")
                ?.trim()
                ?.lowercase()
                ?.takeIf(String::isNotBlank)
                ?: error("AUTH_RATE_LIMIT_MODE debe ser 'valkey' o, solo en desarrollo, 'memory'.")
            val hmacSecret = System.getenv("AUTH_RATE_LIMIT_HMAC_SECRET")
                ?.takeIf { it.length >= 32 }
                ?: error("AUTH_RATE_LIMIT_HMAC_SECRET debe tener al menos 32 caracteres.")
            val configuration = OposiBotsAuthConfiguration(
                supabaseUrl = requiredEnvironment("SUPABASE_URL").trimEnd('/'),
                publishableKey = publishableKey,
                secretKey = serviceKey,
                appEnvironment = environment,
                passwordRecoveryRedirectUrl = optionalEnvironment("OPOSIBOTS_PASSWORD_RECOVERY_REDIRECT_URL"),
                appleClientId = optionalEnvironment("APPLE_CLIENT_ID"),
                appleClientSecret = optionalEnvironment("APPLE_CLIENT_SECRET"),
                captchaRequired = System.getenv("AUTH_CAPTCHA_REQUIRED")
                    ?.toBooleanStrictOrNull()
                    ?: !AppEnvironment.isDevelopment(environment),
                trustProxyHeaders = System.getenv("TRUST_PROXY_HEADERS")
                    ?.toBooleanStrictOrNull()
                    ?: false,
                trustedProxyHosts = optionalEnvironment("TRUSTED_PROXY_HOSTS")
                    ?.split(',')
                    ?.map(String::trim)
                    ?.filter(String::isNotBlank)
                    ?.toSet()
                    .orEmpty(),
                forwardClientIpToSupabase = System.getenv("SUPABASE_AUTH_FORWARD_CLIENT_IP")
                    ?.toBooleanStrictOrNull()
                    ?: false,
                rateLimitMode = rateLimitMode,
                rateLimitHmacSecret = hmacSecret,
                valkeyUrl = optionalEnvironment("VALKEY_URL"),
                emailConfirmRedirectUrl = optionalEnvironment("OPOSIBOTS_EMAIL_CONFIRM_REDIRECT_URL"),
                pkceMode = PkceMode.parse(System.getenv("AUTH_PKCE_MODE")),
                oauthNonceRequired = System.getenv("AUTH_OAUTH_NONCE_REQUIRED")?.trim()?.takeIf(String::isNotEmpty)?.let {
                    it.toBooleanStrictOrNull() ?: error("AUTH_OAUTH_NONCE_REQUIRED debe ser true o false.")
                } ?: false,
                avatarPhotoUploadsEnabled = System.getenv("AVATAR_PHOTO_UPLOADS_ENABLED")?.trim()?.takeIf(String::isNotEmpty)?.let {
                    it.toBooleanStrictOrNull() ?: error("AVATAR_PHOTO_UPLOADS_ENABLED debe ser true o false.")
                } ?: false,
            )
            configuration.requireDeployable()
            return configuration
        }

        /** Invariantes de arranque (fallo cerrado). Separadas de la lectura del entorno para poder probarlas. */
        internal fun OposiBotsAuthConfiguration.requireDeployable() {
            require(supabaseUrl.startsWith("https://") || development) {
                "SUPABASE_URL debe usar HTTPS fuera de desarrollo."
            }
            require(rateLimitMode == "valkey" || (rateLimitMode == "memory" && development)) {
                "El rate limiter en memoria solo está permitido en desarrollo."
            }
            // MASTER-SEC-001: la comparacion con el peer es solo por literal IP; un nombre de host nunca coincidiria.
            require(trustedProxyHosts.all { isIpLiteral(normalizePeerAddress(it)) }) {
                "TRUSTED_PROXY_HOSTS solo admite literales IP (no nombres de host)."
            }
            require(!trustProxyHeaders || trustedProxyHosts.isNotEmpty()) {
                "TRUSTED_PROXY_HOSTS es obligatorio cuando TRUST_PROXY_HEADERS=true."
            }
            // MASTER2-AUTH-002: fuera de desarrollo el backend corre SIEMPRE detras de Caddy (ops/caddy, DEPLOYMENT.md).
            // Sin confiar en su X-Forwarded-For, la "IP de cliente" es la del proxy: todos los usuarios comparten un
            // unico cupo por IP (auto-DoS) y la clave (email, IP) del login se degrada a (email, proxy).
            require(development || trustProxyHeaders) {
                "Fuera de desarrollo TRUST_PROXY_HEADERS=true es obligatorio (el backend corre detras de Caddy), " +
                    "con TRUSTED_PROXY_HOSTS = IP literal del proxy."
            }
            if (rateLimitMode == "valkey") require(!valkeyUrl.isNullOrBlank()) {
                "VALKEY_URL es obligatorio cuando AUTH_RATE_LIMIT_MODE=valkey."
            }
            // RB-04 / SEC-V1-04: fuera de desarrollo el codigo del enlace de correo SIEMPRE va ligado al dispositivo (FA39). Sin
            // esto, omitir `codeVerifier` saltaba el binding (`optional`) y un enlace interceptado bastaba para tomar la cuenta.
            // Mas estricto que `development`: solo APP_ENV local|test (igual que el proveedor de pagos sandbox) admite off/optional.
            require(AppEnvironment.resolve(appEnvironment) in PKCE_RELAXED_ENVIRONMENTS || pkceMode == PkceMode.REQUIRED) {
                "AUTH_PKCE_MODE=required es obligatorio salvo con APP_ENV=local o test (off/optional solo ahi)."
            }
            // Callback/deep link: `redirect_to` sale SOLO de estas variables (nunca del cliente). Fuera de desarrollo, solo el
            // esquema propio de la app (`oposibots://auth[/ruta]`) o https, sin userinfo, puerto en el esquema propio, query ni fragmento.
            if (!development) {
                listOf(
                    "OPOSIBOTS_PASSWORD_RECOVERY_REDIRECT_URL" to passwordRecoveryRedirectUrl,
                    "OPOSIBOTS_EMAIL_CONFIRM_REDIRECT_URL" to emailConfirmRedirectUrl,
                ).forEach { (name, value) ->
                    require(value == null || isAllowedAuthRedirect(value)) {
                        "$name debe ser oposibots://auth[/ruta] o una URL https sin userinfo, query ni fragmento."
                    }
                }
            }
        }

        /** RB-04 / SEC-V1-04: the only APP_ENV values where AUTH_PKCE_MODE may be off/optional. */
        private val PKCE_RELAXED_ENVIRONMENTS = setOf("local", "test")

        /** Allow-list of the `redirect_to` the backend may hand to GoTrue (startup check; GoTrue's own allow-list is the second gate). */
        internal fun isAllowedAuthRedirect(value: String): Boolean {
            val uri = runCatching { java.net.URI(value) }.getOrNull() ?: return false
            if (!uri.isAbsolute || uri.isOpaque || uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null) return false
            val path = uri.rawPath.orEmpty()
            if (path.contains("..") || path.contains("//") || path.contains('\\')) return false
            return when (uri.scheme?.lowercase()) {
                "oposibots" -> uri.host.equals("auth", ignoreCase = true) && uri.port == -1 && uri.rawAuthority.equals("auth", ignoreCase = true)
                "https" -> !uri.host.isNullOrBlank()
                else -> false
            }
        }

        private fun optionalEnvironment(name: String): String? =
            System.getenv(name)?.trim()?.takeIf(String::isNotBlank)

        private fun requiredEnvironment(name: String): String =
            optionalEnvironment(name) ?: error("$name es obligatorio.")
    }
}

internal class OposiBotsAuthRuntime(
    val configuration: OposiBotsAuthConfiguration,
    val gateway: OposiBotsAuthGateway,
    val rateLimiter: OposiBotsAuthRateLimiter,
    val json: Json,
    /** SLICE 1: perfil canonico, borrado de cuenta y adaptadores legacy. Obligatorio (MASTER-ARCH-005): sin costura nula. */
    val canonical: CanonicalProfileRuntime,
    /**
     * B1 (2026-10-13): retiene el correo de register/resend/recover si el email tiene una solicitud de acceso de
     * administrador no aprobada (AccessRequestMailGuard.kt). OBLIGATORIO y sin valor por defecto: un runtime no puede
     * quedarse sin guarda por omision. [fromConfiguration] cablea la real; las pruebas pasan su doble de forma explicita.
     */
    val accessRequestMailGuard: AccessRequestMailGuard,
    /** SEC-V1-10: deny-list de sesiones (logout). El proceso la cierra (Application.module); el runtime no. */
    val sessionRevocations: SessionRevocationStore? = null,
) : AutoCloseable {
    /**
     * MASTER-ARCH-008: cierre ordenado (cliente Valkey del limitador y `HttpClient` del gateway) al parar la
     * aplicacion. Cada recurso se cierra aunque el anterior falle.
     */
    override fun close() {
        // MASTER2-OBS-004: un cierre fallido se registra (redactado) en vez de tragarse en silencio.
        runCatching { rateLimiter.close() }.onFailure { logCloseFailure("rateLimiter", it) }
        runCatching { (gateway as? AutoCloseable)?.close() }.onFailure { logCloseFailure("gateway", it) }
        runCatching { (accessRequestMailGuard as? AutoCloseable)?.close() }.onFailure { logCloseFailure("accessRequestMailGuard", it) }
    }

    private fun logCloseFailure(resource: String, failure: Throwable) {
        org.slf4j.LoggerFactory.getLogger("OC-KTOR-AUTH")
            .warn("runtime close failed resource={}: {}", resource, failure.redactedMessage("close failed"))
    }

    companion object {
        fun fromEnvironment(
            json: Json,
            required: Boolean,
            jwtVerifier: SupabaseJwtVerifier? = null,
            sessionRevocations: SessionRevocationStore? = null,
        ): OposiBotsAuthRuntime? {
            val configuration = OposiBotsAuthConfiguration.fromEnvironment(required) ?: return null
            return fromConfiguration(configuration, json, jwtVerifier, sessionRevocations)
        }

        /**
         * Todo el cableado de [fromEnvironment] salvo la lectura del entorno, para poder probarlo: UNA sola guarda real
         * ([PostgrestAccessRequestMailGuard]) hace de guarda de correo del runtime y de puerta de sesion del gateway.
         * No abre ninguna conexion al construirse.
         */
        internal fun fromConfiguration(
            configuration: OposiBotsAuthConfiguration,
            json: Json,
            jwtVerifier: SupabaseJwtVerifier? = null,
            sessionRevocations: SessionRevocationStore? = null,
        ): OposiBotsAuthRuntime {
            val accessRequests = accessRequestMailGuard(configuration)
            val bindingTransport = SupabaseRequestTransport(configuration.supabaseUrl, SupabaseRequestAuthPolicy(configuration.secretKey))
            val codeBinding = PostgrestEmailCodeBinding(rpc = { function, body -> bindingTransport.send("POST", "/rest/v1/rpc/$function", body) })
            val gateway = SupabaseOposiBotsAuthGateway(
                configuration,
                json,
                accessRequestSessionGate = accessRequests,
                codeBinding = codeBinding,
                sessionRevocations = sessionRevocations,
            )
            return OposiBotsAuthRuntime(
                configuration = configuration,
                gateway = gateway,
                rateLimiter = OposiBotsAuthRateLimiterFactory.create(configuration),
                json = json,
                canonical = canonicalProfileRuntime(
                    configuration = configuration,
                    authProvider = gateway,
                    verifier = jwtVerifier ?: SupabaseJwtVerifier(
                        configuration.supabaseUrl,
                        json,
                        revocationCheck = sessionRevocations?.let { it::isRevoked },
                    ),
                    json = json,
                ),
                accessRequestMailGuard = accessRequests,
                sessionRevocations = sessionRevocations,
            )
        }

        /**
         * La guarda real: misma URL y misma clave de servicio que el resto del runtime de auth, y el seudonimo con clave
         * del correo para sus logs. Devuelve el tipo concreto porque es a la vez guarda de correo y puerta de sesion. Su
         * almacen es un [SupabaseAdminAccessRequestGateway] propio (lee la tabla, la API de administracion de GoTrue y
         * escribe la auditoria de las solicitudes que dejan de reservar el correo); no abre ninguna conexion al construirse
         * y se cierra con el runtime.
         */
        internal fun accessRequestMailGuard(
            configuration: OposiBotsAuthConfiguration,
            json: Json = Json { ignoreUnknownKeys = true },
        ): PostgrestAccessRequestMailGuard {
            val store = SupabaseAdminAccessRequestGateway(
                supabaseUrl = configuration.supabaseUrl,
                serviceRoleKey = configuration.secretKey,
                json = json,
                emailRef = configuration::authLogEmailRef,
            )
            return PostgrestAccessRequestMailGuard(store = store, emailRef = configuration::authLogEmailRef)
        }

        /**
         * El servicio canonico de perfil con la clave de servicio (`SupabaseRequestTransport`) y el mismo
         * `SupabaseJwtVerifier` que el resto del backend. Identidad = solo el `sub` del JWT.
         */
        internal fun canonicalProfileRuntime(
            configuration: OposiBotsAuthConfiguration,
            authProvider: AuthProviderClient,
            verifier: SupabaseJwtVerifier,
            json: Json,
        ): CanonicalProfileRuntime {
            val transport = SupabaseRequestTransport(configuration.supabaseUrl, SupabaseRequestAuthPolicy(configuration.secretKey))
            val upstream = TransportCanonicalUpstream(transport)
            // FA42: el mismo firmante (y su cache de URLs) para /me y para la subida del avatar
            val avatarSigner = AvatarUrlSigner(TransportAvatarStorage(transport))
            val profiles = SupabaseCanonicalProfileService(upstream, authProvider, json, avatarSigner)
            return CanonicalProfileRuntime(
                resolver = CanonicalIdentityResolver(
                    verifySubject = verifier::subFrom,
                    directory = PostgrestCanonicalProfileDirectory(transport),
                    verifyClaims = verifier::claimsFrom,
                ),
                profiles = profiles,
                deletion = AccountDeletionService(upstream, authProvider, json = json),
                legacy = LegacyProfileAdapter(
                    profiles,
                    ReferralService(TransportEconomyUpstream(transport)).let { svc -> ReferralAttach { user, code -> svc.attach(user, code) } },
                    PostgrestSpecialtyResolver(upstream, json),
                ),
                avatars = AvatarService.fromTransport(transport, avatarSigner, photoUploadsEnabled = configuration.avatarPhotoUploadsEnabled),
            )
        }
    }
}
