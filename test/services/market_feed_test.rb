require "test_helper"

# Sin la transacción de los fixtures: así los commits y los errores de Postgres son los de producción
# (dentro de esa transacción un error de SQL la abortaría y el test no podría seguir).
class MarketFeedTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  self.fixture_table_names = []

  TABLES = [FeedEvent, OutboxMessage, MarketBid, MarketOffer, Cycle, ProcessedMessage, SwapIntention, AuditLog].freeze

  setup do
    @previous_city = ENV["CITY_ID"]
    ENV["CITY_ID"] = "TK3"
    @max_ids = TABLES.to_h { |model| [model, model.maximum(:id).to_i] }
  end

  # solo las filas de este test
  teardown do
    TABLES.each { |model| model.where("id > ?", @max_ids[model]).delete_all }
    ENV["CITY_ID"] = @previous_city
  end

  test "an event is published after the commit, not before" do
    inside = nil
    ApplicationRecord.transaction do
      MarketFeed.offer_published(cycle_id: "c-1", offer_id: "HGW-c-1", city_id: "HGW", quantity: 10, price: BigDecimal("2.5"))
      inside = new_events.count
    end

    assert_equal 0, inside
    event = new_events.sole
    assert_equal "offer-published", event.event_type
    assert_equal "c-1", event.cycle_id
    assert_equal({ "offerId" => "HGW-c-1", "cityId" => "HGW", "own" => false, "quantity" => 10, "pricePerEnergy" => 2.5 },
                 event.payload)
  end

  test "nothing is published if the transaction rolls back" do
    ApplicationRecord.transaction do
      MarketFeed.offer_published(cycle_id: "c-1", offer_id: "HGW-c-1", city_id: "HGW", quantity: 10, price: 2)
      raise ActiveRecord::Rollback
    end

    assert_empty new_events
  end

  test "outside a transaction it is published right away" do
    MarketFeed.bid_rejected(create_bid(side: "buy"), reason: "QUANTITY_UNAVAILABLE")

    event = new_events.sole
    assert_equal ["bid-rejected", "QUANTITY_UNAVAILABLE", "buy"], [event.event_type, event.payload["reason"], event.payload["side"]]
  end

  test "if the feed insert fails in Postgres, the job goes on and the bid change and its outbox row are kept" do
    cycle = create_cycle
    offer = MarketOffer.create!(cycle_id: cycle.cycle_id, offer_id: "TK3-#{cycle.cycle_id}", city_id: "TK3", quantity: 20,
                                remaining: 20, reserved_quantity: 0, price_per_energy: 2, active: true)
    # 5 kWh con min_bid 10: el job lo rechaza con BID_TOO_SMALL
    bid = create_bid(cycle_id: cycle.cycle_id, offer_id: offer.offer_id,
                     raw_payload: { "cityId" => "COR", "data" => { "offerId" => offer.offer_id, "quantity" => 5 } })

    with_failing_feed_insert { SellMarketBidJob.perform_now(bid.bid_idpk) }

    assert_equal "rejected", bid.reload.status
    rejection = OutboxMessage.where("id > ?", @max_ids[OutboxMessage]).sole
    assert_equal ["bid-rejected", "BID_TOO_SMALL", "city.COR", "pending"],
                 [rejection.message_type, rejection.payload["reason"], rejection.routing_key, rejection.status]
    assert_empty new_events
  end

  test "an error while publishing never reaches the caller and is logged" do
    logs = capture_logs do
      with_singleton(FeedEvent, :publish, ->(**) { raise IOError, "sin base" }) do
        ApplicationRecord.transaction { MarketFeed.bid_accepted(create_bid) }
      end
    end

    line = JSON.parse(logs.find { |text| text.include?("feed_event_not_published") })
    assert_equal ["WARN", "bid-accepted", "IOError"], line.values_at("level", "eventType", "error")
  end

  test "a bid that cannot be found is only logged" do
    logs = capture_logs { MarketFeed.bid_placed("idpk-que-no-existe") }

    assert_empty new_events
    assert(logs.any? { |text| text.include?("feed_event_not_published") && text.include?("idpk-que-no-existe") })
  end

  test "bid events carry cycle, swap and idpk, and never the swap token" do
    bid = create_bid(swap_id: "swap-1", price_per_energy: BigDecimal("0.2"), amount: BigDecimal("8"))

    MarketFeed.bid_accepted(bid)

    event = new_events.sole
    assert_equal [bid.cycle_id, "swap-1", bid.bid_idpk], [event.cycle_id, event.swap_id, event.idpk]
    assert_equal %w[amount buyerCity offerId pricePerEnergy quantity sellerCity side], event.payload.keys.sort
    assert_equal [0.2, 8.0], event.payload.values_at("pricePerEnergy", "amount")
  end

  test "the market processor publishes offers from other cities, received bids and received rejections" do
    MarketMessageProcessor.call(event("offer", "HGW", { offerId: "HGW-c-1", quantity: 30, pricePerEnergy: 1.5 }))
    MarketMessageProcessor.call(event("offer", "TK3", { offerId: "TK3-c-1", quantity: 20, pricePerEnergy: 1.0 }))
    MarketMessageProcessor.call(event("offer-updated", "HGW", { offerId: "HGW-c-1", remaining: 25, pricePerEnergy: 1.5 }))
    received = event("bid", "COR", { offerId: "TK3-c-1", quantity: 5 })
    MarketMessageProcessor.call(received)
    ours = create_bid(side: "buy", buyer_city: "TK3", seller_city: "HGW")
    MarketMessageProcessor.call(event("bid-rejected", "HGW", { target: ours.bid_msg_id, offerId: ours.offer_id, requested: 5 },
                                      reason: "OFFER_WITHDRAWN"))

    offer, placed, rejected = new_events.order(:id).to_a
    assert_equal 3, new_events.count, "ni nuestra propia oferta ni offer-updated van al feed"
    assert_equal ["offer-published", "HGW", false], [offer.event_type, offer.payload["cityId"], offer.payload["own"]]
    assert_equal ["bid-placed", received["idpk"], "sell"], [placed.event_type, placed.idpk, placed.payload["side"]]
    assert_equal ["bid-rejected", ours.bid_idpk, "OFFER_WITHDRAWN"], [rejected.event_type, rejected.idpk, rejected.payload["reason"]]
  end

  private

  def new_events
    FeedEvent.where("id > ?", @max_ids[FeedEvent])
  end

  def create_cycle
    Cycle.create!(cycle_id: "cycle-feed-#{SecureRandom.hex(3)}", generation_capacity: 100, consumption: 80,
                  generation_cost: 10, sellable: 20, buyback_price: 10, imbalance_price: 100, min_bid: 10,
                  closes_at: 10.minutes.from_now, valid_until: 15.minutes.from_now)
  end

  def create_bid(**attributes)
    MarketBid.create!({ cycle_id: "cycle-feed", offer_id: "TK3-cycle-feed", bid_idpk: SecureRandom.uuid,
                        bid_msg_id: SecureRandom.uuid, side: "sell", buyer_city: "COR", seller_city: "TK3",
                        quantity: 5, status: "pending" }.merge(attributes))
  end

  def event(type, city, data, **extra)
    { "idpk" => SecureRandom.uuid, "msgId" => SecureRandom.uuid, "type" => type, "cityId" => city,
      "cycleId" => "cycle-feed", "timestamp" => Time.now.utc.iso8601, "data" => data.deep_stringify_keys,
      **extra.transform_keys(&:to_s) }
  end

  # el INSERT del evento choca con un error real de Postgres
  def with_failing_feed_insert(&)
    with_singleton(FeedEvent, :create!, ->(**) { FeedEvent.connection.execute("SELECT 1/0") }, &)
  end

  def with_singleton(owner, name, replacement)
    original = owner.method(name)
    owner.define_singleton_method(name, &replacement)
    yield
  ensure
    owner.define_singleton_method(name, original)
  end

  def capture_logs
    lines = []
    logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(StringIO.new).tap do |fake|
      fake.define_singleton_method(:add) { |_severity, message = nil, progname = nil| lines << (message || progname).to_s }
    end
    yield
    lines
  ensure
    Rails.logger = logger
  end
end
