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
| 6 | `bash ops/deploy/v1/migrar-1-4.sh main` | Las 12 migraciones de verdad. Pide escribir `MIGRAR` | **Sí** |
| 7 | `bash $L arrancar` | Cambia los tres Ktor, uno a uno. Pide escribir `ARRANCAR` | **Sí** |
| 8 | `bash $L humo` | Comprueba que todo contesta | No |
| 9 | Instalador nuevo del panel | Después del servidor, nunca antes | — |

## Sentry (antes del paso 7)

En el `backend.control.env` del servidor (`SENTRY_DSN` va en `backend.common.env`):

```
SENTRY_ORG=<organización>
SENTRY_API_TOKEN=<token personal con solo «Issue & Event: Read»>
SENTRY_API_URL=https://de.sentry.io
```

Sin ellas todo funciona y el panel dice «Sentry no está configurado en el servidor».

## Volver atrás

1. Servidor: `OLD_BOT=<imagen anterior> OLD_CONTROL=<imagen anterior> bash $L imagenes-anteriores`.
2. Base: solo si hace falta, los bloques ROLLBACK en orden inverso. Se pierden las marcas nuevas (reserva asignada, repetida, tres opciones, imagen de enunciado).

## No publicar todavía

Preguntas de tres opciones o con imagen en el enunciado, hasta comprobarlas en la app instalada.
