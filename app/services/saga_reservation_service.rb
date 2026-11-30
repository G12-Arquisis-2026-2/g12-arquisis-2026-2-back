class SagaReservationService
  Result = Struct.new(:http_status, :body, keyword_init: true)
  RESERVATION_STATUSES = %w[proposing proposed accepting].freeze
  RELEASED_STATUSES = %w[rejected cancelled expired].freeze

  def self.reserve!(bid_idpk:)
    ApplicationRecord.transaction do
      bid = MarketBid.lock.find_by!(bid_idpk: bid_idpk)
      return stored_result(bid, "reserve") if stored_result(bid, "reserve")
      return persist_existing_reservation(bid) if RESERVATION_STATUSES.include?(bid.status)
      return persist_not_reservable(bid) unless bid.status == "pending"

      reserve_pending_bid(bid)
    end
  end

  def self.compensate!(bid_idpk:)
    ApplicationRecord.transaction do
      bid = MarketBid.lock.find_by!(bid_idpk: bid_idpk)
      return stored_result(bid, "compensate") if stored_result(bid, "compensate")

      compensate_bid(bid)
    end
  end

  def self.reserve_pending_bid(bid)
    offer = lock_offer(bid)
    available = available_quantity(offer)
    reason = rejection_reason(bid, offer, available)
    return reject_reservation(bid, reason, available) if reason

    expires_at = reservation_expiry(Cycle.find_by!(cycle_id: bid.cycle_id))
    return reject_reservation(bid, "MARKET_CLOSED", available) unless expires_at

    reserve_inventory(bid, offer, expires_at)
  end
  private_class_method :reserve_pending_bid

  def self.lock_offer(bid)
    MarketOffer.lock.find_by(cycle_id: bid.cycle_id, city_id: bid.seller_city, offer_id: bid.offer_id)
  end
  private_class_method :lock_offer

  def self.rejection_reason(bid, offer, available)
    return "OFFER_WITHDRAWN" unless offer&.active?

    cycle = Cycle.find_by(cycle_id: bid.cycle_id)
    return "OFFER_WITHDRAWN" unless cycle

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
    proposal_idpk = bid.proposal_idpk.presence || SecureRandom.uuid
    bid.update!(
      status: "proposing",
      price_per_energy: price,
      amount: amount,
      proposal_idpk: proposal_idpk,
      expires_at: expires_at
    )
    offer.update!(reserved_quantity: offer.reserved_quantity + bid.quantity)
    save_intention(bid, amount, expires_at)
    publish_offer_update(offer, bid.cycle_id)
    body = reservation_payload(bid)
    store_result(bid, "reserve", 200, body)
    StructuredLogger.info(
      "saga_reservation_created",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: proposal_idpk,
      quantity: bid.quantity
    )
    Result.new(http_status: 200, body: body)
  end
  private_class_method :reserve_inventory

  def self.save_intention(bid, amount, expires_at)
    intention = SwapIntention.find_or_initialize_by(idpk: bid.proposal_idpk)
    intention.update!(
      give_amount: bid.quantity,
      take_amount: amount,
      expires_at: expires_at,
      cycle_id: bid.cycle_id,
      status: :pending
    )
  end
  private_class_method :save_intention

  def self.persist_existing_reservation(bid)
    body = reservation_payload(bid)
    store_result(bid, "reserve", 200, body)
    Result.new(http_status: 200, body: body)
  end
  private_class_method :persist_existing_reservation

  def self.persist_not_reservable(bid)
    body = { "reserved" => false, "reason" => "BID_NOT_RESERVABLE" }
    store_result(bid, "reserve", 409, body)
    Result.new(http_status: 409, body: body)
  end
  private_class_method :persist_not_reservable

  def self.reject_reservation(bid, reason, available)
    bid.update!(status: "rejected")
    enqueue_rejection(bid, reason, available)
    FeedEvent.publish(
      event_type: "saga-failed",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: bid.bid_idpk,
      payload: { reason: reason, stage: "reserve" }
    )
    body = rejection_payload(reason, available)
    store_result(bid, "reserve", SellMarketBidJob::REJECTION_CODES.fetch(reason), body)
    StructuredLogger.warn(
      "saga_reservation_rejected",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: bid.bid_idpk,
      reason: reason,
      available: available
    )
    Result.new(http_status: SellMarketBidJob::REJECTION_CODES.fetch(reason), body: body)
  end
  private_class_method :reject_reservation

  def self.enqueue_rejection(bid, reason, available)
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
  end
  private_class_method :enqueue_rejection

  def self.compensate_bid(bid)
    offer = lock_offer(bid)
    reserve_record = stored_result(bid, "reserve")
    reservation_exists = reserve_record&.http_status == 200 && reserve_record.body["reserved"] == true
    return persist_uncompensated(bid, offer, "already_settled") if bid.status == "settled"

    released = release_active_reservation(bid, offer)
    compensated = released || (reservation_exists && RELEASED_STATUSES.include?(bid.status))
    reason = "not_reserved" unless compensated
    publish_saga_failure(bid, reason, "compensate") unless compensated
    body = compensation_payload(offer, compensated, released, reason)
    store_result(bid, "compensate", 200, body)
    publish_compensated(bid, body) if compensated
    Result.new(http_status: 200, body: body)
  end
  private_class_method :compensate_bid

  def self.release_active_reservation(bid, offer)
    return false unless reservation_exists?(bid) && RESERVATION_STATUSES.include?(bid.status)
    raise ActiveRecord::RecordNotFound, "Market offer missing for bid #{bid.bid_idpk}" unless offer

    offer.update!(reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max)
    bid.update!(status: "rejected")
    SwapIntention.find_by(idpk: bid.proposal_idpk)&.update!(status: :rejected)
    publish_offer_update(offer, bid.cycle_id)
    true
  end
  private_class_method :release_active_reservation

  def self.reservation_exists?(bid)
    stored = stored_result(bid, "reserve")
    stored&.http_status == 200 && stored.body["reserved"] == true
  end
  private_class_method :reservation_exists?

  def self.persist_uncompensated(bid, offer, reason)
    body = compensation_payload(offer, false, false, reason)
    store_result(bid, "compensate", 200, body)
    publish_saga_failure(bid, reason, "compensate")
    Result.new(http_status: 200, body: body)
  end
  private_class_method :persist_uncompensated

  def self.publish_saga_failure(bid, reason, stage)
    idpk = bid.proposal_idpk.presence || bid.bid_idpk
    FeedEvent.publish(
      event_type: "saga-failed",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: idpk,
      payload: { reason: reason, stage: stage }
    )
    StructuredLogger.error(
      "saga_failed",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: idpk,
      reason: reason,
      stage: stage
    )
  end
  private_class_method :publish_saga_failure

  def self.compensation_payload(offer, compensated, released, reason = nil)
    {
      "compensated" => compensated,
      "released" => released,
      "remaining" => available_quantity(offer)
    }.tap { |body| body["reason"] = reason if reason }
  end
  private_class_method :compensation_payload

  def self.publish_compensated(bid, body)
    idpk = bid.proposal_idpk.presence || bid.bid_idpk
    FeedEvent.publish(
      event_type: "saga-compensated",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: idpk,
      payload: { offerId: bid.offer_id, released: body["released"], remaining: body["remaining"] }
    )
    StructuredLogger.info(
      "saga_compensated",
      cycle_id: bid.cycle_id,
      swap_id: bid.swap_id,
      idpk: idpk,
      released: body["released"],
      remaining: body["remaining"]
    )
  end
  private_class_method :publish_compensated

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
    body = { "reserved" => false, "reason" => reason, "code" => SellMarketBidJob::REJECTION_CODES.fetch(reason) }
    body["available"] = available if reason == "QUANTITY_UNAVAILABLE"
    body
  end
  private_class_method :rejection_payload

  def self.stored_result(bid, operation)
    stored = bid.saga_reservation.to_h.deep_stringify_keys[operation]
    return unless stored

    Result.new(http_status: stored.fetch("httpStatus"), body: stored.fetch("body"))
  end
  private_class_method :stored_result

  def self.store_result(bid, operation, status, body)
    results = bid.saga_reservation.to_h.deep_stringify_keys
    results[operation] = { "httpStatus" => status, "body" => body }
    bid.update!(saga_reservation: results)
  end
  private_class_method :store_result
end
