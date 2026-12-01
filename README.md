# EnergyShark · Backend de Tokyo-3 (TK3) · Entrega 2

Backend del nodo de la ciudad **Tokyo-3 (TK3)** para EnergyShark (IIC2173, 2026-2). En la E2 (protocolo v3), el nodo compra y vende energía directamente con otras ciudades. La wallet de la central actúa como escrow: custodia créditos (`CR`) y energía (`KWH`), y liquida cada swap en una sola transacción.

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

En producción: API Gateway (HTTP API, authorizer JWT de Auth0) → Nginx en EC2 → contenedores `web` y `connector`. Imágenes en Amazon ECR (`us-east-2`). Monitoreo con New Relic (APM en `web` y agente de infraestructura en la EC2).

  El detalle está en el [diagrama UML de componentes](docs/diagrama_UML_E2.md).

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

## Tests

```bash
cd connector
bundle install
for f in test/*_test.rb; do ruby -Itest "$f"; done
```

Incluye los contract tests (`contract_examples_test.rb`), que validan los mensajes contra los ejemplos oficiales del curso (`test/fixtures/contracts-v3.0.2`). Corren en GitHub Actions en cada PR ([.github/workflows/ci.yml](.github/workflows/ci.yml)).

## Documentación

| Documento | Contenido |
| --- | --- |
| [docs/e2-spec-milestones.md](docs/e2-spec-milestones.md) | Spec de la entrega, plan de milestones y roles |
| [docs/indices_ADRs.md](docs/indices_ADRs.md) | Índice de decisiones de arquitectura (AD1 a AD7) y su correspondencia con los archivos ADR |
| [docs/diagrama_UML_E1.md](docs/diagrama_UML_E1.md) | Diagrama de componentes de la entrega anterior |
| [docs/diagrama_UML_E2.md](docs/diagrama_UML_E2.md) | Diagrama de componentes actualizado para la entrega 2 |
| [docs/guia-local.md](docs/guia-local.md) | Cómo correr la aplicación en local |
| [docs/deploy-e2.md](docs/deploy-e2.md) | Pasos de deploy en EC2 y ECR, con rollback |
| [docs/documentacion_ia/](docs/documentacion_ia/) | Logs de uso de AI por integrante |
 | [docs/monitoreo-e2.md](docs/monitoreo-e2.md) | Cómo replicar el monitoreo (New Relic APM e infraestructura, logs) |

## Alertas New Relic
| Nombre | Query NRQL | Operador | Umbral | Ventana (for at least) | Donde mirar |
| --- | --- | --- | --- |--- | --- | 
| Wallet lenta | `SELECT percentile(duration, 95) FROM Span WHERE name LIKE '%wallet%' OR http.url LIKE '%wallet%'` | `above` (>) | 2.5 | 1 minute | Dashboard de observabilidad, logs estructurados del backend filtrando por `cycleId` y `swapId` |
| Consumidor detenido | `SELECT count(*) OR 0 FROM Transaction WHERE name LIKE '%EventsController#create%' OR request.uri = '/events'` | `equals` (=)| 0 | 10 minutes | Estado del contenedor en EC2 y logs del contenedor, Pestaña **Auditoría (RF05)** en el frontend |
| Ledger desviado | `SELECT max(abs(delta)) OR 0 FROM LedgerDelta` | `above` (>)| 0 |  1 minute | Logs de reconciliación filtrando por `cycleId`,  consola de AWS Step Functions, pestaña **Auditoría (RF05)** en el frontend |
| Saga atascada | `SELECT sum(aws.states.ExecutionsFailed) + sum(aws.states.ExecutionsTimedOut) FROM Metric WHERE aws.states.StateMachineArn LIKE '%:stateMachine:energyshark-saga-%' FACET aws.states.StateMachineArn` (supuesto: nombres de la integración CloudWatch de New Relic, confirmar en el Data Explorer) | `above` (>)| 0 |  5 minutes (la integración consulta CloudWatch cada 5 min) | Consola de **AWS Step Functions** , buscar la traza exacta en `StructuredLogger` |
| Outbox con atraso | `SELECT max(outbox_oldest_pending_age_seconds) OR 0 FROM OutboxLag` | `above` (>)| 30 |  1 minute | Tabla `outbox` en PostgreSQL, Logs del worker despachador del outbox y conectividad de red hacia el broker AMQP / AWS Step Functions |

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

