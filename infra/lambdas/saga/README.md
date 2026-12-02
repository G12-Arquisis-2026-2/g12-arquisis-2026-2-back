# Lambdas de la saga AD7

Las funciones comparten `handler.rb` y se empaquetan para Ruby 3.3 ejecutando `bash build.sh` desde este directorio. El artefacto `dist/saga.zip` no se versiona; Terraform lo consume para desplegar las funciones.

| Nombre de Lambda | Handler | Máquina | Uso |
| --- | --- | --- | --- |
| `energyshark-reservar` | `handler.reservar` | vendedor | Con `SAGA_RESERVATION_ENABLED=true`, reserva la energía con `POST /internal/saga/reservations/reserve` en Rails; un rechazo de negocio (4xx con `reserved: false`) vuelve como resultado, no como error. Sin el flag (modo local) solo devuelve el `proposalIdpk`, porque `SellMarketBidJob` ya reservó. |
| `energyshark-proponer` | `handler.proponer` | vendedor | Persiste el task token antes de `POST /swaps`; espera `swap-proposed` en 202 o completa el callback con la respuesta en 200. |
| `energyshark-avisar` | `handler.avisar` | vendedor | Guarda el task token de cierre y le pide a Rails el `bid-accepted` con `POST /internal/saga/bid-accepted`; Rails lo deja en el outbox y el connector lo publica (G04). La Lambda no publica al broker. En modo local Rails ya lo encoló al procesar `swap-proposed`, y la Lambda solo espera. Luego espera el evento terminal. |
| `energyshark-cancelar` | `handler.cancelar` | vendedor | Persiste el token antes de `POST /swaps/{swapId}/cancel`. |
| `energyshark-compensar` | `handler.compensar` | vendedor | Con `SAGA_RESERVATION_ENABLED=true`, libera la reserva con `POST /internal/saga/reservations/compensate`. En modo local no hace nada: Rails libera con `swap-cancelled`/`swap-expired`/`swap-rejected` o `StuckSwapsCleanupJob`. |
| `energyshark-verificar` | `handler.verificar` | comprador | Verifica firma ES256 y claims del token del swap contra JWKS; usa timeout de 2 s al abrir y 3 s al leer. |
| `energyshark-revisar-plazo` | `handler.revisar_plazo` | comprador | Decide si alcanza a aceptar: `eligible` solo si ahora + `WALLET_LATENCY_SECONDS` (5 por omisión) es anterior a `expiresAt` y a `closesAt`. No llama a nadie. |
| `energyshark-aceptar` | `handler.aceptar` | comprador | Persiste el token antes de `POST /swaps/{swapId}/accept`; mantiene la misma clave idempotente en todos los intentos. |
| `energyshark-reconciliar` | `handler.reconciliar` | ambas | Consulta `GET /swaps/{swapId}` con reintentos acotados para 429, 502/503/504 y fallas de red; devuelve status HTTP y status del swap. |

Las funciones leen la tabla `energyshark-task-tokens`, con clave primaria `token_key` y TTL `expires_at`. Proponer indexa por `proposalIdpk`; avisar guarda alias por `swapId` y `proposalIdpk` antes de notificar; aceptar guarda alias por `acceptIdpk` y `swapId`; cancelar guarda alias por `cancelIdpk` y `swapId`. `AvisarYEsperarCierre` combina el aviso y la espera en una tarea callback: registrar el token antes de pedir el `bid-accepted` a Rails evita que una aceptación rápida llegue antes de que exista el token. El consumer debe buscar los eventos `swap-settled`, `swap-cancelled` y `swap-expired` por `swapId`, y los eventos `swap-proposed` y `swap-rejected` por `data.idpk` (con fallback a `swapId` para el rechazo de una operación ya propuesta).

Las Lambdas emiten logs JSON `saga.task` correlacionables por `cycleId`, `swapId` e `idpk`. Los task tokens, API keys y tokens de swap no se incluyen en esos registros.

La respuesta 202 deja el callback pendiente; 200 completa el token con el JSON de la wallet. Los 429 se reintentan dentro de la tarea respetando `Retry-After` hasta 20 s (si piden más, la máquina espera con su Retry de `Wallet429`); las fallas transitorias restantes se propagan para que Step Functions aplique el backoff. Los errores `IDEMPOTENCY_MISMATCH`, 401 y 404 no se reintentan.

### Configuración

- `WALLET_URL`: URL base de la wallet, terminada en `/v1`.
- `WALLET_API_KEY_SECRET_ID`: ARN del secreto con la API key (texto plano o JSON con `api_key`).
- `RAILS_INTERNAL_URL`, `SAGA_RESERVATION_SECRET_ID` y `SAGA_RESERVATION_ENABLED`: endpoint interno de Rails (listener 8080). Lo usan reservar, compensar y avisar (con el flag encendido, Terraform pone esas tres en la VPC); avisar no publica al broker: Rails encola `bid-accepted` en el outbox (G04). Con el flag apagado, las tres funcionan en modo local.
- `TASK_TOKENS_TABLE`: nombre de la tabla DynamoDB.
- `TASK_TOKEN_TTL_SECONDS`: retención mínima de los registros de espera; los timeouts de Step Functions siguen siendo el límite efectivo.
- `CITY_ID`: obligatorio; código de la ciudad. No tiene fallback en Terraform.

Los inputs deben incluir los identificadores y datos que el flujo necesita. La tarea de reservar devuelve `proposalIdpk` y los datos del bid; verificar devuelve `acceptIdpk`. Las claves se guardan antes de las escrituras a la wallet y los task tokens nunca se escriben en logs.
