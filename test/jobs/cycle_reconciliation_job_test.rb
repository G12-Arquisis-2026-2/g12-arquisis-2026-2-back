require "test_helper"

class CycleReconciliationJobTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  class Wallet
    def initialize(balance)
      @balance = balance
    end

    def get_balance
      @balance
    end
  end

  setup do
    @cycle = Cycle.create!(cycle_id: "cycle-reconciliation")
    @metrics = []
    @logs = []
  end

  test "emits zero ledger metrics and feed event when balances match" do
    run_job(balance: { "assets" => { "CR" => 0, "KWH" => 0 } })

    assert_equal [0.0, 0.0], metric_attributes.map { |attributes| attributes[:delta] }
    assert_metrics_include_cycle
    assert_equal 0.to_d, @cycle.reload.cr_delta
    assert_equal 0.to_d, @cycle.kwh_delta
    assert_equal "desconocida", @cycle.reconciliation_details.fetch("probableCause")
    assert_feed_event(local: { "CR" => 0.0, "KWH" => 0.0 },
                      wallet: { "CR" => 0.0, "KWH" => 0.0 },
                      delta: { "CR" => 0.0, "KWH" => 0.0 })
    assert_equal "ledger_reconciled", @logs.fetch(0).fetch(:message)
  end

  test "emits the nonzero ledger delta and records likely causes with evidence" do
    SwapIntention.create!(
      idpk: "pending-swap",
      cycle_id: @cycle.cycle_id,
      give_amount: 10,
      take_amount: 20,
      expires_at: 1.minute.from_now
    )
    MarketOffer.create!(
      cycle_id: @cycle.cycle_id,
      offer_id: "offer-reconciliation",
      city_id: "TK3",
      quantity: 20,
      remaining: 20,
      reserved_quantity: 10,
      price_per_energy: 2,
      active: true
    )

    run_job(balance: { "assets" => { "CR" => { "available" => 12, "held" => 3 }, "KWH" => 0 } })

    assert_equal [15.0, 0.0], metric_attributes.map { |attributes| attributes[:delta] }
    assert_metrics_include_cycle
    details = @cycle.reload.reconciliation_details
    assert_equal "in_flight_swaps", details.fetch("probableCause")
    assert_equal %w[in_flight_swaps retained_reservations], details.fetch("possibleCauses")
    assert_equal "pending-swap", details.dig("evidence", "inFlightSwapIntentions", 0, "idpk")
    assert_equal 10, details.dig("evidence", "retainedReservations", 0, "quantity")
    assert_feed_event(local: { "CR" => 0.0, "KWH" => 0.0 },
                      wallet: { "CR" => 15.0, "KWH" => 0.0 },
                      delta: { "CR" => 15.0, "KWH" => 0.0 })
  end

  private

  def run_job(balance:)
    wallet = Wallet.new(balance)
    with_stub(WalletClient.singleton_class, :new, -> { wallet }) do
      with_stub(CycleReconciliationJob, :agent_started?, -> { true }) do
        with_stub(NewRelic::Agent.singleton_class, :record_custom_event,
                  ->(type, attributes) { @metrics << [type, attributes] }) do
          with_stub(StructuredLogger.singleton_class, :info,
                    ->(message, **attributes) { @logs << attributes.merge(message: message) }) do
            CycleReconciliationJob.perform_now(@cycle.cycle_id)
          end
        end
      end
    end
  end

  def metric_attributes
    assert_equal ["LedgerDelta", "LedgerDelta"], @metrics.map(&:first)
    @metrics.map(&:last).tap do |attributes|
      attributes.each do |event|
        assert_equal "ledger.delta", event[:metricName]
      end
    end
  end

  def assert_metrics_include_cycle
    assert_equal [@cycle.cycle_id, @cycle.cycle_id], @metrics.map { |_, event| event[:cycleId] }
  end

  def assert_feed_event(local:, wallet:, delta:)
    event = FeedEvent.find_by!(event_type: "ledger-reconciled", cycle_id: @cycle.cycle_id)
    assert_equal(
      { "localBalance" => local, "walletBalance" => wallet, "delta" => delta },
      event.payload
    )
  end

  def with_stub(owner, name, replacement)
    backup = :"original_#{name}_for_test"
    owner.alias_method(backup, name)
    owner.define_method(name) { |*args, **kwargs| replacement.call(*args, **kwargs) }
    yield
  ensure
    owner.alias_method(name, backup)
    owner.remove_method(backup)
  end
end