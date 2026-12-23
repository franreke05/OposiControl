# Publicar la versión 1.4 (guía corta para el propietario)

Reserva una hora sin prisa. Todo se lanza en **Git Bash**, desde `OposiControl-IMP`, con la llave SSH cargada. Si un paso da ERROR, para ahí: no sigas con el siguiente.

```bash
export V1_SHA=$(git rev-parse --short=12 HEAD)
export MAIN_DB_URL='...'        # la de siempre (session pooler); solo en esta ventana
L=ops/deploy/v1/lanzar-v1.sh
```

| Paso | Orden | Qué hace | ¿Escribe en producción? |
|---|---|---|---|
| 1 | `bash $L comprobar` | Espacio y variables del servidor. Apunta la imagen actual de los Ktor | No |
| 2 | `bash $L imagen` | Construye y sube la imagen, sin arrancarla | No |
| 3 | `bash $L backup` | Copia de seguridad | No |
| 4 | `bash $L restaurar-prueba` | Comprueba que la copia se puede restaurar | No |
| 5 | `bash ops/deploy/v1/migrar-1-4.sh ensayo` | Las 12 migraciones sobre esa copia, en tu ordenador | No |
| 6 | `bash $L caddy` | Límites de subida y cabeceras de seguridad del servidor web. Enseña los cambios y pide `CADDY` y tu contraseña del servidor | **Sí** |
| 7 | `bash $L alertas` | Avisos nuevos de vigilancia. Pide `ALERTAS` | **Sí** |
| 8 | `bash ops/deploy/v1/migrar-1-4.sh main` | Las 12 migraciones de verdad. Pide escribir `MIGRAR` | **Sí** |
| 9 | `bash $L arrancar` | Cambia los tres Ktor, uno a uno. Pide escribir `ARRANCAR` | **Sí** |
| 10 | `bash $L humo` | Comprueba que todo contesta | No |
| 11 | Instalador nuevo del panel | Después del servidor, nunca antes | — |

## Variables del servidor (antes del paso 9)

En `backend.common.env`: `SENTRY_DSN` con valor y `SENTRY_RELEASE=<V1_SHA>`; si no, los errores nuevos saldrán con la versión vieja.

Solo en `backend.control.env` (los servidores de la app no deben tener este token):

```
SENTRY_ORG=<organización>
SENTRY_API_TOKEN=<token personal con solo «Issue & Event: Read»>
SENTRY_API_URL=https://de.sentry.io
```

Sin ellas todo funciona y el panel dice «Sentry no está configurado en el servidor».

## Volver atrás

1. Servidor: `OLD_BOT=<imagen anterior> OLD_CONTROL=<imagen anterior> bash $L imagenes-anteriores`.
2. Base: solo si hace falta, y siempre después del servidor. Bloques ROLLBACK en orden inverso, y **después de cada uno** borrar su línea del historial; si no, `migrar-1-4.sh` creerá que sigue aplicada:
   `delete from supabase_migrations.schema_migrations where version = '<version>';`
   Procedimiento exacto: `V1_PRODUCTION_DEPLOY_PLAN.md`, sección 7.
3. `20261222100400`, `100600` y `100700` se niegan a deshacerse (`..._ROLLBACK_IN_USE`) si ya hay contenido que las usa. Es a propósito.

## Si algo se corta

Si se va la conexión en el paso 8, repítelo: lo ya hecho se salta. Si entonces una migración falla con «already exists», puede que se aplicara sin llegar a registrarse:

1. `MANIFEST=<su manifiesto> bash ops/deploy/v1/apply-main-migration.sh --verify-only supabase/migrations/<fichero>.sql`.
2. Solo si dice `VERIFY = 0`, regístrala: `insert into supabase_migrations.schema_migrations (version, name) values ('<version>', '<nombre>');`
3. Repite el paso 8.

## No publicar todavía

Preguntas de tres opciones o con imagen en el enunciado, hasta comprobarlas en la app instalada.
