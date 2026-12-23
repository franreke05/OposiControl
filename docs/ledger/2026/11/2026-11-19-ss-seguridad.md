# SS — Seguridad del servidor (plan 2026-11-19, sección C: 1, 2, 3, 4, 5 y 7) (2026-11-19)

Rama local `ss/seguridad` desde `origin/develop` (`e715fade`, con HF1 y F31). Sin push. MAIN, VPS y Caddy del host sin tocar.
Decisión del propietario: **sin MFA por ahora** (C4 se hace sin segundo factor).

## C1 — SEC-V1-10: sesión cerrada de verdad (deny-list en Valkey)

- `SessionRevocation.kt` (nuevo): `SessionRevocationStore` (Valkey real / memoria en desarrollo). Dos claves:
  - `oposibots:revoked:session:<session_id>`: la sesión del claim `session_id`, con TTL = vida restante del token + 60 s.
  - `oposibots:revoked:user:<sub>` = epoch de corte: cualquier token del usuario con `iat` anterior se rechaza. TTL =
    `JWT_MAX_LIFETIME_SECONDS` (3600 por defecto, el *JWT expiry* de Supabase) + 60 s.
- `SupabaseJwtVerifier` (AppV1Routes.kt): tras verificar firma, emisor, `aud` y `exp`, consulta la lista (un `MGET`); revocado =
  `JwtRejectedException` → **401**. Un token falso no llega a consultar Valkey.
- Dónde se revoca:
  - **Logout** (`POST /v1/auth/logout`): ANTES de llamar a GoTrue, sesión + corte de usuario (el logout es `scope=global`).
  - **Cambio de contraseña** (`/v1/auth/reset-password`, tras el éxito): corte de usuario. Mejor esfuerzo: la contraseña ya cambió
    y el token de recuperación ya se gastó, así que un fallo de Valkey solo deja un WARN y la métrica.
  - **Baja de cuenta** (`POST /api/v1/admin/usuarios/{id}/estado-cuenta` con `bloqueada`): corte de usuario, también si ya estaba
    bloqueada (un reintento completa la revocación).
- **Política ante fallo (decisión documentada): falla CERRADO**, como el limitador de auth (que ya hace 503 contra el mismo Valkey
  en toda ruta canónica). Si no se puede consultar, la petición recibe **503 UPSTREAM_UNAVAILABLE** con `Retry-After` (nunca 401,
  que cerraría la sesión del cliente). Si falla la escritura en logout o en la baja, también 503 (reintentable). En el cambio de
  contraseña, mejor esfuerzo.
- Mismo Valkey en los dos perfiles: bot usa `VALKEY_URL` y control `ADMIN_RATE_LIMIT_VALKEY_URL`. En producción los dos apuntan al
  servicio `valkey`, así que una baja hecha en control la ven las réplicas bot.
- Riesgos que quedan:
  - Valkey corre sin persistencia (`--save ""`): si se reinicia, olvida las revocaciones vivas. Como mucho dura la vida de un
    token, que es la situación de antes de este cambio.
  - Con `maxmemory-policy volatile-ttl`, Valkey desaloja antes las claves de TTL más corto, que son los contadores de 60 s.
- Métrica `session_revocation_failures_total{op=check|write}` con su alerta.
- Pruebas: `SessionRevocationTest` (9 casos):
  - sesión revocada → 401, y otra sesión del mismo usuario sigue valiendo;
  - corte por `iat`;
  - lista caída → IOException (503);
  - un token falso no consulta la lista;
  - TTL;
  - selección del almacén por perfil;
  - logout revoca antes de GoTrue, y con Valkey caído da 503 sin llamar a GoTrue;
  - una baja revoca los tokens del usuario.

## C2 — Subidas de admin

- Recursos de pregunta:
  - Tope de **50 MiB**, el del bucket (antes 300 MB, que en la práctica eran 50 MiB porque el `formFieldLimit` de Ktor cortaba con un **500**).
  - El archivo llega a un **fichero temporal** en trozos de 64 KB y se borra siempre.
  - Solo se carga en memoria (para comprimirlo y subirlo) después de comprobar tamaño y tipo.
  - Tope del multipart entero en Ktor: 54 MiB, igual que Caddy. Si se pasa, es 413 y no 500.
