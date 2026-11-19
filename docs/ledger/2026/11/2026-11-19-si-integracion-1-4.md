# 2026-11-19 SI integración 1.4 (ps/velocidad + ss/seguridad)

Rama local `si/integracion-1-4` (worktree `OposiControl-SI14`) desde `origin/develop` `e715fade`. Sin push, sin despliegue, MAIN y VPS sin tocar,
`.env` sin leer. El worktree se llama `OposiControl-SI14` porque `OposiControl-SI` ya existe (rama `integ/v1-3-server`) y no se toca.

## Commits incluidos

- `39054d1e` merge `ps/velocidad` (`93c6027d`): B1 analítica/rankings/legacy fuera de Netty, B2 `/metrics` barato (8 tramos fijos, sonda cacheada),
  B3 `/admin/sesion` en una lectura con embed, B4 `HttpClient` compartido + keepalive JVM, B5 URLs firmadas memorizadas y cachés locales,
  B7 `DailyChallengeJob` solo en control, B8 menos bytes (ETag catálogo/noticias FA59, `select` acotado, objetos inmutables). Acta `2026-11-19-ps-velocidad.md`.
- `5861f606` merge `ss/seguridad` (`259e579e`, 10 commits): C1 deny-list de sesiones en Valkey (SEC-V1-10), C2 subidas admin 50MiB + magic bytes
  (Caddy 54MiB en `@control`), C3 alertas + auditoría obligatoria en dinero, C4 plano admin (caché de rol 30 s, `ADMIN_IP_ALLOWLIST` opcional,
  JSON estricto, `ADMIN_TRUSTED_PROXY_HOSTS`), C5 cabeceras Caddy, C7 limpieza. Acta `2026-11-19-ss-seguridad.md`.

## Conflictos

- Único conflicto textual: `ops/deploy/backend.control.env.example`. PS añade el bloque `CHALLENGE_JOB_SECONDS=` (B7, el job pasa a control) y SS el
  bloque `ADMIN_IP_ALLOWLIST=` / `ADMIN_TRUSTED_PROXY_HOSTS=` (C4) en el mismo hueco. Resuelto conservando los dos bloques, PS primero.
- Auto-fusionados y revisados a mano (`Application.kt`, `AdminV1Routes.kt`, `AppV1Routes.kt`, `alert_rules.yml`):
  - JSON estricto de admin (SS) frente a rutas admin de PS: PS solo cambia `GET /api/v1/admin/sesion` (sin cuerpo) y la subida de portada
    (`cacheControl` inmutable en `storagePut`); el interceptor de SS no les afecta.
  - `HttpClient` compartido (PS, cliente Ktor hacia Supabase) frente a JWKS/verificador (SS): el verificador usa `java.net.http.HttpClient` propio;
    no comparten objeto ni configuración.
  - Alertas: PS solo añade un comentario (tramos fijos de latencia); las 7 alertas nuevas de SS usan `_count` y contadores propios
    (`audit_write_failures_total`, `jwks_refresh_failures_total`, `session_revocation_failures_total`), no `_bucket`: compatibles con los 8 tramos.

## Pruebas (árbol del merge `5861f606`)

- Gradle con mutex (`LOCALAPPDATA` propio `OposiBotEnv-SI`): `:backend:ktor:test` + línea JVM de Control del CI (`:composeApp:compileKotlinJvm`,
  `:composeApp:jvmTest`, `:data`, `:domain`, `:core:*`, `:features:*:jvmTest`, `-Pci.quarantine=true`): **BUILD SUCCESSFUL** (11m 20s).
  `:backend:ktor:test`: **2621 pruebas, 0 fallos, 0 errores, 1 omitida** (PS 2599, SS 2606 por separado).
- `scripts/db-pg17-gate.sh`: **db-pg17-gate OK**. `scripts/db-pg17-gate.test.sh`: **OK (22 escenarios)**.
- `scripts/verify-ops-config.sh`: OK. `scripts/verify-ops-config.test.sh`: **OK (106 mutaciones)**.
- `promtool check rules` (`prom/prometheus:v3.14.0`): **SUCCESS, 27 rules**.
- `caddy validate` (`caddy:2.6.2`, versión exacta del host) sobre `ops/caddy/Caddyfile.hostcaddy`: **Valid configuration**.
- `:backend:dbtest:test` no se ejecutó en este paso (no se toca SQL en los merges; SS tampoco lo corrió).

## Lista de despliegue unificada (la ejecuta el propietario)

1. **Imagen Ktor nueva** (construida solo con el script) para los TRES Ktor. `ktor-control` con la imagen nueva ANTES o a la vez que los bot
   (B7: con bots nuevos y control viejo nadie ejecuta el reto diario ni los jobs de ranking/foro/dificultad/referidos).
