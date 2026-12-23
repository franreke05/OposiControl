# PS — Velocidad del servidor (plan B1-B5, B7, B8) (2026-11-19)

Rama local `ps/velocidad` desde `origin/develop` (`e715fade`, incluye HF1 `476931a1` y F31). Sin push, sin despliegue, MAIN sin tocar.
Sin migraciones (B6 índices y B9 telemetría quedan para el lote siguiente).

## Cambios

| Item | Qué | Ficheros |
|---|---|---|
| B1 | Analítica de Control fuera del hilo de Netty: las 6 secciones de `/api/v1/admin/analytics`, rankings y las lecturas legacy de `/admin/*` (+ `/dashboard/metrics`) van en `withUpstreamIo`. Los 8 conteos de `producto` en paralelo (`withUpstreamIoParallel`), siguen `count=exact` (el panel los enseña como cifras; `count=estimated` puede desviarse mucho en tablas pequeñas). Las otras secciones siguen en serie (dentro del pool IO). | `AdminAnalytics.kt`, `AdminRankings.kt`, `AdminGateway.kt` |
| B2 | `/metrics`: `scrape()` en el pool IO; `upstream_supabase_up` publica la última respuesta guardada de la sonda (`ReadinessGrace.cachedAnswer`) y, si caducó (30 s), pide UNA sonda en un hilo daemon propio: raspar ya no sondea Supabase. Histograma HTTP con 8 tramos fijos (0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 s) en vez de `percentilesHistogram`; los umbrales p95 > 1 s y p99 > 5 s de `alert_rules.yml` caen en un borde. | `PrometheusMetrics.kt`, `Observability.kt`, `alert_rules.yml` (comentario) |
| B3 | `/api/v1/admin/sesion`: roles en UNA lectura con embed `roles_usuario → roles_app!inner(codigo)` (antes: catálogo `roles_app` entero + `roles_usuario`), en paralelo con el nombre. 2 viajes en paralelo en vez de 3 en serie. | `AdminV1Routes.kt` |
| B4 | Los 5 `newUpstreamHttpClient()` por defecto pasan a `sharedUpstreamHttpClient`. `-Djdk.httpclient.keepalive.timeout=300` en los `JAVA_TOOL_OPTIONS` por defecto de compose (solo entorno). | `AdminAnalytics.kt`, `AdminGateway.kt`, `AdminRankings.kt`, `Application.kt`, `TagSearchGateway.kt`, `compose.production.yaml` |
| B5 | `SignedUrlMemo` / `LocalTtlCache` (`LocalCaches.kt`): portadas firmadas 1 h reutilizadas hasta que les quedan 10 min (~50 min); recursos de intento (TTL 300 s) reutilizados mientras les quede la mitad, con `expiresAt` real; capacidades por especialidad y facetas 60 s por réplica, acotadas a 512 entradas. `communityNames()` ya estaba en caché 5 min (sin cambio). | `LocalCaches.kt`, `CatalogService.kt`, `AttemptService.kt`, `QuestionResources.kt` |
| B7 | `DailyChallengeJob` corre por defecto SOLO en `control` (y `combined`); `CHALLENGE_JOB_ENABLED` lo fuerza (compose: bots `false`, control `true`). Transporte propio con `CHALLENGE_JOB_UPSTREAM_TIMEOUT_MS` (defecto 40 s, mínimo 35 s). Sustituye a CAND-03 (`ServerProfile.runsBotJobs` eliminado). `CHALLENGE_JOB_SECONDS` pasa de `backend.bot.env.example` a `backend.control.env.example`. | `DailyChallengeJob.kt`, `Application.kt`, `ServerProfile.kt`, `SupabaseRequestTransport.kt`, compose y env examples |
| B8 | Columnas explícitas: `SupabaseV1Gateway` (especialidades y exámenes públicos), lista de exámenes y perfil de `AppV1Routes` (comprobadas contra la forma de MAIN). ETag fuerte de contenido + 304 en D2-01 (`/api/v1/app/examenes`) y D4-18 (`/api/v1/app/noticias`, ahora `private, max-age=60`; D4-27 sigue `no-store`). `cache-control: max-age=31536000, immutable` al subir avatares (ruta sha256), portadas de examen (uuid nuevo, sin upsert) e imágenes de noticias (carpeta uuid nueva). OpenAPI FA59 + manifiesto. | `SupabaseV1Gateway.kt`, `AppV1Routes.kt`, `ContentEtag.kt`, `CatalogRoutes.kt`, `NewsFeed.kt`, `SupabaseRequestTransport.kt`, `Avatars.kt`, `AdminV1Routes.kt`, `NewsGateway.kt`, `openapi/catalog/catalog.yaml`, `openapi/news/news-app.yaml`, `freeze-manifest.sha256` |

