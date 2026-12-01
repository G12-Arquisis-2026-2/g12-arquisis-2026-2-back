# Runbook Operacional - EnergyShark E3 (RDOC04)

## 1. Alerta: Wallet Lenta (`WALLET_SLOW`)
* **Qué significa:** El tiempo de respuesta (p95) de las llamadas HTTP hacia la wallet externa (`POST /transfer`, `GET /balance`) superó el umbral de ~2.5s–3.0s, poniendo en riesgo el timeout de los pasos de reserva y pago dentro de las sagas.
* **Dónde mirar primero:**
  1. Dashboard de observabilidad (panel de latencia externa / spans hacia wallet).
  2. Logs estructurados del backend filtrando por `cycleId` y `swapId` para identificar si la demora ocurre en la reserva inicial o en el pago final (`202 Accepted`).
* **Primera acción de mitigación:**
  1. Verificar en la consola de AWS Step Functions si las ejecuciones afectadas están reintentando automáticamente con backoff exponencial.
  2. Si la degradación persiste, ajustar en caliente el parámetro `spanSeconds` desde `/control` (RF04) para dar mayor margen antes del cierre del ciclo y evitar acumulación de bids tardíos.

---

## 2. Alerta: Consumidor Detenido (`CONSUMER_STOPPED`)
* **Qué significa:** El servicio `connector` dejó de procesar mensajes de las colas `city.{CODE}` y `market.{CODE}` durante una ventana de 20 minutos (1 ciclo completo) o perdió la conexión AMQP con el broker.
* **Dónde mirar primero:**
  1. Estado del contenedor en EC2 (`docker compose ps`) y logs del contenedor (`docker compose logs --tail=100 connector`).
  2. Pestaña **Auditoría (RF05)** en el frontend para descartar un bloqueo por mensajes malformados o `IDENTITY_MISMATCH` repetidos.
* **Primera acción de mitigación:**
  1. Reiniciar el contenedor del consumidor (`docker compose restart connector`) y confirmar en los logs que reconecta a RabbitMQ sin perder mensajes (los mensajes durables permanecen en cola).
  2. Verificar que la API `master` siga respondiendo con normalidad mientras el consumidor retoma la lectura.

---

## 3. Alerta: Ledger Desviado (`LEDGER_DRIFT`)
* **Qué significa:** Al cierre del ciclo, el balance registrado en la base de datos local de la ciudad no coincide (`abs(delta) > 0`) con el saldo real reportado por `GET /balance` en la wallet externa.
* **Consulta:** `SELECT max(abs(delta)) OR 0 FROM LedgerDelta` (evento propio de `CycleReconciliationJob`), umbral `> 0` durante 1 minuto.
* **Dónde mirar primero:**
  1. Logs de reconciliación filtrando por `cycleId` para identificar qué `swapId` o `idpk` generó la diferencia.
  2. Consola de AWS Step Functions buscando ejecuciones del `cycleId` que hayan terminado en estado `FAILED` o con compensación incompleta.
  3. Pestaña **Auditoría (RF05)** para verificar que ningún mensaje duplicado (`idpk`) haya mutado dos veces el estado.
* **Primera acción de mitigación:**
  1. Ejecutar el proceso/endpoint de reconciliación contra `GET /balance` para sincronizar el saldo local con la fuente de verdad de la wallet antes de emitir el `negotiation-report`.
  2. Si hay una compensación pendiente en Step Functions, verificar el estado del `transfer` en la wallet para evitar doble reembolso.

---

## 4. Alerta: Saga Atascada o Fallando (`SAGA_STUCK_FAILED`)
* **Qué significa:** Al menos una ejecución de `energyshark-saga-vendedor` o `energyshark-saga-comprador` terminó en `Falla` (`ExecutionsFailed`) o por timeout (`ExecutionsTimedOut`) en los últimos 5 minutos. Un rechazo de negocio (`Rechazado`) no cuenta: termina en éxito. Cada estado que espera tiene timeout (máximo 20 minutos), así que una saga atascada termina como falla o compensación y entra en esta alerta.
* **Consulta:** `SELECT sum(aws.states.ExecutionsFailed) + sum(aws.states.ExecutionsTimedOut) FROM Metric WHERE aws.states.StateMachineArn LIKE '%:stateMachine:energyshark-saga-%' FACET aws.states.StateMachineArn`, umbral `> 0` durante 5 minutos. Los nombres de métrica y del atributo del ARN son un supuesto de la integración CloudWatch de New Relic: confirmarlos en el Data Explorer.
* **Dónde mirar primero:**
  1. Consola de **AWS Step Functions** $\rightarrow$ filtrar ejecuciones por estado `Failed` o `Running` y abrir el grafo visual de estados.
  2. Copiar el `swapId` / `cycleId` / `idpk` del input de la ejecución y buscar la traza exacta en los logs estructurados del backend (`StructuredLogger`).
