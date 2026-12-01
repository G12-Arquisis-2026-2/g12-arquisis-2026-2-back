# Eventos del mercado para el feed SSE del panel (RF01): ofertas y bids.
#
# Se publican DESPUÉS del commit. FeedEvent.publish hace un INSERT y atrapa sus errores: si fallara
# dentro de nuestra transacción, Postgres la dejaría abortada y se perdería el cambio de estado y su
# fila del outbox sin aviso. Además, así un rollback no deja en el feed algo que no pasó.
# Sin transacción abierta, after_all_transactions_commit corre el bloque de inmediato.
#
# Nunca levanta un error hacia quien la llama: si algo falla, queda en el log.
module MarketFeed
  module_function

  # own: true para nuestra oferta, false para la de otra ciudad
  def offer_published(cycle_id:, offer_id:, city_id:, quantity:, price:, idpk: nil, own: false)
    later("offer-published", cycle_id: cycle_id, idpk: idpk) do
      { offerId: offer_id, cityId: city_id, own: own, quantity: quantity, pricePerEnergy: price }
    end
  end

  # bid: un MarketBid o su bid_idpk. side "buy" = bid nuestro (enviado), "sell" = bid hacia nuestra oferta
  def bid_placed(bid)
    bid_event("bid-placed", bid)
  end

  def bid_accepted(bid)
    bid_event("bid-accepted", bid)
  end

  # reason: el código del contrato (QUANTITY_UNAVAILABLE, OFFER_WITHDRAWN...) o uno nuestro
  def bid_rejected(bid, reason:)
    bid_event("bid-rejected", bid, reason: reason)
  end

  def bid_event(event_type, bid_or_idpk, reason: nil)
    idpk = bid_or_idpk.is_a?(MarketBid) ? bid_or_idpk.bid_idpk : bid_or_idpk
    later(event_type, cycle_id: nil, idpk: idpk) do
      bid = bid_or_idpk.is_a?(MarketBid) ? bid_or_idpk : MarketBid.find_by!(bid_idpk: bid_or_idpk)
      [bid_payload(bid, reason), { cycle_id: bid.cycle_id, swap_id: bid.swap_id, idpk: bid.bid_idpk }]
    end
  end

  # solo datos del mercado: nunca el swapToken ni nada de la wallet
  def bid_payload(bid, reason)
    {
      side: bid.side,
      offerId: bid.offer_id,
      buyerCity: bid.buyer_city,
      sellerCity: bid.seller_city,
      quantity: bid.quantity,
      pricePerEnergy: bid.price_per_energy,
      amount: bid.amount,
      reason: reason
    }
  end

  # Eventos de la saga y de la wallet (saga-started, saga-failed, swap-settled, wallet-transfer):
  # payload ya armado e ids explícitos. También después del commit y sin levantar errores.
  def event(event_type, cycle_id:, swap_id: nil, idpk: nil, **payload)
    later(event_type, cycle_id: cycle_id, idpk: idpk) do
      [payload, { cycle_id: cycle_id, swap_id: swap_id, idpk: idpk }]
    end
  end

  # el bloque arma el payload (o [payload, ids]) cuando ya hubo commit, fuera de la transacción
  def later(event_type, cycle_id:, idpk:, &build)
    ActiveRecord.after_all_transactions_commit { deliver(event_type, cycle_id, idpk, build) }
  rescue StandardError => e
    failed(event_type, e, cycle_id: cycle_id, idpk: idpk)
  end

  def deliver(event_type, cycle_id, idpk, build)
    payload, ids = build.call
    ids ||= { cycle_id: cycle_id, idpk: idpk }
    FeedEvent.publish(event_type: event_type, payload: plain(payload.compact), **ids)
  rescue StandardError => e
    failed(event_type, e, cycle_id: cycle_id, idpk: idpk)
  end

  # BigDecimal se guardaría como texto en el jsonb
  def plain(payload)
    payload.transform_values { |value| value.is_a?(BigDecimal) ? value.to_f : value }
  end

  def failed(event_type, error, cycle_id:, idpk:)
    StructuredLogger.warn("feed_event_not_published", cycle_id: cycle_id, idpk: idpk,
                                                      eventType: event_type, error: error.class.name)
  rescue StandardError
    nil
  end
end
