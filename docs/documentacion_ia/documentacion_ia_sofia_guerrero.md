# Declaración de uso de IA — Sofía Guerrero

## Entrega 1

> - **Modelo:** Claude Sonnet 5.5 (chat) y Claude Code

> - **Plataforma:** Claude (web) y Claude code

> - **Cómo se usó:** En primer lugar, se utilizó para explicar el enunciado y para ayudar a comprender conceptos que no se entendían totalmente. Luego, se usó para ayudar con el paso a paso para el despliegue y la documentación. Finalmente, usó Claude code para escribir (no se hizo ningún cambio sin que yo lo leyera y aprobara) y revisar código del back mediante testing. En cada uso se utilizaron promts propios. Yo definí cada tarea, revisé los cambios, corrí los tests, desplegué y verifiqué en la EC2. En cada promt (tanto en Claude code como web) se tomó la precaución de no subir claves personales ni que se accediera a los vales del .env

> - **Archivos/partes afectadas:** 
- Infraestructura y despliegue (Claude fue guiando el paso a paso pero todo lo hice yo): EC2, Nginx, API Gateway, Auth0, CloudFront y S3, ECR, New Relic (infraestructura y APM), build y publicación del front.
- Back (código escrito por Claude code y revisado por mí): limpieza del repo (se habían subido muchos archivos de caché), ENABLE_PUBLISHER, POST /events y manejo de errores (500/503/422), reintentos y validación del connector, orquestador de ciclos, ledger, negociación de propuestas, gema newrelic_rpm, /connectivity y /audit-logs reales con sus tests.
- Front: arreglo de errores cuando un ciclo no tiene reporte de negociación.
- Documentación (borradores de Claude/Claude Code, revisados y corregidos por mí): docs/guia-local.md, docs/arquitectura-y-despliegue.md, diagramas UML y  repo de contratos (OpenAPI y agents.md).

## Entrega 2

> - **Modelo:** Claude (chat) y Claude Code

> - **Plataforma:** Claude (web) y Claude Code en Ubuntu (WSL)

> - **Cómo se usó:** Usé Claude (chat) para distribuir el trabajo del grupo, escribir la spec y los milestones, y entender los conceptos nuevos de la E2 (wallet, idempotencia, swapToken con JWKS, las dos colas). También para guiarme paso a paso en el despliegue a producción y para diagnosticar errores en producción a partir de los logs y las consultas a la base que yo corría en la EC2. Usé Claude Code para auditar el estado del front, del back y del repo de contratos contra los requisitos de la entrega, y para aplicar un fix puntual que revisé antes del commit. Todos los cambios de código los pegué o revisé yo antes de cada commit, y los PRs pasaron por revisión del grupo. Yo corrí los comandos, desplegué y verifiqué en la EC2. Igual que en la E1, en ningún prompt compartí claves (API key de la wallet, credenciales del broker, `.env`), y las pruebas con la wallet desde local fueron solo de lectura.

> - **Archivos/partes afectadas:**
- Planificación: distribución de tareas entre los 5 integrantes y `docs/e2-spec-milestones.md`.
- Entorno local: migración de los repos desde OneDrive a Ubuntu (WSL), `Dockerfile.dev` (copiar `Gemfile.lock`), RabbitMQ local en el `docker-compose.yml` de desarrollo y separación de los `.env` del front (local y producción).
- Secretos: la API key de la wallet se carga solo en el `.env` de la EC2 y nunca en el repo; `.env.example` actualizado con las variables de la E2 (ciclo de 20 min, `WALLET_URL`, `CITY_API_KEY`) y solo placeholders; `.gitignore` del front. Se tuvo cuidado de nunca mandar ningún secreto o información privada al chat.
- Infraestructura y despliegue (Claude guió el paso a paso, yo lo ejecuté): build y push de imágenes a ECR desde la EC2, variables del ciclo, despliegues fuera de las ventanas de reporte, migraciones y rollback; CORS en API Gateway (orígenes, métodos PUT/PATCH); publicación del front en S3 y la invalidación en CloudFront.
- Back, fixes encontrados en producción (diagnóstico con Claude, código revisado por mí):
  - `WalletTokenValidator`: URL del JWKS en la raíz del dominio.
  - `NegotiationStrategyService`: la distancia viene en metros y el transporte se calcula en km.
  - `MarketCycleJob` y `CycleReconciliationJob`: lectura del saldo desde `assets` de `GET /balance`.
  - `MarketSwapEventService#rejected`: liberar la reserva del vendedor cuando falla el accept del comprador, y corrección de un NameError en ese mismo método.
  - `MarketApiController#span`: campos alineados con el front y cálculo del baseline y del costo efectivo (RF06).
- Front: normalización de las respuestas de `/cycles` y `/market/live` en `apiService.ts` (evita TypeError en RF01 y RF02) y validaciones del formulario de estrategia (RF04).
- CI: workflow de GitHub Actions con los tests del connector.
- Documentación (borradores de Claude revisados y corregidos por mí): `docs/deploy-e2.md`, el diagrama UML de componentes de la E2 con interfaces provistas y requeridas (`docs/diagrama_UML_E2.md`, `docs/uml/`), `docs/indices_ADRs.md` para explicar la confusión que hubo con la numeración de estos, README y `.env.example`.
- Auditorías con Claude Code (solo lectura): integración front ↔ back, requisitos de la entrega y repo de contratos. Con sus resultados repartí las tareas finales del grupo.
- Análisis del mercado en producción: revisión de bids, swaps y saldo de la wallet para verificar G04 y documentar por qué no se liquidaron swaps (los compradores no tenían crédito: `INSUFFICIENT_ASSET`).

> - **Link de chat con Claude:**
https://claude.ai/share/818734b3-2eaa-430b-a1af-21c0a799c1e3


