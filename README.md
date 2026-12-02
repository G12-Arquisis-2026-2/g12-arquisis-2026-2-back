# EnergyShark · Backend de Tokyo-3 (TK3) · Entrega 3

Backend del nodo de la ciudad **Tokyo-3 (TK3)** para EnergyShark (IIC2173, 2026-2). En la E2 (protocolo v3), el nodo compra y vende energía directamente con otras ciudades. La wallet de la central actúa como escrow: custodia créditos (`CR`) y energía (`KWH`), y liquida cada swap en una sola transacción.
En la E3, el ciclo de vida de cada swap se ejecuta como una saga en **AWS Step Functions** (una máquina para vendedor y otra para comprador, con tareas Lambda), todos los mensajes que nacen de un cambio de estado salen por un **outbox**, el panel tiene un **feed en tiempo real por SSE** y la infraestructura está descrita con **Terraform** y revisada con **Prowler**.

- API en producción: https://api.sofiaguerrero.me
- Frontend: repositorio aparte (React + Vite), publicado en S3 + CloudFront

## Repositorio de contratos

Los schemas de los mensajes y el OpenAPI de la API viven en el repositorio de contratos: [G12-Arquisis-2026-2/IIC2173-2026-2-G12-contratos](https://github.com/G12-Arquisis-2026-2/IIC2173-2026-2-G12-contratos)

Contexto compartido para agentes: ver [`agents.md`](https://github.com/G12-Arquisis-2026-2/IIC2173-2026-2-G12-contratos/blob/main/agents.md) en ese repositorio.

## Arquitectura

| Componente | Qué hace |
| --- | --- |
| `connector` (Ruby + Bunny) | Única conexión al broker. Consume `city.TK3.q` (central, otras ciudades y eventos de la wallet) y `market.TK3` (feed de ofertas), cada una en su propio canal. Valida el envelope y el `user_id`, responde ACK/NACK, reenvía a la API y publica lo que la API deja en el outbox |
| `web` (Rails 8, modo API) | Ledger, ciclos, auditoría, cliente de la wallet y estrategia de mercado. Expone la API JSON para el frontend. Los jobs corren con Solid Queue dentro de Puma |
| `db` (PostgreSQL 15) | Base de datos del nodo |
| Step Functions (`energyshark-saga-vendedor`, `energyshark-saga-comprador`) | Orquestan cada swap hasta un estado terminal explícito: Liquidado, Rechazado, Cancelado (compensado) o Falla |
| 9 Lambdas (`energyshark-*`) | Tareas de la saga: reservar, proponer, avisar, cancelar, compensar, reconciliar, verificar, revisar-plazo y aceptar. Leen la API key de la wallet desde Secrets Manager |
| DynamoDB `energyshark-task-tokens` | Guarda los task tokens de las esperas (TTL). El connector los busca para reanudar la saga con `SendTaskSuccess` |
| Outbox (`outbox_messages`) | Todo mensaje nace en la misma transacción que el cambio de estado; el connector lo publica al broker o inicia la saga |

En producción: CloudFront + S3 (front) → API Gateway (HTTP API, authorizer JWT de Auth0, header `X-Origin-Verify`) → Nginx en EC2 → contenedores `web` y `connector`. El feed SSE entra por `stream.sofiaguerrero.me` directo a Nginx. Las sagas corren en Step Functions y Lambda; los task tokens, en DynamoDB, y los secretos, en Secrets Manager. Imágenes en Amazon ECR (`us-east-2`). Monitoreo con New Relic (APM, infraestructura e integración con CloudWatch para Step Functions y Lambda).

  El detalle está en el [diagrama UML de componentes de la E3](docs/uml/diagrama_uml_e3.png) (versiones anteriores: [E2](docs/diagrama_UML_E2.md), [E1](docs/diagrama_UML_E1.md)).

## Correr en local

Guía completa: [docs/guia-local.md](docs/guia-local.md).

```bash
cp .env.example .env      # completar; en local RabbitMQ apunta al contenedor rabbitmq
docker compose up -d --build
```

- API local: `http://localhost:3001` (master1) y `http://localhost:3002` (master2)
- Panel de RabbitMQ local: `http://localhost:15672` (guest / guest)
- Si el build falla en `apt-get` por la red, usar `docker build --network=host -f Dockerfile.dev -t back-master1 .`

**No usar las credenciales reales del broker en local** mientras producción esté corriendo: los dos connectors se repartirían los mensajes de `city.TK3.q`.

Tests de Rails y de las Lambdas de la saga:

```bash
bin/rails test                                   # Rails (requiere PostgreSQL)
cd infra/lambdas/saga && ruby test/handler_test.rb   # Lambdas (Ruby 3.3)
```

Incluye los contract tests (`contract_examples_test.rb`), que validan los mensajes contra los ejemplos oficiales del curso (`test/fixtures/contracts-v3.0.2`). Corren en GitHub Actions en cada PR ([.github/workflows/ci.yml](.github/workflows/ci.yml)).

## Documentación

| Documento | Contenido |
| --- | --- |
| [docs/e2-spec-milestones.md](docs/e2-spec-milestones.md) | Spec de la entrega, plan de milestones y roles |
| [docs/indices_ADRs.md](docs/indices_ADRs.md) | Índice de decisiones de arquitectura (AD1 a AD7) y su correspondencia con los archivos ADR |
| [docs/diagrama_UML_E1.md](docs/diagrama_UML_E1.md) | Diagrama de componentes de la entrega anterior |
| [docs/diagrama_UML_E2.md](docs/diagrama_UML_E2.md) | Diagrama de componentes actualizado para la entrega 2 |
| [docs/uml/diagrama_uml_e3.png](docs/uml/diagrama_uml_e3.png) | Diagrama de componentes de la E3: máquinas de estados, Lambdas, outbox y feed SSE |
| [docs/guia-local.md](docs/guia-local.md) | Cómo correr la aplicación en local |
| [docs/deploy-e2.md](docs/deploy-e2.md) | Pasos de deploy en EC2 y ECR, con rollback |
| [docs/documentacion_ia/](docs/documentacion_ia/) | Logs de uso de AI por integrante |
| [docs/monitoreo-e2.md](docs/monitoreo-e2.md) | Cómo replicar el monitoreo (New Relic APM e infraestructura, logs) |
| [docs/e3-spec-milestones.md](docs/e3-spec-milestones.md) | Spec y milestones de la E3 |
| [docs/ADR7.md](docs/ADR7.md) / [docs/ADR8.md](docs/ADR8.md) | Saga orquestada (AD7) y outbox (AD8) |
| [docs/runbook.md](docs/runbook.md) | Runbook de las 5 alertas |
| [docs/prowler/README.md](docs/prowler/README.md) | Reportes de Prowler, hallazgos reparados y evidencia |
| [infra/terraform-recreate/README.md](infra/terraform-recreate/README.md) | Cómo recrear la infraestructura en una cuenta limpia |


## Alertas New Relic

Canal de todas las alertas: workflow **"Enviar Alertas E3 al Feed SSE y Correo"** → **correo** al grupo + **webhook** a `POST /events/newrelic-webhook` (aparece en el feed SSE del panel). El tiempo de detección objetivo es la ventana de la condición más el retraso de agregación de New Relic (~2 min).

| Nombre | Query NRQL | Condición | Ventana | Detección objetivo | Canal | Dónde mirar |
| --- | --- | --- | --- | --- | --- | --- |
| Wallet lenta | `SELECT percentile(duration, 95) FROM Span WHERE name LIKE '%wallet%' OR http.url LIKE '%wallet%'` | p95 > 2,5 s | 1 min | ≤ 3 min | Correo + feed | Dashboard de observabilidad; logs estructurados por `cycleId` y `swapId` |
| Consumidor detenido | `SELECT count(*) OR 0 FROM Transaction WHERE name LIKE '%EventsController#create%' OR request.uri = '/events'` | = 0 eventos (o señal perdida 10 min) | 10 min | ≤ 12 min (simulacro del 30/11: ~6 min) | Correo + feed | Estado del contenedor `connector` en la EC2 y sus logs; pestaña **Auditoría (RF05)** |
| Ledger desviado | `SELECT max(abs(delta)) OR 0 FROM LedgerDelta` | > 0 | 1 min | ≤ 3 min | Correo + feed | Logs de reconciliación por `cycleId`; evento `ledger-reconciled` en el feed; pestaña **Auditoría (RF05)** |
| Saga atascada o fallando | `SELECT sum(provider.executionsFailed.Sum) + sum(provider.executionsTimedOut.Sum) + sum(provider.executionsAborted.Sum) FROM AwsStatesStateMachineSample WHERE provider.stateMachineArn LIKE '%:stateMachine:energyshark-saga-%' FACET entityName` | > 0 ejecuciones fallidas, vencidas o abortadas | 5 min | ≤ 15 min (la integración consulta CloudWatch cada 5 min) | Correo + feed | Consola de **AWS Step Functions** (historial de la ejecución); logs `saga.*` del connector y `StructuredLogger` por `swapId` |
| Outbox con atraso | `SELECT max(outbox_oldest_pending_age_seconds) OR 0 FROM OutboxLag` | > 30 s (o señal perdida 10 min) | 1 min | ≤ 3 min | Correo + feed | Tabla `outbox_messages` en PostgreSQL; logs del connector (relay); conectividad con el broker y con Step Functions |

## Configuración

Todas las variables están documentadas en [.env.example](.env.example). 

Las de la E2 son:

- `WALLET_URL`: URL de la wallet terminada en `/v1`
- `CITY_API_KEY`: API key de la wallet (secreto)
- `CYCLE_LENGTH_MINUTES=20`, `NEGOTIATION_WINDOW_MINUTES=15`, `REPORT_PERIOD_MINUTES=5`: ciclo de 20 minutos

Las de la E3 son:
- `NEW_RELIC_DISTRIBUTED_TRACING_ENABLED="true"`
- `NEW_RELIC_APPLICATION_LOGGING_FORWARDING_ENABLED="true"`
- `NEW_RELIC_WEBHOOK_SECRET="secreto-falso-new-relic"`

Nunca subir `.env`, `.pem` ni la API key al repositorio.


## Infraestructura E3

- **IaC (Terraform):**
  - `infra/terraform/`: lo nuevo de la E3, aplicado en producción: tabla DynamoDB de task tokens, secretos, roles IAM, 9 Lambdas, 2 máquinas de estado (vendedor y comprador), budget alert (Step Functions y Lambda) y el rol de la integración CloudWatch → New Relic.
  - `infra/terraform-recreate/`: la infra existente (EC2, ECR, API Gateway, S3 + CloudFront, CloudTrail), descrita para recrearla en una cuenta limpia. Ver su README.
- **Feed SSE:** `stream.sofiaguerrero.me` va directo a nginx y expone solo `/events/stream`, porque API Gateway HTTP no soporta streaming. Se autentica con un ticket de un solo uso que se pide por la API con JWT.
- **Seguridad:** reportes de Prowler, hallazgos reparados y evidencia en `docs/prowler/`.
- **Decisiones:** ADR7 (saga), ADR8 (outbox), runbook de alertas en `docs/runbook.md` y diagrama UML en `docs/uml/`.

### Flags de producción (`.env` de la EC2)
| Variable | Valor en prod | Para qué |
|---|---|---|
| `SAGA_START_ENABLED` | `true` | Activa el inicio de sagas |
| `SAGA_BUYER_ENABLED` / `SAGA_SELLER_ENABLED` | `true` / `true` | Saga por rol |
| `SAGA_CALLBACKS_ENABLED` | `true` | El connector reanuda las sagas con los eventos de la wallet |
| `SAGA_RESERVATION_ENABLED` | `false` | Reserva remota (Lambdas en VPC). Apagada: el vendedor corre en modo local |
| `OUTBOX_CLAIM_ENABLED` | `false` | Claim con `SKIP LOCKED` en el relay. Apagado: el relay publica en orden con un solo consumidor (el connector). Ver ADR8 |
| `SELL_PRICE_ALLOW_BELOW_BUYBACK` | `true` | Permite ofrecer bajo el buyback. Se usó para conseguir el primer swap; con `sell_price_multiplier = 1.1` no tiene efecto |
| `HTTP_WRITE_TIMEOUT` / `HTTP_IDLE_TIMEOUT` | `3600` | Thruster no corta el stream SSE a los 30 s |
| `RAILS_MAX_THREADS` | `10` | Hilos de Puma (el SSE ocupa un hilo por conexión) |