- **Tipo real por bytes (números mágicos)**, en `UploadGuards.kt`:
  - **Portadas**: PNG, JPEG o WebP.
  - **Recursos**: PNG, JPEG, WebP, GIF, MP3, M4A, WAV o MP4. Solo se mira si el tipo declarado está admitido para ese recurso; un
    tipo no admitido sigue dando su 422.
  - **Importación PDF**: `%PDF-` en el primer KB.
  - Si los bytes no casan, la respuesta es **415 UPLOAD_CONTENT_MISMATCH**, sin llegar a compresión, PDFBox ni Storage.
- PDFBox (RafagaParser.kt):
  - `MemoryUsageSetting.setupMainMemoryOnly(64 MiB)`.
  - Plazo cooperativo de **30 s**, comprobado al cargar y entre páginas. Si se pasa, 422.
  - Se mantienen los topes de 400 páginas y de 4 M de caracteres.
- Caddy (`Caddyfile.production` → `Caddyfile.hostcaddy` regenerado):
  - `handle @control { request_body { max_size 54MiB } }`.
  - **Ojo: en Caddy `MB` = 10^6.** `52MB` habría cortado por debajo de los 50 MiB de Ktor; por eso va en MiB.
  - Tope JSON de 2 MB (`@bounded`, `body-limit.caddy`): sin cambios, solo documentado.
- Pruebas:
  - 51 MB → 413 sin tocar Storage.
  - Bytes falsos (PNG/MP3/MP4) → 415.
  - Portada SVG con tipo `image/png` → 415.
  - PDF no PDF → 415.
  - PDF con cabecera pero dañado → 422.
  - `UploadGuardsTest`: firmas, copia limitada que borra el temporal, plazo del PDF.
  - Los fixtures de pruebas que mandaban `byteArrayOf(1,2,3)` como imagen pasan a usar cabeceras válidas.

## C3 — Alertas de seguridad y auditoría obligatoria (SEC-V1-15)

- `ops/monitoring/prometheus/alert_rules.yml`, grupo `security`. Los umbrales son iniciales y se revisarán con tráfico real:

  | Alerta | Condición | Severidad |
  |---|---|---|
  | `AuthFailureSpike` | más de 0,5/s de 401/403/429 en `/v1/auth/*` durante 10 min | — |
  | `RateLimitedSpike` | más de 1/s de 429 por perfil durante 10 min | — |
  | `AdminMutationVolumeHigh` | más de 300 mutaciones `/api/v1/admin/*` en 15 min | — |
  | `AdminAuditWriteLost` | `audit_write_failures_total{required="false"}` mayor que 0 | critical |
  | `AdminAuditWriteRejectingMutations` | `audit_write_failures_total{required="true"}` mayor que 0 | — |
  | `JwksRefreshFailing` | más de 3 fallos en 10 min | — |
  | `SessionRevocationFailures` | — | — |

- Métrica nueva `jwks_refresh_failures_total`: se cuenta en cada descarga fallida del JWKS (AppV1Routes.kt).
- `promtool check rules` (docker `prom/prometheus:v3.14.0`, la imagen de compose): **SUCCESS, 27 rules**.
  `verify-ops-config.sh` comprueba que alertas y paneles solo usan métricas que existen: ok.
- **Auditoría obligatoria** en rutas de dinero y de roles. Rutas que **pasan** a obligatoria:
  - Guardados, obligatorios tras el upsert (idempotente: un reintento la repite):
    - `producto_comercial_guardado` (POST /comercial/productos);
    - `tarifa_producto_guardada` (POST …/tarifas);
    - `plan_suscripcion_guardado` (POST /planes);
    - `beneficio_plan_guardado`;
    - `pack_opositickets_guardado`;
    - `servicio_market_guardado`;
    - `promocion_guardada`.
  - Borrados, con la auditoría movida **antes** del borrado y obligatoria (sin rastro no se borra):
    - `tarifa_producto_eliminada`;
    - `producto_comercial_eliminado`;
    - `beneficio_plan_eliminado`;
    - `plan_eliminado`.
- Ya eran obligatorias, sin cambios:
  - `tickets_grant` (concesión de OposiTickets);
  - `putPlan` / `putTarifa` / `putProducto` (PUT canónicos);
  - roles (`syncRoles`, con intención antes y RPC auditada);
  - baja/reactivación de cuenta;
  - moderación;
  - soporte;
  - todo `AdminControlV1.audit` (comercio, pedidos, configuración);
  - usuarios legacy (OposiBotsUserAdminRoutes).
