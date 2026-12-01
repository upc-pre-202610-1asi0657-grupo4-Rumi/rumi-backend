# Despliegue local con Docker Compose

Levanta los nueve servicios de Rumi con PostgreSQL, TimescaleDB y RabbitMQ.

```bash
mkdir rumi && cd rumi
git clone https://github.com/upc-pre-202610-1asi0657-grupo4-Rumi/rumi-backend.git
bash rumi-backend/deploy/clone-all.sh
cd rumi-backend/deploy
cp .env.example .env      # y reemplaza change-me: openssl rand -base64 48
docker compose up --build
docker ps
curl http://localhost:8080/api/v1/gateway/health
```

## Puertos

Solo el gateway se publica en la red: todas las peticiones pasan por él y por su validación del JWT.
La infraestructura se publica únicamente en `127.0.0.1` (no es accesible desde otras máquinas) y los
microservicios no publican puertos: el gateway los alcanza por la red interna `rumi-net`.

| Componente | Puerto en el host | Interno |
|---|---|---|
| api-gateway | `8080` (todas las interfaces) | 8080 |
| building / monitoring / seismic | no se publica | 8081 / 8082 / 8083 |
| iam / notification / safety / billing / maintenance | no se publica | 8084 a 8088 |
| PostgreSQL / TimescaleDB | `127.0.0.1:5432` / `127.0.0.1:5433` | 5432 |
| RabbitMQ AMQP / management | `127.0.0.1:5672` / `127.0.0.1:15672` | 5672 / 15672 |
| Mailpit UI y API / SMTP | `127.0.0.1:8025` / `127.0.0.1:1025` | 8025 / 1025 |
| MinIO API / consola (fotos, F2) | `127.0.0.1:9000` / `127.0.0.1:9001` | 9000 / 9001 |
| Redis (versiones de token, T10a) | no se publica | 6379 |

Las credenciales locales para las bases de datos y RabbitMQ son `rumi` / `rumi`.
RabbitMQ Management queda disponible en `http://localhost:15672`. Los tests de
`rumi-notification-service` siguen usando el RabbitMQ local en `127.0.0.1:5672`.

### Puertos de los servicios para depurar

Para abrir el Swagger UI de un servicio o llamarlo sin el gateway, añade `docker-compose.debug.yml`,
que publica los puertos 8081 a 8088 **solo en `127.0.0.1`**:

```bash
docker compose -f docker-compose.yml -f docker-compose.debug.yml up -d
# por ejemplo: http://localhost:8085/swagger-ui.html
```

Sin el `-f`, los servicios no publican puertos. **No renombres este archivo a
`docker-compose.override.yml`**: Compose lo cargaría automáticamente en cada `docker compose up` y
volvería a publicar los puertos de todos los servicios.

`JWT_SECRET` es obligatorio: si falta en `.env`, `docker compose` se detiene con el mensaje
`Set JWT_SECRET (at least 32 characters) before running docker compose`. El valor `change-me` de
`.env.example` no sirve: el gateway e IAM exigen al menos 32 caracteres.

`notificationsdb` tambien se aloja en PostgreSQL. Se crea junto con sus tablas desde
`rumi-notification-service/docs/schema.sql` al inicializar el volumen. Monitoring,
Seismic, Notifications, Building e IAM se conectan a RabbitMQ.

Building publica `BuildingRegistered` en el exchange `rumi.building-management.events` mediante un
outbox transaccional (tabla `outbox_events`, decisión D3.9) e IAM lo consume en la cola
`rumi.iam.building-registered` para vincular al administrador con su edificio. Si RabbitMQ no
está disponible, el evento espera en el outbox y se publica cuando vuelve. Las tablas
`outbox_events` (buildingsdb) y `processed_events` (iamdb) vienen de los `docs/schema.sql` de cada
servicio: si tu volumen se creó antes de este cambio, ejecuta una vez `docker compose down -v`.

`iamdb` tambien se aloja en PostgreSQL y se crea desde `rumi-iam-service/docs/schema.sql`.
Los scripts de inicializacion solo se ejecutan con un volumen vacio; para recrear las
bases de datos usa `docker compose down -v`. Antes de `docker compose up` exporta
`JWT_SECRET` (al menos 32 caracteres), por ejemplo `export JWT_SECRET=...`.

`billingdb` tambien se aloja en PostgreSQL y se crea con sus tablas y los dos planes desde
`rumi-billing-service/docs/schema.sql` (script `05-create-billing-database.sql`). Si ya
tenias el volumen creado antes de este cambio, ejecuta una vez `docker compose down -v`
para que se cree `billingdb`. Billing no necesita `JWT_SECRET`: el gateway valida el token.

`evacuationdb` (Safety) y `maintenancedb` (Maintenance) tambien se alojan en PostgreSQL y se crean con
sus tablas desde `rumi-safety-service/docs/schema.sql` y `rumi-maintenance-service/docs/schema.sql`
(scripts `06-create-evacuation-database.sql` y `07-create-maintenance-database.sql`). Ninguno de los
dos usa RabbitMQ.

`buildingsdb` y `seismiceventsdb` se alojan en PostgreSQL; `sensorreadingsdb` se
aloja en TimescaleDB, con la extensión `timescaledb` habilitada. Los datos persisten
en volúmenes de Docker.

### Scripts de inicialización y volúmenes

Los scripts de `postgres/init` y los `docs/schema.sql` montados solo se ejecutan cuando el volumen de
PostgreSQL está vacío, es decir, la primera vez. Si tu volumen se creó antes de que se añadiera una base
o una tabla, esa base no existe y el servicio que la usa no arranca. Para recrearlas:

```bash
docker compose down -v   # borra TODOS los datos locales (bases y RabbitMQ)
docker compose up --build -d
```

Usa `down -v` solo si aceptas perder esos datos; `docker compose down` (sin `-v`) o
`docker compose stop` los conservan. El healthcheck de PostgreSQL comprueba por TCP
(`pg_isready -h 127.0.0.1`), así que los servicios esperan a que terminen los scripts de init.
Los montajes nuevos usan la sintaxis larga con `create_host_path: false`: si falta un `docs/schema.sql`,
Compose falla en vez de montar un directorio vacío.

Los Dockerfile están en cada repositorio de servicio.

## Datos de demostración (`scripts/seed-demo.sh`)

Carga datos realistas **a través del API Gateway**, como lo haría un usuario: sin perfil `dev` y sin tocar las bases
a mano. Es idempotente: lo que ya existe (un usuario que inicia sesión, un edificio con el mismo nombre, un sensor de
la misma zona, una suscripción, alertas, checklists, inspecciones, reportes) se salta, así que puede correrse otra vez
después de una corrida parcial.