## No hecho a propósito

- `TagSearchGateway` sigue con `select=*`: lee tablas legacy en singular (`examen`, `pregunta`, `app_role`, ...) que no están en la forma de MAIN; no se puede comprobar que las columnas de sus DTO existan, y una columna inexistente convierte la lectura en 400.
- `AppV1Routes`: el resto de `select=*` (detalle de examen, preguntas, intentos, compras...) se deja: o leen muchas columnas por `JsonObject` o el KDoc pide `select=*` a propósito (`preguntas_examen`).
- `immutable` NO en la subida legacy de `Application.kt` (`questions/{id}/{recurso}-{fichero}` con upsert), ni en recursos de pregunta (`preguntas/{p}/{recurso}.ext` con upsert) ni en imágenes del foro (ruta decidida por la base): sus rutas pueden reescribirse con otro contenido.
- Secciones de analítica distintas de `producto`: siguen en serie (dentro del pool IO).

## Pruebas

- `:backend:ktor:test` completo sobre el árbol commiteado: **2599 tests, 0 fallos, 1 omitido** (BUILD SUCCESSFUL).
- Nuevos: `AdminAnalyticsGatewayTest.productoLaunchesItsEightCountsConcurrently` (barrera de 8), `AdminSystemStatusSessionTest.theSessionReadsRolesInOneEmbeddedCallPlusTheName` (2 llamadas, ninguna a `roles_app`), `PrometheusMetricsTest` (8 tramos + gauge sin sonda), `ReadinessGraceTest.theCachedAnswerNeverProbesInline...`, `LocalCachesTest` (acierto/fallo, TTL en la clave, acotada), `AttemptRoutesTest` (URL de recurso reutilizada sin volver a firmar), `ServerProfileRuntimeTest` (job solo en control, flag, timeout >= 35 s), `ContentEtagTest` (304, W/ y listas, immutable en la subida).
- Ajustados por el cambio de comportamiento: `AppNewsRoutesTest` (D4-18 `private, max-age=60` + ETag), `SupabaseV1GatewayExamAccessTest` (la columna `total_preguntas` contenía "preguntas": ahora se mira la tabla `/rest/v1/preguntas`), `AttemptRoutesTest` (caché de capacidades a 0 porque el test cambia capacidades a mitad; Storage caído probado con un recurso sin URL memorizada).
- `scripts/verify-ops-config.sh`: todo `ok`, salida 0. `scripts/verify-ops-config.test.sh`: OK (106 mutaciones).
- Control `:features:*:jvmTest` / `:data:jvmTest`: no aplica (no se tocó el cliente Control).

Commits: `3043cb83` B1, `df0d41a3` B2, `61492380` B3, `e7878447` B4, `b1027765` B5, `8cdffc11` B7, `0ae1fb9d` B8.

## Despliegue (propietario)

- Imagen Ktor nueva para los TRES Ktor. Importante (B7): desplegar `ktor-control` con esta imagen a la vez o ANTES que los bot; si los bot llevan la imagen nueva y control la antigua, ningún contenedor ejecuta el reto diario ni los jobs de ranking/foro/dificultad/referidos.
- `compose.production.yaml` nuevo (keepalive en `JAVA_TOOL_OPTIONS`, `CHALLENGE_JOB_ENABLED`, `CHALLENGE_JOB_UPSTREAM_TIMEOUT_MS`). Si `compose.env` del servidor define `BOT_JAVA_TOOL_OPTIONS` o `CONTROL_JAVA_TOOL_OPTIONS`, añadir allí `-Djdk.httpclient.keepalive.timeout=300` a mano.
- Si `backend.bot.env` del servidor tiene `CHALLENGE_JOB_SECONDS`, copiarlo a `backend.control.env` (vacío = 900).
- Prometheus: recargar las reglas no hace falta (solo cambia un comentario); los paneles basados en `_bucket` pierden resolución fina por debajo de 50 ms.
- CONTRACT_FREEZE.md (repo OposiBot): registrar FA59 (PENDING_OWNER).
