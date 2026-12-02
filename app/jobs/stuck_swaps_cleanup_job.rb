require "digest"
require "securerandom"

class StuckSwapsCleanupJob < ApplicationJob
  queue_as :default

  SAGA_START_GRACE_PERIOD = 90.minutes
  # Reserva en modo local (SAGA_RESERVATION_ENABLED distinto de "true"): la Lambda compensar no libera nada,
  # así que una saga que termina sin evento de la wallet deja la reserva a cargo de este job. 25 min cubre
  # Proponer (TimeoutSeconds 1200) más sus reintentos, y la libera antes del cierre del ciclo.
  LOCAL_SAGA_GRACE_PERIOD = 25.minutes
  NO_SWAP_ID_GRACE_PERIOD = 1.hour
  # Must stay synchronized with EnergySharkSaga::IDPK_NAMESPACE and both stable-ID tests.
  SAGA_IDPK_NAMESPACE = "1b671a64-40d5-491e-99b0-da01ff1f3341".freeze

  def perform
    now = Time.current
    SwapIntention.pending.where("expires_at < ?", now).find_each do |intention|
      bid = bid_for(intention)
      # El comprador no es el proponente: la wallet rechaza su cancel. Su intent lo cierran
      # swap-settled/swap-expired o la reconciliación de la saga, no este job.
      next if bid&.side == "buy"

      saga_start = saga_start_for(bid)
      next if (intention.swap_id.blank? || saga_start.present?) && !grace_elapsed?(intention, saga_start, now)
      next unless expire_pending_saga_start!(saga_start, now)

      if intention.swap_id.blank?
        release_local_reservation(intention, bid, saga_start, now)
        next
      end

      swap_id = intention.swap_id
      idempotency_key = nil
      intention.with_lock do
        next unless intention.pending? && intention.swap_id == swap_id

        if saga_start
          intention.cancel_idempotency_key = saga_cancel_idempotency_key(saga_start, swap_id)
        else
          intention.cancel_idempotency_key ||= SecureRandom.uuid
        end
        intention.save! if intention.changed?
        idempotency_key = intention.cancel_idempotency_key
      end
      next unless idempotency_key

      result = WalletClient.new.cancel_swap(
        swap_id: swap_id,
        idempotency_key: idempotency_key
      )

      if result&.success?
        intention.cancelled!
        publish_saga_failed(bid, saga_start, "cancelled_by_cleanup") if saga_start
      end
    rescue KeyError, ArgumentError => error
      # Un registro malo no debe frenar la limpieza del resto: el job corre cada minuto.
      StructuredLogger.error(
        "stuck_swap_cleanup_skipped",
        cycle_id: intention.cycle_id,
        swap_id: intention.swap_id,
        idpk: intention.idpk,
        error: error.class.name,
        reason: error.message
      )
    end
  end

  private

  def bid_for(intention)
    bid = MarketBid.find_by(proposal_idpk: intention.idpk)
    bid ||= MarketBid.find_by(accept_idpk: intention.idpk)
    bid ||= MarketBid.find_by(swap_id: intention.swap_id) if intention.swap_id.present?
    bid
  end

  def saga_start_for(bid)
    return unless bid

    OutboxMessage.where(message_type: "saga-start")
                 .where("payload -> 'data' -> 'input' ->> 'bidIdpk' = ?", bid.bid_idpk)
                 .where.not(status: "failed")
                 .order(:id).last
  end

  def grace_elapsed?(intention, saga_start, now)
    anchor = [intention.expires_at, saga_start&.sent_at].compact.max
    grace_period = saga_start.present? ? saga_grace_period : NO_SWAP_ID_GRACE_PERIOD
    anchor && now >= anchor + grace_period
  end

  def saga_grace_period
    ENV.fetch("SAGA_RESERVATION_ENABLED", "false") == "true" ? SAGA_START_GRACE_PERIOD : LOCAL_SAGA_GRACE_PERIOD
  end

  def saga_cancel_idempotency_key(saga_start, swap_id)
    input = saga_start.payload.dig("data", "input")
    raise ArgumentError, "saga-start input must be an object" unless input.is_a?(Hash)

    cancel_idpk = input["cancelIdpk"]
    return cancel_idpk if cancel_idpk

    proposal_idpk = input["proposalIdpk"]
    raise KeyError, "proposalIdpk missing from saga-start input" if proposal_idpk.blank?

    stable_saga_id("cancel:#{proposal_idpk}:#{swap_id}")
  end

  def stable_saga_id(name)
    namespace = [SAGA_IDPK_NAMESPACE.delete("-")].pack("H*")
    bytes = Digest::SHA1.digest(namespace + name)[0, 16].bytes
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    hex = bytes.pack("C*").unpack1("H*")
    [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join("-")
  end

  def expire_pending_saga_start!(saga_start, now)
    return true unless saga_start&.status == "pending"

    saga_start.with_lock do
      next false unless saga_start.status == "pending"
      next false if saga_start.locked_until && saga_start.locked_until > now

      saga_start.mark_failed!("SAGA_START_EXPIRED: grace period exceeded")
      true
    end
  end

  def release_local_reservation(intention, bid, saga_start, now)
    return unless bid&.side == "sell"

    MarketBid.transaction do
      bid.lock!
      intention.lock!
      next unless intention.pending? && intention.swap_id.blank? &&
                  bid.status == "proposing" && bid.swap_id.blank? &&
                  grace_elapsed?(intention, saga_start, now)

      offer = MarketOffer.lock.find_by(
        cycle_id: bid.cycle_id,
        city_id: bid.seller_city,
        offer_id: bid.offer_id
      )
      raise ActiveRecord::RecordNotFound, "Market offer missing for bid #{bid.bid_idpk}" unless offer

      offer.update!(reserved_quantity: [offer.reserved_quantity - bid.quantity, 0].max)
      bid.update!(status: "expired")
      intention.expired!
      publish_saga_failed(bid, saga_start, "released_by_cleanup") if saga_start
    end
  end

  # RF01: una saga que pasó su gracia sin terminar es una falla que Rails sí conoce (una vez por intent:
  # el intent deja de estar pending). Después del commit.
  def publish_saga_failed(bid, saga_start, reason)
    MarketFeed.event("saga-failed", cycle_id: bid.cycle_id, swap_id: bid.swap_id,
                                    idpk: saga_start.payload.dig("data", "name"), reason: reason, stage: "cleanup")
  end
end
