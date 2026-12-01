class CycleReconciliationJob < ApplicationJob
  queue_as :default

  def perform(cycle_id)
    cycle = Cycle.find_by(cycle_id: cycle_id)
    return unless cycle

    wallet_balance = WalletClient.new.get_balance
    return unless wallet_balance.is_a?(Hash)

    balances = wallet_balance["assets"] || wallet_balance["balances"] || wallet_balance
    actual_cr = asset_total(balances["CR"] || balances["cr"])
    actual_kwh = asset_total(balances["KWH"] || balances["kwh"])

    settled = SwapIntention.settled.where(cycle_id: cycle_id)
    expected_cr = settled.sum(:take_amount).to_d - settled.sum(:give_amount).to_d
    expected_kwh = settled.sum(:give_amount).to_d - settled.sum(:take_amount).to_d
    cr_delta = actual_cr - expected_cr
    kwh_delta = actual_kwh - expected_kwh
    deltas = { "CR" => cr_delta, "KWH" => kwh_delta }
    details = reconciliation_details(cycle_id).merge(
      "delta" => deltas.transform_values(&:to_f)
    )

    cycle.update!(
      cr_delta: cr_delta,
      kwh_delta: kwh_delta,
      reconciliation_details: details,
      reconciled_at: Time.current
    )

    metric_status = report_metrics(cycle_id, deltas)
    feed_event = FeedEvent.publish(
      event_type: "ledger-reconciled",
      cycle_id: cycle_id,
      payload: {
        localBalance: { CR: expected_cr.to_f, KWH: expected_kwh.to_f },
        walletBalance: { CR: actual_cr.to_f, KWH: actual_kwh.to_f },
        delta: deltas.transform_values(&:to_f)
      }
    )
    StructuredLogger.info(
      "ledger_reconciled",
      cycle_id: cycle_id,
      delta: details["delta"],
      probable_cause: details["probableCause"],
      reconciliation_details: details["evidence"],
      new_relic: metric_status,
      feed: feed_event ? "published" : "failed"
    )
  end

  private

  def reconciliation_details(cycle_id)
    in_flight_intentions = SwapIntention.pending.where(cycle_id: cycle_id)
                                             .order(:id).pluck(:idpk, :swap_id)
    active_bids = MarketBid.where(cycle_id: cycle_id, status: %w[proposing proposed accepting])
                           .order(:id).pluck(:bid_idpk, :swap_id, :status)
    retained_reservations = MarketOffer.where(cycle_id: cycle_id)
                                       .where("reserved_quantity > 0")
                                       .order(:offer_id).pluck(:offer_id, :reserved_quantity)

    causes = []
    causes << "in_flight_swaps" if in_flight_intentions.any? || active_bids.any?
    causes << "retained_reservations" if retained_reservations.any?

    {
      "probableCause" => causes.first || "desconocida",
      "possibleCauses" => causes.presence || ["desconocida"],
      "evidence" => {
        "inFlightSwapIntentions" => in_flight_intentions.map { |idpk, swap_id| { "idpk" => idpk, "swapId" => swap_id } },
        "activeBids" => active_bids.map { |idpk, swap_id, status| { "bidIdpk" => idpk, "swapId" => swap_id, "status" => status } },
        "retainedReservations" => retained_reservations.map do |offer_id, quantity|
          { "offerId" => offer_id, "quantity" => quantity }
        end
      }
    }
  end

  def report_metrics(cycle_id, deltas)
    return "inactivo" unless agent_started?

    deltas.each do |asset, delta|
      NewRelic::Agent.record_custom_event(
        # "Metric" es un tipo reservado de New Relic: con ese nombre el evento se descarta
        "LedgerDelta",
        { metricName: "ledger.delta", delta: delta.to_f, cycleId: cycle_id, asset: asset }
      )
    end
    "registrado"
  rescue StandardError => error
    "error:#{error.class}"
  end

  def agent_started?
    defined?(NewRelic::Agent) && NewRelic::Agent.agent&.started? && NewRelic::Agent.config[:agent_enabled]
  end

  def asset_total(asset)
    return decimal_value(asset) unless asset.is_a?(Hash)

    decimal_value(asset["available"]) + decimal_value(asset["held"])
  end

  def decimal_value(value)
    return 0.to_d if value.nil?

    value.respond_to?(:to_d) ? value.to_d : BigDecimal(value.to_s)
  end
end