require "test_helper"

class SagaReservationServiceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  self.fixture_table_names = []

  TABLES = [FeedEvent, OutboxMessage, SwapIntention, MarketBid, MarketOffer, Cycle].freeze

  setup do
    @previous_city = ENV["CITY_ID"]
    ENV["CITY_ID"] = "TK3"
    @max_ids = TABLES.to_h { |model| [model, model.maximum(:id).to_i] }
    @cycle = Cycle.create!(
      cycle_id: "cycle-saga-reservation-#{SecureRandom.hex(3)}",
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
      offer_id: "TK3-#{@cycle.cycle_id}",
      city_id: "TK3",
      quantity: 100,
      remaining: 100,
      reserved_quantity: 0,
      price_per_energy: 20,
      active: true
    )
    @bid = incoming_bid(quantity: 40)
  end

  teardown do
    TABLES.each { |model| model.where("id > ?", @max_ids[model]).delete_all }
    ENV["CITY_ID"] = @previous_city
  end

  test "reserves capacity and replays the same result without repeating outbox effects" do
    first = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)
    replay = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)

    assert_equal first, replay
    assert_equal true, first.body.fetch("reserved")
    assert_equal @bid.bid_idpk, first.body.fetch("bidIdpk")
    assert_equal 40, @offer.reload.reserved_quantity
    assert_equal 1, OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).where(message_type: "offer-updated").count
    update = OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).find_by!(message_type: "offer-updated")
    assert_equal 60, update.payload.dig("data", "remaining")
    assert_equal first.body.fetch("proposalIdpk"), @bid.reload.proposal_idpk
    assert_equal "pending", SwapIntention.find_by!(idpk: @bid.proposal_idpk).status
  end

  test "insufficient reservation enqueues one bid rejection and replays its original result" do
    @offer.update!(reserved_quantity: 70)

    first = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)
    replay = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)

    assert_equal first, replay
    assert_equal 409, first.http_status
    assert_equal({ "reserved" => false, "reason" => "QUANTITY_UNAVAILABLE", "code" => 409, "available" => 30 },
                 first.body)
    assert_equal "rejected", @bid.reload.status
    assert_equal 1, OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).where(message_type: "bid-rejected").count
    assert_equal 0, OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).where(message_type: "offer-updated").count
    assert_equal 1, FeedEvent.where("id > ?", @max_ids[FeedEvent]).where(event_type: "saga-failed").count
  end

  test "rolls back the reservation when its offer update cannot enter the outbox" do
    with_singleton(RabbitMQPublisher, :publish, ->(*) { raise IOError, "outbox unavailable" }) do
      assert_raises(IOError) { SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk) }
    end

    assert_equal "pending", @bid.reload.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_empty SwapIntention.where(idpk: @bid.proposal_idpk)
    assert_empty OutboxMessage.where("id > ?", @max_ids[OutboxMessage])
    assert_empty @bid.reload.saga_reservation
  end

  test "compensation releases reservation once and reports the persisted available quantity" do
    SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)

    first = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)
    replay = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)

    assert_equal first, replay
    assert_equal({ "compensated" => true, "released" => true, "remaining" => 100 }, first.body)
    assert_equal "rejected", @bid.reload.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal 2, OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).where(message_type: "offer-updated").count
    assert_equal 1, FeedEvent.where("id > ?", @max_ids[FeedEvent]).where(event_type: "saga-compensated").count
  end

  test "does not release settled inventory" do
    SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)
    @offer.reload.update!(remaining: 60, reserved_quantity: 0)
    @bid.update!(status: "settled")

    result = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)

    assert_equal(
      { "compensated" => false, "released" => false, "remaining" => 60, "reason" => "already_settled" },
      result.body
    )
    assert_equal "settled", @bid.reload.status
    assert_equal 0, @offer.reload.reserved_quantity
    assert_empty FeedEvent.where("id > ?", @max_ids[FeedEvent]).where(event_type: "saga-compensated")
    assert_equal 1, FeedEvent.where("id > ?", @max_ids[FeedEvent]).where(event_type: "saga-failed").count
  end

  test "an unsuccessful compensation emits one failure event and replays idempotently" do
    first = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)
    replay = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)

    assert_equal first, replay
    assert_equal(
      { "compensated" => false, "released" => false, "remaining" => 100, "reason" => "not_reserved" },
      first.body
    )
    failure = FeedEvent.where("id > ?", @max_ids[FeedEvent]).find_by!(event_type: "saga-failed")
    assert_equal @cycle.cycle_id, failure.cycle_id
    assert_equal @bid.bid_idpk, failure.idpk
    assert_equal({ "reason" => "not_reserved", "stage" => "compensate" }, failure.payload)
    assert_equal 0, @offer.reload.reserved_quantity
  end

  private

  def with_singleton(owner, name, replacement)
    original = owner.method(name)
    owner.define_singleton_method(name, &replacement)
    yield
  ensure
    owner.define_singleton_method(name, original)
  end

  def incoming_bid(quantity:)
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
