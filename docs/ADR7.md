# ADR9: Orquestación de swaps con Step Functions

## Contexto

En la E2, el ciclo de vida de un swap se reparte entre el consumer RabbitMQ, los jobs de Rails y las llamadas a la wallet. El flujo funciona, pero sus pasos, esperas, reintentos y compensaciones quedan distribuidos en código y son difíciles de inspeccionar durante una falla. La E3 exige que cada operación se pueda seguir de punta a punta, sin cambiar el protocolo v3, la mecánica del mercado ni la autoridad de la wallet.

Un swap puede esperar eventos de la wallet durante un ciclo de 20 minutos. Si el proceso que inició una llamada cae mientras espera, la operación debe poder reanudarse; si el evento no llega, la espera debe terminar y liberar las reservas locales. La integración debe además tolerar mensajes duplicados, respuestas tardías y errores transitorios sin repetir efectos en la wallet.

## Fuerzas

- **Flujo observable:** cada paso, espera, error y compensación debe poder inspeccionarse por ejecución.
- **Sin cambios al contrato v3:** se conservan los mensajes, endpoints, códigos de error y límites de la E2.
- **Wallet como autoridad:** el ledger local sigue siendo una proyección aplicada por el consumer; no se mueve a la máquina de estados.
- **Idempotencia:** cada reintento de una escritura a la wallet usa la misma `Idempotency-Key`, persistida antes de la primera llamada.
- **Sin carreras de eventos:** el task token debe persistirse antes de llamar a la wallet, porque un evento puede llegar mientras la llamada aún está en curso.
- **Cierre acotado:** toda espera tiene timeout; al cierre del ciclo no deben quedar ejecuciones abiertas ni reservas locales retenidas.
- **Despliegue reversible:** las nuevas ejecuciones se habilitan detrás de un feature flag y se prueban gradualmente, un ciclo a la vez.

## Alternativas consideradas

1. **Orquestar vendedor y comprador en dos máquinas Standard de Step Functions, con Lambdas para las operaciones externas y callback por task token.**
   - *Pro:* el flujo y sus transiciones quedan visibles; los retries, catches y timeouts tienen un lugar explícito; las tareas pueden esperar sin mantener un proceso de Rails ocupado.
   - *Contra:* agrega AWS, permisos IAM, Lambdas y almacenamiento de tokens; las llamadas al consumer y a Step Functions deben correlacionarse y observarse.
2. **Mantener la coreografía de E2 en RabbitMQ y Rails, agregando más estados y jobs.**
   - *Pro:* reutiliza el runtime actual y no agrega servicios de orquestación.
   - *Contra:* el estado del swap seguiría repartido entre colas, base de datos y jobs; sería más difícil ver una ejecución completa y asegurar timeout y compensación uniformes.
3. **Una sola máquina de estados para ambos roles.**
   - *Pro:* menos recursos de Step Functions que desplegar.
   - *Contra:* mezcla flujos con responsabilidades y compensaciones distintas, y multiplica las ramas condicionales. Dos máquinas hacen explícita la diferencia entre aceptar una compra y cumplir una venta.

Para almacenar los task tokens se consideran:

1. **DynamoDB con TTL:** almacén durable y administrado, consultable por la identidad del evento que reanuda la espera. Requiere permisos adicionales y el TTL es limpieza eventual, no un mecanismo de timeout.
2. **PostgreSQL:** reutiliza la base existente, pero añade consultas concurrentes del consumer a la base de Rails y acopla el callback a su disponibilidad y esquema.
3. **Solo el historial de Step Functions:** evita otro almacenamiento, pero no ofrece al consumer una búsqueda directa y durable del task token por el identificador de un evento entrante.

## Decisión

Se opta por la alternativa 1 y por DynamoDB con TTL para los task tokens.

Se despliegan dos máquinas **Standard**: una para el rol vendedor y otra para el comprador. Cada ejecución representa una operación y recibe como nombre el `idpk` del mensaje iniciador, según AD8. La selección de estrategia y oferta permanece fuera de la saga.

Los flujos son:

- **Vendedor:** reservar energía localmente; proponer el swap a la wallet; avisar al comprador; esperar el evento de cierre; reconciliar el ledger; y terminar liquidado o cancelar y compensar la reserva cuando corresponda.
- **Comprador:** verificar el token del swap; comprobar la ventana de tiempo; aceptar el swap; reconciliar el ledger; y terminar liquidado o rechazado, incluyendo el rechazo funcional `SWAP_NOT_PROPOSED` cuando aplique.

Las tareas que esperan confirmación usan el patrón callback de Step Functions. Antes de llamar a la wallet, la tarea persiste el task token y la identidad necesaria para encontrarlo. El consumer sigue consumiendo RabbitMQ y aplicando cada evento al ledger una sola vez (AD5); después busca el token y llama a `SendTaskSuccess` o `SendTaskFailure`. La búsqueda usa `data.idpk` para `swap-proposed` y `swap-rejected`, y `swapId` para `swap-settled`, `swap-cancelled` y `swap-expired`. La tabla conserva los tokens solo hasta su expiración; el timeout de la espera lo impone la máquina, no el TTL.

Las Lambdas llaman a la wallet por HTTP y publican los mensajes que les corresponden. La política de respuesta distingue:

