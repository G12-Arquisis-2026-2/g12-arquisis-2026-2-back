```mermaid
flowchart TB
    %% Estilos UML Profesionales
    classDef component fill:#f8fafc,stroke:#334155,stroke-width:1.5px,color:#0f172a
    classDef interface fill:#ffffff,stroke:#475569,stroke-width:1.5px,color:#1e293b
    classDef boundary fill:#f1f5f9,stroke:#64748b,stroke-width:1.5px,stroke-dasharray: 5 5,color:#0f172a
    classDef external fill:#e2e8f0,stroke:#334155,stroke-width:1.5px,color:#0f172a

    %% Sistemas Externos
    Admin["«actor»<br/>Operador / Administrador"]:::external
    Broker["«external system»<br/>RabbitMQ Broker<br/>(city.TK3, market.TK3)"]:::external
    Wallet["«external system»<br/>Wallet Externa v3<br/>(REST API & JWKS)"]:::external

    %% Interfaces Lollipop (Provistas)
    I_SPA(( )):::interface
    I_APIGW(( )):::interface
    I_SSE(( )):::interface
    I_InternalSaga(( )):::interface
    I_Outbox(( )):::interface
    I_DB(( )):::interface
    I_SFN(( )):::interface
    I_Tokens(( )):::interface
    I_Secrets(( )):::interface
    I_Broker(( )):::interface
    I_Wallet(( )):::interface
    I_Telemetry(( )):::interface

    %% Frontera AWS Edge
    subgraph AWS_Edge ["«node» AWS Edge & API Gateway"]
        direction TB
        S3_CF["«component»<br/>Frontend SPA<br/>(S3 + CloudFront)"]:::component
        APIGW["«component»<br/>API Gateway + Authorizer<br/>(JWT Validation)"]:::component
    end

    %% Frontera AWS Serverless
    subgraph AWS_Serverless ["«node» AWS Serverless (IaC)"]
        direction TB
        SFN_Seller["«component»<br/>Step Functions: Saga Vendedor<br/>(Standard State Machine)"]:::component
        SFN_Buyer["«component»<br/>Step Functions: Saga Comprador<br/>(Standard State Machine)"]:::component
        Lambdas["«component»<br/>Funciones Lambda Saga<br/>(Propose, Accept, Cancel, Reconcile, Compensate)"]:::component
        TokenStore["«component»<br/>Task Token Store<br/>(idpk / swapId)"]:::component
        Secrets["«component»<br/>AWS Secrets Manager"]:::component
    end

    %% Frontera AWS EC2
    subgraph EC2 ["«node» AWS EC2 (i-036f0972b7a8959d5 - t3.micro - IMDSv2)"]
        direction TB
        Nginx["«component»<br/>Nginx Reverse Proxy<br/>(:443 HTTPS / :8080 SG)"]:::component
        
        subgraph Docker ["«executionEnvironment» Docker Compose (energyshark-back)"]
            direction LR
            Web["«component»<br/>Rails API Web<br/>(REST, /control, /internal/saga, SSE)"]:::component
            Worker["«component»<br/>Background Worker<br/>(Orchestrator, Outbox Relay, Reconciler)"]:::component
            Connector["«component»<br/>AMQP Connector<br/>(Consumer, Deduplicador, Ledger)"]:::component
        end

        subgraph Postgres ["«database» PostgreSQL"]
            direction LR
            CoreDB["«component»<br/>Tablas de Dominio<br/>(Cycles, Offers, Swaps, Ledger)"]:::component
            Outbox["«component»<br/>Tabla Outbox<br/>(Mensajes, Sagas, Eventos SSE)"]:::component
        end
    end

    %% Frontera Observabilidad
    subgraph Observability ["«node» Observabilidad y Auditoría"]
        direction LR
        NewRelic["«component»<br/>New Relic<br/>(APM, Infra, CloudWatch, 5 Alertas)"]:::component
        CloudTrail["«component»<br/>AWS CloudTrail<br/>(energyshark-trail Multi-Región)"]:::component
    end

    %% Relaciones Lollipop-Socket: Frontend y Edge
    S3_CF ---|"IFrontendHTTPS"| I_SPA
    Admin --o I_SPA

    APIGW ---|"IRestAPI"| I_APIGW
    S3_CF --o I_APIGW

    Nginx ---|"IReverseProxy"| I_SSE
    APIGW --o I_SSE
    Admin --o|"ISSEStream (Last-Event-ID)"| I_SSE
    Nginx --> Web

    %% Relaciones Lollipop-Socket: Persistencia y Outbox
    CoreDB ---|"IDomainPersistence"| I_DB
    Web --o I_DB
    Worker --o I_DB
    Connector --o I_DB

    Outbox ---|"IOutboxQueue"| I_Outbox
    Web --o|"Tx Write"| I_Outbox
    Connector --o|"Tx Write"| I_Outbox
    Worker --o|"Polling & Lock"| I_Outbox

    %% Relaciones Lollipop-Socket: Mensajería y Sagas
    Broker ---|"IAMQPMessaging"| I_Broker
    Worker --o|"Publish (Confirms)"| I_Broker
    Connector --o|"Consume"| I_Broker
    Lambdas --o|"Publish"| I_Broker

    SFN_Seller ---|"ISagaExecution"| I_SFN
    SFN_Buyer ---|"ISagaExecution"| I_SFN
    Worker --o|"StartExecution (idpk)"| I_SFN
    Connector --o|"SendTaskSuccess/Failure"| I_SFN

    TokenStore ---|"ITaskTokenStorage"| I_Tokens
    Lambdas --o|"PutToken"| I_Tokens
    Connector --o|"GetToken"| I_Tokens

    Secrets ---|"ISecretsProvider"| I_Secrets
    Lambdas --o I_Secrets

    Wallet ---|"IWalletAPIv3 / IJWKS"| I_Wallet
    Lambdas --o I_Wallet

    Nginx ---|"IInternalReservation (:8080)"| I_InternalSaga
    Lambdas --o I_InternalSaga

    %% Relaciones Lollipop-Socket: Observabilidad y Auditoría
    NewRelic ---|"ITelemetryIngestion"| I_Telemetry
    Web --o I_Telemetry
    Worker --o I_Telemetry
    EC2 --o I_Telemetry
    AWS_Serverless --o I_Telemetry
    AWS_Serverless -->|"API Audit"| CloudTrail
    EC2 -->|"API Audit"| CloudTrail
```