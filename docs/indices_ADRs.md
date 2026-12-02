# Índice de decisiones de arquitectura

Los archivos ADR se numeran en el orden en que se escribieron, que no coincide con la numeración de las decisiones del enunciado. Esta tabla hace la correspondencia. Los archivos no se renombraron, para conservar en el historial el orden entre cada ADR y su implementación (RDOC01).

## Decisiones de la E2

| Decisión del enunciado | Archivo | Mecanismo elegido | Commit del ADR |
| --- | --- | --- | --- |
| AD4: serialización de la aceptación | [ADR6](ADR6.md) | Lock pesimista en PostgreSQL: los bids de una oferta se aceptan en serie | 5809bb0 (2026-10-29) |
| AD5: consistencia entre el ledger local y la wallet | [ADR5](ADR5.md) | Idempotency-Key persistida antes de cada escritura a la wallet | 5809bb0 (2026-10-29) |
| AD6: estrategia como configuración | [ADR4](ADR4.md) | Estrategia versionada en PostgreSQL (MarketStrategy); se lee al inicio de cada ciclo y su ID queda registrado | 5809bb0 (2026-10-29) |

## Re-examen de las decisiones de la E1

| Decisión | Archivo | Qué cambió en la E2 | Commit |
| --- | --- | --- | --- |
| AD1: consumo de mensajes | [ADR1](ADR1.md) (E1) y [ADR1.1](ADR1.1.md) (E2) | Dos colas (city.TK3.q y market.TK3) en el mismo connector, un canal por cola, y respuestas a otras ciudades | 2c4a107 (E1), 5d7603c (2026-11-04) |
| AD2: ledger local | [ADR2](ADR2.md) | (el ledger pierde autoridad frente a la wallet) | 2c4a107 (E1) |
| AD3: negociación con timeout | [ADR3](ADR3.md) | (el flujo se retira; la disciplina de timeout y reintento con el mismo idpk se reutiliza con la wallet y con otras ciudades) | 2c4a107 (E1) |

## Decisiones de la E3

| Decisión del enunciado | Archivo | Mecanismo elegido | Commit del ADR |
| --- | --- | --- | --- |
| AD7: orquestación de swaps | [ADR7](ADR7.md) | Dos máquinas Standard de Step Functions (vendedor y comprador) con Lambdas y task tokens en DynamoDB con TTL | ef518ed (2026-11-29); infraestructura inicial de la tabla el f93cc3c (2026-11-27) |
| AD8: publicación confiable | [ADR8](ADR8.md) | Outbox en la misma transacción que el cambio, con reserva de filas, y el inicio de sagas por el mismo relay | 3bb3121 (2026-11-26) |

## Re-examen en la E3

| Decisión | Archivo | Qué cambió en la E3 | Commit |
| --- | --- | --- | --- |
| AD1: consumo de mensajes | [ADR1.1](ADR1.1.md#incidente-en-producción-connector-detenido-18-días-7-a-25-de-noviembre) | Se reexaminó por el incidente del connector detenido 18 días: el connector ya no se apaga sin broker y hay alertas que avisan en minutos | [COMPLETAR: commit de docs/e3-victor al hacer merge] |
| AD8: publicación confiable | [ADR8](ADR8.md#reexamen-1-de-diciembre-bid-accepted-de-la-saga-por-el-outbox) | El `bid-accepted` de la saga pasa por el outbox (G04); la Lambda avisar ya no publica al broker | [COMPLETAR: commit de docs/e3-victor al hacer merge] |

## Verificar el orden en el historial

    git log --follow --diff-filter=A --format="%h %ad %s" --date=short -- docs/ADR6.md

Repetir para cada archivo. El commit que agrega cada ADR de la E2 es anterior a los commits que lo implementan.

En la E3:
- **ADR8:** 3bb3121 (26 nov, 10:26) es anterior a 3f04da5 (26 nov, 18:35), que implementa el outbox con reserva de filas.
- **ADR7:** ef518ed (29 nov, 16:36) es anterior a 639c834 (29 nov, 16:55), que agrega las Lambdas y las máquinas de estados.
- **Ojo con `--follow` en `docs/ADR7.md`:** también muestra 5d7603c (4 nov), porque el ADR1.1 se escribió primero con el nombre `ADR7.md`. Para el ADR7 de la E3 hay que usar el comando sin `--follow`.