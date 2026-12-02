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
* **Qué significa:** El servicio `connector` dejó de procesar mensajes de las colas `city.{CODE}` y `market.{CODE}` durante una ventana de 10 minutos (medio ciclo) o perdió la conexión AMQP con el broker.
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

## 4. Alerta: Saga atascada o fallando (`SAGA_STUCK_FAILED`)
- **Condición y métricas confirmadas (CloudWatch / Step Functions en New Relic):**
  - `aws.states.ExecutionsFailed > 0`
  - `aws.states.ExecutionsTimedOut > 0`
  - `aws.states.ExecutionsAborted > 0`
  - Ejecuciones en estado `RUNNING` que superan el tiempo límite (`closesAt + 60s`).
- **Umbral / Ventana / Detección / Canal:** `> 0` ejecuciones fallidas o abiertas `> 60s` tras `closesAt` | Ventana `1 min` | Detección `≤ 1 min` | Email + Feed SSE.
- **1) Qué significa:** Una máquina de estados de AWS Step Functions (orquestadora del swap P2P) terminó en error (`FAILED` / `TIMED_OUT`), ejecutó una compensación por fallo o quedó detenida esperando respuesta de la wallet o del broker más allá del cierre del ciclo.
- **2) Dónde mirar primero:**
  - Buscar el `swapId`, `cycleId` e `idpk` en los logs estructurados de New Relic (`level:ERROR` o `service:city-backend`).
  - Abrir la ejecución exacta por `executionArn` (o filtrando por nombre con `swapId`) en la consola de **AWS Step Functions** e inspeccionar el grafo visual de estados y el payload de entrada/salida del paso en rojo.
- **3) Primera acción de mitigación:**
  - Confirmar en el historial de eventos de Step Functions si la rama de compensación revirtió la reserva local.
  - Si quedó una ejecución abierta por timeout externo de la wallet, verificar el estado final de la transferencia en `GET /transfers/:id` y cerrar/conciliar el swap en el ledger antes del reporte de cierre.


## 5. Alerta: Outbox con atraso (`OUTBOX_BACKLOG`)
- **Condición / Umbral / Ventana / Detección / Canal:** Antigüedad de la fila pendiente más antigua en `outbox_messages` `> 30s` (máx. `45s`) | Ventana `30 seg` | Detección `≤ 30 seg` | Email + Feed SSE.
- **1) Qué significa:** Existen mensajes persistidos en la tabla **`outbox_messages`** pendientes de ser publicados hacia RabbitMQ (`market.{CODE}` o colas de ciudades pares) por más de 30 segundos.
- **2) Dónde mirar primero:**
  - Consultar directamente en PostgreSQL las filas pendientes más antiguas:
    ```sql
    SELECT id, event_type, routing_key, status, created_at
    FROM outbox_messages
    WHERE status = 'pending'
    ORDER BY created_at ASC
    LIMIT 10;
    ```
  - Revisar estado y logs del contenedor **`connector`**: `docker compose ps connector` y `docker compose logs --tail=100 connector` (verificar errores de conexión AMQPS con el broker o fallos HTTP al consultar `GET /events/outbox`).
- **3) Primera acción de mitigación:**
  - Verificar conectividad de red entre **`connector`** y RabbitMQ y reiniciar el worker despachador si quedó bloqueado:
    ```bash
    docker compose restart connector
    ```
  - Confirmar en los logs que `connector` retoma el ciclo de lectura de `GET /events/outbox` y marca los registros en `outbox_messages` como enviados (`POST /events/outbox/{id}`) dentro de la meta de recuperación (`≤ 60s`).

---

## 6. Endpoint privado de reserva de saga
* **Estado inicial:** `SAGA_RESERVATION_ENABLED` y `SAGA_START_ENABLED` deben permanecer en `false` hasta configurar y probar el acceso privado. Habilitar solo el inicio de saga sin la reserva deja la ejecución en fallo.
* **Configuración requerida:** guardar el valor compartido únicamente en Secrets Manager; configurar `SAGA_RESERVATION_SECRET_ID` y `AWS_REGION` en Rails, y `rails_internal_url`, subnets privadas y Security Groups en Terraform. No agregar el valor del secreto a variables versionadas, `.env` ni imágenes.
* **Red:** `RAILS_INTERNAL_URL` debe apuntar a Rails por la red privada en TCP/8080. El listener público de Nginx devuelve 404 para `/internal/saga/reservations/`; el Security Group de EC2 debe permitir 8080 solo desde los Security Groups de las Lambdas de reserva y compensación. Las subnets Lambda necesitan salida a Secrets Manager, mediante NAT o VPC endpoint.
* **Activación:** primero provisionar el secreto y conectividad, habilitar `SAGA_RESERVATION_ENABLED` en Rails y Terraform, validar reserva/compensación idempotentes en un entorno controlado y recién entonces habilitar `SAGA_START_ENABLED`.
* **Si falla una operación:** buscar los logs estructurados `saga_reservation_created`, `saga_reservation_adopted`, `saga_compensated` o `saga_compensation_failed` por `cycleId`, `swapId` e `idpk`. No editar `reserved_quantity` ni liberar manualmente una reserva sin verificar el estado del bid, la intención del swap y la ejecución de Step Functions; un reintento debe usar el mismo `bidIdpk`.