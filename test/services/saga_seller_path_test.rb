require "test_helper"

# Camino real de la saga del vendedor, sin dobles en el servicio: SellMarketBidJob reserva y encola
# start_saga, y después la Lambda reservar/compensar llama a SagaReservationService.
class SagaSellerPathTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @env = ENV.to_h.slice("CITY_ID", "SAGA_START_ENABLED", "SAGA_SELLER_ENABLED")
    ENV["CITY_ID"] = "TK3"
    ENV["SAGA_START_ENABLED"] = "true"
    ENV.delete("SAGA_SELLER_ENABLED")
    Cycle.create!(cycle_id: "c-path", generation_capacity: 100, consumption: 50, generation_cost: 1, sellable: 50,
                  buyback_price: 1, imbalance_price: 10, min_bid: 1, closes_at: 10.minutes.from_now,
                  valid_until: 20.minutes.from_now)
    @offer = MarketOffer.create!(cycle_id: "c-path", offer_id: "TK3-c-path", city_id: "TK3", quantity: 50, remaining: 50,
                                 reserved_quantity: 0, price_per_energy: 2, active: true)
    @bid = MarketBid.create!(cycle_id: "c-path", offer_id: @offer.offer_id, bid_idpk: SecureRandom.uuid,
                             bid_msg_id: SecureRandom.uuid, side: "sell", buyer_city: "COR", seller_city: "TK3",
                             quantity: 5, status: "pending",
                             raw_payload: { "cityId" => "COR", "data" => { "offerId" => @offer.offer_id, "quantity" => 5 } })
  end

  teardown do
    %w[CITY_ID SAGA_START_ENABLED SAGA_SELLER_ENABLED].each { |key| @env.key?(key) ? ENV[key] = @env[key] : ENV.delete(key) }
  end

  test "the job reservation is adopted by reserve! and released by compensate!" do
    SellMarketBidJob.perform_now(@bid.bid_idpk)

    assert_equal "proposing", @bid.reload.status
    assert_equal "c-path", SwapIntention.find_by!(idpk: @bid.proposal_idpk).cycle_id
    assert_equal @bid.bid_idpk, OutboxMessage.find_by!(message_type: "saga-start").payload.dig("data", "name")

    reserve = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)
    assert_equal 200, reserve.http_status
    assert_equal [true, @bid.proposal_idpk], reserve.body.values_at("reserved", "proposalIdpk")
    assert_equal 5, @offer.reload.reserved_quantity, "adoptar no reserva dos veces"

    compensate = SagaReservationService.compensate!(bid_idpk: @bid.bid_idpk)
    assert_equal [true, true], compensate.body.values_at("compensated", "released")
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal "rejected", @bid.reload.status
  end

  test "a proposing bid whose reservation cannot be adopted is released and rejected as a business result" do
    SellMarketBidJob.perform_now(@bid.bid_idpk)
    SwapIntention.find_by!(idpk: @bid.reload.proposal_idpk).update!(take_amount: 999)

    result = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)

    assert_equal 409, result.http_status
    assert_equal [false, "QUANTITY_UNAVAILABLE"], result.body.values_at("reserved", "reason")
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal "rejected", @bid.reload.status
    assert_equal "rejected", SwapIntention.find_by!(idpk: @bid.proposal_idpk).status
    rejection = OutboxMessage.find_by!(message_type: "bid-rejected")
    assert_equal ["city.COR", @bid.bid_msg_id], [rejection.routing_key, rejection.payload.dig("data", "target")]
  end

  test "a bid that is no longer reservable is a business conflict and nothing is released" do
    @offer.update!(reserved_quantity: 7)
    @bid.update!(status: "settled")

    result = SagaReservationService.reserve!(bid_idpk: @bid.bid_idpk)

    assert_equal 409, result.http_status
    assert_equal [false, "BID_NOT_RESERVABLE"], result.body.values_at("reserved", "reason")
    assert_equal 7, @offer.reload.reserved_quantity
    assert_equal "settled", @bid.reload.status
  end
end
