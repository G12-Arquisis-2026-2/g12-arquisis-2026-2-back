require "test_helper"

class StuckSwapsCleanupJobTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  class SuccessfulWallet
    attr_reader :cancelled, :cancel_calls

    def initialize
      @cancel_calls = 0
    end

    def cancel_swap(**attributes)
      @cancel_calls += 1
      @cancelled = attributes
      WalletClient::Result.new(success?: true, status: 200, body: "{}", retry_required?: false)
    end
  end

  setup do
    @old_saga_start = ENV["SAGA_START_ENABLED"]
    @old_saga_seller = ENV["SAGA_SELLER_ENABLED"]
    @old_saga_reservation = ENV["SAGA_RESERVATION_ENABLED"]
    ENV["SAGA_START_ENABLED"] = "true"
    ENV["SAGA_SELLER_ENABLED"] = "true"
    # Los tests de la gracia de 90 min son con reserva remota; el modo local (25 min) tiene el suyo.
    ENV["SAGA_RESERVATION_ENABLED"] = "true"
    @cycle = Cycle.create!(
      cycle_id: "cycle-stuck-swap",
      generation_capacity: 1_000,
      consumption: 800,
      generation_cost: 10,
      closes_at: 2.hours.from_now,
      valid_until: 3.hours.from_now
    )
    @offer = MarketOffer.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: "TK3-cycle-stuck-swap",
      city_id: "TK3",
      quantity: 100,
      remaining: 100,
      reserved_quantity: 0,
      price_per_energy: 20,
      active: true
    )
  end

  teardown do
    @old_saga_start ? ENV["SAGA_START_ENABLED"] = @old_saga_start : ENV.delete("SAGA_START_ENABLED")
    @old_saga_seller ? ENV["SAGA_SELLER_ENABLED"] = @old_saga_seller : ENV.delete("SAGA_SELLER_ENABLED")
    @old_saga_reservation ? ENV["SAGA_RESERVATION_ENABLED"] = @old_saga_reservation : ENV.delete("SAGA_RESERVATION_ENABLED")
  end

  test "does not cancel or release a swap owned by a saga before the grace period" do
    bid, intention = create_proposing_bid(swap_id: "swap-in-flight", expires_at: 2.hours.ago)
    create_saga_start(bid, status: "sent", sent_at: 5.minutes.ago)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      StuckSwapsCleanupJob.perform_now
    end

    assert_nil wallet.cancelled
    assert_equal 20, @offer.reload.reserved_quantity
    assert_equal "proposing", bid.reload.status
    assert_predicate intention.reload, :pending?
  end

  test "releases a no-swap-id reservation only after the saga grace period" do
    bid, intention = create_proposing_bid(expires_at: 2.hours.ago)
    create_saga_start(bid, status: "sent", sent_at: 5.minutes.ago)

    travel_to(84.minutes.from_now + 59.seconds) do
      StuckSwapsCleanupJob.perform_now
      assert_equal 20, @offer.reload.reserved_quantity
      assert_equal "proposing", bid.reload.status
      assert_predicate intention.reload, :pending?
    end

    travel_to(85.minutes.from_now + 1.second) do
      StuckSwapsCleanupJob.perform_now
      assert_equal 0, @offer.reload.reserved_quantity
      assert_equal "expired", bid.reload.status
      assert_predicate intention.reload, :expired?
    end
  end

  test "with local reservation mode releases a no-swap-id saga reservation after 25 minutes, not 90" do
    ENV["SAGA_RESERVATION_ENABLED"] = "false"
    bid, intention = create_proposing_bid(expires_at: 2.hours.ago)
    create_saga_start(bid, status: "sent", sent_at: 5.minutes.ago)

    travel_to(19.minutes.from_now + 59.seconds) do
      StuckSwapsCleanupJob.perform_now
      assert_equal 20, @offer.reload.reserved_quantity
      assert_equal "proposing", bid.reload.status
      assert_predicate intention.reload, :pending?
    end

    travel_to(20.minutes.from_now + 1.second) do
      StuckSwapsCleanupJob.perform_now
      assert_equal 0, @offer.reload.reserved_quantity
      assert_equal "expired", bid.reload.status
      assert_predicate intention.reload, :expired?
    end
  end

  test "releases a stale no-swap-id reservation after grace with the saga flag disabled" do
    ENV.delete("SAGA_START_ENABLED")
    ENV["SAGA_SELLER_ENABLED"] = "false"
    bid, intention = create_proposing_bid(expires_at: 2.hours.ago)

    StuckSwapsCleanupJob.perform_now

    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal "expired", bid.reload.status
    assert_predicate intention.reload, :expired?
  end

  test "does not clean a reservation while its pending saga start is within grace" do
    bid, intention = create_proposing_bid(expires_at: 5.minutes.ago)
    saga_start = create_saga_start(bid, status: "pending", sent_at: nil)

    StuckSwapsCleanupJob.perform_now

    assert_equal 20, @offer.reload.reserved_quantity
    assert_equal "proposing", bid.reload.status
    assert_predicate intention.reload, :pending?
    assert_equal "pending", saga_start.reload.status
  end

  test "fails an unclaimed stale saga start and releases its local reservation" do
    bid, intention = create_proposing_bid(expires_at: 2.hours.ago)
    saga_start = create_saga_start(bid, status: "pending", sent_at: nil)

    StuckSwapsCleanupJob.perform_now

    assert_equal "failed", saga_start.reload.status
    assert_match "SAGA_START_EXPIRED", saga_start.error
    assert_equal 0, @offer.reload.reserved_quantity
    assert_equal "expired", bid.reload.status
    assert_predicate intention.reload, :expired?
  end

  test "does not fail a stale saga start while the relay claim is active" do
    bid, intention = create_proposing_bid(expires_at: 2.hours.ago)
    saga_start = create_saga_start(bid, status: "pending", sent_at: nil, locked_until: 30.seconds.from_now)

    StuckSwapsCleanupJob.perform_now

    assert_equal "pending", saga_start.reload.status
    assert_equal 20, @offer.reload.reserved_quantity
    assert_equal "proposing", bid.reload.status
    assert_predicate intention.reload, :pending?
  end

  # Keep this fixture synchronized with SagaHandlerTest's stable cancel ID test.
  test "cancels a stale saga swap once with the Lambda idempotency key" do
    bid, intention = create_proposing_bid(
      swap_id: "swap-after-grace",
      expires_at: 2.hours.ago,
      proposal_idpk: "proposal-stable-1"
    )
    create_saga_start(bid, status: "sent", sent_at: 2.hours.ago)
    intention.update!(cancel_idempotency_key: "old-random-key")
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      StuckSwapsCleanupJob.perform_now
      StuckSwapsCleanupJob.perform_now
    end

    expected_key = "b525e3ac-636f-53b6-9f3f-8d6972f33ae3"
    assert_equal 1, wallet.cancel_calls
    assert_equal expected_key, wallet.cancelled[:idempotency_key]
    assert_equal expected_key, intention.reload.cancel_idempotency_key
    assert_predicate intention, :cancelled?
  end

  test "cancels a stale swap without a saga immediately using the legacy behavior" do
    bid, intention = create_proposing_bid(swap_id: "swap-without-saga", expires_at: 5.minutes.ago)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      StuckSwapsCleanupJob.perform_now
    end

    assert_equal 1, wallet.cancel_calls
    assert_equal "swap-without-saga", wallet.cancelled[:swap_id]
    assert_equal wallet.cancelled[:idempotency_key], intention.reload.cancel_idempotency_key
    assert_predicate intention, :cancelled?
  end

  test "skips a buyer saga intention past grace without raising and still cleans later intentions" do
    # Así lo deja AcceptMarketBidJob con SAGA_BUYER_ENABLED: input de la saga sin proposalIdpk.
    buy_bid, buy_intention = create_accepting_buy_bid(swap_id: "swp-buy-1", expires_at: 3.hours.ago)
    OutboxMessage.create!(
      msg_id: SecureRandom.uuid,
      idpk: SecureRandom.uuid,
      message_type: "saga-start",
      payload: {
        "data" => {
          "role" => "buyer",
          "input" => { "bidIdpk" => buy_bid.bid_idpk, "acceptIdpk" => buy_bid.accept_idpk, "swapId" => "swp-buy-1" }
        }
      },
      status: "sent",
      sent_at: 3.hours.ago - 1.minute,
      routing_key: "buyer",
      exchange: RabbitMQPublisher::SAGA_EXCHANGE
    )
    _sell_bid, sell_intention = create_proposing_bid(swap_id: "swp-sell-1", expires_at: 1.minute.ago)
    wallet = SuccessfulWallet.new

    with_singleton_stub(WalletClient, :new, wallet) do
      StuckSwapsCleanupJob.perform_now
    end

    assert_equal 1, wallet.cancel_calls
    assert_equal "swp-sell-1", wallet.cancelled[:swap_id]
    assert_predicate sell_intention.reload, :cancelled?
    assert_predicate buy_intention.reload, :pending?
    assert_nil buy_intention.cancel_idempotency_key
  end

  test "a malformed saga start is logged and does not stop the cleanup of later intentions" do
    bad_bid, bad_intention = create_proposing_bid(swap_id: "swp-bad", expires_at: 3.hours.ago)
    OutboxMessage.create!(
      msg_id: SecureRandom.uuid,
      idpk: bad_bid.bid_idpk,
      message_type: "saga-start",
      payload: { "data" => { "input" => { "bidIdpk" => bad_bid.bid_idpk } } },
      status: "sent",
      sent_at: 3.hours.ago - 1.minute,
      routing_key: "seller",
      exchange: RabbitMQPublisher::SAGA_EXCHANGE
    )
    _good_bid, good_intention = create_proposing_bid(swap_id: "swp-good", expires_at: 1.minute.ago)
    wallet = SuccessfulWallet.new
    logged = []

    with_singleton_stub(StructuredLogger, :error, ->(message, **fields) { logged << [message, fields] }) do
      with_singleton_stub(WalletClient, :new, wallet) do
        StuckSwapsCleanupJob.perform_now
      end
    end

    assert_predicate good_intention.reload, :cancelled?
    assert_predicate bad_intention.reload, :pending?
    assert_equal ["stuck_swap_cleanup_skipped"], logged.map(&:first)
    assert_equal "KeyError", logged.first.last[:error]
    assert_equal bad_intention.idpk, logged.first.last[:idpk]
  end

  private

  def create_accepting_buy_bid(swap_id:, expires_at:)
    accept_idpk = SecureRandom.uuid
    bid = MarketBid.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: "HGW-cycle-stuck-swap",
      bid_idpk: SecureRandom.uuid,
      bid_msg_id: SecureRandom.uuid,
      side: "buy",
      buyer_city: "TK3",
      seller_city: "HGW",
      quantity: 10,
      price_per_energy: 20,
      amount: 200,
      status: "accepting",
      accept_idpk: accept_idpk,
      swap_id: swap_id,
      expires_at: expires_at,
      raw_payload: {}
    )
    intention = SwapIntention.create!(
      idpk: accept_idpk,
      cycle_id: @cycle.cycle_id,
      give_amount: 10,
      take_amount: 200,
      expires_at: expires_at,
      swap_id: swap_id,
      status: :pending
    )
    [bid, intention]
  end

  def create_proposing_bid(swap_id: nil, expires_at:, proposal_idpk: nil)
    proposal_idpk ||= SecureRandom.uuid
    bid = MarketBid.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: @offer.offer_id,
      bid_idpk: SecureRandom.uuid,
      bid_msg_id: SecureRandom.uuid,
      side: "sell",
      buyer_city: "HGW",
      seller_city: "TK3",
      quantity: 20,
      price_per_energy: 20,
      amount: 400,
      status: "proposing",
      proposal_idpk: proposal_idpk,
      swap_id: swap_id,
      expires_at: expires_at,
      raw_payload: {}
    )
    intention = SwapIntention.create!(
      idpk: proposal_idpk,
      cycle_id: @cycle.cycle_id,
      give_amount: 20,
      take_amount: 400,
      expires_at: expires_at,
      swap_id: swap_id,
      status: :pending
    )
    @offer.update!(reserved_quantity: 20)
    [bid, intention]
  end

  def create_saga_start(bid, status:, sent_at:, locked_until: nil)
    OutboxMessage.create!(
      msg_id: SecureRandom.uuid,
      idpk: bid.bid_idpk,
      message_type: "saga-start",
      payload: {
        "data" => {
          "input" => { "bidIdpk" => bid.bid_idpk, "proposalIdpk" => bid.proposal_idpk }
        }
      },
      status: status,
      sent_at: sent_at,
      locked_until: locked_until,
      routing_key: "seller",
      exchange: RabbitMQPublisher::SAGA_EXCHANGE
    )
  end

  def with_singleton_stub(owner, name, replacement)
    singleton = owner.singleton_class
    backup = :"original_#{name}_#{object_id}"
    singleton.alias_method(backup, name)
    singleton.define_method(name) { |*args, **kwargs, &block| replacement.respond_to?(:call) ? replacement.call(*args, **kwargs, &block) : replacement }
    yield
  ensure
    singleton.alias_method(name, backup)
    singleton.remove_method(backup)
  end
end