- `202`: esperar el evento correspondiente mediante callback.
- `200`: continuar según el estado devuelto por la wallet.
- `429`: reintentar respetando `Retry-After` y reutilizando la misma `Idempotency-Key`.
- `502`, `503` y `504`: reintentar con backoff y la misma `Idempotency-Key`.
- `422 IDEMPOTENCY_MISMATCH`, `401` y `404`: no reintentar automáticamente; propagar el error al manejo explícito de la saga.

La reserva y compensación local se ejecutan mediante un endpoint interno autenticado de Rails, no mediante una conexión Lambda→PostgreSQL. El endpoint recibe solo el `bidIdpk`, bloquea el bid/oferta y persiste las respuestas de ambas operaciones en `market_bids.saga_reservation`, para que un reintento devuelva el mismo resultado sin duplicar efectos. La reserva sigue el modelo E2: incrementa `reserved_quantity`; el `remaining` de inventario se consume al liquidar, y la oferta publica lo disponible (`remaining - reserved_quantity`). Una reserva insuficiente encola `bid-rejected` en la misma transacción y la ASL actual sigue su ruta `Falla`. La compensación libera la reserva y encola `offer-updated` atómicamente.

El endpoint requiere un secreto compartido almacenado en Secrets Manager y se habilita con `SAGA_RESERVATION_ENABLED` (por defecto `false`). Rails y Lambda leen el secreto en runtime usando `SAGA_RESERVATION_SECRET_ID`; Rails lo cachea por cinco minutos. El Nginx público devuelve 404 para la ruta, mientras el listener privado separado requiere que el Security Group solo permita TCP/8080 desde el Security Group de las Lambdas. Antes de activar la bandera, infraestructura debe configurar la ruta privada Lambda→EC2; no se debe dirigir la Lambda al dominio público/API Gateway.

Cada estado de espera tiene un timeout y una ruta de error o compensación que deja la operación en un estado terminal y libera las reservas locales que ya no correspondan. Los reintentos de tareas no generan nuevas claves de idempotencia. Los tokens y secretos no se escriben en logs; los roles solo reciben los permisos necesarios para sus tareas y callbacks.

## Justificación

- Step Functions ofrece un historial por operación que permite inspeccionar qué paso falló sin reconstruir el flujo a partir de varios jobs y colas.
- Las dos máquinas representan los procesos diferentes de vendedor y comprador sin cambiar el protocolo ni concentrar toda la lógica de mercado en una definición condicional.
- El callback permite esperar eventos sin dejar un worker ocupado. Persistir primero el token evita perder una respuesta rápida de la wallet.
- El consumer mantiene la responsabilidad ya existente de procesar los eventos y actualizar el ledger una sola vez; la orquestación no convierte el ledger local en autoridad.
- Los timeouts explícitos evitan esperas indefinidas. El TTL limita la retención de tokens vencidos, pero no sustituye el control de timeout de Step Functions.
- Los retries con la misma clave mantienen la idempotencia frente a fallas de red y respuestas transitorias de la wallet.

## Consecuencias

- **Positivas:** las ejecuciones, esperas, fallas y compensaciones quedan visibles; se puede medir su duración y correlacionar el historial con `cycleId`, `swapId` e `idpk`.
- **Negativas:** el sistema depende de Step Functions, Lambda y DynamoDB, además de la configuración de red, roles y permisos correspondientes. Un fallo de integración puede dejar la operación esperando hasta que venza su timeout.
- **Riesgos y mitigaciones:** el TTL puede eliminar elementos después de su hora de expiración, no exactamente en ella; por eso cada estado de espera tiene su propio timeout y la máquina gestiona la compensación. La activación gradual detrás del flag permite volver al flujo anterior si una ejecución real no se completa correctamente.
- **Fuera de alcance:** no se cambia la semántica del protocolo v3, la estrategia de mercado, la autoridad de la wallet, ni el mecanismo de publicación durable del outbox definido por AD8.

## Estimación de costo

Para una estimación inicial se presupuestan **16 transiciones Standard por ejecución** como promedio de planificación para cualquiera de los dos roles, incluyendo estados de control, pero sin reintentos. Se debe reemplazar este supuesto por el promedio observado en las métricas una vez desplegadas las definiciones. Con `N` ejecuciones por ciclo, 72 ciclos diarios y el precio de referencia de USD 0,025 por cada 1.000 transiciones:

`costo mensual ≈ 16 × N × 72 × 30 ÷ 1.000 × USD 0,025`

Para una ejecución por ciclo, el estimado bruto de Step Functions es **USD 0,86 al mes**. No incluye Lambda, DynamoDB, CloudWatch, transferencias, reintentos ni descuentos de nivel gratuito; el costo real se revisa con las métricas y las alertas de presupuesto de AWS.

## Objetivos medibles por ciclo

Las métricas se calculan sobre las ejecuciones del ciclo y se correlacionan por `cycleId`:

1. **Resolución antes del cierre:** al menos el 95 % de las ejecuciones iniciadas llega a un estado terminal (liquidado, rechazado, cancelado o expirado) antes de `closesAt`.
2. **Espera sin timeout:** al menos el 99 % de los callbacks de wallet recibe su evento antes del timeout configurado para esa espera.
3. **Cierre limpio:** 60 segundos después de `closesAt`, hay cero ejecuciones abiertas de ese ciclo y cero reservas locales no liquidadas o no liberadas.

Los porcentajes se calculan como numerador dividido por el total de ejecuciones o esperas aplicables al ciclo; el tercer objetivo se verifica con la métrica de ejecuciones activas y el ledger local.
