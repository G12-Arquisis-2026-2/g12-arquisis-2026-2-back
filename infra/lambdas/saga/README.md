# Lambdas de la saga AD7

Las funciones comparten `handler.rb` y se empaquetan para Ruby 3.3 ejecutando `bash build.sh` desde este directorio. El artefacto `dist/saga.zip` no se versiona; Terraform lo consume para desplegar las funciones.

| Nombre de Lambda | Handler | Uso |
| --- | --- | --- |
| `energyshark-reservar` | `handler.reservar` | Reserva la oferta local por `bidIdpk` mediante el endpoint Rails autenticado; devuelve los campos que consume Proponer. |
| `energyshark-compensar` | `handler.compensar` | Libera una reserva local por `bidIdpk` y devuelve el `remaining` real después de escribir el `offer-updated` al outbox. |
| `energyshark-proponer` | `handler.proponer` | Persiste el task token antes de `POST /swaps`; espera `swap-proposed` en 202 o completa el callback con la respuesta en 200. |
| `energyshark-avisar` | `handler.avisar` | Guarda el task token de cierre antes de publicar `bid-accepted`; luego espera el evento terminal. |
| `energyshark-cancelar` | `handler.cancelar` | Persiste el token antes de `POST /swaps/{swapId}/cancel`. |
| `energyshark-aceptar` | `handler.aceptar` | Persiste el token antes de `POST /swaps/{swapId}/accept`; mantiene la misma clave idempotente en todos los intentos. |
| `energyshark-verificar` | `handler.verificar` | Verifica firma ES256 y claims del token del swap contra JWKS; usa timeout de 2 s al abrir y 3 s al leer. |
| `energyshark-reconciliar` | `handler.reconciliar` | Consulta `GET /swaps/{swapId}` con reintentos acotados para 429, 502/503/504 y fallas de red; devuelve status HTTP y status del swap. |

Las funciones leen la tabla `energyshark-task-tokens`, con clave primaria `token_key` y TTL `expires_at`. Proponer indexa por `proposalIdpk`; avisar guarda alias por `swapId` y `proposalIdpk` antes de notificar; aceptar guarda alias por `acceptIdpk` y `swapId`; cancelar guarda alias por `cancelIdpk` y `swapId`. `AvisarYEsperarCierre` combina la publicación y espera en una tarea callback: registrar el token antes de publicar evita que una aceptación rápida llegue antes de que exista el token. El consumer debe buscar los eventos `swap-settled`, `swap-cancelled` y `swap-expired` por `swapId`, y los eventos `swap-proposed` y `swap-rejected` por `data.idpk` (con fallback a `swapId` para el rechazo de una operación ya propuesta).

Las Lambdas emiten logs JSON `saga.task` correlacionables por `cycleId`, `swapId` e `idpk`. Los task tokens, API keys y tokens de swap no se incluyen en esos registros.

La respuesta 202 deja el callback pendiente; 200 completa el token con el JSON de la wallet. Los 429 se reintentan dentro de la tarea respetando `Retry-After`; las fallas transitorias restantes se propagan para que Step Functions aplique el backoff. Los errores `IDEMPOTENCY_MISMATCH`, 401 y 404 no se reintentan.

### Configuración

- `WALLET_URL`: URL base de la wallet, terminada en `/v1`.
- `WALLET_API_KEY_SECRET_ID`: ARN del secreto con la API key (texto plano o JSON con `api_key`).
- `BROKER_SECRET_ID`: ARN de un secreto JSON con `url` y `exchange` para RabbitMQ.
- `RAILS_INTERNAL_URL`: URL privada de Rails; no debe apuntar al dominio público/API Gateway.
- `SAGA_RESERVATION_SECRET_ID`: ARN del secreto compartido que autoriza las operaciones de reserva y compensación.
- `SAGA_RESERVATION_ENABLED`: flag de reserva/compensación; permanece `false` hasta que estén listos el secreto y el acceso privado Lambda→EC2.
- `TASK_TOKENS_TABLE`: nombre de la tabla DynamoDB.
- `TASK_TOKEN_TTL_SECONDS`: retención mínima de los registros de espera; los timeouts de Step Functions siguen siendo el límite efectivo.
- `CITY_ID`: ciudad que publica `bid-accepted`.

Los inputs deben incluir los identificadores y datos que el flujo necesita. La tarea de reservar devuelve `proposalIdpk` y los datos del bid; verificar devuelve `acceptIdpk`. Las claves se guardan antes de las escrituras a la wallet y los task tokens nunca se escriben en logs.

Reservar y compensar envían solo el `bidIdpk` persistido en Rails. Las operaciones y sus respuestas quedan guardadas en la fila del bid para que una repetición no duplique la reserva, su liberación ni los mensajes de outbox. Si falta inventario, Rails escribe `bid-rejected` al outbox y la Lambda devuelve `reserved: false`; la ASL termina por `Falla`. Un error técnico en Reservar pasa por Compensar para liberar una reserva cuyo resultado haya quedado ambiguo. Compensar solo termina como cancelada si Rails confirma `compensated: true`; de lo contrario, la ASL termina en `Falla`.

El endpoint es `POST /internal/saga/reservations/{reserve|compensate}` y exige `X-Saga-Internal-Secret`. El Nginx público devuelve 404 para esa ruta. Al habilitar `saga_reservation_enabled`, Terraform conecta únicamente las Lambdas `reservar` y `compensar` a las subnets/SG configurados y agrega ingress TCP/8080 al SG de Rails desde esos SG. Las subnets deben tener ruta a EC2 y salida a Secrets Manager mediante NAT o VPC endpoint; los SG deben permitir el tráfico de salida correspondiente. No se aplica ni despliega esta configuración automáticamente.

Terraform requiere `rails_internal_url`, `saga_reservation_subnet_ids`, `saga_reservation_security_group_ids` y `rails_security_group_id` solo para habilitar las operaciones; sus valores vacíos por defecto mantienen el plan desactivado. La política IAM de acceso VPC para Lambda también se adjunta solo al activar el flag. El Security Group existente de EC2 debe permitir exclusivamente TCP/8080 desde los SG de estas Lambdas; revisa y elimina cualquier regla pública preexistente por fuera de este módulo.

Reservar/Compensar tienen timeout Lambda de 40 s y timeout de tarea Step Functions de 45 s. El peor caso configurado del cliente es ~26 s (5 s para el secreto + dos solicitudes de 10 s + 1 s de pausa), dejando margen para inicialización y respuesta antes del timeout de Step Functions.

Rails y las Lambdas leen el mismo secreto directamente desde Secrets Manager mediante `SAGA_RESERVATION_SECRET_ID`; Rails lo mantiene en memoria por cinco minutos. El rol de EC2 y el de las Lambdas necesitan permiso de lectura limitado a ese secreto. La imagen del web recibe el ARN, no el valor.
