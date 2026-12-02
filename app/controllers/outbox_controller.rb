# Rutas internas que usa el connector para publicar los mensajes pendientes.
class OutboxController < ApplicationController
  # El connector pide de a pocos y vuelve a preguntar cada 2 segundos.
  BATCH_SIZE = 50

  # GET /events/outbox  (relay sin reserva; se mantiene para volver atrás con OUTBOX_CLAIM_ENABLED=false)
  def pending
    OutboxMessage.expire_late_reports!
    render json: OutboxMessage.pending.limit(BATCH_SIZE).map { |message| item(message) }
  end

  # POST /events/outbox/claim   { "relay": "connector-1" }
  def claim
    relay = params[:relay].to_s
    return render json: { error: "relay is required" }, status: :unprocessable_entity if relay.blank?

    OutboxMessage.expire_late_reports!
    rows = OutboxMessage.claim!(relay: relay, limit: BATCH_SIZE)
    # el relay pregunta cada 2 s: sin filas no se loguea
    log_claimed(relay, rows)
    render json: rows.map { |message| item(message) }
  end

  # GET /events/outbox/lag: lo mismo que se envía a New Relic, para verlo sin New Relic
  def lag
    render json: OutboxMessage.lag
  end

  # GET /events/outbox/current-offer: nuestra última oferta enviada del ciclo vigente, o 204 si no hay
  def current_offer
    cycle = Cycle.where.not(valid_until: nil).order(valid_until: :desc).first
    offer = OutboxMessage.last_sent_offer(cycle.cycle_id) if offer_open?(cycle)
    return head :no_content unless offer

    render json: item(offer)
  end

  # POST /events/outbox/:id   { "status": "sent" }  o  { "status": "failed", "reason": "..." }
  def result
    message = OutboxMessage.find_by(id: params[:id])
    return render json: { error: "not found" }, status: :not_found unless message

    previous_status = message.status

    case params[:status]
    when "sent" then message.mark_sent!
    when "failed" then message.mark_failed!(params[:reason])
    else return render json: { error: "status must be sent or failed" }, status: :unprocessable_entity
    end

    log_result(message)
    saga_not_started(message) if message.message_type == "saga-start" && message.status == "failed" &&
                                  previous_status != "failed"
    render json: { id: message.id, status: message.status }
  end

  private

  def log_claimed(relay, rows)
    StructuredLogger.info("outbox_claimed", relay: relay, rows: rows.size) if rows.any?
  rescue StandardError
    nil
  end

  # la fila ya quedó marcada: si el log falla, el relay igual recibe 200 (si no, la reenviaría)
  def log_result(message)
    fields = message.log_fields.merge(destination: message.destination)
    return StructuredLogger.info("outbox_sent", **fields) if message.status == "sent"

    StructuredLogger.warn("outbox_failed", **fields, reason: message.error)
  rescue StandardError
    nil
  end

  # RF01: StartExecution falló de forma permanente; la saga nunca existió. MarketFeed no levanta errores.
  def saga_not_started(message)
    data = message.payload["data"].to_h
    MarketFeed.event("saga-failed", cycle_id: data.dig("input", "cycleId"), swap_id: data.dig("input", "swapId"),
                                    idpk: data["name"], role: data["role"], reason: message.error, stage: "start")
  end

  def item(message)
    message.slice(:id, :payload, :exchange, :routing_key)
  end

  # Igual que antes en el connector: solo mientras el ciclo acepta ofertas
  def offer_open?(cycle, now = Time.current)
    cycle && cycle.market_closed_at.nil? && cycle.last_offer_at && now < cycle.last_offer_at
  end
end
