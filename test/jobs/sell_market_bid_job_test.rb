require "test_helper"

class SellMarketBidJobTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  class SuccessfulWallet
    attr_reader :proposed

    def propose_swap(**attributes)
      @proposed = attributes
      WalletClient::Result.new(success?: true, status: 202, body: "{}", retry_required?: false)
    end
  end

  setup do
    @old_city = ENV["CITY_ID"]
    @old_saga_start = ENV["SAGA_START_ENABLED"]
    @old_saga_seller = ENV["SAGA_SELLER_ENABLED"]
    @old_saga_buyer = ENV["SAGA_BUYER_ENABLED"]
    ENV["CITY_ID"] = "TK3"
    @cycle = Cycle.create!(
      cycle_id: "cycle-sell",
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
      offer_id: "TK3-cycle-sell",
      city_id: "TK3",
      quantity: 100,
      remaining: 100,
      reserved_quantity: 0,
      price_per_energy: 20,
      active: true
    )
  end

  teardown do
    ENV["CITY_ID"] = @old_city
    @old_saga_start ? ENV["SAGA_START_ENABLED"] = @old_saga_start : ENV.delete("SAGA_START_ENABLED")
    @old_saga_seller ? ENV["SAGA_SELLER_ENABLED"] = @old_saga_seller : ENV.delete("SAGA_SELLER_ENABLED")
    @old_saga_buyer ? ENV["SAGA_BUYER_ENABLED"] = @old_saga_buyer : ENV.delete("SAGA_BUYER_ENABLED")
  end

  test "starts the seller saga in the reservation transaction and skips the direct wallet call" do
    ENV["SAGA_START_ENABLED"] = "true"
    bid = incoming_bid(quantity: 40)

    with_singleton_stub(WalletClient, :new, lambda { raise "direct wallet call must be disabled" }) do
      SellMarketBidJob.perform_now(bid.bid_idpk)
    end

    bid.reload
    saga = OutboxMessage.find_by!(message_type: "saga-start")
    assert_equal "seller", saga.routing_key
    assert_equal bid.bid_idpk, saga.idpk
    assert_equal(
      {
        "proposalIdpk" => bid.proposal_idpk,
        "quantity" => 40,
        "amount" => 800.0,
        "offerId" => bid.offer_id,
        "expiresAt" => bid.expires_at.iso8601,
        "bidIdpk" => bid.bid_idpk,
        "bidMsgId" => bid.bid_msg_id,
        "buyerCity" => bid.buyer_city,
        "cycleId" => bid.cycle_id,
        "sellerCity" => "TK3",
        "pricePerEnergy" => 20.0
      },
      saga.payload.dig("data", "input")
    )
  end

  test "with the seller saga turned off, proposes through the direct wallet path without a saga" do
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_SELLER_ENABLED"] = "false"
    bid = incoming_bid(quantity: 40)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      SellMarketBidJob.perform_now(bid.bid_idpk)
    end

    bid.reload
    assert_not OutboxMessage.exists?(message_type: "saga-start")
    assert_equal "proposing", bid.status
    assert_equal bid.proposal_idpk, wallet.proposed[:idempotency_key]
    assert_equal 40, wallet.proposed[:give][:amount]
  end

  test "with the global saga flag unset, proposes directly without creating a saga" do
    ENV.delete("SAGA_START_ENABLED")
    ENV["SAGA_SELLER_ENABLED"] = "true"
    bid = incoming_bid(quantity: 40)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      SellMarketBidJob.perform_now(bid.bid_idpk)
    end

    assert_not OutboxMessage.exists?(message_type: "saga-start")
    assert_equal "proposing", bid.reload.status
    assert_equal bid.proposal_idpk, wallet.proposed[:idempotency_key]
  end

  test "reserves capacity before proposing a wallet swap and never handles the bid twice" do
    bid = incoming_bid(quantity: 40)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      SellMarketBidJob.perform_now(bid.bid_idpk)
      SellMarketBidJob.perform_now(bid.bid_idpk)
    end

    bid.reload
    assert_equal "proposing", bid.status
    assert_equal 40, @offer.reload.reserved_quantity
    assert_equal 800.to_d, wallet.proposed[:take][:amount]
    assert_kind_of Numeric, wallet.proposed[:take][:amount]
    assert_equal bid.proposal_idpk, wallet.proposed[:idempotency_key]
    assert_equal 60, OutboxMessage.find_by!(message_type: "offer-updated").payload.dig("data", "remaining")
  end

  test "rejects a stale bid when it exceeds the remaining offer quantity" do
    @offer.update!(reserved_quantity: 70)
    bid = incoming_bid(quantity: 40)

    SellMarketBidJob.perform_now(bid.bid_idpk)

    assert_equal "rejected", bid.reload.status
    rejection = OutboxMessage.find_by!(message_type: "bid-rejected").payload
    assert_equal "QUANTITY_UNAVAILABLE", rejection["reason"]
    assert_equal 30, rejection.dig("data", "available")
    assert_equal 70, @offer.reload.reserved_quantity
  end

  test "if the bid-rejected cannot be written, the bid is not rejected either" do
    @offer.update!(reserved_quantity: 70)
    bid = incoming_bid(quantity: 40)

    with_singleton_stub(RabbitMQPublisher, :publish, nil) do
      RabbitMQPublisher.singleton_class.define_method(:publish) { |*| raise "no se pudo escribir el outbox" }
      assert_raises(RuntimeError) { SellMarketBidJob.perform_now(bid.bid_idpk) }
    end

    assert_equal "pending", bid.reload.status
    assert_equal 0, OutboxMessage.count
  end

  test "the proposal expires SwapExpiry.seconds after acceptance when the close is far" do
    travel_to Time.utc(2026, 12, 1, 18, 0, 0) do
      @cycle.update!(last_bid_at: 5.minutes.from_now, closes_at: 6.minutes.from_now)
      bid = incoming_bid(quantity: 40)
      wallet = SuccessfulWallet.new

      with_singleton_stub(WalletClient, :new, wallet) do
        SellMarketBidJob.perform_now(bid.bid_idpk)
      end

      assert_equal Time.current + 60.seconds, bid.reload.expires_at
      assert_equal "2026-12-01T18:01:00Z", wallet.proposed[:expires_at]
      assert_equal bid.expires_at, SwapIntention.find_by!(idpk: bid.proposal_idpk).expires_at
    end
  end

  test "SWAP_EXPIRES_SECONDS changes the window without touching code" do
    old = ENV["SWAP_EXPIRES_SECONDS"]
    ENV["SWAP_EXPIRES_SECONDS"] = "180"
    travel_to Time.utc(2026, 12, 1, 18, 0, 0) do
      @cycle.update!(last_bid_at: 5.minutes.from_now, closes_at: 6.minutes.from_now)
      assert_equal Time.current + 180.seconds, SwapExpiry.for(@cycle)
    end
  ensure
    old ? ENV["SWAP_EXPIRES_SECONDS"] = old : ENV.delete("SWAP_EXPIRES_SECONDS")
  end

  test "near the close the proposal expires 30 s before closesAt" do
    travel_to Time.utc(2026, 12, 1, 18, 0, 0) do
      @cycle.update!(last_bid_at: 60.seconds.from_now, closes_at: 70.seconds.from_now)
      bid = incoming_bid(quantity: 40)
      wallet = SuccessfulWallet.new

      with_singleton_stub(WalletClient, :new, wallet) do
        SellMarketBidJob.perform_now(bid.bid_idpk)
      end

      assert_equal "proposing", bid.reload.status
      assert_equal @cycle.closes_at - 30.seconds, bid.expires_at
      assert_equal "2026-12-01T18:00:40Z", wallet.proposed[:expires_at]
    end
  end

  test "without enough time before the close the bid is rejected as MARKET_CLOSED" do
    travel_to Time.utc(2026, 12, 1, 18, 0, 0) do
      # closesAt - 30 s deja 15 s de plazo, menos que el mínimo de 20 s
      @cycle.update!(last_bid_at: 40.seconds.from_now, closes_at: 45.seconds.from_now)
      bid = incoming_bid(quantity: 40)

      with_singleton_stub(WalletClient, :new, lambda { raise "must not propose a swap" }) do
        SellMarketBidJob.perform_now(bid.bid_idpk)
      end

      assert_equal "rejected", bid.reload.status
      assert_nil bid.proposal_idpk
      assert_equal 0, @offer.reload.reserved_quantity
      assert_equal 0, SwapIntention.count
      rejection = OutboxMessage.find_by!(message_type: "bid-rejected").payload
      assert_equal "MARKET_CLOSED", rejection["reason"]
      assert_not OutboxMessage.exists?(message_type: "offer-updated")
    end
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
