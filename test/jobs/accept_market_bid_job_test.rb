require "test_helper"

class AcceptMarketBidJobTest < ActiveSupport::TestCase
  self.fixture_table_names = []
  include ActiveJob::TestHelper

  class SuccessfulWallet
    attr_reader :accepted

    def accept_swap(**attributes)
      @accepted = attributes
      WalletClient::Result.new(success?: true, status: 202, body: "{}", retry_required?: false)
    end
  end

  setup do
    @old_city = ENV["CITY_ID"]
    @old_saga_start = ENV["SAGA_START_ENABLED"]
    @old_saga_seller = ENV["SAGA_SELLER_ENABLED"]
    @old_saga_buyer = ENV["SAGA_BUYER_ENABLED"]
    ENV["CITY_ID"] = "TK3"
    @cycle = Cycle.create!(cycle_id: "cycle-buy", generation_capacity: 800, consumption: 900,
                           generation_cost: 10, closes_at: 6.minutes.from_now, valid_until: 10.minutes.from_now)
    @bid = MarketBid.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: "HGW-cycle-buy",
      bid_idpk: SecureRandom.uuid,
      bid_msg_id: SecureRandom.uuid,
      side: "buy",
      buyer_city: "TK3",
      seller_city: "HGW",
      quantity: 50,
      price_per_energy: 20,
      amount: 1_000,
      status: "sent",
      raw_payload: {}
    )
  end

  teardown do
    ENV["CITY_ID"] = @old_city
    @old_saga_start ? ENV["SAGA_START_ENABLED"] = @old_saga_start : ENV.delete("SAGA_START_ENABLED")
    @old_saga_seller ? ENV["SAGA_SELLER_ENABLED"] = @old_saga_seller : ENV.delete("SAGA_SELLER_ENABLED")
    @old_saga_buyer ? ENV["SAGA_BUYER_ENABLED"] = @old_saga_buyer : ENV.delete("SAGA_BUYER_ENABLED")
  end

  test "starts the buyer saga and skips the direct wallet accept when enabled" do
    ENV["SAGA_START_ENABLED"] = "true"
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, token_claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    saga = OutboxMessage.find_by!(message_type: "saga-start")
    assert_equal "buyer", saga.routing_key
    assert_equal accepted_message["idpk"], saga.idpk
    assert_equal(
      {
        "cycleId" => @bid.cycle_id,
        "closesAt" => @cycle.closes_at.iso8601,
        "swapId" => "swap-buy",
        "expiresAt" => @bid.reload.expires_at.iso8601,
        "acceptIdpk" => @bid.accept_idpk,
        "bidIdpk" => @bid.bid_idpk,
        "bidMsgId" => @bid.bid_msg_id,
        "sellerCity" => @bid.seller_city,
        "offerId" => @bid.offer_id,
        "quantity" => 50,
        "amount" => 1_000.0,
        "swapToken" => "signed-token"
      },
      saga.payload.dig("data", "input")
    )
    assert_nil wallet.accepted
  end

  test "starts the buyer saga when only the seller saga is turned off" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_SELLER_ENABLED"] = "false"
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, token_claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    saga = OutboxMessage.find_by!(message_type: "saga-start")
    assert_equal "buyer", saga.routing_key
    assert_equal "swap-buy", saga.payload.dig("data", "input", "swapId")
    assert_nil wallet.accepted
  end

  test "with the buyer saga turned off, accepts through the direct wallet path without a saga" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_BUYER_ENABLED"] = "false"
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, token_claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    assert_not OutboxMessage.exists?(message_type: "saga-start")
    assert_equal @bid.reload.accept_idpk, wallet.accepted[:idempotency_key]
  end

  test "with the global saga flag unset, accepts directly without creating a saga" do
    ENV.delete("SAGA_START_ENABLED")
    ENV["SAGA_BUYER_ENABLED"] = "true"
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, token_claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    assert_not OutboxMessage.exists?(message_type: "saga-start")
    assert_equal @bid.reload.accept_idpk, wallet.accepted[:idempotency_key]
  end

  test "verifies the seller token and accepts the swap with a persisted idempotency key" do
    claims = token_claims
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    @bid.reload
    assert_equal "accepting", @bid.status
    assert_equal "swap-buy", @bid.swap_id
    assert_equal @bid.accept_idpk, wallet.accepted[:idempotency_key]
    assert SwapIntention.exists?(idpk: @bid.accept_idpk, swap_id: "swap-buy")
  end

  test "does not accept an invalid token and resumes the market strategy" do
    with_singleton_stub(WalletTokenValidator, :verify!, false) do
      AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
    end

    assert_equal "rejected", @bid.reload.status
    assert_enqueued_with(job: MarketCycleJob, args: [@cycle.cycle_id])
  end

  test "does not accept a swap after the cycle closes" do
    @cycle.update!(market_closed_at: Time.current)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletTokenValidator, :verify!, token_claims) do
      with_singleton_stub(WalletClient, :new, wallet) do
        AcceptMarketBidJob.perform_now(@bid.bid_msg_id, accepted_message)
      end
    end

    assert_equal "timed_out", @bid.reload.status
    assert_nil wallet.accepted
  end

  private

  def token_claims
    {
      "sub" => "swap-buy",
      "proposer" => "HGW",
      "give" => { "asset" => "KWH", "amount" => 50 },
      "take" => { "asset" => "CR", "amount" => 1_000 },
      "memo" => @bid.offer_id,
      "exp" => 1.minute.from_now.to_i
    }
  end

  def accepted_message
    {
      "idpk" => "bid-accepted-idpk",
      "msgId" => "bid-accepted-msg",
      "data" => {
        "target" => @bid.bid_msg_id,
        "offerId" => @bid.offer_id,
        "quantity" => @bid.quantity,
        "pricePerEnergy" => @bid.price_per_energy,
        "amount" => @bid.amount,
        "swapId" => "swap-buy",
        "swapToken" => "signed-token",
        "expiresAt" => 1.minute.from_now.iso8601
      }
    }
  end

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
end
