class MarketSwapEventService
  # Rechazos de la wallet por falta de fondos (el único del contrato v3.0.2 es INSUFFICIENT_ASSET).
  FUNDS_REJECTIONS = %w[INSUFFICIENT_ASSET].freeze

  def self.call(event)
    new(event).call
  end

  # Encola bid-accepted para el comprador (outbox). Lo usan el camino sin saga (swap-proposed) y el
  # endpoint interno que llama la Lambda avisar de la saga del vendedor (G04).
  # idpk: el de la saga (estable), para que un reintento repita la misma operación.
  def self.enqueue_bid_accepted(bid, token, expires_at, idpk: nil)
    RabbitMQPublisher.publish(
      {
        type: "bid-accepted",
        cycleId: bid.cycle_id,
        data: {
          target: bid.bid_msg_id,
          offerId: bid.offer_id,
          quantity: bid.quantity,
          pricePerEnergy: bid.price_per_energy,
          amount: bid.amount,
          swapId: bid.swap_id,
          swapToken: token,
          expiresAt: expires_at.iso8601
        }
      },
      idpk: idpk,
      to_city: bid.buyer_city
    )
  end

  def initialize(event)
    @event = event
    @data = event.fetch("data")
  end

  def call
    case @event.fetch("type")
    when "swap-proposed" then proposed
    when "swap-settled" then settled
    when "swap-rejected" then rejected
    when "swap-cancelled", "swap-expired" then released
    end
  end

  private

  def proposed
    bid = MarketBid.find_by(proposal_idpk: @data.fetch("idpk"))
    return true unless bid

    claims = begin
      WalletTokenValidator.verify!(@data.fetch("token"))
    rescue JWT::DecodeError, JWT::InvalidIatError, JWT::ExpiredSignature => error
      Rails.logger.warn("[MarketSwapEventService] Token JWT inválido en swap-proposed para bid #{bid.bid_idpk}: #{error.message}")
      return true
    end

    unless valid_proposal_token?(claims, bid)
      Rails.logger.warn("[MarketSwapEventService] Token inválido en swap-proposed para bid #{bid.bid_idpk}")
      return true
    end

    expires_at = Time.iso8601(@data.fetch("expiresAt"))
    MarketBid.transaction do
      bid.lock!
      return true unless bid.status == "proposing"

      bid.update!(status: "proposed", swap_id: @data.fetch("swapId"), expires_at: expires_at)
      publish_bid_accepted(bid, @data.fetch("token"), expires_at)
      publish_offer_update(bid)
    end
    SwapIntention.find_by(idpk: bid.proposal_idpk)&.update!(
      swap_id: bid.swap_id,
      cycle_id: bid.cycle_id,
      expires_at: expires_at
    )
    true
  end

  def settled
    bid = MarketBid.find_by(swap_id: @data.fetch("swapId"))
    update_intention(:settled)
    return true unless bid

    transitioned = false
    MarketBid.transaction do
      bid.lock!
      next if bid.status == "settled"

      bid.update!(status: "settled")
      transitioned = true
      if bid.side == "sell"
        offer = MarketOffer.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
        offer&.with_lock do
          offer.update!(
            remaining: [offer.remaining - bid.quantity, 0].max,
            reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max
          )
        end
        publish_offer_update(bid) if offer
      end
    end
    if transitioned
      # Después del commit (esto corre dentro de la transacción del procesador)
      ids = { cycle_id: @event["cycleId"] || bid.cycle_id, swap_id: @data["swapId"] }
      MarketFeed.event("swap-settled", **ids, idpk: @data["idpk"] || bid.proposal_idpk || bid.bid_idpk,
                                       status: "settled", side: bid.side)
      # La transferencia real en la wallet: vendemos (sale KWH, entra CR) o compramos (al revés)
      MarketFeed.event("wallet-transfer", **ids, idpk: bid.bid_idpk, side: bid.side,
                                          direction: bid.side == "sell" ? "out" : "in",
                                          kwh: bid.quantity, credits: bid.amount&.to_f,
                                          counterparty: bid.side == "sell" ? bid.buyer_city : bid.seller_city)
      MarketCycleJob.perform_later(bid.cycle_id)
    end
    true
  end

  def rejected
    idpk = @data["idpk"]
    bid = MarketBid.find_by(proposal_idpk: idpk) || MarketBid.find_by(accept_idpk: idpk)
    counterparty_accept_failed = false
    # Si falló el accept del comprador, el idpk es suyo y no lo tenemos: buscamos por swapId,
    # solo para operation "accept" y solo si el bid sigue en "proposed" (evita liberar dos veces
    # la reserva cuando llega después el rechazo de nuestro propio cancel).
    if bid.nil? && @data["operation"] == "accept" && @data["swapId"].present?
      bid = MarketBid.find_by(swap_id: @data["swapId"], side: "sell", status: "proposed")
      counterparty_accept_failed = bid.present?
    end
    update_intention(:rejected, idpk:)
    return true unless bid

    if bid.side == "sell"
      released = release_seller_reservation(bid) # libera la reserva y deja el bid en "rejected"
      if released
        # Al comprador ya le enviamos bid-accepted: si falló su accept, no corresponde bid-rejected
        publish_bid_rejected(bid) unless counterparty_accept_failed
        publish_offer_update(bid)
      end
    else
      bid.update!(status: "rejected")
      halt_buying(bid) if FUNDS_REJECTIONS.include?(@event["reason"])
      MarketCycleJob.perform_later(bid.cycle_id)
    end
    true
  end

  # Si la wallet rechazó nuestro accept por fondos, volver a pujar en el mismo ciclo solo repite el
  # rechazo (y el curso puede verlo como abuso). La marca queda en el ciclo, en la base, y
  # MarketCycleJob#send_best_bid no envía más bids de compra en ese ciclo.
  def halt_buying(bid)
    now = Time.current
    halted = Cycle.where(cycle_id: bid.cycle_id, buy_halted_at: nil)
                  .update_all(buy_halted_at: now, buy_halt_reason: @event["reason"], updated_at: now)
    return if halted.zero?

    StructuredLogger.warn("buy_bids_halted", cycle_id: bid.cycle_id, swap_id: bid.swap_id, idpk: bid.bid_idpk,
                                             reason: @event["reason"], asset: @data["asset"],
                                             available: @data["available"], required: @data["required"])
  end

  def released
    bid = MarketBid.find_by(swap_id: @data.fetch("swapId"))
    final_status = @event.fetch("type") == "swap-expired" ? :expired : :cancelled
    update_intention(final_status)
    return true unless bid

    if bid.side == "sell"
      release_seller_reservation(bid, final_status.to_s)
      publish_offer_update(bid)
    else
      bid.update!(status: final_status.to_s)
      MarketCycleJob.perform_later(bid.cycle_id)
    end
    true
  end

  def valid_proposal_token?(claims, bid)
    return false unless claims.is_a?(Hash)
    return false unless claims["sub"] == @data["swapId"] && claims["proposer"] == ENV.fetch("CITY_ID", "TK3")
    return false unless claims["memo"] == bid.offer_id
    return false unless amount_of(claims["give"], "KWH") == bid.quantity.to_d
    return false unless amount_of(claims["take"], "CR") == bid.amount.to_d

    claims["exp"].is_a?(Numeric) && claims["exp"] > Time.current.to_i
  end

  def amount_of(value, asset)
    return unless value.is_a?(Hash) && value["asset"] == asset

    value["amount"].to_d
  end

  # Con la saga del vendedor, bid-accepted (y su evento del feed) lo encola el endpoint interno que
  # llama la Lambda avisar después de guardar su task token: SagaReservationService.enqueue_bid_accepted!
  def publish_bid_accepted(bid, token, expires_at)
    # Con reserva remota lo encola la Lambda avisar; en modo local (sin VPC) lo publica Rails aquí.
    return if SagaFlags.seller? && ENV.fetch("SAGA_RESERVATION_ENABLED", "false") == "true"

    MarketFeed.bid_accepted(bid)
    self.class.enqueue_bid_accepted(bid, token, expires_at)
  end

  def publish_bid_rejected(bid)
    available = MarketOffer.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
                             &.then { |offer| [offer.remaining - offer.reserved_quantity, 0].max } || 0
    reason = @event["reason"] == "MARKET_CLOSED" ? "MARKET_CLOSED" : "QUANTITY_UNAVAILABLE"
    MarketFeed.bid_rejected(bid, reason: reason)
    RabbitMQPublisher.publish(
      {
        type: "bid-rejected",
        cycleId: bid.cycle_id,
        reason: reason,
        code: reason == "MARKET_CLOSED" ? 410 : 409,
        data: {
          target: bid.bid_msg_id,
          offerId: bid.offer_id,
          requested: bid.quantity
        }
          .tap { |data| data[:available] = available if reason == "QUANTITY_UNAVAILABLE" }
      },
      to_city: bid.buyer_city
    )
  end

  def publish_offer_update(bid)
    offer = MarketOffer.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
    return unless offer

    RabbitMQPublisher.publish(
      {
        type: "offer-updated",
        cycleId: bid.cycle_id,
        data: {
          offerId: offer.offer_id,
          remaining: [offer.remaining - offer.reserved_quantity, 0].max,
          pricePerEnergy: offer.price_per_energy
        }
      },
      to_market: true
    )
  end

  def release_seller_reservation(bid, status = "rejected")
    MarketBid.transaction do
      bid.lock!
      return if %w[rejected cancelled expired settled].include?(bid.status)

      offer = MarketOffer.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
      offer&.with_lock do
        offer.update!(reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max)
      end
      bid.update!(status: status)
    end
  end

  def update_intention(status, idpk: nil)
    intention = if idpk.present?
      SwapIntention.find_by(idpk: idpk)
    else
      SwapIntention.find_by(swap_id: @data["swapId"])
    end

    if intention.nil?
      intention = SwapIntention.new(
        idpk: idpk.presence || @data["idpk"] || "resolved-#{@data['swapId'] || SecureRandom.uuid}",
        swap_id: @data["swapId"],
        cycle_id: @event["cycleId"],
        give_amount: nested_amount(@data["give"]),
        take_amount: nested_amount(@data["take"])
      )
    end

    return true if %w[settled rejected cancelled expired].include?(intention.status)

    intention.update!(status: status)
  end

  def nested_amount(value)
    return 0.to_d unless value.is_a?(Hash)

    (value["quantity"] || value["amount"] || 0).to_d
  end
end
