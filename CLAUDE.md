# OposiControl

@AGENTS.md

Las reglas están en `AGENTS.md` (importado arriba). Aquí solo va lo que hace falta para arrancar. Si algo se contradice, manda `AGENTS.md`.

## Qué es

Panel de administración (escritorio y móvil) y servidor de OposiBot: exámenes, preguntas, importación de PDF, usuarios, tienda y soporte. La app del usuario final está en otro repositorio, OposiBot.

## Stack

- Panel: Kotlin Multiplatform + Compose Multiplatform, con Koin y SQLDelight. Versiones en `gradle/libs.versions.toml`.
- Servidor: Ktor en `backend/ktor`. Pruebas de base de datos en `backend/dbtest`.
- Datos: Supabase (PostgreSQL). Migraciones en `supabase/migrations/`.
- Módulos: `:composeApp`, `:core:*`, `:domain`, `:data`, `:features:*`, `:backend:*`.

## En qué rama trabajar (visto el 2026-12-19)

- `develop` es la base de integración. La carpeta principal va por detrás de `origin/develop`: actualízala antes de empezar.
- `si/integracion-1-4` es la versión 1.4 del servidor (en GitHub desde el 2026-12-22, sin fusionar en `develop` ni desplegar). No la borres.
- `feature/mejoras-contenido` sale de ella: es la rama de las mejoras del importador y de las preguntas.
- Compruébalo antes de fiarte: `git status -sb` y `git worktree list`.

## Comandos (Windows, desde la raíz; en Mac usa `./gradlew`)

```powershell
.\gradlew.bat :backend:ktor:test --no-daemon --console=plain
.\gradlew.bat :composeApp:compileKotlinJvm --no-daemon --console=plain
.\gradlew.bat :composeApp:jvmTest --no-daemon --console=plain
.\gradlew.bat :composeApp:run
.\scripts\run-backend-dev.ps1
```

- Pruebas de una función: `.\gradlew.bat :features:exams:jvmTest` (cambia `exams`).
- `run-backend-dev.ps1` arranca el servidor con las variables de `.env`. Antes, comprueba a qué base de datos apunta, sin mostrar sus valores.
- Aviso (2026-12-19): `:composeApp:assembleDevDebug` falla en este PC porque `aapt2` no pasa la verificación de dependencias. No desactives la verificación: hay que revisar `gradle/verification-metadata.xml`.

## Antes de tocar nada

- **Está en producción, con gente usándolo.** Nada de migraciones, despliegues ni reinicios sin permiso expreso de Francisco.
- Orden de despliegue: primero la migración, después el servidor. Ver `docs/engineering/RELEASE_RUNBOOK.md` y `docs/engineering/DEPLOYMENT.md`.
- Los clientes solo hablan con el backend, nunca directamente con las tablas de Supabase.
- Cambiar un endpoint puede romper OposiBot: mira antes `docs/integration/` y `openapi/`.
- **El repositorio es público** (visto el 2026-12-19): nada de claves, datos de clientes ni direcciones internas en el código ni en la documentación.
- Nada de `git add`, commit ni push sin permiso.

## Con Francisco

Responder en español y explicar el porqué de los cambios importantes: está aprendiendo.