* **Primera acción de mitigación:**
  1. Distinguir si el fallo es un rechazo normal de negocio (ej. `SWAP_NOT_PROPOSED` en el comprador) o un error técnico de integración/timeout.
  2. Si quedó una reserva bloqueada sin completar el pago, verificar que la rama de compensación (estado `Compensar`) se haya ejecutado correctamente; de lo contrario, liberar la reserva manualmente o mediante reintento idempotente con el mismo `idpk`.

---

### 5. Alerta: Outbox con atraso (`OUTBOX_BACKLOG`)
- **Tiempo de detección objetivo:** ≤ 30 segundos.
- **Canal de aviso:** Email / Slack (New Relic Workflow) y panel Actividad en Vivo (Feed SSE).
- **1) Qué significa:** Existen mensajes en la tabla `outbox` pendientes de publicación hacia RabbitMQ (`market.{CODE}` o colas de ciudades pares) con una antigüedad superior a 30–45 segundos.
- **2) Dónde mirar primero:**
  - En PostgreSQL, revisar las filas pendientes más antiguas (`SELECT id, routing_key, status, created_at FROM outbox WHERE status = 'pending' ORDER BY created_at ASC LIMIT 10;`) y correlacionar por `cycleId`, `swapId` e `idpk`.
  - Revisar estado y logs del contenedor **`connector`**: `docker compose ps connector` y `docker compose logs --tail=100 connector` (verificar errores de conexión AMQP o HTTP contra `/events/outbox`).
- **3) Primera acción de mitigación:**
  - Verificar conectividad del contenedor **`connector`** con el broker RabbitMQ y reiniciar el worker si quedó bloqueado: `docker compose restart connector`.
  - Confirmar en logs que `connector` retome el polling de `GET /events/outbox` y marque los envíos como `sent` en `POST /events/outbox/{id}` dentro de la meta de recuperación (≤ 60s).

---

## 6. Endpoint privado de reserva de saga
* **Estado inicial:** `SAGA_RESERVATION_ENABLED` y `SAGA_START_ENABLED` deben permanecer en `false` hasta configurar y probar el acceso privado. Habilitar solo el inicio de saga sin la reserva deja la ejecución en fallo.
* **Configuración requerida:** guardar el valor compartido únicamente en Secrets Manager; configurar `SAGA_RESERVATION_SECRET_ID` y `AWS_REGION` en Rails, y `rails_internal_url`, subnets privadas y Security Groups en Terraform. No agregar el valor del secreto a variables versionadas, `.env` ni imágenes.
* **Red:** `RAILS_INTERNAL_URL` debe apuntar a Rails por la red privada en TCP/8080. El listener público de Nginx devuelve 404 para `/internal/saga/reservations/`; el Security Group de EC2 debe permitir 8080 solo desde los Security Groups de las Lambdas de reserva y compensación. Las subnets Lambda necesitan salida a Secrets Manager, mediante NAT o VPC endpoint.
* **Activación:** primero provisionar el secreto y conectividad, habilitar `SAGA_RESERVATION_ENABLED` en Rails y Terraform, validar reserva/compensación idempotentes en un entorno controlado y recién entonces habilitar `SAGA_START_ENABLED`.
* **Si falla una operación:** buscar los logs estructurados `saga_reservation_created`, `saga_reservation_adopted`, `saga_compensated` o `saga_compensation_failed` por `cycleId`, `swapId` e `idpk`. No editar `reserved_quantity` ni liberar manualmente una reserva sin verificar el estado del bid, la intención del swap y la ejecución de Step Functions; un reintento debe usar el mismo `bidIdpk`.