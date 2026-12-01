class SagaReservationService
  Result = Struct.new(:http_status, :body, keyword_init: true)

  ACTIVE_STATUSES = %w[proposing proposed accepting].freeze
  RELEASED_STATUSES = %w[rejected cancelled expired].freeze

  def self.reserve!(bid_idpk:)
    result = nil
    MarketBid.transaction do
      bid = MarketBid.lock.find_by!(bid_idpk: bid_idpk)
      result = stored_result(bid, "reserve")
      unless result
        result = if bid.status == "pending"
                   reserve_pending_bid(bid)
                 elsif bid.status == "proposing"
                   adopt_existing_reservation(bid)
                 else
                   persist_reservation_conflict(bid)
                 end
      end
    end
    result
  end

  def self.compensate!(bid_idpk:)
    result = nil
    MarketBid.transaction do
      bid = MarketBid.lock.find_by!(bid_idpk: bid_idpk)
      result = stored_result(bid, "compensate")
      unless result
        reservation = stored_result(bid, "reserve")
        result = if reservation
                   compensate_bid(bid)
                 else
                   offer = lock_offer(bid)
                   Result.new(
                     http_status: 200,
                     body: compensation_payload(offer, false, false, "not_reserved")
                   )
                 end
      end
    end
    result
  end

  # Lambda avisar (saga del vendedor): encola bid-accepted en el outbox, en la misma transacción.
  # Solo si el bid sigue "proposed" con ese swap (Rails ya procesó swap-proposed y validó el token).
  # Idempotente por idpk: si la Lambda reintenta, no se encola un segundo bid-accepted.
  def self.enqueue_bid_accepted!(bid_idpk:, swap_id:, swap_token:, expires_at:, idpk:)
    result = nil
    MarketBid.transaction do
      bid = MarketBid.lock.find_by!(bid_idpk: bid_idpk)
      if OutboxMessage.exists?(message_type: "bid-accepted", idpk: idpk)
        result = Result.new(http_status: 200, body: { "enqueued" => true, "duplicate" => true, "idpk" => idpk })
        next
      end
      unless bid.side == "sell" && bid.status == "proposed" && bid.swap_id == swap_id
        log_after_commit(:warn, "saga_bid_accepted_conflict", bid, idpk, status: bid.status)
        result = Result.new(http_status: 409, body: { "enqueued" => false, "reason" => "BID_NOT_PROPOSED",
                                                      "status" => bid.status })
        next
      end

      MarketSwapEventService.enqueue_bid_accepted(bid, swap_token, Time.iso8601(expires_at), idpk: idpk)
      MarketFeed.bid_accepted(bid)
      log_after_commit(:info, "saga_bid_accepted_enqueued", bid, idpk)
      result = Result.new(http_status: 200, body: { "enqueued" => true, "idpk" => idpk })
    end
    result
  end

  def self.reserve_pending_bid(bid)
    return persist_reservation_conflict(bid) unless bid.side == "sell"

    offer = lock_offer(bid)
    cycle = Cycle.find_by(cycle_id: bid.cycle_id)
    available = available_quantity(offer)
    reason = rejection_reason(bid, cycle, offer, available)
    return reject_reservation(bid, reason, available) if reason

    expires_at = reservation_expiry(cycle)
    return reject_reservation(bid, "MARKET_CLOSED", available) unless expires_at

    reserve_inventory(bid, offer, expires_at)
  end
  private_class_method :reserve_pending_bid

  def self.adopt_existing_reservation(bid)
    offer = lock_offer(bid)
    intention = SwapIntention.find_by(idpk: bid.proposal_idpk, cycle_id: bid.cycle_id)
    valid_intention = intention&.pending? &&
                      intention.give_amount.to_d == bid.quantity.to_d &&
                      intention.take_amount.to_d == bid.amount.to_d &&
                      intention.expires_at == bid.expires_at
    unless bid.proposal_idpk.present? && bid.amount.present? && bid.expires_at.present? &&
           offer && offer.reserved_quantity >= bid.quantity && valid_intention
      return release_unadoptable_reservation(bid, offer)
    end

    body = reservation_payload(bid)
    store_result(bid, "reserve", 200, body)
    log_after_commit(:info, "saga_reservation_adopted", bid, bid.proposal_idpk)
    Result.new(http_status: 200, body: body)
  end
  private_class_method :adopt_existing_reservation

  def self.rejection_reason(bid, cycle, offer, available)
    return "OFFER_WITHDRAWN" unless cycle && offer&.active?

    NegotiationStrategyService.bid_rejection_reason(
      cycle: cycle,
      offer_id: offer.offer_id,
      bid: bid.raw_payload,
      remaining: available
    )
  end
  private_class_method :rejection_reason

  def self.reservation_expiry(cycle)
    now = Time.current
    expires_at = [now + 60.seconds, cycle.closes_at].compact.min
    expires_at if expires_at > now
  end
  private_class_method :reservation_expiry

  def self.reserve_inventory(bid, offer, expires_at)
    price = offer.price_per_energy.to_d
    amount = (bid.quantity * price).round(2)
    proposal_idpk = SecureRandom.uuid
    bid.update!(
      status: "proposing",
      price_per_energy: price,
      amount: amount,
      proposal_idpk: proposal_idpk,
      expires_at: expires_at
    )
    offer.update!(reserved_quantity: offer.reserved_quantity + bid.quantity)
    save_intention(bid, expires_at)
    publish_offer_update(offer, bid.cycle_id)

    body = reservation_payload(bid)
    store_result(bid, "reserve", 200, body)
    log_after_commit(:info, "saga_reservation_created", bid, proposal_idpk, quantity: bid.quantity)
    Result.new(http_status: 200, body: body)
  end
  private_class_method :reserve_inventory

  def self.save_intention(bid, expires_at)
    SwapIntention.create!(
      idpk: bid.proposal_idpk,
      cycle_id: bid.cycle_id,
      give_amount: bid.quantity,
      take_amount: bid.amount,
      expires_at: expires_at,
      status: :pending
    )
  end
  private_class_method :save_intention

  def self.reject_reservation(bid, reason, available)
    bid.update!(status: "rejected")
    MarketFeed.bid_rejected(bid, reason: reason)
    data = { target: bid.bid_msg_id, offerId: bid.offer_id, requested: bid.quantity }
    data[:available] = available if reason == "QUANTITY_UNAVAILABLE"
    RabbitMQPublisher.publish(
      {
        type: "bid-rejected",
        cycleId: bid.cycle_id,
        reason: reason,
        code: SellMarketBidJob::REJECTION_CODES.fetch(reason),
        data: data
      },
      to_city: bid.buyer_city
    )
    body = rejection_payload(reason, available)
    store_result(bid, "reserve", SellMarketBidJob::REJECTION_CODES.fetch(reason), body)
    log_after_commit(:warn, "saga_reservation_rejected", bid, bid.bid_idpk, reason: reason, available: available)
    Result.new(http_status: SellMarketBidJob::REJECTION_CODES.fetch(reason), body: body)
  end
  private_class_method :reject_reservation

  # Bid en "proposing" cuya reserva no se puede adoptar (datos incompletos o que no calzan): se libera
  # lo que tenga reservado y se rechaza, para que la saga termine limpia en Rechazado y el comprador
  # reciba bid-rejected, en vez de dejar la energía retenida hasta el cleanup.
  def self.release_unadoptable_reservation(bid, offer)
    if offer && bid.side == "sell"
      offer.update!(reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max)
      publish_offer_update(offer, bid.cycle_id)
    end
    SwapIntention.find_by(idpk: bid.proposal_idpk)&.update!(status: :rejected) if bid.proposal_idpk.present?
    reason = offer&.active? ? "QUANTITY_UNAVAILABLE" : "OFFER_WITHDRAWN"
    reject_reservation(bid, reason, available_quantity(offer))
  end
  private_class_method :release_unadoptable_reservation

  # Conflicto de negocio (el bid ya no está para reservar): "reserved": false hace que la Lambda lo
  # devuelva como resultado y la saga termine en Rechazado, no en Falla. No toca la reserva.
  def self.persist_reservation_conflict(bid)
    body = { "reserved" => false, "reason" => "BID_NOT_RESERVABLE", "error" => "BID_NOT_RESERVABLE" }
    store_result(bid, "reserve", 409, body)
    log_after_commit(:warn, "saga_reservation_conflict", bid, bid.bid_idpk, status: bid.status)
    Result.new(http_status: 409, body: body)
  end
  private_class_method :persist_reservation_conflict

  def self.compensate_bid(bid)
    reservation = stored_result(bid, "reserve")
    offer = lock_offer(bid)
    compensated = reservation&.http_status == 200 && reservation.body["reserved"] == true
    released = false
    reason = nil

    if !compensated
      reason = "not_reserved"
    elsif bid.status == "settled"
      compensated = false
      reason = "already_settled"
    elsif ACTIVE_STATUSES.include?(bid.status)
      raise ActiveRecord::RecordNotFound, "Market offer missing for bid #{bid.bid_idpk}" unless offer

      offer.update!(reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max)
      bid.update!(status: "rejected")
      SwapIntention.find_by(idpk: bid.proposal_idpk)&.update!(status: :rejected)
      publish_offer_update(offer, bid.cycle_id)
      released = true
    elsif !RELEASED_STATUSES.include?(bid.status)
      compensated = false
      reason = "reservation_not_active"
    end

    body = compensation_payload(offer, compensated, released, reason)
    store_result(bid, "compensate", 200, body)
    if compensated
      publish_feed_after_commit(
        "saga-compensated",
        bid,
        bid.proposal_idpk.presence || bid.bid_idpk,
        released: released,
        remaining: body["remaining"]
      )
      log_after_commit(:info, "saga_compensated", bid, bid.proposal_idpk.presence || bid.bid_idpk,
                       released: released, remaining: body["remaining"])
    else
      publish_feed_after_commit(
        "saga-failed",
        bid,
        bid.proposal_idpk.presence || bid.bid_idpk,
        reason: reason,
        stage: "compensate"
      )
      log_after_commit(:error, "saga_compensation_failed", bid, bid.proposal_idpk.presence || bid.bid_idpk,
                       reason: reason)
    end
    Result.new(http_status: 200, body: body)
  end
  private_class_method :compensate_bid

  def self.lock_offer(bid)
    MarketOffer.lock.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
  end
  private_class_method :lock_offer

  def self.available_quantity(offer)
    offer ? [offer.remaining - offer.reserved_quantity, 0].max : 0
  end
  private_class_method :available_quantity

  def self.reservation_payload(bid)
    {
      "reserved" => true,
      "bidIdpk" => bid.bid_idpk,
      "proposalIdpk" => bid.proposal_idpk,
      "cycleId" => bid.cycle_id,
      "offerId" => bid.offer_id,
      "quantity" => bid.quantity,
      "pricePerEnergy" => bid.price_per_energy.to_f,
      "amount" => bid.amount.to_f,
      "expiresAt" => bid.expires_at.iso8601
    }
  end
  private_class_method :reservation_payload

  def self.rejection_payload(reason, available)
    body = {
      "reserved" => false,
      "reason" => reason,
      "code" => SellMarketBidJob::REJECTION_CODES.fetch(reason)
    }
    body["available"] = available if reason == "QUANTITY_UNAVAILABLE"
    body
  end
  private_class_method :rejection_payload

  def self.compensation_payload(offer, compensated, released, reason)
    {
      "compensated" => compensated,
      "released" => released,
      "remaining" => available_quantity(offer)
    }.tap { |body| body["reason"] = reason if reason }
  end
  private_class_method :compensation_payload

  def self.publish_offer_update(offer, cycle_id)
    RabbitMQPublisher.publish(
      {
        type: "offer-updated",
        cycleId: cycle_id,
        data: {
          offerId: offer.offer_id,
          remaining: available_quantity(offer),
          pricePerEnergy: offer.price_per_energy
        }
      },
      to_market: true
    )
  end
  private_class_method :publish_offer_update

  def self.store_result(bid, operation, status, body)
    results = bid.saga_reservation.to_h.deep_stringify_keys
    results[operation] = { "httpStatus" => status, "body" => body }
    bid.update!(saga_reservation: results)
  end
  private_class_method :store_result

  def self.stored_result(bid, operation)
    stored = bid.saga_reservation.to_h.deep_stringify_keys[operation]
    return unless stored

    Result.new(http_status: stored.fetch("httpStatus").to_i, body: stored.fetch("body"))
  end
  private_class_method :stored_result

  def self.publish_feed_after_commit(event_type, bid, idpk, payload = {})
    ActiveRecord.after_all_transactions_commit do
      FeedEvent.publish(
        event_type: event_type,
        cycle_id: bid.cycle_id,
        swap_id: bid.swap_id,
        idpk: idpk,
        payload: payload
      )
    end
  end
  private_class_method :publish_feed_after_commit

  def self.log_after_commit(level, event, bid, idpk, **fields)
    ActiveRecord.after_all_transactions_commit do
      StructuredLogger.public_send(
        level,
        event,
        cycle_id: bid.cycle_id,
        swap_id: bid.swap_id,
        idpk: idpk,
        **fields
      )
    end
  end
  private_class_method :log_after_commit
end