- Las altas de administrador desde solicitudes de acceso dan el rol por `syncRoles`, que ya es obligatoria. Sus filas de
  «resolución» siguen como antes porque son estado de la solicitud, no rol ni dinero.

## C4 — Admin más blindado sin MFA

- Caché de decisión de rol admin, moderador y cuenta activa: **90 s → 30 s**.
- Lista de IPs **opcional** `ADMIN_IP_ALLOWLIST` (`AdminIpAllowlist.kt`), en `backend.control.env`:
  - Formato: IPs o CIDR v4/v6 separados por comas. Vacía = desactivada.
  - Una entrada inválida hace **fallar el arranque**.
  - Cubre todo lo que va tras `gateway-auth` y responde **403 ADMIN_IP_NOT_ALLOWED** antes de verificar el JWT.
  - El `X-Forwarded-For` solo se cree si el par TCP está en `ADMIN_TRUSTED_PROXY_HOSTS` (mismo formato que `TRUSTED_PROXY_HOSTS` de bot; nombre propio porque cada variable vive en un solo env), y se toma el último valor.
  - **Límite de Caddy 2.6** (el del host): no tiene `trusted_proxies` ni `{client_ip}` (llegan en 2.7). `{remote_host}` es la IP
    real solo mientras no haya un CDN delante de Caddy. Si algún día se pone Cloudflare, hay que subir a 2.7+ antes de activar la lista.
  - Activarla es decisión del propietario.
- **JSON estricto en las escrituras admin.** `AdminStrictJson.kt` usa un conversor JSON único que codifica igual que siempre y
  decodifica con `ignoreUnknownKeys=false` solo dentro de `gateway-auth`, mediante una marca de corrutina.
  - Por qué no un ContentNegotiation por ruta: Ktor 3.2 da `DuplicatePluginException` si el plugin está en la aplicación y en una ruta.
  - Un campo desconocido es **400 VALIDATION `{campo, UNKNOWN_FIELD}`**. kotlinx corta en el primero, así que se nombra uno.
    Un nombre de campo raro sale como `(desconocido)`.
  - `receiveAdminBody` con `Idempotency-Key` también pasa a ser estricto.
- **Auditoría de la app Control** (lectura de las ~70 llamadas `setBody`): ningún cuerpo JSON del plano admin lleva campos que su
  DTO de servidor no declare. Las rutas que reciben `JsonObject` (PATCH examen/pregunta) no se ven afectadas. Las canónicas
  (`receiveCanonicalCommand`, `NewsCommands`, catálogo PUT) ya eran estrictas.
  - Las pruebas jvm de Control no detectarían un desajuste: el E2E necesita el stack aislado. Por eso se hizo esta auditoría estática.
- Pruebas: `AdminHardeningTest`:
  - campo desconocido → 400 que lo nombra;
  - fuera del plano admin sigue laxo;
  - la respuesta no cambia;
  - parseo de IPs y CIDR, IPv4 mapeada, arranque fallido con basura;
  - XFF solo del proxy;
  - 403 con la lista activa.

  Además, `AppV1GatewayAuthorizationTest` ajustado a 30 s.

## C5 — Cabeceras de Caddy

- `Caddyfile.production` (y `Caddyfile.hostcaddy` regenerado con `node scripts/gen-hostcaddy.mjs`):
  - nuevas: `X-Frame-Options DENY`, `Referrer-Policy no-referrer`, `Content-Security-Policy "default-src 'none'; frame-ancestors 'none'"`
    y `Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()"`;
  - se mantienen HSTS y `nosniff`.
- La API no sirve HTML: se buscó `text/html` en el backend, sin resultados.
- Validación:
  - `Caddyfile.hostcaddy`: `docker run caddy:2.6.2 caddy validate` → **Valid configuration**. Es la versión EXACTA del host (2.6.2,
    según CURRENT_STATE y DEPLOYMENT_PLAN). `caddy adapt` confirma `max_size` 2000000 / 56623104 / 3000000.
  - `Caddyfile.production`: `caddy:2.11.7 caddy adapt` (la imagen de compose) → adapta sin errores. No se puede hacer `validate`
    completo porque los certificados de origen no están en el repo.