| Qué | Detalle |
|---|---|
| Plataforma | El `PLATFORM_ADMIN` `admin@rumi.pe` viene del bootstrap (el script no lo crea) y 1 cuenta `PLATFORM_SUPPORT` `soporte@rumi.pe` (60 días), activada con el enlace del correo (Mailpit) |
| Edificios | "Torre Miraflores" (Av. José Larco, Miraflores) y "Residencial San Isidro" (Av. Javier Prado Oeste), cada uno con su administrador |
| Sensores | 5 por edificio, zonas `FLOOR-1`..`FLOOR-5`, activos, con umbrales (aviso 0.05 g, crítico 0.10 g) |
| Residentes | 4 por edificio (invitación + `resident-sign-up`), propietarios e inquilinos; `residente.miraflores@rumi.pe` con teléfono de alerta y consentimiento. Además `residente.nuevo@rumi.pe` **sin edificio**, para mostrar en vivo cómo se une con una invitación |
| Suscripción | Con `PAYMENTS_PROVIDER=fake`, MONTHLY activa (pago Fake). Con `mercadopago`, queda **pendiente de pago**: se paga en vivo en la demo con la tarjeta de prueba de Mercado Pago y el titular `APRO` |
| Lecturas y alertas | 15 lecturas `SensorReadingRecorded` por edificio (una de `FLOOR-3` sobre el umbral crítico) y dos alertas por edificio a partir de eventos de riesgo, como en las e2e de alertas: una `CRITICAL` abierta y una `HIGH` resuelta. Apuntan al último sismo real del IGP guardado por Seismic |
| Safety | 2 checklists respondidos por residentes |
| Maintenance | 1 inspección completada con 2 hallazgos (con foto) y 2 reportes de daño con foto, uno en revisión |

Los sismos vienen del feed real del IGP: el script no crea ninguno. Las fotos son imágenes PNG generadas (una pared
con una grieta dibujada) y se suben a MinIO con la URL prefirmada.

**Límites (sin perfil `dev`):**
- Las lecturas no aparecen en el dashboard de Monitoring: el registro de lecturas por API (`POST /api/v1/readings`)
  solo existe en el perfil `dev`, y Monitoring no consume `SensorReadingRecorded` (lo consume Seismic, para la
  correlación).
- Por la misma razón, las alertas por umbral no se generan desde estas lecturas: la evaluación por umbral solo se
  expone en el perfil `dev` de Notification. Las alertas del seed salen de los eventos de riesgo de Seismic.

Al final imprime la tabla de credenciales. Son **las mismas cuentas del panel de acceso del frontend** (si cambian
allí, cambian aquí) y todas usan la contraseña **pública** de demo `RumiDemo2026!` (`DEMO_PASSWORD`):

| Rol | Correo | Edificio |
|---|---|---|
| PLATFORM_ADMIN | `admin@rumi.pe` (bootstrap) | — |
| PLATFORM_SUPPORT | `soporte@rumi.pe` | — |
| ADMINISTRATOR | `admin.miraflores@rumi.pe` | Torre Miraflores |
| ADMINISTRATOR | `admin.sanisidro@rumi.pe` | Residencial San Isidro |
| RESIDENT | `residente.miraflores@rumi.pe` (teléfono de alerta), `residente.miraflores.2`..`4@rumi.pe` | Torre Miraflores |
| RESIDENT | `residente.sanisidro.1`..`4@rumi.pe` | Residencial San Isidro |
| RESIDENT | `residente.nuevo@rumi.pe` | ninguno |

El bootstrap debe crear `admin@rumi.pe` con `RumiDemo2026!` (`PLATFORM_ADMIN_EMAIL` y `PLATFORM_ADMIN_PASSWORD` del
`.env` del stack de demo). Si el `.env` usa otra contraseña, pásala en `PLATFORM_ADMIN_PASSWORD`: la tabla no la
muestra y dice `(PLATFORM_ADMIN_PASSWORD)`.

**En local** (stack levantado con el bootstrap encendido):

```bash
cd rumi-backend/deploy
PLATFORM_BOOTSTRAP_ENABLED=true PLATFORM_ADMIN_EMAIL=admin@rumi.pe PLATFORM_ADMIN_PASSWORD='RumiDemo2026!' \
  docker compose up -d
bash scripts/seed-demo.sh
```

**En la EC2**: se corre en la misma instancia, porque usa la API de administración de RabbitMQ
(`127.0.0.1:15672`), Mailpit (`127.0.0.1:8025`) y MinIO, que solo escuchan en `127.0.0.1`:

```bash
cd rumi-backend/deploy
BASE_URL=https://api-44-218-72-244.sslip.io PAYMENTS_PROVIDER=mercadopago bash scripts/seed-demo.sh
```

| Variable | Por defecto | Para qué |
|---|---|---|
| `BASE_URL` | `http://localhost:8080` | API Gateway |
| `RABBITMQ_API` | `http://127.0.0.1:15672` | API de administración de RabbitMQ (usuario `rumi`), para publicar lecturas y eventos de riesgo |
| `MAILPIT` | `http://127.0.0.1:8025` | Para leer el enlace de activación de la cuenta de soporte. Con `EMAIL_PROVIDER=ses` el correo sale de verdad y la cuenta queda pendiente: se activa a mano con el enlace |
| `PAYMENTS_PROVIDER` | `fake` | El mismo valor que usa `rumi-billing-service` |
| `PLATFORM_ADMIN_EMAIL`, `PLATFORM_ADMIN_PASSWORD` | `admin@rumi.pe`, `DEMO_PASSWORD` | El `PLATFORM_ADMIN` del bootstrap, con el que se crea la cuenta de soporte |
| `DEMO_PASSWORD` | `RumiDemo2026!` | Contraseña pública de los usuarios de demo. Nunca un secreto real |

El código de salida es el número de pasos que fallaron.

## Prueba de punta a punta

`scripts/e2e-building-access.sh` recorre, contra el gateway (`http://localhost:8080`), el flujo de
acceso por edificio:

1. Espera a que los servicios hayan arrancado.
2. Registra e inicia sesión con dos administradores (A y B).
3. A registra un edificio; comprueba que el evento pasó por `outbox_events` (con `published_at`) y
   que IAM creó el vínculo en `user_building_ids` y `processed_events`.
4. A reemite su token (`POST /api/v1/users/me/token`) hasta que `buildingIds` incluye el edificio.
5. `GET /api/v1/alerts?buildingId=<edificio>`: A → 200, B → 403, sin token → 401.
6. Reinicia building-service; detiene RabbitMQ, registra otro edificio y comprueba que queda pendiente
   en el outbox; levanta RabbitMQ y comprueba que se publica y se vincula.

```bash
cd rumi-backend
bash deploy/scripts/e2e-building-access.sh            # con el stack ya levantado
RESET=1 bash deploy/scripts/e2e-building-access.sh    # antes hace docker compose down -v && up --build -d
```

