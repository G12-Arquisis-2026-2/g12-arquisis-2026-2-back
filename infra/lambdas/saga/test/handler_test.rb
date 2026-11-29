require "json"
require "minitest/autorun"
require_relative "../handler"

class SagaHandlerTest < Minitest::Test
  class TokenStore
    attr_reader :calls, :events

    def initialize(events = [])
      @calls = []
      @events = events
    end

    def save!(**arguments)
      @events << :token_saved
      @calls << arguments
    end
  end

  class Callback
    attr_reader :successes, :failures

    def initialize
      @successes = []
      @failures = []
    end

    def succeed(**arguments)
      @successes << arguments
    end

    def fail(**arguments)
      @failures << arguments
    end
  end

  class Wallet
    attr_reader :calls, :events

    def initialize(response, events = [])
      @response = response
      @events = events
      @calls = []
    end

    def post(**arguments)
      @events << :wallet_called
      @calls << arguments
      @response
    end
  end

  class Broker
    attr_reader :calls

    def initialize(events = [])
      @calls = []
      @events = events
    end

    def publish(**arguments)
      @events << :broker_published
      @calls << arguments
    end
  end

  def setup
    @events = []
    @logs = []
    @tokens = TokenStore.new(@events)
    @callbacks = Callback.new
    @wallet = Wallet.new(EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}), @events)
    @broker = Broker.new(@events)
    @handler = handler
  end

  def test_propose_persists_the_task_token_before_calling_wallet_and_waits_for_the_event
    result = @handler.propose(
      "input" => {
        "proposalIdpk" => "proposal-1",
        "offerId" => "TK3-cycle",
        "quantity" => 40,
        "amount" => 800,
        "expiresAt" => "2026-11-29T20:00:00Z"
      },
      "taskToken" => "private-task-token"
    )

    assert_equal %i[token_saved wallet_called], @events
    assert_equal ["proposal-1"], @tokens.calls.first[:keys]
    assert_equal "proposal-1", @wallet.calls.first[:idempotency_key]
    assert_equal({ give: { asset: "KWH", amount: 40 }, take: { asset: "CR", amount: 800.0 },
                   memo: "TK3-cycle", expiresAt: "2026-11-29T20:00:00Z" }, @wallet.calls.first[:payload])
    assert_equal({ "waitingForWalletEvent" => true }, result)
    assert_empty @callbacks.successes
    assert_empty @callbacks.failures
  end

  def test_accept_registers_event_keys_for_both_settlement_and_rejection_before_calling_wallet
    @handler.accept(
      "input" => {
        "bidIdpk" => "bid-1",
        "swapId" => "swap-1",
        "acceptIdpk" => "accept-1",
        "expiresAt" => "2026-11-29T20:00:00Z"
      },
      "taskToken" => "private-task-token"
    )

    assert_equal %w[accept-1 swap-1], @tokens.calls.first[:keys]
    assert_equal "accept-1", @tokens.calls.first[:idempotency_key]
    assert_equal "/swaps/swap-1/accept", @wallet.calls.first[:path]
    assert_equal "accept-1", @wallet.calls.first[:idempotency_key]
    assert_operator @events.index(:token_saved), :<, @events.index(:wallet_called)
  end

  def test_wallet_200_completes_callback_synchronously
    @wallet = Wallet.new(EnergySharkSaga::Response.new(status: 200, body: '{"state":"proposed"}', headers: {}))
    @handler = handler

    @handler.propose(
      "input" => {
        "proposalIdpk" => "proposal-1",
        "offerId" => "TK3-cycle",
        "quantity" => 40,
        "amount" => 800,
        "expiresAt" => "2026-11-29T20:00:00Z"
      },
      "taskToken" => "private-task-token"
    )

    assert_equal [{ task_token: "private-task-token", output: { "state" => "proposed" } }],
                 @callbacks.successes
  end

  def test_structured_logs_include_cycle_correlation_without_task_tokens
    @handler.propose(
      "input" => {
        "proposalIdpk" => "proposal-1",
        "cycleId" => "cycle-1",
        "offerId" => "TK3-cycle",
        "quantity" => 40,
        "amount" => 800,
        "expiresAt" => "2026-11-29T20:00:00Z"
      },
      "taskToken" => "private-task-token"
    )

    record = JSON.parse(@logs.fetch(0))
    assert_equal "cycle-1", record.fetch("cycleId")
    assert_equal "proposal-1", record.fetch("idpk")
    assert_equal "waiting_for_event", record.fetch("outcome")
    refute_includes @logs.join, "private-task-token"
  end

  def test_idempotency_mismatch_is_failed_without_being_retried
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(
        status: 422,
        body: '{"code":"IDEMPOTENCY_MISMATCH"}',
        headers: {}
      )
    )
    @handler = handler

    @handler.accept(
      "input" => { "bidIdpk" => "bid-1", "swapId" => "swap-1", "acceptIdpk" => "accept-1" },
      "taskToken" => "private-task-token"
    )

    assert_equal 1, @wallet.calls.length
    assert_equal "IDEMPOTENCY_MISMATCH", @callbacks.failures.first[:error]
    assert_equal({ "status" => 422, "code" => "IDEMPOTENCY_MISMATCH" }, @callbacks.failures.first[:cause])
  end

  def test_swap_not_proposed_is_reported_as_a_business_rejection
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(
        status: 422,
        body: '{"code":"SWAP_NOT_PROPOSED"}',
        headers: {}
      )
    )
    @handler = handler

    @handler.accept(
      "input" => { "bidIdpk" => "bid-1", "swapId" => "swap-1", "acceptIdpk" => "accept-1" },
      "taskToken" => "private-task-token"
    )

    assert_equal "SWAP_NOT_PROPOSED", @callbacks.failures.first[:error]
  end

  def test_notify_saves_the_closure_token_before_publishing_the_accepted_swap
    event = {
      "input" => {
        "bidIdpk" => "bid-1",
        "bidMsgId" => "bid-message-1",
        "cycleId" => "cycle-1",
        "sellerCity" => "TK3",
        "buyerCity" => "COR",
        "offerId" => "TK3-cycle-1",
        "quantity" => 40,
        "pricePerEnergy" => 20,
        "amount" => 800,
        "proposalEvent" => {
          "type" => "swap-proposed",
          "data" => {
            "swapId" => "swap-1",
            "token" => "signed-token",
            "expiresAt" => "2026-11-29T20:00:00Z"
          }
        }
      }
    }

    event["taskToken"] = "private-task-token"
    @handler.notify_buyer(event)
    @handler.notify_buyer(event)

    first, second = @broker.calls.map { |call| call[:message] }
    assert_equal %i[token_saved broker_published token_saved broker_published], @events
    assert_equal "bid-accepted", first["type"]
    assert_equal first["idpk"], second["idpk"]
    refute_equal first["msgId"], second["msgId"]
    assert_equal "city.COR", @broker.calls.first[:routing_key]
    assert_equal "signed-token", first.dig("data", "swapToken")
    assert_equal "bid-message-1", first.dig("data", "target")
  end

  def test_retry_after_is_honored_and_the_same_idempotency_key_is_reused
    response_429 = EnergySharkSaga::Response.new(
      status: 429,
      body: "{}",
      headers: { "retry-after" => "3" }
    )
    response_ok = EnergySharkSaga::Response.new(status: 200, body: "{}", headers: {})
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :keys

      def initialize(responses, **arguments)
        super(**arguments)
        @responses = responses
        @keys = []
      end

      private

      def perform_post(_path, _payload, idempotency_key)
        @keys << idempotency_key
        @responses.shift
      end
    end.new(
      [response_429, response_ok],
      base_url: "https://wallet.example",
      api_key: "test-key",
      sleeper: ->(seconds) { sleeps << seconds }
    )

    gateway.post(path: "/swaps", payload: {}, idempotency_key: "same-key")

    assert_equal [3.0], sleeps
    assert_equal ["same-key", "same-key"], gateway.keys
  end

  private

  def handler
    EnergySharkSaga::TaskHandler.new(
      token_store: @tokens,
      callbacks: @callbacks,
      wallet_factory: -> { @wallet },
      broker_factory: -> { @broker },
      clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) },
      logger: ->(message) { @logs << message }
    )
  end
end

class SagaDefinitionTest < Minitest::Test
  DEFINITIONS = %w[buyer seller].freeze

  def test_every_callback_task_has_a_timeout_retry_and_catch
    DEFINITIONS.each do |name|
      definition = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/#{name}.asl.json")))
      states = definition.fetch("States")
      assert states.key?(definition.fetch("StartAt"))

      states.each_value do |state|
        targets = []
        targets << state["Next"] if state["Next"]
        targets << state["Default"] if state["Default"]
        targets.concat(state.fetch("Choices", []).map { |choice| choice.fetch("Next") })
        targets.concat(state.fetch("Catch", []).map { |catcher| catcher.fetch("Next") })
        targets.each { |target| assert states.key?(target), "#{name} has missing state #{target}" }

        next unless state["Type"] == "Task" && state["Resource"].to_s.end_with?("waitForTaskToken")

        assert_operator state.fetch("TimeoutSeconds"), :>, 0
        refute_empty state.fetch("Retry")
        refute_empty state.fetch("Catch")
      end
    end
  end
end