## Entrega 3

> - **Modelo:** Claude (chat) y Claude Code

> - **Plataforma:** Claude (web), Claude Code en Ubuntu (WSL) y la extensión de Claude en Chrome (para leer el enunciado en Notion)

> - **Cómo se usó:** Usé Claude (chat) para leer el enunciado, repartir el trabajo entre los 5 integrantes y armar el plan de la entrega con la spec y los milestones. También me guió paso a paso en las tareas de infraestructura (Terraform, Prowler, nginx, API Gateway, New Relic, despliegues) y me ayudó a diagnosticar errores en producción a partir de los logs, el historial de Step Functions y las consultas que yo corría en la EC2 y en CloudShell. Usé Claude Code para revisar en modo solo lectura los PRs del grupo (sagas, Lambdas, Terraform, outbox y webhook) antes de desplegarlos, y para escribir los arreglos que salieron de esas revisiones. Cada cambio lo leí y aprobé antes del commit, los tests se corrieron en contenedores desechables y los PRs pasaron por revisión del grupo. Yo ejecuté todos los comandos, los `terraform plan/apply`, los builds y los despliegues, siempre fuera de las ventanas del reporte de negociación. Igual que en la E1 y la E2, en ningún prompt compartí claves: la API key de la wallet, la URL del broker y el secreto del webhook se cargaron con `read -s` o se generaron directamente en el servidor, y nunca quedaron en el repo, en las imágenes ni en el state de Terraform.

> - **Archivos/partes afectadas:**
- Planificación: distribución de tareas entre los 5 integrantes, plan de trabajo E3 y `docs/e3-spec-milestones.md`.
- Incidente del connector (caída por falta de memoria): diagnóstico con Claude, cambio de la EC2 de t3.micro a t3.small, y `docker-compose.prod.yml` con `restart: unless-stopped`, healthchecks, `depends_on` y límite de logs. También `.dockerignore`, para que los `.env*` no entren a las imágenes.
- Prowler (RNF03): reportes inicial y posterior desde CloudShell, y reparación de 3 hallazgos con evidencia antes y después (IMDSv2 obligatorio, imágenes viejas de ECR que contenían el `.env` y CloudTrail), documentados en `docs/prowler/README.md`.
- Accesos: usuarios IAM del grupo (`proyecto-arquisis`) para no usar la cuenta root.
- IaC (RNF02), en `infra/terraform/main.tf`:
  - tabla DynamoDB de task tokens con TTL;
  - secretos de la wallet y del broker en Secrets Manager;
  - roles de las Lambdas y de Step Functions con permisos mínimos, y permisos de la EC2 para iniciar y reanudar sagas;
  - `iam:PassRole` para el grupo;
  - budget alert de los servicios serverless;
  - rol de solo lectura para la integración de CloudWatch con New Relic.
- IaC, despliegue de lo que escribió el grupo: aplicación de las Lambdas y las máquinas de estados del grupo desde CloudShell, con revisión del plan antes de cada `apply`, y corrección de sintaxis en `lambdas.tf`.
- IaC de la infraestructura existente: `infra/terraform-recreate/` (EC2, ECR, API Gateway, S3 con CloudFront y CloudTrail), con un README para recrearla en una cuenta limpia.
- nginx y API Gateway: bloqueo de las rutas internas (`/events`, `/events/rejected`, `/events/outbox`) y subdominio `stream.sofiaguerrero.me` con certificado de Let's Encrypt para el feed SSE, porque API Gateway HTTP no soporta streaming. También la ruta pública del webhook de New Relic, que Rails valida con un secreto en un header. Configs en `infra/nginx/`.
- New Relic (RNF01):
  - integración con CloudWatch (Lambda, Step Functions y DynamoDB);
  - ajuste de las alertas "Consumidor detenido" (event timer, valor 0 en vacíos y señal perdida) y "Outbox con atraso" (señal perdida);
  - destino webhook con el header del secreto;
  - simulacro de incidente deteniendo el connector, para tener evidencia del aviso por correo y por el feed.
- Back, código escrito con Claude Code y revisado por mí:
  - `build.sh` de las Lambdas construido dentro de la imagen de Lambda (Ruby 3.3 / Amazon Linux);
  - flags de saga por rol (`SagaFlags`), para encender solo el comprador;
  - `token_key` como String en DynamoDB, en la Lambda y en el connector (bug de producción `Type mismatch ... expected: S actual: M`);
  - `StuckSwapsCleanupJob`, que ya no se cae con intents del comprador;
  - `ErrorEquals` con el formato `Function<Clase>` del runtime de Ruby en las ASL;
  - modo local del vendedor (reservar, compensar y avisar sin la reserva remota en VPC);
  - piso de precio de venta configurable (`SELL_PRICE_ALLOW_BELOW_BUYBACK`).
- Revisiones con Claude Code (solo lectura): PRs de sagas, Lambdas y Terraform (Thomas), consumidor, reservas y cleanup (Max), saga final (Victor) y el controller del webhook (Cami). Con sus resultados prioricé qué desplegar y qué dejar para después de la entrega.
- Front: el `EventSource` del feed usa `VITE_SSE_BASE_URL` (`stream.sofiaguerrero.me`), y publicación en S3 con invalidación de CloudFront.
- Análisis en producción para G03:
  - la saga del comprador funciona de punta a punta, pero la wallet rechaza nuestras compras (`INSUFFICIENT_ASSET`, saldo de CR negativo);
  - por eso se activó la saga del vendedor;
  - se diagnosticó que nuestra oferta salía vacía o cara, con diagnósticos de `MarketCycleJob` y comparación de precios entre ciudades.

> - **Link de chat con Claude:**
https://claude.ai/share/12d3f235-5cad-427e-a2e3-344cd56ca211