- Necesita `docker compose`, `curl` y `python` (solo para leer JSON) y `deploy/.env` con `JWT_SECRET`.
- Cada ejecución usa correos nuevos, así que se puede repetir sin recrear los volúmenes.
- `RESET=1` borra los volúmenes locales.
- Termina con código 0 si todos los chequeos pasan; si no, el código es el número de fallos.
- `SERVICES` cambia la lista de servicios que espera (por defecto, los nueve).
- Para otro proyecto de Compose, exporta `COMPOSE_PROJECT_NAME` antes de ejecutarlo.

### Invitaciones de residentes

`scripts/e2e-resident-invitation.sh` recorre el flujo de invitación (US06): el administrador invita a un
`OWNER`, el residente se registra (`resident-sign-up`) y acepta, el evento `ResidentJoinedBuilding` pasa por
el outbox, IAM vincula al residente, este reemite su token y lee las alertas del edificio. También comprueba
que aceptar dos veces publica un solo evento, que otro residente recibe `409`, que un administrador no puede
aceptar ni invitar en un edificio ajeno y que un residente no puede listar las invitaciones.

```bash
cd rumi-backend
bash deploy/scripts/e2e-resident-invitation.sh
```

Para comprobar también el vencimiento (`410`), levanta un proyecto **de prueba** con una invitación corta
y pasa la espera al script (el valor por defecto de `INVITATION_TTL` es `P7D`):

```bash
cd rumi-backend/deploy
COMPOSE_PROJECT_NAME=rumi-prueba INVITATION_TTL=PT10S docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba EXPIRY_WAIT_SECONDS=12 bash scripts/e2e-resident-invitation.sh
COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

`INVITATION_BASE_URL` (por defecto `http://localhost:4200/invitacion`) es la página del frontend que abre los
enlaces `#token=`.

### Sismos recientes del IGP

En este compose, seismic lee el servicio ArcGIS público del IGP cada 60 s (`IGP_PROVIDER=arcgis`) y guarda
cada reporte una sola vez (por su código del IGP). Los dashboards leen `GET /api/v1/seismic-events/recent`
(administrador y residente) desde la base de seismic; si el IGP se cae, siguen viendo lo último guardado con
`stale: true` y la hora de la última sincronización. Sin internet, `IGP_PROVIDER=fake` usa una respuesta real
guardada. Detalles y límites: README de `rumi-seismic-service`, sección "Integración con el IGP (ArcGIS)".

| Variable | Por defecto | Para qué |
|---|---|---|
| `IGP_PROVIDER` | `arcgis` | `arcgis` (IGP real) o `fake` (respuesta guardada) |
| `IGP_POLL_INTERVAL` | `60s` | Cada cuánto se lee el IGP |
| `IGP_STALE_AFTER` | `3m` | Desde cuándo `/recent` marca `stale: true` sin sincronizar |
| `IGP_FAKE_FAIL` | `false` | Con `fake`, simula un IGP caído |
| `CORRELATION_MIN_MAGNITUDE` | `4.5` | Magnitud mínima para correlacionar un sismo con las lecturas de los edificios |

`scripts/e2e-seismic-recent.sh` comprueba los sismos recientes a través del gateway: lectura para
administrador y residente, orden, `limit`, que el residente no lee el historial de `/seismic-events` y que
una nueva sincronización no duplica eventos. Con `IGP_PROVIDER=fake` verifica además los eventos exactos de la
respuesta guardada. Con `DEGRADE_CHECK=1` recrea seismic con `IGP_FAKE_FAIL=true` y luego lo restaura, así
que úsalo **solo en un proyecto de prueba** y con las variables exportadas:

```bash
cd rumi-backend/deploy
export COMPOSE_PROJECT_NAME=rumi-t8 IGP_PROVIDER=fake IGP_POLL_INTERVAL=5s IGP_STALE_AFTER=15s
docker compose up --build -d
DEGRADE_CHECK=1 bash scripts/e2e-seismic-recent.sh
docker compose down -v
```

## Pagos con Mercado Pago Checkout Pro

Billing cobra la suscripción con la página alojada de Mercado Pago: **el backend nunca recibe datos de tarjeta**. El
administrador elige un plan, Billing crea la preferencia con el precio del plan de la base de datos (PEN), el
frontend redirige a Mercado Pago, Mercado Pago devuelve el navegador a
`${FRONTEND_BASE_URL}/building/<id>/billing/result?payment_id=...` y Billing consulta ese pago en la API de Mercado Pago
antes de activar la suscripción (una sola vez por pago). Detalles, tarjetas de prueba y límites: README de
`rumi-billing-service`, sección "Integración con Mercado Pago".

| Variable | Por defecto | Para qué |
|---|---|---|
| `PAYMENTS_PROVIDER` | `fake` | `fake` (no cobra nada y vuelve como aprobado) o `mercadopago` |
| `MERCADOPAGO_ACCESS_TOKEN` | vacío | Access token del vendedor (credenciales de **prueba** para la demo); obligatorio con `mercadopago`. Solo en `.env` |
| `MERCADOPAGO_CHECKOUT_URL` | `sandbox` | `sandbox` (`sandbox_init_point`) o `production` (`init_point`) |
| `MERCADOPAGO_WEBHOOK_SECRET` | vacío | Clave secreta de la sección *Webhooks* de Mercado Pago; sin ella el webhook responde `401`. Solo en `.env` (en la nube, desde SSM) |
| `MERCADOPAGO_AUTO_RETURN` | vacío | `true`/`false` manda. Vacío: Billing lo desactiva si `FRONTEND_BASE_URL` no es HTTPS público (Mercado Pago responde `400 invalid_auto_return` con `localhost`); el comprador vuelve con el botón "Volver al sitio" |
| `FRONTEND_BASE_URL` | `http://localhost:4200` | Base de la URL de vuelta |

**Webhook firmado.** Mercado Pago avisa del pago aunque el comprador cierre la pestaña (también pendiente → aprobado).
En el panel de la aplicación de Mercado Pago, sección *Webhooks* (modo de prueba para la demo):

- URL: `https://<dominio>/api/v1/payments/webhooks/mercadopago` (ruta pública del gateway; necesita HTTPS público,
  `localhost` no sirve).
- Evento: **Pagos**.
- La *clave secreta* que muestra el panel va en `MERCADOPAGO_WEBHOOK_SECRET`. En la nube se guarda en SSM Parameter
  Store como `/rumi/demo/MERCADOPAGO_WEBHOOK_SECRET` (SecureString) y se escribe en el `.env` de la EC2 al desplegar;
  nunca en Git.

Billing valida la firma `x-signature` (rechaza las de más de 5 minutos), consulta el pago a Mercado Pago y aplica la
misma confirmación idempotente que la vuelta del navegador. Detalles: README de `rumi-billing-service`, "Signed
webhook".

