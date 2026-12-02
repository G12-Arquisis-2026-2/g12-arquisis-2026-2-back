require "test_helper"

class SagaReservationServiceTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @old_city = ENV["CITY_ID"]
    ENV["CITY_ID"] = "TK3"
    @cycle = Cycle.create!(
      cycle_id: "cycle-saga-reservation",
      generation_capacity: 1_000,
      consumption: 800,
      generation_cost: 10,
      sellable: 200,
      buyback_price: 10.5,
      imbalance_price: 100,
      min_bid: 10,
      last_bid_at: 5.minutes.from_now,
      closes_at: 6.minutes.from_now,
      valid_until: 10.minutes.from_now
    )
    @offer = MarketOffer.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: "TK3-cycle-saga-reservation",
      city_id: "TK3",
      quantity: 100,
      remaining: 100,
      reserved_quantity: 0,
      price_per_energy: 20,
      active: true
    )
  end

  teardown do
    @old_city ? ENV["CITY_ID"] = @old_city : ENV.delete("CITY_ID")
  end

  test "reserve adopts the existing job reservation without reserving inventory twice" do
    bid = incoming_bid
    expires_at = 1.minute.from_now.change(usec: 0)
    bid.update!(
      status: "proposing",
      price_per_energy: 20,
      amount: 800,
      proposal_idpk: "proposal-saga-reservation",
      expires_at: expires_at
    )
    @offer.update!(reserved_quantity: 40)
    SwapIntention.create!(
      idpk: bid.proposal_idpk,
      cycle_id: @cycle.cycle_id,
      give_amount: 40,
      take_amount: 800,
      expires_at: expires_at,
      status: :pending
    )

    result = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

    assert_equal 200, result.http_status
    assert_equal true, result.body.fetch("reserved")
    assert_equal 40, @offer.reload.reserved_quantity
    assert_equal bid.proposal_idpk, bid.reload.saga_reservation.dig("reserve", "body", "proposalIdpk")
    # saga-started lo publica start_saga (los dos roles), no la reserva
    assert_equal 0, FeedEvent.where(event_type: "saga-started").count
  end

  test "reserve is idempotent and only reserves a pending bid once" do
    bid = incoming_bid

    first = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)
    second = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

    assert_equal first.body, second.body
    assert_equal "proposing", bid.reload.status
    assert_equal 40, @offer.reload.reserved_quantity
    assert_equal 1, SwapIntention.where(idpk: bid.proposal_idpk).count
    assert_equal 1, OutboxMessage.where(message_type: "offer-updated").count
    assert_equal 0, FeedEvent.where(event_type: "saga-started").count
  end

  test "a reservation without enough time before the close is rejected as MARKET_CLOSED" do
    travel_to Time.utc(2026, 12, 1, 18, 0, 0) do
      @cycle.update!(last_bid_at: 40.seconds.from_now, closes_at: 45.seconds.from_now)
      bid = incoming_bid(quantity: 40)

      result = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

      assert_equal false, result.body.fetch("reserved")
      assert_equal "MARKET_CLOSED", result.body.fetch("reason")
      assert_equal "rejected", bid.reload.status
      assert_equal 0, @offer.reload.reserved_quantity
    end
  end

  test "insufficient inventory returns the expected business rejection" do
    @offer.update!(reserved_quantity: 70)
    bid = incoming_bid(quantity: 40)

    result = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

    assert_equal 409, result.http_status
    assert_equal false, result.body.fetch("reserved")
    assert_equal "QUANTITY_UNAVAILABLE", result.body.fetch("reason")
    assert_equal 30, result.body.fetch("available")
    assert_equal "rejected", bid.reload.status
    assert_equal 70, @offer.reload.reserved_quantity
    assert_equal "bid-rejected", OutboxMessage.find_by!(message_type: "bid-rejected").payload.fetch("type")
  end

  test "a failed outbox insert rolls back the reservation and its feed event" do
    bid = incoming_bid

    with_singleton_stub(RabbitMQPublisher, :publish, ->(*) { raise "outbox unavailable" }) do
      assert_raises(RuntimeError) { SagaReservationService.reserve!(bid_idpk: bid.bid_idpk) }
    end

    assert_equal "pending", bid.reload.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_empty bid.saga_reservation
    assert_equal 0, SwapIntention.count
    assert_equal 0, FeedEvent.where(event_type: "saga-started").count
  end

  test "compensate releases a reservation once and reports the real remaining amount" do
    bid = incoming_bid
    SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

    first = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)
    second = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)

    assert_equal({ "compensated" => true, "released" => true, "remaining" => 100 }, first.body)
    assert_equal first.body, second.body
    assert_equal "rejected", bid.reload.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal 2, OutboxMessage.where(message_type: "offer-updated").count
    assert_equal 1, FeedEvent.where(event_type: "saga-compensated").count
  end

  test "compensate without a reservation does not persist the result and later releases a reservation" do
    bid = incoming_bid

    before_reservation = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)

    assert_equal(
      { "compensated" => false, "released" => false, "remaining" => 100, "reason" => "not_reserved" },
      before_reservation.body
    )
    assert_empty bid.reload.saga_reservation
    assert_equal 0, FeedEvent.where(event_type: "saga-failed").count

    SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)
    after_reservation = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)

    assert_equal true, after_reservation.body.fetch("compensated")
    assert_equal true, after_reservation.body.fetch("released")
    assert_equal 100, after_reservation.body.fetch("remaining")
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal "rejected", bid.reload.status
    assert_equal 1, FeedEvent.where(event_type: "saga-compensated").count
  end

  test "repeated compensate without a reservation does not persist or publish failure" do
    bid = incoming_bid

    first = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)
    second = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)

    assert_equal first.body, second.body
    assert_equal "not_reserved", second.body.fetch("reason")
    assert_empty bid.reload.saga_reservation
    assert_equal "pending", bid.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal 0, FeedEvent.where(event_type: "saga-failed").count
    assert_equal 0, FeedEvent.where(event_type: "saga-compensated").count
  end

  test "compensate does not release inventory for a settled bid" do
    bid = incoming_bid
    SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)
    bid.update!(status: "settled")

    result = SagaReservationService.compensate!(bid_idpk: bid.bid_idpk)

    assert_equal false, result.body.fetch("compensated")
    assert_equal "already_settled", result.body.fetch("reason")
    assert_equal 40, @offer.reload.reserved_quantity
  end

  private

  def with_singleton_stub(owner, name, replacement)
    singleton = owner.singleton_class
    backup = :"original_#{name}_#{object_id}"
    singleton.alias_method(backup, name)
    singleton.define_method(name) { |*arguments| replacement.call(*arguments) }
    yield
  ensure
    singleton.alias_method(name, backup)
    singleton.remove_method(backup)
  end

  def incoming_bid(quantity: 40)
    payload = {
      "idpk" => SecureRandom.uuid,
      "msgId" => SecureRandom.uuid,
      "type" => "bid",
      "cityId" => "COR",
      "cycleId" => @cycle.cycle_id,
      "data" => { "offerId" => @offer.offer_id, "quantity" => quantity }
    }
    MarketBid.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: @offer.offer_id,
      bid_idpk: payload["idpk"],
      bid_msg_id: payload["msgId"],
      side: "sell",
      buyer_city: "COR",
      seller_city: "TK3",
      quantity: quantity,
      status: "pending",
      raw_payload: payload
    )
  end
end
