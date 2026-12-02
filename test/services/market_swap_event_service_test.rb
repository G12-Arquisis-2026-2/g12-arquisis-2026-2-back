require "test_helper"

class MarketSwapEventServiceTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @old_city = ENV["CITY_ID"]
    @old_saga_start = ENV["SAGA_START_ENABLED"]
    @old_saga_seller = ENV["SAGA_SELLER_ENABLED"]
    @old_saga_buyer = ENV["SAGA_BUYER_ENABLED"]
    @old_saga_reservation = ENV["SAGA_RESERVATION_ENABLED"]
    ENV["CITY_ID"] = "TK3"
    @cycle = Cycle.create!(
      cycle_id: "cycle-swap",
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
      cycle_id: @cycle.cycle_id, offer_id: "TK3-cycle-swap", city_id: "TK3",
      quantity: 100, remaining: 100, reserved_quantity: 40, price_per_energy: 20, active: true
    )
    @proposal_idpk = SecureRandom.uuid
    @bid = MarketBid.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: @offer.offer_id,
      bid_idpk: SecureRandom.uuid,
      bid_msg_id: SecureRandom.uuid,
      side: "sell",
      buyer_city: "COR",
      seller_city: "TK3",
      quantity: 40,
      price_per_energy: 20,
      amount: 800,
      status: "proposing",
      proposal_idpk: @proposal_idpk,
      raw_payload: {}
    )
    SwapIntention.create!(idpk: @proposal_idpk, give_amount: 40, take_amount: 800, status: :pending)
  end

  teardown do
    ENV["CITY_ID"] = @old_city
    @old_saga_start ? ENV["SAGA_START_ENABLED"] = @old_saga_start : ENV.delete("SAGA_START_ENABLED")
    @old_saga_seller ? ENV["SAGA_SELLER_ENABLED"] = @old_saga_seller : ENV.delete("SAGA_SELLER_ENABLED")
    @old_saga_buyer ? ENV["SAGA_BUYER_ENABLED"] = @old_saga_buyer : ENV.delete("SAGA_BUYER_ENABLED")
    @old_saga_reservation ? ENV["SAGA_RESERVATION_ENABLED"] = @old_saga_reservation : ENV.delete("SAGA_RESERVATION_ENABLED")
  end

  private

  def with_singleton_stub(owner, name, replacement)
    singleton = owner.singleton_class
    backup = :"original_#{name}_#{object_id}"
    singleton.alias_method(backup, name)
    singleton.define_method(name) { |*| replacement }
    yield
  ensure
    singleton.alias_method(name, backup)
    singleton.remove_method(backup)
  end

  public

  test "forwards a proposed swap to the buyer only after token claims match the bid" do
    token = "signed-swap-token"
    claims = {
      "sub" => "swap-1",
      "proposer" => "TK3",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => @offer.offer_id,
      "exp" => 1.minute.from_now.to_i
    }
    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => token
        }
      )
    end

    accepted = OutboxMessage.find_by!(message_type: "bid-accepted")
    assert_equal "city.COR", accepted.routing_key
    assert_equal @bid.bid_msg_id, accepted.payload.dig("data", "target")
    assert_equal token, accepted.payload.dig("data", "swapToken")
    assert_equal "proposed", @bid.reload.status
  end

  test "does not publish bid-accepted directly when saga start is enabled with remote reservation" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_RESERVATION_ENABLED"] = "true"
    token = "signed-swap-token"
    claims = {
      "sub" => "swap-1",
      "proposer" => "TK3",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => @offer.offer_id,
      "exp" => 1.minute.from_now.to_i
    }

    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => token
        }
      )
    end

    assert_equal "proposed", @bid.reload.status
    assert_not OutboxMessage.exists?(message_type: "bid-accepted")
  end

  test "publishes bid-accepted from Rails when the seller saga runs with local reservation" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_RESERVATION_ENABLED"] = "false"
    token = "signed-swap-token"
    claims = {
      "sub" => "swap-1",
      "proposer" => "TK3",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => @offer.offer_id,
      "exp" => 1.minute.from_now.to_i
    }

    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => token
        }
      )
    end

    assert_equal "proposed", @bid.reload.status
    accepted = OutboxMessage.find_by!(message_type: "bid-accepted")
    assert_equal "swap-1", accepted.payload.dig("data", "swapId")
    assert_equal token, accepted.payload.dig("data", "swapToken")
  end

  test "publishes bid-accepted directly when only the seller saga is turned off" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_SELLER_ENABLED"] = "false"
    claims = {
      "sub" => "swap-1",
      "proposer" => "TK3",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => @offer.offer_id,
      "exp" => 1.minute.from_now.to_i
    }

    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => "signed-swap-token"
        }
      )
    end

    assert OutboxMessage.exists?(message_type: "bid-accepted")
  end

  test "with the global saga flag unset, publishes bid-accepted directly" do
    ENV.delete("SAGA_START_ENABLED")
    ENV["SAGA_SELLER_ENABLED"] = "true"
    claims = {
      "sub" => "swap-1",
      "proposer" => "TK3",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => @offer.offer_id,
      "exp" => 1.minute.from_now.to_i
    }

    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => "signed-swap-token"
        }
      )
    end

    assert OutboxMessage.exists?(message_type: "bid-accepted")
    assert_not OutboxMessage.exists?(message_type: "saga-start")
  end

  test "logs and acknowledges a wallet proposal with claims that do not match the bid" do
    with_singleton_stub(WalletTokenValidator, :verify!, false) do
      assert MarketSwapEventService.call(
        "type" => "swap-proposed",
        "data" => {
          "idpk" => @proposal_idpk,
          "swapId" => "swap-1",
          "expiresAt" => 1.minute.from_now.iso8601,
          "token" => "invalid-token"
        }
      )
    end

    assert_equal "proposing", @bid.reload.status
  end

  test "does not publish another bid rejection for a late swap-rejected event" do
    intention = SwapIntention.find_by!(idpk: @proposal_idpk)
    @offer.update!(reserved_quantity: 0)

    %w[rejected cancelled expired settled].each do |terminal_status|
      @bid.update!(status: terminal_status)
      intention.update!(status: terminal_status)
      event = {
        "type" => "swap-rejected",
        "cycleId" => @cycle.cycle_id,
        "data" => { "idpk" => @proposal_idpk, "swapId" => "swap-1" }
      }

      assert_no_difference -> { OutboxMessage.where(message_type: "bid-rejected").count } do
        MarketSwapEventService.call(event)
      end
      assert_equal 0, @offer.reload.reserved_quantity
      assert_equal terminal_status, @bid.reload.status
    end
  end

  test "settlement consumes seller inventory and releases its reservation" do
    @bid.update!(status: "proposed", swap_id: "swap-1")
    SwapIntention.find_by!(idpk: @proposal_idpk).update!(swap_id: "swap-1")

    settled_idpk = SecureRandom.uuid
    event = {
      "type" => "swap-settled",
      "cycleId" => @cycle.cycle_id,
      "data" => { "swapId" => "swap-1", "idpk" => settled_idpk }
    }
    MarketSwapEventService.call(event)
    MarketSwapEventService.call(event)

    assert_equal "settled", @bid.reload.status
    assert_equal 60, @offer.reload.remaining
    assert_equal 0, @offer.reserved_quantity
    assert_equal :settled, SwapIntention.find_by!(idpk: @proposal_idpk).status.to_sym
    feed_event = FeedEvent.find_by!(event_type: "swap-settled")
    assert_equal settled_idpk, feed_event.idpk
    assert_equal "swap-1", feed_event.swap_id
    assert_equal @cycle.cycle_id, feed_event.cycle_id
    assert_equal 1, FeedEvent.where(event_type: "swap-settled").count
  end
end