`MERCADOPAGO_PUBLIC_KEY` no la usa el backend (Checkout Pro por redirección no la necesita); solo serviría en el
frontend con Bricks.

`scripts/e2e-billing-checkout.sh` recorre el pago con el Fake: un administrador registra un edificio y reemite su
token; otro administrador no puede elegir plan para ese edificio (403); elige MONTHLY, crea el checkout (199.00 PEN,
vuelta a `/building/<id>/billing/result`), un segundo pedido reutiliza el mismo checkout, un pago pendiente responde
`202` sin guardar nada, el aprobado activa la suscripción y el mismo `payment_id` otra vez no renueva dos veces; el
otro administrador no puede pagar ni confirmar (404), `POST /api/v1/payments` ya no existe y ninguna columna de
`billingdb` puede guardar datos de tarjeta. **Levántalo con el Fake**, diga lo que diga tu `.env`:

```bash
cd rumi-backend/deploy
PAYMENTS_PROVIDER=fake COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-billing-checkout.sh
PAYMENTS_PROVIDER=fake COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

**Volúmenes creados antes de este cambio:** `billingdb` tiene las columnas de tarjeta y no tiene `checkouts`, así que
Billing no arranca con la imagen nueva. Aplica el SQL de "Databases created before this change" del README de
`rumi-billing-service` antes de `up --build`, o `docker compose down -v` si no necesitas los datos.

## Correo en local (Mailpit)

Mailpit atrapa todos los correos del stack: nada llega a buzones reales. Ábrelo en <http://127.0.0.1:8025>
(solo en esta máquina). Los mensajes no se guardan en un volumen: se pierden al recrear el contenedor.

Hoy envían correo por SMTP a Mailpit (`EMAIL_PROVIDER=smtp`, el valor por defecto de este compose):

- IAM: el correo de restablecer contraseña (US03).
- Notification: las alertas `HIGH` y `CRITICAL`, a los residentes y al administrador del edificio (ver "Correos de
  alerta").

Para usar Amazon SES, `EMAIL_PROVIDER=ses` y `EMAIL_FROM` con una identidad verificada (las mismas variables valen
para los dos servicios); las credenciales no van en `.env`: vienen de la cadena por defecto de AWS (en la EC2, el
rol de la instancia, con el límite de saltos de IMDSv2 en 2 para que el contenedor lo alcance). Detalles, sandbox
de SES y límites: sección "Integración con Amazon SES" del README de `rumi-iam-service` y de
`rumi-notification-service`.

| Variable | Por defecto | Para qué |
|---|---|---|
| `EMAIL_PROVIDER` | `smtp` | `smtp` (Mailpit) o `ses` |
| `EMAIL_FROM` | `Rumi <no-reply@rumi.local>` | Remitente; con SES, una identidad verificada |
| `AWS_REGION` | `us-east-1` | Región de SES |
| `SES_CONFIGURATION_SET` | vacío | Configuration set opcional para rebotes y quejas |
| `PASSWORD_RESET_BASE_URL` | `http://localhost:4200/reset-password` | Página del frontend que abre el enlace `#token=` |
| `ALERT_APP_URL` | `http://localhost:4200/alerts` | Página del frontend que muestra una alerta (enlace del correo) |
| `ALERT_EMAIL_MIN_SEVERITY` | `HIGH` | Severidad mínima que se envía por correo |
| `ALERT_DISPATCH_BATCH_SIZE` / `ALERT_DISPATCH_INTERVAL` | `20` / `PT1S` | Ritmo de envío de los correos de alerta |

`scripts/e2e-password-reset-email.sh` recorre el restablecimiento a través del gateway y de la API de Mailpit:
pide el enlace, lee el correo (asunto, versión HTML y texto en español, enlace con `#token=`), cambia la
contraseña, inicia sesión con la nueva, comprueba que el enlace sirve una sola vez, que `email_deliveries` no
guarda la dirección, que ni el token ni la dirección aparecen en el log de IAM, que un correo desconocido recibe
el mismo `202` sin correo y que un usuario recibe como máximo 3 correos por hora.

```bash
cd rumi-backend/deploy
COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-password-reset-email.sh
COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

Cada ejecución usa un correo nuevo. El límite de 3 por hora es por usuario, así que el script puede repetirse.

### Correos de alerta

Cuando un usuario se une a un edificio, IAM publica su contacto (`AlertContactChanged`, por su outbox) y
Notification lo guarda en `alert_recipients`. Cada alerta nueva `HIGH` o `CRITICAL` se envía una vez a cada
miembro del edificio. El correo es el canal de respaldo; el canal rápido para el QA-01 es el push (ver "Alertas
push (Firebase Cloud Messaging)").

`scripts/e2e-alert-email.sh` lo recorre de punta a punta: un administrador registra un edificio y un residente se
une con una invitación; otro administrador tiene otro edificio. Publica un evento de riesgo `CRITICAL` en RabbitMQ
(con la API de administración, como lo haría Seismic Correlation) y comprueba que llega exactamente un correo a
cada miembro del edificio y ninguno al otro administrador; el asunto, el aviso del SASPe, la finalidad del correo
(Ley 29733) y el enlace a la alerta; que `alert_dispatches` queda en `SENT` y no tiene columna de dirección; que la
consulta del QA-01 funciona; que el mismo evento repetido y una alerta `MEDIUM` no envían correo; que ni IAM ni
Notification escriben las direcciones en el log, y que la cola de mensajes muertos los guarda como máximo 7 días.

```bash
cd rumi-backend/deploy
COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-alert-email.sh
COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

**Volúmenes creados antes de este cambio:** `iamdb` no tiene `outbox_events` y `notificationsdb` no tiene
`alert_recipients`, `alert_contact_versions` ni `alert_dispatches`, así que IAM y Notification no arrancan con las
imágenes nuevas (Hibernate valida el esquema). Para conservar los datos, aplica el SQL de la sección "Databases
created before this change" del README de cada servicio antes de `up --build`, y después el `INSERT` de IAM que
publica el contacto de los usuarios que ya tenían edificio. Por ejemplo, con cada bloque guardado en un archivo:

```bash
docker compose exec -T postgres psql -U rumi -d iamdb < migracion-iam.sql
docker compose exec -T postgres psql -U rumi -d notificationsdb < migracion-notification.sql
```

Si no necesitas los datos, `docker compose down -v` recrea todo desde los `docs/schema.sql`.

## Fotos de reportes y hallazgos (MinIO, F2)