2. **`compose.production.yaml` nuevo**: `CHALLENGE_JOB_ENABLED` (`false` en bots, `true` en control), `CHALLENGE_JOB_UPSTREAM_TIMEOUT_MS`
   (control, defecto 40000, mínimo 35 s), `-Djdk.httpclient.keepalive.timeout=300` en los `JAVA_TOOL_OPTIONS` por defecto. Si `compose.env` del
   servidor define `BOT_JAVA_TOOL_OPTIONS` / `CONTROL_JAVA_TOOL_OPTIONS`, añadir el flag allí a mano.
3. **Caddy del host**: copiar `ops/caddy/Caddyfile.hostcaddy`, `caddy validate` en el host (2.6.2) y `reload` (cabeceras C5, 54MiB en `@control`).
4. **Prometheus**: `ops/monitoring/prometheus/alert_rules.yml` nuevo (27 reglas) y recarga.
5. **Entorno** (sin valores en el repo):
   - si `backend.bot.env` tiene `CHALLENGE_JOB_SECONDS`, moverlo a `backend.control.env` (vacío = 900);
   - opcional `JWT_MAX_LIFETIME_SECONDS` (común; vacío = 3600; solo si se cambió el *JWT expiry* de Supabase);
   - opcional `ADMIN_IP_ALLOWLIST` + `ADMIN_TRUSTED_PROXY_HOSTS` en `backend.control.env`, si se decide activar la lista;
   - comprobar que `VALKEY_URL` (bot) y `ADMIN_RATE_LIMIT_VALKEY_URL` (control) apuntan al MISMO Valkey (las bajas/revocaciones hechas en
     control las tienen que ver los bot).
6. **Base de datos**: sin migraciones obligatorias para esta integración.
7. `CONTRACT_FREEZE.md` (repo OposiBot): registrar FA59 (PENDING_OWNER), como dice el acta de PS.

## Higiene del gate y del baseline (commit aparte, auditada por Control)

En MAIN las 14 tablas heredadas (`beneficios_plan`, `capacidades_especialidad`, `suscripciones`, `comunidades_autonomas`, `especialidades`,
`etiquetas`, `etiquetas_pregunta`, `examenes`, `lotes_importacion_preguntas`, `opciones_pregunta`, `preguntas`, `preguntas_examen`,
`recursos_pregunta`, `soluciones_pregunta`) ya solo tienen SELECT para anon/authenticated (20261023100000 y 20261023100600, aplicadas a mano;
no son pendientes por DEBT-156b). `supabase/baseline/main_shape_subset.sql` (captura 2026-10-14) es anterior y aún concede
DELETE/INSERT/UPDATE a authenticated (~2864-2927); los `extra*` crean las tres de planes con los privilegios por defecto (ALL).

- Nueva pendiente `20261119100000_v1_client_write_revoke_baseline` (idempotente, una transacción): solo
  `REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON <14 tablas> FROM anon, authenticated`. En MAIN es un NO-OP. VERIFY: ningún privilegio de escritura
  (también por columnas) de anon/authenticated en las 14.
- Registrada como las demás: `supabase/V1_MIGRATIONS.txt`, `supabase/baseline/PENDING_MIGRATIONS.txt`, `docs/engineering/DEPLOYMENT.md` y
  manifiesto `ops/deploy/v1/main-migrations-2026-11-si14.manifest` (blob `git hash-object` 12, predecesora `20261115100200`, clase `apply`).
- `scripts/db-assert-no-client-writes.sql`: fuera la tabla `known_debt`; **0 excepciones**.
- `supabase/baseline/assertions.sql`: caso nuevo: `SET ROLE authenticated; INSERT INTO examenes` → **42501 `permission denied for table examenes`**
  (por privilegio, no por RLS); la misma escritura como `service_role` → OK.
- `scripts/db-pg17-gate.test.sh`: escenario (k): la pendiente deja de revocar `examenes` → falla su VERIFY con contador 3.
- **ROLLBACK: no recomendado**, porque reabriría el agujero (escritura directa de clientes con la clave pública). El bloque ROLLBACK existe solo
  para que el gate compruebe la vuelta a F0 en su contenedor desechable; NUNCA ejecutarlo en MAIN.
- Despliegue: opcional y sin orden respecto a la imagen (NO-OP en MAIN). Si se registra en MAIN, con el script de siempre y el manifiesto `si14`.

Pruebas de este commit (árbol final):
- `scripts/db-pg17-gate.sh`: **db-pg17-gate OK** (60 pendientes, VERIFY = 0, `assertions.sql` con el caso 42501/service_role,
  `db-assert-no-client-writes.sql` sin excepciones, rollback inverso == bootstrap).
- `scripts/db-pg17-gate.test.sh`: **OK (23 escenarios)**, con el nuevo (k).
- `:backend:dbtest:test` (mutex Gradle): **BUILD SUCCESSFUL, 450 pruebas, 0 fallos**.
- `scripts/verify-migrations-manifest.sh`: OK (V1 = 56). `verify-migrations-manifest.test.sh`: **OK (47 escenarios)**. `scripts/verify-ops-config.sh`: OK.
