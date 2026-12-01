require "test_helper"

# Contrato Rails -> Lambdas (AD7): el input real que arman SellMarketBidJob y AcceptMarketBidJob en
# start_saga trae cada campo que leen los handlers de su máquina, con el mismo tipo JSON.
# La lista vive en infra/lambdas/saga/test/fixtures/rails_saga_inputs.json, y SagaInputContractTest
# (handler_test.rb) corre los handlers con ella.
class SagaInputContractTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  CONTRACT = JSON.parse(Rails.root.join("infra/lambdas/saga/test/fixtures/rails_saga_inputs.json").read)

  setup do
    @env = ENV.to_h.slice("CITY_ID", "SAGA_START_ENABLED")
    ENV["CITY_ID"] = "TK3"
    ENV["SAGA_START_ENABLED"] = "true"
    Cycle.create!(cycle_id: "c-contract", generation_capacity: 100, consumption: 50, generation_cost: 1, sellable: 50,
                  buyback_price: 1, imbalance_price: 10, min_bid: 1, closes_at: 10.minutes.from_now,
                  valid_until: 20.minutes.from_now)
  end

  teardown do
    %w[CITY_ID SAGA_START_ENABLED].each { |key| @env.key?(key) ? ENV[key] = @env[key] : ENV.delete(key) }
  end

  test "the seller saga input has every field the seller Lambdas read" do
    offer = MarketOffer.create!(cycle_id: "c-contract", offer_id: "TK3-c-contract", city_id: "TK3", quantity: 50,
                                remaining: 50, reserved_quantity: 0, price_per_energy: 2.5, active: true)
    bid = MarketBid.create!(cycle_id: "c-contract", offer_id: offer.offer_id, bid_idpk: SecureRandom.uuid,
                            bid_msg_id: SecureRandom.uuid, side: "sell", buyer_city: "COR", seller_city: "TK3",
                            quantity: 5, status: "pending",
                            raw_payload: { "cityId" => "COR", "data" => { "offerId" => offer.offer_id, "quantity" => 5 } })

    SellMarketBidJob.perform_now(bid.bid_idpk)

    assert_contract "seller", saga_input("seller")
  end

  test "the buyer saga input has every field the buyer Lambdas read" do
    bid = MarketBid.create!(cycle_id: "c-contract", offer_id: "HGW-c-contract", bid_idpk: SecureRandom.uuid,
                            bid_msg_id: SecureRandom.uuid, side: "buy", buyer_city: "TK3", seller_city: "HGW",
                            quantity: 5, price_per_energy: 2.5, amount: 12.5, status: "sent")
    expires_at = 1.minute.from_now.change(usec: 0)
    message = { "idpk" => SecureRandom.uuid, "type" => "bid-accepted",
                "data" => { "target" => bid.bid_msg_id, "offerId" => bid.offer_id, "quantity" => 5,
                            "pricePerEnergy" => 2.5, "amount" => 12.5, "swapId" => "swap-1",
                            "swapToken" => "signed-token", "expiresAt" => expires_at.iso8601 } }
    claims = { "sub" => "swap-1", "proposer" => "HGW", "memo" => bid.offer_id, "exp" => expires_at.to_i,
               "give" => { "asset" => "KWH", "amount" => 5 }, "take" => { "asset" => "CR", "amount" => 12.5 } }

    with_singleton(WalletTokenValidator, :verify!, ->(*) { claims }) do
      AcceptMarketBidJob.perform_now(bid.bid_msg_id, message)
    end

    assert_contract "buyer", saga_input("buyer")
  end

  private

  def saga_input(role)
    OutboxMessage.where(message_type: "saga-start").sole.payload.fetch("data").tap do |data|
      assert_equal role, data.fetch("role")
    end.fetch("input")
  end

  def assert_contract(role, input)
    CONTRACT.fetch(role).each do |field, example|
      assert input.key?(field), "#{role}: falta #{field} en el input de start_saga"
      refute_nil input[field], "#{role}: #{field} viene vacío"
      assert_equal json_type(example), json_type(input[field]), "#{role}: #{field} cambió de tipo"
    end
  end

  def json_type(value)
    case value
    when Integer then "integer"
    when Float then "number"
    when String then "string"
    else value.class.name
    end
  end

  def with_singleton(owner, name, replacement)
    original = owner.method(name)
    owner.define_singleton_method(name, &replacement)
    yield
  ensure
    owner.define_singleton_method(name, original)
  end
end