MinIO es el almacenamiento de archivos local, compatible con S3: `rumi-maintenance-service` usa el mismo adaptador
contra Amazon S3 en la nube. El servicio nunca recibe la imagen: firma una URL y el navegador sube la foto directo
al bucket privado `rumi-maintenance-photos`, que `minio-init` crea al levantar el stack (sin acceso anónimo).
La imagen es `pgsty/silo`, el fork comunitario del servidor MinIO, porque MinIO Inc. retiró `minio/minio` y
`minio/mc` de Docker Hub en septiembre de 2026. Tiene la misma API S3, las mismas variables `MINIO_*`, la consola y
el cliente `mc`.

1. El frontend llama a `POST /api/v1/uploads/presigned` con `{buildingId, purpose, contentType, sizeBytes}` y recibe
   `uploadUrl` (vence en 5 minutos), `headers`, `photoUrl`, `readUrl`, `objectKey` y `expiresAt`.
2. Sube el archivo con un `PUT uploadUrl` y el `Content-Type` indicado. La URL va firmada con el tipo y el tamaño
   exactos, así que MinIO rechaza otro tipo u otro tamaño.
3. Envía `photoUrl` en `POST /api/v1/damage-reports` o en `POST /api/v1/inspections/{id}/findings`. Las respuestas
   devuelven la foto como una URL de lectura firmada por 15 minutos.

| Variable | Por defecto | Para qué |
|---|---|---|
| `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | `rumi-minio` / `rumi-minio-local` | Usuario de MinIO (consola y firma de las URLs). Cámbialos en `.env` si la máquina es compartida |
| `STORAGE_PROVIDER` | `s3` | `s3` (MinIO) o `fake` (URLs que no llevan a ningún lado) |
| `STORAGE_S3_PUBLIC_ENDPOINT` | `http://localhost:9000` | Host para el que se firman las URLs: debe ser el que usa el navegador |
| `FRONTEND_BASE_URL` | `http://localhost:4200` | Único origen permitido por el CORS de MinIO |

