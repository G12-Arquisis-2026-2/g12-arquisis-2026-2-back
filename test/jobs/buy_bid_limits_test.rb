require "test_helper"

# Lazo de producción: la wallet rechazaba nuestro accept con INSUFFICIENT_ASSET, el bid quedaba
# "rejected", MarketSwapEventService encolaba MarketCycleJob y send_best_bid volvía a pujar en el
# mismo ciclo (69 bids en 8 minutos).
class BuyBidLimitsTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @old_city = ENV["CITY_ID"]
    @old_max = ENV["MAX_BUY_BIDS_PER_CYCLE"]
    ENV["CITY_ID"] = "TK3"
    ENV.delete("MAX_BUY_BIDS_PER_CYCLE")
    @strategy = MarketStrategy.create!(
      sell_price_multiplier: 1.1,
      max_buy_effective_price_ratio: 1,
      span_seconds: 60,
      active: true
    )
    DistanceTable.create!(destination_code: "HGW", distance: 100, transport_cost: 0.1, enabled: true)
    @cycle = buying_cycle("cycle-buy-1")
    @warnings = []
  end

  teardown do
    ENV["CITY_ID"] = @old_city
    @old_max ? ENV["MAX_BUY_BIDS_PER_CYCLE"] = @old_max : ENV.delete("MAX_BUY_BIDS_PER_CYCLE")
  end

  test "after an INSUFFICIENT_ASSET on our accept, no more buy bids are sent in that cycle" do
    bid = run_cycle_and_take_bid(@cycle)
    bid.update!(status: "accepting", accept_idpk: SecureRandom.uuid, swap_id: "swap-funds")

    recording_warnings { MarketSwapEventService.call(swap_rejected(bid, "INSUFFICIENT_ASSET")) }

    assert_equal "rejected", bid.reload.status
    @cycle.reload
    assert @cycle.buy_halted_at.present?
    assert_equal "INSUFFICIENT_ASSET", @cycle.buy_halt_reason
    halted_log = @warnings.find { |message, _| message == "buy_bids_halted" }
    assert_equal({ cycle_id: @cycle.cycle_id, swap_id: "swap-funds", idpk: bid.bid_idpk,
                   reason: "INSUFFICIENT_ASSET", asset: "CR", available: -500, required: 44_000 },
                 halted_log.last)

    recording_warnings { 3.times { MarketCycleJob.perform_now(@cycle.cycle_id) } }

    assert_equal 1, buy_bids(@cycle).count
    assert_equal 1, OutboxMessage.where(message_type: "bid").count
    skipped = @warnings.select { |message, _| message == "buy_bid_skipped" }
    assert_equal 3, skipped.size
    assert_equal({ cycle_id: @cycle.cycle_id, rule: "BUY_HALTED", reason: "INSUFFICIENT_ASSET" }, skipped.first.last)
  end

  test "the halt only applies to its cycle: the next cycle bids again" do
    bid = run_cycle_and_take_bid(@cycle)
    bid.update!(status: "accepting", accept_idpk: SecureRandom.uuid, swap_id: "swap-funds")
    MarketSwapEventService.call(swap_rejected(bid, "INSUFFICIENT_ASSET"))
    MarketCycleJob.perform_now(@cycle.cycle_id)
    assert_equal 1, buy_bids(@cycle).count

    next_cycle = buying_cycle("cycle-buy-2")
    MarketCycleJob.perform_now(next_cycle.cycle_id)

    assert_nil next_cycle.reload.buy_halted_at
    assert_equal 1, buy_bids(next_cycle).count
  end

  test "a wallet rejection for another reason does not halt buying" do
    bid = run_cycle_and_take_bid(@cycle)
    bid.update!(status: "accepting", accept_idpk: SecureRandom.uuid, swap_id: "swap-expired")

    MarketSwapEventService.call(swap_rejected(bid, "SWAP_EXPIRED"))
    MarketCycleJob.perform_now(@cycle.cycle_id)

    assert_nil @cycle.reload.buy_halted_at
    assert_equal 2, buy_bids(@cycle).count
  end

  test "an INSUFFICIENT_ASSET of a buyer that accepted our sale does not halt our buying" do
    sale = MarketBid.create!(
      cycle_id: @cycle.cycle_id, offer_id: "TK3-#{@cycle.cycle_id}", bid_idpk: SecureRandom.uuid,
      bid_msg_id: SecureRandom.uuid, side: "sell", buyer_city: "HGW", seller_city: "TK3",
      quantity: 10, status: "proposed", swap_id: "swap-our-sale", proposal_idpk: SecureRandom.uuid
    )
    event = {
      "type" => "swap-rejected", "reason" => "INSUFFICIENT_ASSET", "code" => 402,
      "data" => { "idpk" => SecureRandom.uuid, "operation" => "accept", "swapId" => sale.swap_id,
                  "asset" => "CR", "required" => 2_200 }
    }

    MarketSwapEventService.call(event)

    assert_nil @cycle.reload.buy_halted_at
    MarketCycleJob.perform_now(@cycle.cycle_id)
    assert_equal 1, buy_bids(@cycle).count
  end

  test "never more than one pending buy bid at a time" do
    3.times { MarketCycleJob.perform_now(@cycle.cycle_id) }

    assert_equal 1, buy_bids(@cycle).count
  end

  test "the per-cycle cap stops at MAX_BUY_BIDS_PER_CYCLE (5 by default)" do
    recording_warnings do
      7.times do
        MarketCycleJob.perform_now(@cycle.cycle_id)
        # cada bid lo rechaza el vendedor por otra razón (no fondos): el caso sano vuelve a pujar
        buy_bids(@cycle).where(status: "sent").update_all(status: "rejected")
      end
    end

    assert_equal 5, buy_bids(@cycle).count
    cap_logs = @warnings.select { |message, fields| message == "buy_bid_skipped" && fields[:rule] == "BUY_BID_CAP" }
    assert_equal 2, cap_logs.size
    assert_equal({ cycle_id: @cycle.cycle_id, rule: "BUY_BID_CAP", sent: 5, max: 5 }, cap_logs.first.last)
  end

  test "MAX_BUY_BIDS_PER_CYCLE changes the cap without touching code" do
    ENV["MAX_BUY_BIDS_PER_CYCLE"] = "2"

    4.times do
      MarketCycleJob.perform_now(@cycle.cycle_id)
      buy_bids(@cycle).where(status: "sent").update_all(status: "rejected")
    end

    assert_equal 2, buy_bids(@cycle).count
  end

  private

  def buying_cycle(cycle_id)
    cycle = Cycle.create!(
      cycle_id: cycle_id,
      generation_capacity: 800,
      consumption: 1_000,
      generation_cost: 200,
      sellable: 0,
      buyback_price: 210,
      imbalance_price: 600,
      min_bid: 10,
      market_opens_at: 1.minute.ago,
      last_offer_at: 5.minutes.from_now,
      last_bid_at: 6.minutes.from_now,
      closes_at: 7.minutes.from_now,
      valid_until: 10.minutes.from_now,
      market_strategy: @strategy
    )
    MarketOffer.create!(cycle_id: cycle_id, offer_id: "HGW-#{cycle_id}", city_id: "HGW",
                        quantity: 200, remaining: 200, price_per_energy: 220, active: true)
    cycle
  end

  def run_cycle_and_take_bid(cycle)
    MarketCycleJob.perform_now(cycle.cycle_id)
    buy_bids(cycle).sole
  end

  def buy_bids(cycle)
    MarketBid.where(cycle_id: cycle.cycle_id, side: "buy")
  end

  def swap_rejected(bid, reason)
    {
      "type" => "swap-rejected", "reason" => reason, "code" => 402,
      "data" => { "idpk" => bid.accept_idpk, "operation" => "accept", "swapId" => bid.swap_id,
                  "asset" => "CR", "available" => -500, "required" => 44_000 }
    }
  end

  def recording_warnings
    warnings = @warnings
    singleton = StructuredLogger.singleton_class
    singleton.alias_method(:original_warn_for_test, :warn)
    singleton.define_method(:warn) do |message, **fields|
      warnings << [message, fields]
      original_warn_for_test(message, **fields)
    end
    yield
  ensure
    singleton.alias_method(:warn, :original_warn_for_test)
    singleton.remove_method(:original_warn_for_test)
  end
end