## C7 — Limpieza

- Retirado de `Application.kt` el camino antiguo de subida con **URL pública**: `uploadRecurso`, `storageUpload`,
  `storagePublicUrl` y `validateResourceMime`.
  - Prueba de que no se usa: `grep` sin llamadores en `src/main` ni en `src/test`. Su ruta `/content/preguntas/{id}/recursos/{rid}/upload`
    ya respondía 410 (`retiredLegacyWriter`).
- `.gitignore`: `ops/deploy/*.env` y `ops/deploy/**/*.env`. Los `*.env.example` siguen versionados (`git check-ignore` lo confirma).
- `scripts/db-assert-no-client-writes.sql` (nuevo), cableado en `db-pg17-gate.sh` tras `assertions.sql`:
  - Comprueba que ninguna tabla de `public` tiene INSERT/UPDATE/DELETE/TRUNCATE para `anon` ni `authenticated`, también por columnas.
  - Sirve además como VERIFY de solo lectura contra MAIN.
  - **HALLAZGO**: la primera ejecución falló. Hay 14 tablas heredadas con grants de escritura de cliente:
    - 3 con grants completos **también para anon**: `beneficios_plan`, `capacidades_especialidad` y `suscripciones`;
    - 11 de contenido para `authenticated` (con RLS `es_admin()` de la época en que el panel escribía directo): `comunidades_autonomas`,
      `especialidades`, `etiquetas`, `etiquetas_pregunta`, `examenes`, `lotes_importacion_preguntas`, `opciones_pregunta`, `preguntas`,
      `preguntas_examen`, `recursos_pregunta` y `soluciones_pregunta`.
  - Se toleran **exactamente** esas ternas (lista `known_debt`), así que el control falla ante cualquier grant nuevo. Revocarlas
    necesita una migración REVOKE en MAIN: decisión del propietario.
  - Escenario (j) nuevo en `db-pg17-gate.test.sh`.

## Pruebas

- `:backend:ktor:test` completo: **BUILD SUCCESSFUL**, 2606 pruebas, 0 fallos. Nuevas: SessionRevocationTest 9,
  UploadGuardsTest 4 y AdminHardeningTest 5, además de los casos nuevos en las pruebas de portada, recursos y PDF.
- Pruebas jvm de Control (la línea de CI sin backend ni dbtest: `:composeApp:compileKotlinJvm`, `:data`, `:domain`, `:core:*` y
  `:features:*:jvmTest`): **BUILD SUCCESSFUL**.
- `scripts/db-pg17-gate.sh`: **db-pg17-gate OK**. 59 pendientes; incluye `db-assert-no-client-writes.sql` con la deuda tolerada.
- `scripts/db-pg17-gate.test.sh`: **OK (22 escenarios)**, con el nuevo (j).
- `scripts/verify-ops-config.sh`: OK; `verify-ops-config.test.sh`: OK (106 mutaciones). La primera vez falló porque `TRUSTED_PROXY_HOSTS` estaba en dos `env.example`; se renombró
  a `ADMIN_TRUSTED_PROXY_HOSTS` para control.
- `promtool check rules`: SUCCESS (27). `caddy validate` 2.6.2 (hostcaddy): Valid configuration.

## Lo que despliega el propietario

1. **Imagen Ktor nueva** (bot y control): C1, C2, C3 (auditoría y métrica), C4 y C7. Se construye solo con el script.
2. **Caddy del host**: copiar `ops/caddy/Caddyfile.hostcaddy`, `caddy validate` en el host (2.6.2) y `reload`. Lleva las cabeceras de C5
   y los 54MiB de `@control`.
3. **Prometheus**: `alert_rules.yml` nuevo y recarga.
4. **Entorno** (sin valores en el repo):
   - opcionales: `JWT_MAX_LIFETIME_SECONDS` (común; vacío = 3600, solo si se cambió el *JWT expiry* de Supabase), y
     `ADMIN_IP_ALLOWLIST` + `ADMIN_TRUSTED_PROXY_HOSTS` en `backend.control.env`, si se decide activar la lista.
   - comprobar que `ADMIN_RATE_LIMIT_VALKEY_URL` de control y `VALKEY_URL` de bot apuntan al MISMO Valkey.
5. Base de datos: nada obligatorio. Opcional: la migración REVOKE de la deuda de grants, con decisión previa.
