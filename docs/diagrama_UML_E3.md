# Diagrama de componentes · E3

![Diagrama UML de componentes E3](uml/diagrama_uml_e3.png)

Versión vectorial editable (draw.io): [`uml/diagrama_uml_e3.drawio.svg`](uml/diagrama_uml_e3.drawio.svg).

**Notación.** Cada interfaz se dibuja como un círculo (*lollipop*) unido al componente que la **provee**. Un semicírculo (*socket*) indica que un componente **requiere** esa interfaz. Cuando un componente provee y otro requiere la misma interfaz, se ve el ensamble *ball-and-socket*. Las flechas punteadas representan dependencias internas de ejecución dentro de un mismo nodo (como el enrutamiento interno de `Nginx` hacia `web` o la invocación de tareas Lambda desde las máquinas de estados).

## Interfaces

| Interfaz | La provee | La requiere | Qué viaja |
| --- | --- | --- | --- |
| `I_REST_API` | API Gateway & Authorizer | Frontend SPA | Peticiones HTTPS hacia `https://api.sofiaguerrero.me` validadas con JWT de Auth0 |
| `I_HTTP_Proxy` | Nginx Reverse Proxy | API Gateway | Tráfico HTTP reenviado hacia la EC2 con verificación de origen |
| `I_SSE_Stream` | Nginx Reverse Proxy (`web`) | Frontend SPA | Flujo continuo de eventos en tiempo real por Server-Sent Events (`Last-Event-ID`) |
| `I_InternalReservation (:8080)` | Nginx Reverse Proxy (`web`) | Funciones Lambda Saga | Llamadas privadas (`POST /internal/saga/reservations/`) restringidas por Security Group para reservar o liberar inventario |
| `I_DomainPersistence` | PostgreSQL (`Dominio & Ledger`) | `web`, `worker`, `connector` | Ciclos, ofertas, bids, estrategias, ledger inmutable de transacciones y auditoría |
| `I_OutboxQueue` | PostgreSQL (`Tabla Outbox`) | `web`, `connector`, `worker` | Mensajes pendientes (`negotiation-report`, `offer-*`), solicitudes de inicio de saga y eventos para el feed SSE |
| `I_AMQPMessaging` | RabbitMQ Broker (`city.TK3`, `market.TK3`) | `worker`, `connector`, Lambdas Saga | Consumo de colas del mercado/ciudad y publicación de mensajes con *publisher confirms* |
| `I_WalletAPI_v3` | Wallet Externa v3 | Funciones Lambda Saga, `worker` | Escrituras de swap (`POST /swaps`, `accept`, `cancel`), consultas (`GET /swaps/{id}`, `/balance`, `/statement`) y llaves públicas JWKS |
| `I_SagaOrchestration` | AWS Step Functions (Vendedor y Comprador) | `worker` (Outbox Relay), `connector` | Inicio de ejecuciones (`StartExecution` usando `idpk` como nombre) y reanudación por callback (`SendTaskSuccess` / `SendTaskFailure`) |
| `I_TaskTokenStore` | Task Token Store | Funciones Lambda Saga, `connector` | Persistencia y búsqueda de *task tokens* indexados por `idpk` o `swapId` antes de invocar la wallet |
| `I_SecretsProvider` | AWS Secrets Manager | Funciones Lambda Saga | API key de la wallet y token interno para el endpoint privado de reservas |
| `I_TelemetryIngestion` | New Relic APM & Infra | `EC2`, `AWS Serverless` | Métricas de latencia, uso de recursos, métricas de CloudWatch y logs correlacionados (`cycleId`, `swapId`, `idpk`) |
| `I_CloudAuditLog` | AWS CloudTrail (`energyshark-trail`) | `EC2`, `AWS Serverless` | Registro inmutable multi-región de llamadas a la API de AWS para auditoría de seguridad |
| `I_DockerRegistry` | AWS ECR (`energyshark-back-*`) | Docker Compose (EC2) | Descarga de imágenes Docker construidas para `web` y `connector` |
| `I_ServerlessMetrics` | AWS CloudWatch | AWS Serverless | Métricas de ejecución de Step Functions y funciones Lambda |
| `I_CloudWatchMetrics` | AWS CloudWatch | New Relic | Exportación de métricas de CloudWatch hacia los dashboards y alertas de New Relic |

## Explicación

**Las dos colas y la reanudación de sagas.** El `connector` en la EC2 sigue siendo la única pieza suscrita al broker del curso, ya que AWS Lambda no puede consumir directamente desde este RabbitMQ. Mantiene canales separados con confirmación manual para `city.TK3` y `market.TK3`. Además de validar reglas de recepción y aplicar eventos al ledger local una sola vez, cuando recibe un evento asíncrono de la wallet (`swap-proposed`, `swap-rejected`, `swap-settled`, `swap-expired`, `swap-cancelled`), consulta el *task token* guardado bajo `idpk` o `swapId` y llama a `SendTaskSuccess` o `SendTaskFailure` para despertar la ejecución correspondiente en Step Functions.

**Orquestación de swaps en Step Functions (AD7).** El ciclo de vida de un swap deja de estar repartido en consumidores y pasa a dos máquinas de estados *Standard* desplegadas como código: una para el rol de vendedor y otra para el de comprador. Cada ejecución usa el `idpk` como nombre único para evitar duplicados ante reintentos. Las máquinas delegan las llamadas HTTP a la wallet y publicaciones al broker a funciones Lambda con permisos mínimos, distinguiendo rechazos normales de negocio (como `SWAP_NOT_PROPOSED`) de fallos técnicos reintentables. Todo estado de espera incorpora timeouts explícitos y compensación (`CompensateReservation`) vía el endpoint interno en el puerto `8080` para garantizar que ninguna reserva quede retenida tras `closesAt`.

**Publicación confiable con Outbox (AD8).** Para eliminar el riesgo de doble escritura entre PostgreSQL y RabbitMQ o Step Functions, `web` y `connector` escriben en la misma transacción de base de datos tanto el cambio de estado de dominio como la fila en la tabla `outbox`. El `worker` opera como *relay*: lee las filas pendientes con bloqueo de concurrencia, publica hacia RabbitMQ exigiendo *publisher confirms* o invoca `StartExecution` en Step Functions, y marca el registro como enviado solo tras recibir confirmación. Si el broker o la red fallan, los mensajes permanecen intactos en PostgreSQL con su `msgId` e `idpk` originales hasta que el servicio se recupera.

**Panel en tiempo real (SSE) y observabilidad.** La misma tabla `outbox` y los registros de eventos alimentan el stream de Server-Sent Events expuesto a través de `Nginx` para usuarios autenticados, permitiendo reconexión sin pérdida de eventos mediante `Last-Event-ID`. En paralelo, toda la operación reporta trazas correlacionadas por `cycleId`, `swapId` e `idpk` hacia New Relic, donde están configuradas las cinco alertas críticas del nodo (`WALLET_SLOW`, `CONSUMER_STOPPED`, `LEDGER_DRIFT`, `SAGA_STUCK_FAILED` y `OUTBOX_BACKLOG`) documentadas en el runbook operacional.