- La API de MinIO se publica solo en `127.0.0.1`, porque el navegador de esta máquina sube a `localhost:9000`.
  La consola (<http://127.0.0.1:9001>) sirve para ver los objetos con el usuario de MinIO.
- Las claves son `buildings/{buildingId}/damage-reports/...` o `.../inspection-findings/...`. Una foto de otro edificio
  no se firma y un reporte que la use recibe `400`.
- En la nube no hay MinIO: Maintenance firma contra un bucket S3 privado con el rol de la instancia, sin
  `STORAGE_S3_PUBLIC_ENDPOINT` ni claves en variables de entorno.

`scripts/e2e-photo-upload.sh` recorre el flujo a través del gateway: firma, sube un JPEG a MinIO, comprueba que el
bucket es privado y que la URL de lectura sirve los mismos bytes, reporta el daño con la foto y revisa el tablero.
También comprueba que MinIO rechaza otro tamaño u otro tipo, que la URL de subida dura 5 minutos y las reglas de
edificio y de rol (`401`, `403` y `400`).

```bash
cd rumi-backend/deploy
COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-photo-upload.sh
COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

## Alertas push (Firebase Cloud Messaging)

Cada alerta nueva `HIGH` o `CRITICAL` se envía por push a **cada dispositivo** de cada miembro del edificio (T7),
con un despachador propio (cada 500 ms, lotes de 100) para que los correos en cola nunca lo retrasen. IAM publica
los dispositivos en `AlertContactChanged` cuando un miembro registra uno (`POST /api/v1/device-tokens`).

**Sin configurar nada, Notification usa el Fake**: no sale ningún push y el log dice `Fake push … to device …XXXXXX`.
Para usar FCM HTTP v1 (la API heredada no se usa), en `deploy/.env`:

| Variable | Para qué |
|---|---|
| `FIREBASE_CREDENTIALS_PATH` | Ruta **en esta máquina** del JSON de la cuenta de servicio, fuera de cualquier repositorio (en Windows, `C:/…/archivo.json`) |
| `FIREBASE_PROJECT_ID` | Proyecto de Firebase |
| `ALERT_PUSH_MIN_SEVERITY` | Severidad mínima que se envía por push (por defecto `HIGH`) |

Compose monta ese archivo **solo lectura** en `/run/secrets/firebase-service-account.json`, pasa al servicio esa
ruta del contenedor y `PUSH_PROVIDER=fcm`. Sin la variable monta un archivo vacío de relleno
(`deploy/firebase/not-configured.json`, que nunca se lee) y `PUSH_PROVIDER` queda vacío: Fake. Si la variable está
definida pero el archivo no existe, está vacío, no se puede leer o no es una cuenta de servicio, Notification **no
arranca** y el log dice qué pasa con esa ruta, nunca el contenido. En Linux (la EC2 de la demo) el archivo debe poder
leerlo el usuario `rumi` del contenedor, por ejemplo con `chmod 444`. No copies el JSON a `deploy/firebase/`: su
`.gitignore` solo admite el archivo de relleno. La `firebaseConfig` web y la clave VAPID son públicas y van en el
frontend (README de `rumi-notification-service`, "Push in the browser").

`scripts/e2e-push-alert.sh` lo recorre con el Fake: un residente registra un navegador antes de unirse (no se
publica nada), se une con una invitación y su navegador llega a Notification; registra un teléfono y refrescarlo no
publica nada nuevo; un evento de riesgo `CRITICAL` deja un push `SENT` por dispositivo (en menos de 3 s) y un correo
por miembro; el mismo evento repetido y una alerta `MEDIUM` no envían nada; el teléfono cambia de cuenta y su token
pasa al otro usuario también en Notification; y ningún token ni dirección aparece en los logs. **Levántalo sin las
credenciales**, aunque tu `.env` las tenga (las variables vacías de la shell mandan sobre `.env`):

```bash
cd rumi-backend/deploy
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-push-alert.sh
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

Para comprobar las credenciales reales sin entregar nada (FCM con `validate_only: true` a un token inventado), usa
`FcmValidateOnlyCheck` del README de `rumi-notification-service` ("Integración con Firebase Cloud Messaging").

**Volúmenes creados antes de T7:** `notificationsdb` no tiene `alert_devices` ni la columna `device_id` en
`alert_dispatches`, así que Notification no arranca con la imagen nueva. Aplica el SQL "Also for T7" de la sección
"Databases created before this change" del README de `rumi-notification-service` y después el `INSERT` de IAM
(ahora también lleva los dispositivos ya registrados). Sin datos que conservar, `docker compose down -v`.

## Alertas por SMS (AWS End User Messaging SMS)

Cada alerta nueva `CRITICAL` se envía además por **SMS** a cada miembro del edificio que dio su celular **con
consentimiento explícito** (`PUT /api/v1/users/me/alert-phone`, README de `rumi-iam-service`, "Alert phone"). IAM
publica el número en `AlertContactChanged` solo mientras el consentimiento sigue vigente; al retirarlo
(`DELETE /api/v1/users/me/alert-phone`) se borra en IAM y en Notification. El texto cabe en un segmento GSM-7 de 160
caracteres sin tildes, y un despachador propio lo envía con la misma expiración de 1 h que el push y el correo.

**Sin configurar nada, Notification usa el Fake**: no sale ningún SMS y el log dice `Fake SMS … to +51******XXX`.
El adaptador `aws` (API `pinpoint-sms-voice-v2`, no SNS) existe y está probado contra un stub, pero **no se puede
usar con el plan gratuito de AWS** y nunca envió un SMS real: detalles, sandbox, permiso IAM mínimo y limitaciones en
el README de `rumi-notification-service`, "Integración con AWS End User Messaging SMS".

| Variable | Por defecto | Para qué |
|---|---|---|
| `SMS_PROVIDER` | `fake` | `fake` o `aws`. Las credenciales de `aws` salen de la cadena por defecto de AWS, nunca de este archivo |
| `SMS_MAX_PRICE` | vacío | Precio máximo por SMS en USD (opcional) |
| `ALERT_SMS_MIN_SEVERITY` | `CRITICAL` | Severidad mínima que va por SMS |
| `ALERT_SMS_MAX_PER_ALERT` | `50` | Tope de SMS por alerta; el resto de miembros queda `SKIPPED` (`SMS_ALERT_CAP`) |
| `ALERT_SMS_MAX_PER_HOUR` | `200` | Tope de SMS por hora entre todas las alertas; pasado el tope quedan `SKIPPED` (`SMS_HOURLY_CAP`) con un WARN |

`scripts/e2e-alert-sms.sh` lo recorre con el Fake y un tope de 1 SMS por alerta: sin consentimiento o con un número
que no es un celular peruano responde `400`; con consentimiento la respuesta y el `GET` muestran el número enmascarado
y el número llega a Notification; una alerta `CRITICAL` deja un SMS `SENT` (con el id del Fake) y otro `SKIPPED` por
el tope, y los correos siguen llegando a todos; una alerta `HIGH` no envía SMS; al retirar el consentimiento el número
se borra en IAM y en Notification y la siguiente alerta solo envía SMS al otro residente; y ningún número aparece en
los logs. **Levántalo con el Fake y el tope de 1**, diga lo que diga tu `.env`:

```bash
cd rumi-backend/deploy
SMS_PROVIDER=fake ALERT_SMS_MAX_PER_ALERT=1 COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-alert-sms.sh
SMS_PROVIDER=fake ALERT_SMS_MAX_PER_ALERT=1 COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

**Volúmenes creados antes de este cambio:** `iamdb` no tiene `user_alert_phones` y `notificationsdb` no tiene
`alert_recipients.phone` ni el canal `SMS`, así que IAM y Notification no arrancan con las imágenes nuevas. Aplica el
SQL de "Databases created before this change" de ambos README, o `docker compose down -v` si no necesitas los datos.

## Aislamiento entre edificios (T11, QA-04)

Desde T11 cada servicio valida, además del gateway, que el usuario pertenece al edificio de la petición, con una sola
política para todo el sistema:

| Caso | Respuesta |
|---|---|
| Sin token o sin identidad | `401` |
| El edificio de la petición (ruta, query o body) no está en el token (`X-Building-Id`) | `403`, sin consultar la base de datos: no revela si el edificio existe |
| Un recurso pedido por su id (sensor, reporte de daño, inspección, alerta, umbral, índice de riesgo, suscripción) es de otro edificio | `404`, igual que si no existiera |
| El rol no puede hacerlo (un residente que revisa daños, lee lecturas o índices de riesgo) | `403` |
| Un rol de plataforma (`PLATFORM_ADMIN`, `PLATFORM_SUPPORT`, T10) | `403` en todos los datos de edificios |

`scripts/e2e-building-isolation.sh` lo demuestra en todos los servicios: dos administradores con un edificio cada uno
y un residente del edificio A; A y el residente crean datos en A (sensor, reporte de daño, inspección, alerta, umbral,
suscripción); el administrador B y el residente intentan leer y escribir en el edificio contrario y cada respuesta debe
ser `401`/`403`/`404` según la tabla. Algunas filas de control comprueban que el dueño sí obtiene sus datos (`200`).
Imprime una tabla `servicio | endpoint | quién | esperado | obtenido`. Levántalo con los Fakes:

```bash
cd rumi-backend/deploy
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake \
  COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-building-isolation.sh
COMPOSE_PROJECT_NAME=rumi-prueba docker compose down -v
```

Límite: no hay forma simple de crear un índice de riesgo real en A, así que `affected-zones` se prueba con un id que no
existe (`404`, coherente con la política).

**Para el frontend:** `GET /api/v1/buildings` ahora devuelve solo los edificios del token; tras registrar un edificio o
aceptar una invitación hay que reemitir el token (`POST /api/v1/users/me/token`) antes de usar ese edificio.

## Plataforma de Rumi: roles y revocación (T10a)

Dos roles para el personal de Rumi, que solo usan `/api/v1/platform/**` (detalle en los README de `rumi-iam-service` y
`rumi-api-gateway`):

| Rol | Cuentas | Puede |
|---|---|---|
| `PLATFORM_ADMIN` (Admin Rumi) | Máximo 2, nunca por sign-up | Todo lo de soporte y las operaciones críticas (en T10a: revocar sesiones, suspender y reactivar) |
| `PLATFORM_SUPPORT` (Soporte Rumi) | Con fecha de vencimiento obligatoria (≤ 90 días), los crea un Admin (T10c) | Ver y gestionar lo no crítico; `403` en lo crítico |

Ninguno ve contraseñas, suplanta usuarios ni ve datos operativos de los edificios (`403`). Cada acción lleva un
motivo y queda auditada; las destructivas piden confirmación explícita.

**Redis.** IAM escribe la versión de token de cada usuario en el servicio `redis` (solo red interna, sin puerto
publicado, AOF en el volumen `redis_data`). El gateway rechaza con `401` un token de una versión anterior (sesiones
revocadas, usuario suspendido o soporte vencido) y, si no puede leer Redis, responde `503` a toda petición con token
(falla cerrado); el sign-in sigue funcionando. Si Redis pierde sus datos, IAM los vuelve a escribir al arrancar.

**Primer administrador (bootstrap).** En `deploy/.env` (nunca en Git):

```bash
PLATFORM_BOOTSTRAP_ENABLED=true
PLATFORM_ADMIN_EMAIL=<correo nominativo>
PLATFORM_ADMIN_PASSWORD=<de 8 caracteres a 72 bytes>
```

`docker compose up -d rumi-iam-service`: IAM crea el `PLATFORM_ADMIN` en el primer espacio libre (de 2), es idempotente
y nunca registra la contraseña. Para el segundo administrador, repite con otro correo. **Después, vuelve a poner
`PLATFORM_BOOTSTRAP_ENABLED=false` y borra la contraseña de `.env`.** El job de vencimiento de soporte corre cada
`PLATFORM_SUPPORT_EXPIRY_CHECK` (1 minuto).

**Prueba de punta a punta.** `scripts/e2e-platform-roles.sh` comprueba quién llega a `/platform/**` (sin token `401`;
administrador y residente de edificio `403`; soporte `403` en lo crítico), que la plataforma recibe `403` en los datos
de un edificio, la revocación, la suspensión con y sin confirmación, el vencimiento de una cuenta de soporte, la
auditoría y el `503` sin Redis. Hasta T10c no existe el endpoint para crear cuentas de soporte, así que el script
convierte un usuario en soporte por SQL (solo como fixture de la prueba).

```bash
cd rumi-backend/deploy
export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<contraseña de prueba>'
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake \
  PLATFORM_BOOTSTRAP_ENABLED=true PLATFORM_SUPPORT_EXPIRY_CHECK=PT5S \
  COMPOSE_PROJECT_NAME=rumi-t10a docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-t10a bash scripts/e2e-platform-roles.sh
COMPOSE_PROJECT_NAME=rumi-t10a docker compose down -v
```

**Volúmenes creados antes de T10a:** aplica el SQL de "Databases created before this change" del README de
`rumi-iam-service` en `iamdb`, o recrea las bases con `docker compose down -v`.

## Plataforma de Rumi: auditoría, eventos y proyecciones (T10b)

Cada servicio sigue siendo dueño de sus datos; lo que otro servicio necesita mostrar en la plataforma le llega por
eventos y lo guarda en una copia local (proyección), sin llamadas síncronas entre servicios:

| Evento | Publica (exchange) | Consume y guarda |
|---|---|---|
| `UserProfileChanged` (nombre, rol, estado; sin correo) | IAM (`rumi.iam.events`, outbox) | Building: `user_directory` |
| `BuildingRegistered` + `name` | Building (`rumi.building-management.events`, outbox) | Billing: `building_directory` |
| `InvitationCreated` | Building (outbox) | IAM: auditoría |
| `SubscriptionChanged`, `PaymentRecorded` | Billing (`rumi.billing.events`, outbox nuevo) | IAM: `user_subscriptions` y auditoría; Building: `building_subscriptions` |
| `AlertAcknowledged`, `AlertResolved` | Notification (`rumi.notification.events`, outbox nuevo) | IAM: auditoría |
| `SeismicEventReported` | Seismic (`rumi.seismic-correlation.events`, directo) | Notification: `latest_reported_earthquake` |

- Las proyecciones son idempotentes (`processed_events` o comparación de fechas) y un evento atrasado no pisa uno más
  nuevo. Cada cola tiene su `.dlq`.
- **Auditoría (IAM, `audit_entries`):** la línea de tiempo de cada usuario (registro, inicios de sesión, edificio,
  invitaciones, suscripción, pagos, alertas) y las acciones del personal de Rumi con su motivo. Solo ids, tipos,
  estados y montos; nunca correos, teléfonos ni tokens. Se borra lo que tiene más de `AUDIT_RETENTION` (365 días).
- Lectura para ambos roles de plataforma: `GET /api/v1/platform/audit/users/{id}` (línea de tiempo) y
  `GET /api/v1/platform/audit?actorId&subjectUserId&types&from&to&page&size` (acciones de plataforma). Detalle en el
  README de `rumi-iam-service`.
- Billing ahora necesita RabbitMQ (`RABBITMQ_*` en el compose).

**Prueba de punta a punta.** `scripts/e2e-platform-audit.sh` recorre el flujo completo (registro, edificio,
invitación, suscripción y pago con el Fake, una alerta reconocida y resuelta, una suspensión) y comprueba cada
proyección, la línea de tiempo, quién lee la auditoría (401/403/200), los `400` de consultas inválidas, que no hay
datos personales en la auditoría, que todos los outbox se publicaron y que las DLQ están vacías. Hasta T10c la cuenta
de soporte se crea por SQL (fixture de la prueba).

```bash
cd rumi-backend/deploy
export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<contraseña de prueba>'
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake   PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10b docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-t10b bash scripts/e2e-platform-audit.sh
COMPOSE_PROJECT_NAME=rumi-t10b docker compose down -v
```

**Volúmenes creados antes de T10b:** aplica el SQL de "Databases created before this change" de IAM, Building,
Billing y Notification (tablas nuevas y backfill por outbox de usuarios y edificios), o recrea las bases con
`docker compose down -v`.

## Plataforma de Rumi: usuarios y cuentas de soporte (T10c)

Endpoints en IAM (detalle en su README, "Users and support accounts for the staff"):

| Endpoint | Quién |
|---|---|
| `GET /api/v1/platform/users` (búsqueda, rol, estado, suscripción, orden), `GET /api/v1/platform/users/{id}`, `GET /api/v1/platform/users/summary` (con `signupsByMonth` de los últimos 12 meses, hora de Lima) | Ambos roles de plataforma |
| `PATCH /api/v1/platform/users/{id}` (nombre o quitar el teléfono), `POST .../password-reset`, `POST .../activation` | Ambos roles |
| `POST /api/v1/platform/users`, `PATCH .../role`, `POST .../anonymization`, `GET` y `POST /api/v1/platform/support-accounts` | Solo `PLATFORM_ADMIN` |

- Las cuentas creadas por el personal quedan en `PENDING_ACTIVATION` y reciben un **enlace de activación** por correo
  (72 horas, `PLATFORM_ACTIVATION_TTL`); al elegir la contraseña con él, la cuenta se activa. En local llega a Mailpit.
- El personal nunca ve ni pone contraseñas y nunca pone un teléfono (requiere el consentimiento del usuario); puede
  quitarlo a pedido del usuario.
- Anonimizar borra los datos personales y conserva el UUID; Building y Notification se enteran por eventos. Un
  administrador de un edificio no se anonimiza hasta cambiar su administrador (T10d).

**Prueba de punta a punta.** `scripts/e2e-platform-users.sh`: accesos (401/403), cuenta de soporte y usuario creados y
activados por correo, listado, detalle y resumen, corrección de nombre y teléfono, enlace de restablecimiento, cambio de
rol y anonimización con sus efectos en Building y Notification, y la auditoría con motivo.

```bash
cd rumi-backend/deploy
export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<contraseña de prueba>'
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake   PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10c docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-t10c bash scripts/e2e-platform-users.sh
COMPOSE_PROJECT_NAME=rumi-t10c docker compose down -v
```

T10c no cambia el esquema de ninguna base.

## Memoria de los servicios (límites de la JVM)

Cada servicio Java tiene un tope de memoria para que el stack completo quepa en una laptop de 16 GB:

- `mem_limit: 512m` por contenedor (`JAVA_MEM_LIMIT` en `.env` lo cambia para todos).
- `JAVA_TOOL_OPTIONS` (ancla `x-java-memory`; `JAVA_MEMORY_OPTIONS` en `.env` la reemplaza):
  `-XX:MaxRAMPercentage=60` (el heap sigue al límite del contenedor: unos 300 MB), `-XX:+UseSerialGC` (el recolector
  con menos sobrecosto para heaps chicos), `-Xss512k`, `-XX:ReservedCodeCacheSize=48m` y `-XX:MaxMetaspaceSize=160m`.

Sin esto, cada JVM dimensiona su heap con el 25 % de la memoria de la VM de Docker (unos 3,9 GB en una laptop de
16 GB) y no tiene apuro en recolectar: nueve servicios podían crecer sin tope. Medido con `docker stats` en el mismo
stack (los 9 servicios con PostgreSQL, TimescaleDB, RabbitMQ, Redis y Mailpit), después de correr
`e2e-building-isolation.sh`, `e2e-platform-roles.sh` y `e2e-frontend-contracts.sh`:

| Contenedor | Antes (sin límites) | Después (con límites) |
|---|---|---|
| `rumi-api-gateway` | 435 MiB | 282 MiB / 512 MiB |
| `rumi-billing-service` | 383 MiB | 280 MiB / 512 MiB |
| `rumi-building-service` | 375 MiB | 319 MiB / 512 MiB |
| `rumi-iam-service` | 451 MiB | 383 MiB / 512 MiB |
| `rumi-maintenance-service` | 276 MiB | 248 MiB / 512 MiB |
| `rumi-monitoring-service` | 311 MiB | 272 MiB / 512 MiB |
| `rumi-notification-service` | 354 MiB | 307 MiB / 512 MiB |
| `rumi-safety-service` | 330 MiB | 258 MiB / 512 MiB |
| `rumi-seismic-service` | 411 MiB | 327 MiB / 512 MiB |
| `mailpit` | 11 MiB | 12 MiB |
| `postgres` | 182 MiB | 182 MiB |
| `rabbitmq` | 161 MiB | 162 MiB |
| `redis` | 8 MiB | 6 MiB |
| `timescaledb` | 163 MiB | 162 MiB |
| **9 servicios Java** | **3326 MiB** | **2676 MiB** (tope: 4608 MiB) |
| **Infraestructura** | **525 MiB** | **524 MiB** |
| **Total** | **3851 MiB** | **3200 MiB** |

- Los 9 arrancan con 512 MB y las tres suites pasan sin reinicios ni `OOMKilled`; ningún servicio necesitó más.
- El más cercano al tope es `rumi-iam-service` (~75 %). Si un servicio se cae por memoria (`docker inspect -f
  '{{.State.OOMKilled}}' <contenedor>` da `true`), súbele el límite solo a él en un override, por ejemplo
  `mem_limit: 768m`, y anótalo aquí.
- Construye las imágenes de a una (`docker compose build <servicio>`): compilar varios proyectos Maven en paralelo
  es lo que agota la memoria de la laptop, no los servicios corriendo.
  
## Plataforma de Rumi: mensajería (T10e)

- **Correo (IAM).** `POST /api/v1/platform/communications/email` (multipart): un `PLATFORM_ADMIN` escribe a un usuario
  (`userId`) o a todos los activos de un rol (`role`), con un PDF opcional de hasta 5 MB. Exige `reason`, deja una
  entrada `PLATFORM_EMAIL_SENT` por destinatario sin el contenido y sale por Mailpit en local (SES en la nube).
- **SMS (Notification).** `POST /api/v1/platform/communications/sms/preview` con `{template, params?}` y luego
  `POST /api/v1/platform/communications/sms` con `{previewId, reason, confirm: true}`. Solo plantillas cerradas
  (`LATEST_EARTHQUAKE`, `DRILL_SCHEDULED`, `CHANNEL_TEST`), a los miembros con teléfono y consentimiento, con topes por
  envío (`PLATFORM_SMS_MAX_PER_SEND`, 200) y por hora (`PLATFORM_SMS_MAX_PER_HOUR`, 300). IAM registra
  `PLATFORM_SMS_SENT` con el motivo. El proveedor real de SMS sigue bloqueado por el plan gratuito de AWS: en la demo
  se usa el fake.
- `PLATFORM_SUPPORT` recibe `403` en las dos rutas, en el gateway y en el servicio.

`scripts/e2e-platform-messaging.sh` lo recorre de punta a punta (correo con PDF en Mailpit, plantillas de SMS,
auditoría, permisos y validaciones) e imprime una tabla servicio | endpoint | quién | esperado | obtenido:

```bash
cd rumi-backend/deploy
export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<al menos 8 caracteres>'
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
  PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10e docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-t10e bash scripts/e2e-platform-messaging.sh
COMPOSE_PROJECT_NAME=rumi-t10e docker compose down -v
```
## Contratos que pide el frontend: tanda F1

De `rumi-frontend/docs/backend-gaps.md` (rama `feature/backend-integration`):

| Endpoint | Servicio | Quién |
|---|---|---|
| `GET /api/v1/subscriptions?buildingId={id}` | Billing | Cualquier administrador del edificio (403 a un residente u otro edificio). La suscripción abierta y su historial, la más nueva primero: el frontend ya no la pierde al volver a iniciar sesión |
| `GET /api/v1/checklists/responses?buildingId={id}&from&to&limit` | Safety | Solo el administrador del edificio. Los checklists post-sismo de los residentes, el más nuevo primero (máx. 200) |
| `PUT /api/v1/evacuation-plans/{buildingId}` | Safety | Solo el administrador del edificio. Guarda una versión nueva del plan; `409` con `currentVersion` si la versión de la edición no es la vigente |
| `GET /api/v1/seismic-events?from&to` | Seismic | Ahora también para residentes (el gateway lo bloqueaba) |

El sign-in de IAM documenta en su OpenAPI el `403` de una cuenta suspendida, vencida o sin activar y los roles de
plataforma.

**Prueba de punta a punta.** `scripts/e2e-frontend-contracts.sh`:

```bash
cd rumi-backend/deploy
FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake   COMPOSE_PROJECT_NAME=rumi-f1 docker compose up --build -d
COMPOSE_PROJECT_NAME=rumi-f1 bash scripts/e2e-frontend-contracts.sh
COMPOSE_PROJECT_NAME=rumi-f1 docker compose down -v
```

**Volúmenes creados antes de F1:** aplica en `evacuationdb` el índice único de "Databases created before this change"
del README de `rumi-safety-service`.
