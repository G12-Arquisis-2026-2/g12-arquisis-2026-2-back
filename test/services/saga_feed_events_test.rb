require "test_helper"

# RF01: eventos de la saga y de la wallet en el feed, siempre después del commit.
class SagaFeedEventsTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @env = ENV.to_h.slice("CITY_ID")
    ENV["CITY_ID"] = "TK3"
  end

  teardown { @env.key?("CITY_ID") ? ENV["CITY_ID"] = @env["CITY_ID"] : ENV.delete("CITY_ID") }

  test "start_saga publishes saga-started for both roles after the commit, and nothing on rollback" do
    inside = nil
    ApplicationRecord.transaction do
      RabbitMQPublisher.start_saga(role: :seller, name: "bid-idpk-1", input: { cycleId: "c-1" })
      RabbitMQPublisher.start_saga(role: :buyer, name: "accepted-idpk-1", input: { cycleId: "c-1", swapId: "swap-1" })
      inside = FeedEvent.count
    end
    ApplicationRecord.transaction do
      RabbitMQPublisher.start_saga(role: :seller, name: "bid-idpk-2", input: { cycleId: "c-1" })
      raise ActiveRecord::Rollback
    end

    assert_equal 0, inside
    events = FeedEvent.where(event_type: "saga-started").order(:id)
    assert_equal [["bid-idpk-1", "seller", nil], ["accepted-idpk-1", "buyer", "swap-1"]],
                 events.map { |event| [event.idpk, event.payload["role"], event.swap_id] }
    assert_equal ["c-1"], events.map(&:cycle_id).uniq
  end

  test "swap-settled and wallet-transfer go out after the processor commit, once" do
    bid = MarketBid.create!(cycle_id: "c-1", offer_id: "HGW-c-1", bid_idpk: SecureRandom.uuid, bid_msg_id: SecureRandom.uuid,
                            side: "buy", buyer_city: "TK3", seller_city: "HGW", quantity: 5, price_per_energy: 2,
                            amount: 10, status: "accepting", swap_id: "swap-1")
    event = { "type" => "swap-settled", "cycleId" => "c-1", "data" => { "swapId" => "swap-1", "idpk" => "settle-1" } }
    inside = nil

    ApplicationRecord.transaction do
      MarketSwapEventService.call(event)
      inside = FeedEvent.count
    end
    ApplicationRecord.transaction { MarketSwapEventService.call(event) }

    assert_equal 0, inside
    assert_equal ["settle-1"], FeedEvent.where(event_type: "swap-settled").pluck(:idpk)
    transfer = FeedEvent.where(event_type: "wallet-transfer").sole
    assert_equal [bid.bid_idpk, "swap-1", "c-1"], [transfer.idpk, transfer.swap_id, transfer.cycle_id]
    assert_equal({ "side" => "buy", "direction" => "in", "kwh" => 5, "credits" => 10.0, "counterparty" => "HGW" },
                 transfer.payload)
  end

  test "a business rejection of the reservation is not a saga failure" do
    Cycle.create!(cycle_id: "c-1", generation_capacity: 100, consumption: 50, generation_cost: 1, sellable: 50,
                  buyback_price: 1, imbalance_price: 10, min_bid: 10, closes_at: 10.minutes.from_now,
                  valid_until: 20.minutes.from_now)
    MarketOffer.create!(cycle_id: "c-1", offer_id: "TK3-c-1", city_id: "TK3", quantity: 50, remaining: 50,
                        reserved_quantity: 0, price_per_energy: 2, active: true)
    bid = MarketBid.create!(cycle_id: "c-1", offer_id: "TK3-c-1", bid_idpk: SecureRandom.uuid, bid_msg_id: SecureRandom.uuid,
                            side: "sell", buyer_city: "COR", seller_city: "TK3", quantity: 5, status: "pending",
                            raw_payload: { "cityId" => "COR", "data" => { "offerId" => "TK3-c-1", "quantity" => 5 } })

    result = SagaReservationService.reserve!(bid_idpk: bid.bid_idpk)

    assert_equal "BID_TOO_SMALL", result.body["reason"]
    assert_equal ["bid-rejected"], FeedEvent.pluck(:event_type)
  end

  test "the cleanup publishes saga-failed once when it releases a seller bid whose saga never finished" do
    MarketOffer.create!(cycle_id: "c-1", offer_id: "TK3-c-1", city_id: "TK3", quantity: 50, remaining: 50,
                        reserved_quantity: 5, price_per_energy: 2, active: true)
    bid = MarketBid.create!(cycle_id: "c-1", offer_id: "TK3-c-1", bid_idpk: SecureRandom.uuid, bid_msg_id: SecureRandom.uuid,
                            side: "sell", buyer_city: "COR", seller_city: "TK3", quantity: 5, status: "proposing",
                            proposal_idpk: SecureRandom.uuid, expires_at: 3.hours.ago, amount: 10)
    SwapIntention.create!(idpk: bid.proposal_idpk, cycle_id: "c-1", give_amount: 5, take_amount: 10,
                          expires_at: 3.hours.ago, status: :pending)
    ApplicationRecord.transaction do
      RabbitMQPublisher.start_saga(role: :seller, name: bid.bid_idpk, input: { cycleId: "c-1", bidIdpk: bid.bid_idpk })
    end
    OutboxMessage.where(message_type: "saga-start").update_all(status: "sent", sent_at: 3.hours.ago)

    2.times { StuckSwapsCleanupJob.perform_now }

    assert_equal "expired", bid.reload.status
    failed = FeedEvent.where(event_type: "saga-failed").sole
    assert_equal [bid.bid_idpk, "released_by_cleanup", "cleanup"], [failed.idpk, failed.payload["reason"], failed.payload["stage"]]
  end
end
