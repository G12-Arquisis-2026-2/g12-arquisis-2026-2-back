require "bigdecimal"
require "json"
require "minitest/autorun"
require_relative "../handler"
require_relative "../../../../connector/test/support/samples"
require_relative "../../../../connector/lib/saga_callback"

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
    attr_reader :calls, :events, :get_calls

    def initialize(response, events = [], get_response: EnergySharkSaga::Response.new(
      status: 200, body: '{"status":"settled"}', headers: {}
    ))
      @response = response
      @events = events
      @calls = []
      @get_response = get_response
      @get_calls = []
    end

    def post(**arguments)
      @events << :wallet_called
      @calls << arguments
      @response
    end

    def get(**arguments)
      @get_calls << arguments
      @get_response
    end
  end

  class TokenVerifier
    attr_reader :calls

    def initialize(result: { "valid" => true })
      @result = result
      @calls = []
    end

    def verify(**arguments)
      @calls << arguments
      @result
    end
  end

  class ReservationClient
    attr_reader :calls

    def initialize(reserve_response: nil, compensate_response: nil, bid_accepted_response: nil, events: [])
      @reserve_response = reserve_response
      @compensate_response = compensate_response
      @bid_accepted_response = bid_accepted_response
      @events = events
      @calls = []
    end

    def bid_accepted(**arguments)
      @events << :rails_enqueued
      @calls << [:bid_accepted, arguments]
      @bid_accepted_response
    end

    def reserve(**arguments)
      @calls << [:reserve, arguments]
      @reserve_response
    end

    def compensate(**arguments)
      @calls << [:compensate, arguments]
      @compensate_response
    end
  end

  class ReservationRawResponse
    attr_reader :code, :body

    def initialize(code, body = "{}")
      @code = code.to_s
      @body = body
    end

    def each_header
      return enum_for(:each_header) unless block_given?
    end
  end

  class ReservationHttp
    attr_accessor :use_ssl, :open_timeout, :read_timeout

    def initialize(responses)
      @responses = responses
    end

    def request(_request)
      response = @responses.shift
      raise response if response.is_a?(Exception)

      response
    end
  end

  # Imita Aws::DynamoDB::Client con simple_attributes (por omisión) sobre la tabla real:
  # token_key es S, así que un Hash ({ "S" => ... }) falla igual que en producción.
  class StrictDynamo
    Response = Struct.new(:item)
    ValidationException = Class.new(StandardError)

    attr_reader :puts, :items

    def initialize
      @puts = []
      @items = {}
    end

    def put_item(table_name:, item:)
      key = string_key!(item)
      item.each do |name, value|
        next if value.is_a?(String) || value.is_a?(Integer)

        raise ValidationException, "#{name} debe ser String o Integer, no #{value.class}"
      end
      @puts << item
      @items[key] = item.transform_values { |value| value.is_a?(Integer) ? BigDecimal(value) : value }
    end

    def get_item(table_name:, key:, consistent_read: false)
      Response.new(@items[string_key!(key)])
    end

    def delete_item(table_name:, key:, condition_expression:, expression_attribute_values:)
      token_key = string_key!(key)
      @items.delete(token_key) if @items.dig(token_key, "task_token") == expression_attribute_values.fetch(":task_token")
    end

    private

    def string_key!(attributes)
      value = attributes.fetch("token_key")
      return value if value.is_a?(String)

      raise ValidationException, "Type mismatch for key token_key expected: S actual: #{value.class}"
    end
  end

  class StepFunctionsRecorder
    attr_reader :successes

    def initialize
      @successes = []
    end

    def send_task_success(task_token:, output:)
      @successes << { task_token: task_token, output: JSON.parse(output) }
    end
  end

  def setup
    @events = []
    @logs = []
    @tokens = TokenStore.new(@events)
    @callbacks = Callback.new
    @wallet = Wallet.new(EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}), @events)
    @rails = ReservationClient.new(
      bid_accepted_response: EnergySharkSaga::Response.new(status: 200, body: '{"enqueued":true}', headers: {}),
      events: @events
    )
    @token_verifier = TokenVerifier.new
    @handler = handler
  end

  # Keep this vector synchronized with StuckSwapsCleanupJobTest and its namespace.
  def test_stable_cancel_id_matches_cleanup_job_fixture
    assert_equal(
      "b525e3ac-636f-53b6-9f3f-8d6972f33ae3",
      @handler.send(:stable_id, "cancel:proposal-stable-1:swap-after-grace")
    )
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

  def test_reserve_calls_internal_rails_and_returns_the_reservation_result
    client = ReservationClient.new(
      reserve_response: EnergySharkSaga::Response.new(
        status: 200,
        body: '{"reserved":true,"proposalIdpk":"proposal-1"}',
        headers: {}
      )
    )
    handler = reservation_handler(client)

    result = handler.reserve(
      "cycleId" => "cycle-1",
      "data" => { "bidIdpk" => "bid-1", "swapId" => "swap-1" }
    )

    assert_equal({ "reserved" => true, "proposalIdpk" => "proposal-1" }, result)
    assert_equal [
      [:reserve, { bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: "swap-1" }]
    ], client.calls
    assert_equal "cycle-1", JSON.parse(@logs.last).fetch("cycleId")
    assert_equal "proposal-1", JSON.parse(@logs.last).fetch("idpk")
  end

  # Modo local (SAGA_RESERVATION_ENABLED apagado): SellMarketBidJob ya reservó en Rails; la Lambda no lo llama.
  def test_reserve_in_local_mode_adopts_the_rails_reservation_without_calling_rails
    client = ReservationClient.new
    handler = reservation_handler(client, enabled: false)

    result = handler.reserve("cycleId" => "cycle-1", "data" => { "bidIdpk" => "bid-1", "proposalIdpk" => "proposal-1" })

    assert_equal({ "reserved" => true, "proposalIdpk" => "proposal-1", "mode" => "local" }, result)
    assert_empty client.calls
  end

  def test_compensate_in_local_mode_leaves_the_release_to_rails
    client = ReservationClient.new
    handler = reservation_handler(client, enabled: false)

    result = handler.compensate("cycleId" => "cycle-1", "data" => { "bidIdpk" => "bid-1" })

    assert_equal true, result["compensated"]
    assert_equal "local", result["mode"]
    assert_empty client.calls
  end

  def test_notify_in_local_mode_saves_the_closure_token_and_does_not_call_rails
    client = ReservationClient.new
    handler = reservation_handler(client, enabled: false)

    result = handler.notify_buyer(notify_event)

    assert_equal "swap-1", result["waitingFor"]
    assert_equal %w[swap-1 proposal-1], @tokens.calls.first[:keys]
    assert_empty client.calls
  end

  def test_reservation_client_retries_a_transient_http_error_once
    http = ReservationHttp.new([
      ReservationRawResponse.new(503),
      ReservationRawResponse.new(200, '{"reserved":true}')
    ])
    sleeps = []
    client = EnergySharkSaga::RailsReservationClient.new(
      base_url: "http://rails.internal:8080",
      secret: "shared-secret",
      http_factory: ->(_uri) { http },
      sleeper: ->(seconds) { sleeps << seconds }
    )

    response = client.reserve(bid_idpk: "bid-1", cycle_id: "cycle-1")

    assert_equal 200, response.status
    assert_equal [1], sleeps
  end

  def test_reservation_client_raises_a_named_transient_error_after_bounded_retries
    http = ReservationHttp.new([
      ReservationRawResponse.new(503),
      ReservationRawResponse.new(503)
    ])
    sleeps = []
    client = EnergySharkSaga::RailsReservationClient.new(
      base_url: "http://rails.internal:8080",
      secret: "shared-secret",
      http_factory: ->(_uri) { http },
      sleeper: ->(seconds) { sleeps << seconds }
    )

    error = assert_raises(EnergySharkSaga::WalletRequestError) do
      client.reserve(bid_idpk: "bid-1", cycle_id: "cycle-1")
    end

    assert_equal "RailsReservationTransient", error.error_name
    # el runtime de Ruby reporta errorType "Function<#{error.class}>": la clase debe llamarse igual
    assert_equal "RailsReservationTransient", error.class.name
    assert_equal [1], sleeps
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

  def test_verify_checks_swap_claims_and_returns_accept_idpk_for_the_next_state
    @token_verifier = TokenVerifier.new
    @handler = handler
    input = {
      "cityId" => "HGW",
      "cycleId" => "cycle-1",
      "data" => {
        "bidIdpk" => "bid-idpk",
        "swapId" => "swap-1",
        "swapToken" => "signed-token",
        "offerId" => "offer-1",
        "quantity" => 40,
        "amount" => 800
      }
    }

    result = @handler.verify(input)

    assert_equal(
      { token: "signed-token", swap_id: "swap-1", seller_city: "HGW", offer_id: "offer-1",
        quantity: 40, amount: 800.0 },
      @token_verifier.calls.first
    )
    assert_equal true, result.fetch("valid")
    assert_match(/\A[0-9a-f-]{36}\z/, result.fetch("acceptIdpk"))
    assert_equal "cycle-1", JSON.parse(@logs.last).fetch("cycleId")
  end

  def test_verify_invalid_token_returns_valid_false_and_reason
    @token_verifier = TokenVerifier.new(result: { "valid" => false, "reason" => "invalid_signature" })
    @handler = handler
    input = {
      "cityId" => "HGW",
      "data" => {
        "bidIdpk" => "bid-idpk",
        "swapId" => "swap-1",
        "swapToken" => "invalid-token",
        "offerId" => "offer-1",
        "quantity" => 40,
        "amount" => 800
      }
    }

    result = @handler.verify(input)
    assert_equal({ "valid" => false, "reason" => "invalid_signature" }, result)
    assert_equal "verification_failed", JSON.parse(@logs.last).fetch("outcome")
    assert_equal "invalid_signature", JSON.parse(@logs.last).fetch("reason")
  end

  def test_verify_missing_token_returns_malformed_token_without_raising
    @token_verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: -> { raise "JWKS should not be requested for an empty token" }
    )
    @handler = handler
    input = {
      "cityId" => "HGW",
      "data" => {
        "bidIdpk" => "bid-idpk",
        "swapId" => "swap-1",
        "offerId" => "offer-1",
        "quantity" => 40,
        "amount" => 800
      }
    }

    assert_equal(
      { "valid" => false, "reason" => "malformed_token" },
      @handler.verify(input)
    )
  end

  def test_verify_uses_seller_city_from_real_bid_accepted_envelope
    event = Samples.message("bid-accepted")
    event["data"]["swapToken"] = "signed-token"
    event["data"]["bidIdpk"] = "bid-idpk"
    @token_verifier = TokenVerifier.new
    @handler = handler

    result = @handler.verify(event)

    assert_equal "HGW", @token_verifier.calls.first.fetch(:seller_city)
    refute event.dig("data").key?("sellerCity")
    assert_equal true, result.fetch("valid")
  end

  def test_revisar_plazo_returns_eligible_when_wallet_latency_fits_before_both_deadlines
    previous = ENV["WALLET_LATENCY_SECONDS"]
    ENV["WALLET_LATENCY_SECONDS"] = "5"
    result = @handler.revisar_plazo(
      "cycleId" => "cycle-1",
      "swapId" => "swap-1",
      "expiresAt" => "2026-11-29T19:00:30Z",
      "closesAt" => "2026-11-29T19:01:00Z",
      "bidIdpk" => "bid-1"
    )

    assert_equal({ "eligible" => true }, result)
    record = JSON.parse(@logs.last)
    assert_equal "revisar-plazo", record.fetch("task")
    assert_equal "cycle-1", record.fetch("cycleId")
    assert_equal "swap-1", record.fetch("swapId")
  ensure
    previous ? ENV["WALLET_LATENCY_SECONDS"] = previous : ENV.delete("WALLET_LATENCY_SECONDS")
  end

  def test_revisar_plazo_returns_ineligible_when_a_deadline_is_too_close
    previous = ENV["WALLET_LATENCY_SECONDS"]
    ENV["WALLET_LATENCY_SECONDS"] = "5"
    result = @handler.revisar_plazo(
      "cycleId" => "cycle-1",
      "swapId" => "swap-1",
      "expiresAt" => "2026-11-29T19:00:04Z"
    )

    assert_equal({ "eligible" => false }, result)
  ensure
    previous ? ENV["WALLET_LATENCY_SECONDS"] = previous : ENV.delete("WALLET_LATENCY_SECONDS")
  end

  def test_revisar_plazo_returns_ineligible_when_closes_at_is_too_close
    previous = ENV["WALLET_LATENCY_SECONDS"]
    ENV["WALLET_LATENCY_SECONDS"] = "5"
    result = @handler.revisar_plazo(
      "cycleId" => "cycle-1",
      "swapId" => "swap-1",
      "expiresAt" => "2026-11-29T19:01:00Z",
      "closesAt" => "2026-11-29T19:00:04Z"
    )

    assert_equal({ "eligible" => false }, result)
  ensure
    previous ? ENV["WALLET_LATENCY_SECONDS"] = previous : ENV.delete("WALLET_LATENCY_SECONDS")
  end

  def test_reconcile_gets_swap_and_returns_wallet_status_for_saga
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}),
      [],
      get_response: EnergySharkSaga::Response.new(
        status: 200, body: '{"status":"settled","id":"swap-1"}', headers: {}
      )
    )
    @handler = handler

    result = @handler.reconcile(
      "cycleId" => "cycle-1",
      "acceptIdpk" => "accept-1",
      "data" => { "swapId" => "swap-1" }
    )

    assert_equal [{ path: "/swaps/swap-1" }], @wallet.get_calls
    assert_equal "settled", result.fetch("status")
    refute_nil result.fetch("status")
    assert_equal 200, result.fetch("httpStatus")
    assert_equal({ "status" => "settled", "swapId" => "swap-1", "httpStatus" => 200 }, result)
    assert_equal "accept-1", JSON.parse(@logs.last).fetch("idpk")
  end

  def test_reconcile_uses_proposal_event_swap_id_when_closure_event_is_absent
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}),
      [],
      get_response: EnergySharkSaga::Response.new(
        status: 200, body: '{"status":"settled"}', headers: {}
      )
    )
    @handler = handler

    result = @handler.reconcile(
      "cycleId" => "cycle-1",
      "proposalEvent" => { "type" => "swap-proposed", "data" => { "swapId" => "swap-from-proposal" } }
    )

    assert_equal [{ path: "/swaps/swap-from-proposal" }], @wallet.get_calls
    assert_equal "swap-from-proposal", result.fetch("swapId")
  end

  def test_reconcile_uses_unknown_when_wallet_response_has_no_status
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}),
      [],
      get_response: EnergySharkSaga::Response.new(
        status: 200,
        body: '{"id":"swap-1","state":"settled"}',
        headers: {}
      )
    )
    @handler = handler

    result = @handler.reconcile(
      "cycleId" => "cycle-1",
      "data" => { "swapId" => "swap-1" }
    )

    assert_equal({ "status" => "unknown", "swapId" => "swap-1", "httpStatus" => 200 }, result)
    warning = @logs.map { |log| JSON.parse(log) }
                   .find { |record| record["event"] == "saga.reconcile.unknown_status" }
    refute_nil warning
    assert_equal "warn", warning.fetch("level")
    assert_nil warning.fetch("rawStatus")
    assert_equal "swap-1", warning.fetch("swapId")
    assert_equal "cycle-1", warning.fetch("cycleId")
  end

  def test_reconcile_returns_not_found_for_wallet_404
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}),
      [],
      get_response: EnergySharkSaga::Response.new(status: 404, body: '{"error":"not found"}', headers: {})
    )
    @handler = handler

    result = @handler.reconcile("data" => { "swapId" => "swap-1", "swapToken" => "must-not-leak" })

    assert_equal "not_found", result.fetch("status")
    assert_equal "swap-1", result.fetch("swapId")
    assert_equal 404, result.fetch("httpStatus")
    assert_equal %w[httpStatus status swapId], result.keys.sort
    refute_nil result.fetch("status")
    refute_includes result.to_json, "must-not-leak"
    assert_equal 1, @wallet.get_calls.length
  end

  def test_reconcile_raises_wallet_permanent_for_wallet_401
    @wallet = Wallet.new(
      EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}),
      [],
      get_response: EnergySharkSaga::Response.new(status: 401, body: "{}", headers: {})
    )
    @handler = handler

    error = assert_raises(EnergySharkSaga::WalletRequestError) do
      @handler.reconcile("data" => { "swapId" => "swap-1" })
    end

    assert_equal "WalletPermanent", error.class.name
    assert_equal "WalletPermanent", error.error_name
    assert_equal 1, @wallet.get_calls.length
  end

  def test_wallet_error_classes_have_simple_step_functions_error_types
    {
      WalletPermanent => "WalletPermanent",
      Wallet429 => "Wallet429",
      WalletTransient => "WalletTransient"
    }.each do |error_class, error_type|
      error = error_class.new("test failure")
      assert_equal error_type, error.class.name
      assert_equal error_type, error.error_name
    end
  end

  def notify_event
    {
      "input" => {
        "bidIdpk" => "bid-1",
        "cycleId" => "cycle-1",
        "proposalIdpk" => "proposal-1",
        "proposalEvent" => {
          "type" => "swap-proposed",
          "data" => { "swapId" => "swap-1", "token" => "signed-token", "expiresAt" => "2026-11-29T20:00:00Z" }
        }
      },
      "taskToken" => "private-task-token"
    }
  end

  # G04: avisar ya no publica al broker; guarda el token y le pide a Rails que encole bid-accepted
  # en el outbox, siempre con el mismo idpk (un reintento no encola dos veces).
  def test_notify_saves_the_closure_token_before_asking_rails_to_enqueue_bid_accepted
    2.times { @handler.notify_buyer(notify_event) }

    assert_equal %i[token_saved rails_enqueued token_saved rails_enqueued], @events
    assert_equal %w[swap-1 proposal-1], @tokens.calls.first[:keys]
    first, second = @rails.calls.map(&:last)
    assert_equal({ bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: "swap-1", swap_token: "signed-token",
                   expires_at: "2026-11-29T20:00:00Z", idpk: first[:idpk] }, first)
    assert_equal first[:idpk], second[:idpk]
    assert_equal @handler.send(:stable_id, "bid-accepted:bid-1"), first[:idpk]
    refute(@logs.any? { |line| line.include?("signed-token") || line.include?("private-task-token") })
  end

  def test_notify_turns_a_rails_conflict_into_a_non_transient_error
    @rails = ReservationClient.new(
      bid_accepted_response: EnergySharkSaga::Response.new(status: 409, body: '{"enqueued":false,"reason":"BID_NOT_PROPOSED"}', headers: {})
    )

    error = assert_raises(WalletRequestError) { handler.notify_buyer(notify_event) }
    assert_equal "RailsBidAcceptedRejected", error.error_name
  end

  def test_notify_lets_a_transient_rails_error_reach_step_functions_with_its_class_name
    @rails = Object.new
    @rails.define_singleton_method(:bid_accepted) { |**| raise RailsReservationTransient, "HTTP 503" }

    error = assert_raises(RailsReservationTransient) { handler.notify_buyer(notify_event) }
    assert_equal "RailsReservationTransient", error.class.name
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

  # Un Retry-After largo no se espera dentro de la Lambda: Wallet429 y la máquina reintenta (P2).
  def test_post_retry_after_above_twenty_seconds_is_left_to_step_functions
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      private

      def perform_post(*)
        EnergySharkSaga::Response.new(status: 429, body: "{}", headers: { "retry-after" => "21" })
      end
    end.new(base_url: "https://wallet.example", api_key: "test-key", sleeper: ->(seconds) { sleeps << seconds })

    assert_raises(Wallet429) { gateway.post(path: "/swaps", payload: {}, idempotency_key: "same-key") }
    assert_empty sleeps
    assert_equal 20, EnergySharkSaga::MAX_RETRY_AFTER_SECONDS
  end

  def test_callback_tasks_retry_wallet_429_with_a_bounded_wait
    %w[seller buyer].each do |name|
      definition = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/#{name}.asl.json")))
      definition.fetch("States").each do |state_name, state|
        next unless state["Resource"].to_s.end_with?("waitForTaskToken")

        retrier = state.fetch("Retry").find { |candidate| candidate.fetch("ErrorEquals").include?("Wallet429") }
        next unless retrier

        assert_operator retrier.fetch("IntervalSeconds"), :>=, EnergySharkSaga::MAX_RETRY_AFTER_SECONDS, state_name
        assert_operator retrier.fetch("MaxAttempts"), :<=, 3, state_name
        assert_operator retrier.fetch("MaxDelaySeconds"), :<=, 120, state_name
      end
    end
  end

  def test_wallet_get_honors_retry_after_and_preserves_response_status
    responses = [
      EnergySharkSaga::Response.new(status: 429, body: "{}", headers: { "retry-after" => "3" }),
      EnergySharkSaga::Response.new(status: 200, body: '{"status":"settled"}', headers: {})
    ]
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :paths

      def initialize(responses, **arguments)
        super(**arguments)
        @responses = responses
        @paths = []
      end

      private

      def perform_get(path)
        @paths << path
        @responses.shift
      end
    end.new(
      responses,
      base_url: "https://wallet.example",
      api_key: "test-key",
      sleeper: ->(seconds) { sleeps << seconds }
    )

    result = gateway.get(path: "/swaps/swap-1")

    assert_equal [3.0], sleeps
    assert_equal ["/swaps/swap-1", "/swaps/swap-1"], gateway.paths
    assert_equal 200, result.status
  end

  def test_wallet_get_retries_gateway_errors_with_bounded_backoff
    responses = [
      EnergySharkSaga::Response.new(status: 502, body: "{}", headers: {}),
      EnergySharkSaga::Response.new(status: 200, body: "{}", headers: {}),
      EnergySharkSaga::Response.new(status: 200, body: "{}", headers: {})
    ]
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :calls

      def initialize(responses, **arguments)
        super(**arguments)
        @responses = responses
        @calls = 0
      end

      private

      def perform_get(_path)
        @calls += 1
        @responses.shift
      end
    end.new(
      responses,
      base_url: "https://wallet.example",
      api_key: "test-key",
      sleeper: ->(seconds) { sleeps << seconds }
    )

    assert_equal 200, gateway.get(path: "/swaps/swap-1").status
    assert_equal [1], sleeps
    assert_equal 2, gateway.calls
  end

  def test_wallet_get_does_not_retry_retry_after_beyond_lambda_budget
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :calls

      def initialize(response, **arguments)
        super(**arguments)
        @response = response
        @calls = 0
      end

      private

      def perform_get(_path)
        @calls += 1
        @response
      end
    end.new(
      EnergySharkSaga::Response.new(status: 429, body: "{}", headers: { "retry-after" => "30" }),
      base_url: "https://wallet.example",
      api_key: "test-key"
    )

    error = assert_raises(EnergySharkSaga::Wallet429) { gateway.get(path: "/swaps/swap-1") }

    assert_equal "Wallet429", error.error_name
    assert_equal 1, gateway.calls
  end

  def test_wallet_get_retries_once_and_caps_total_retry_delay_at_four_seconds
    responses = [
      EnergySharkSaga::Response.new(status: 429, body: "{}", headers: { "retry-after" => "4" }),
      EnergySharkSaga::Response.new(status: 502, body: "{}", headers: {}),
      EnergySharkSaga::Response.new(status: 200, body: "{}", headers: {})
    ]
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :calls

      def initialize(responses, **arguments)
        super(**arguments)
        @responses = responses
        @calls = 0
      end

      private

      def perform_get(_path)
        @calls += 1
        @responses.shift
      end
    end.new(
      responses,
      base_url: "https://wallet.example",
      api_key: "test-key",
      sleeper: ->(seconds) { sleeps << seconds }
    )

    assert_equal 502, gateway.get(path: "/swaps/swap-1").status
    assert_equal [4], sleeps
    assert_equal 2, gateway.calls
  end

  def test_wallet_get_raises_wallet_429_without_waiting_when_retry_after_exceeds_budget
    sleeps = []
    gateway = Class.new(EnergySharkSaga::WalletGateway) do
      attr_reader :calls

      def initialize(response, **arguments)
        super(**arguments)
        @response = response
        @calls = 0
      end

      private

      def perform_get(_path)
        @calls += 1
        @response
      end
    end.new(
      EnergySharkSaga::Response.new(status: 429, body: "{}", headers: { "retry-after" => "5" }),
      base_url: "https://wallet.example",
      api_key: "test-key",
      sleeper: ->(seconds) { sleeps << seconds }
    )

    error = assert_raises(EnergySharkSaga::Wallet429) do
      gateway.get(path: "/swaps/swap-1")
    end

    assert_equal "Wallet429", error.error_name
    assert_empty sleeps
    assert_equal 1, gateway.calls
  end

  def test_wallet_get_returns_401_and_404_without_retry
    [401, 404].each do |status|
      gateway = Class.new(EnergySharkSaga::WalletGateway) do
        attr_reader :calls

        def initialize(response, **arguments)
          super(**arguments)
          @response = response
          @calls = 0
        end

        private

        def perform_get(_path)
          @calls += 1
          @response
        end
      end.new(
        EnergySharkSaga::Response.new(status: status, body: "{}", headers: {}),
        base_url: "https://wallet.example",
        api_key: "test-key"
      )

      assert_equal status, gateway.get(path: "/swaps/swap-1").status
      assert_equal 1, gateway.calls
    end
  end

  def test_wallet_token_verifier_validates_es256_signature_and_claims
    key = OpenSSL::PKey::EC.generate("prime256v1")
    jwk = JWT::JWK.new(key, kid: "wallet-key").export
    now = Time.now.utc
    claims = {
      "sub" => "swap-1",
      "proposer" => "HGW",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => "offer-1",
      "exp" => now.to_i + 60
    }
    token = JWT.encode(claims, key, "ES256", { kid: "wallet-key" })
    fetches = 0
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example/v1",
      jwks_fetcher: -> { fetches += 1; { "keys" => [jwk] } },
      clock: -> { now }
    )

    assert_equal({ "valid" => true }, verifier.verify(
      token: token,
      swap_id: "swap-1",
      seller_city: "HGW",
      offer_id: "offer-1",
      quantity: 40,
      amount: 800.0
    ))
    assert_equal({ "valid" => true }, verifier.verify(
      token: token,
      swap_id: "swap-1",
      seller_city: "HGW",
      offer_id: "offer-1",
      quantity: 40,
      amount: 800
    ))
    assert_equal 1, fetches
  end

  def test_wallet_token_verifier_returns_reason_codes_for_invalid_claims
    key = OpenSSL::PKey::EC.generate("prime256v1")
    other_key = OpenSSL::PKey::EC.generate("prime256v1")
    jwk = JWT::JWK.new(key, kid: "wallet-key").export
    now = Time.now.utc
    claims = {
      "sub" => "swap-1",
      "proposer" => "HGW",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => "offer-1",
      "exp" => now.to_i + 60
    }
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: -> { { "keys" => [jwk] } },
      clock: -> { now }
    )
    valid_token = JWT.encode(claims, key, "ES256", { kid: "wallet-key" })
    bad_signature = JWT.encode(claims, other_key, "ES256", { kid: "wallet-key" })

    assert_equal({ "valid" => false, "reason" => "invalid_signature" }, verifier.verify(
      token: bad_signature, swap_id: "swap-1", seller_city: "HGW",
      offer_id: "offer-1", quantity: 40, amount: 800
    ))
    assert_equal({ "valid" => false, "reason" => "subject_mismatch" }, verifier.verify(
      token: valid_token, swap_id: "different-swap", seller_city: "HGW",
      offer_id: "offer-1", quantity: 40, amount: 800
    ))

    cases = [
      [claims.merge("proposer" => "COR"), "proposer_mismatch"],
      [claims.merge("give" => { "asset" => "CR", "amount" => 40 }), "give_mismatch"],
      [claims.merge("give" => { "asset" => "KWH", "amount" => 41 }), "give_mismatch"],
      [claims.merge("take" => { "asset" => "KWH", "amount" => 800 }), "take_mismatch"],
      [claims.merge("take" => { "asset" => "CR", "amount" => 801 }), "take_mismatch"],
      [claims.merge("memo" => "different-offer"), "memo_mismatch"],
      [claims.merge("exp" => now.to_i - 1), "expired_token"],
      [claims.except("exp"), "expired_or_missing_exp"]
    ]
    cases.each do |invalid_claims, reason|
      invalid_token = JWT.encode(invalid_claims, key, "ES256", { kid: "wallet-key" })
      result = verifier.verify(
        token: invalid_token, swap_id: "swap-1", seller_city: "HGW",
        offer_id: "offer-1", quantity: 40, amount: 800
      )
      assert_equal({ "valid" => false, "reason" => reason }, result)
    end
  end

  def test_wallet_token_verifier_rejects_hs256_none_and_malformed_tokens_without_raising
    key = OpenSSL::PKey::EC.generate("prime256v1")
    jwk = JWT::JWK.new(key, kid: "wallet-key").export
    now = Time.now.utc
    claims = {
      "sub" => "swap-1",
      "proposer" => "HGW",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => "offer-1",
      "exp" => now.to_i + 60
    }
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: -> { { "keys" => [jwk] } },
      clock: -> { now }
    )
    tokens = [
      [JWT.encode(claims, "test-secret", "HS256"), "invalid_algorithm"],
      [JWT.encode(claims, nil, "none"), "invalid_algorithm"],
      ["not-a-jwt", "malformed_token"],
      [JWT.encode(claims.except("exp"), key, "ES256", { kid: "wallet-key" }), "expired_or_missing_exp"]
    ]

    tokens.each do |token, reason|
      result = verifier.verify(
        token: token, swap_id: "swap-1", seller_city: "HGW",
        offer_id: "offer-1", quantity: 40, amount: 800
      )
      assert_equal({ "valid" => false, "reason" => reason }, result)
    end
  end

  def test_wallet_token_verifier_refreshes_jwks_once_for_unknown_kid
    key = OpenSSL::PKey::EC.generate("prime256v1")
    initial_key = OpenSSL::PKey::EC.generate("prime256v1")
    jwk = JWT::JWK.new(key, kid: "new-key").export
    initial_jwk = JWT::JWK.new(initial_key, kid: "old-key").export
    now = Time.now.utc
    claims = {
      "sub" => "swap-1",
      "proposer" => "HGW",
      "give" => { "asset" => "KWH", "amount" => 40 },
      "take" => { "asset" => "CR", "amount" => 800 },
      "memo" => "offer-1",
      "exp" => now.to_i + 60
    }
    token = JWT.encode(claims, key, "ES256", { kid: "new-key" })
    fetches = 0
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: lambda {
        fetches += 1
        { "keys" => [fetches == 1 ? initial_jwk : jwk] }
      },
      clock: -> { now }
    )

    result = verifier.verify(
      token: token, swap_id: "swap-1", seller_city: "HGW",
      offer_id: "offer-1", quantity: 40, amount: 800
    )

    assert_equal({ "valid" => true }, result)
    assert_equal 2, fetches
  end

  def test_wallet_token_verifier_raises_only_for_jwks_infrastructure_failure
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: -> { raise Net::ReadTimeout }
    )
    key = OpenSSL::PKey::EC.generate("prime256v1")
    token = JWT.encode({ "exp" => Time.now.to_i + 60 }, key, "ES256", { kid: "key-1" })

    error = assert_raises(EnergySharkSaga::WalletRequestError) do
      verifier.verify(
        token: token,
        swap_id: "swap-1",
        seller_city: "HGW",
        offer_id: "offer-1",
        quantity: 40,
        amount: 800
      )
    end
    assert_equal "WalletTransient", error.error_name
  end

  def test_wallet_token_verifier_returns_unknown_kid_after_one_jwks_refresh
    key = OpenSSL::PKey::EC.generate("prime256v1")
    initial_key = OpenSSL::PKey::EC.generate("prime256v1")
    initial_jwk = JWT::JWK.new(initial_key, kid: "old-key").export
    now = Time.now.utc
    token = JWT.encode({ "exp" => now.to_i + 60 }, key, "ES256", { kid: "unknown-key" })
    fetches = 0
    verifier = EnergySharkSaga::WalletTokenVerifier.new(
      wallet_url: "https://wallet.example",
      jwks_fetcher: -> { fetches += 1; { "keys" => [initial_jwk] } },
      clock: -> { now }
    )

    result = verifier.verify(
      token: token, swap_id: "swap-1", seller_city: "HGW",
      offer_id: "offer-1", quantity: 40, amount: 800
    )

    assert_equal({ "valid" => false, "reason" => "unknown_kid" }, result)
    assert_equal 2, fetches
  end

  def test_default_handler_is_memoized
    original = EnergySharkSaga.instance_variable_get(:@default_handler)
    EnergySharkSaga.remove_instance_variable(:@default_handler) if EnergySharkSaga.instance_variable_defined?(:@default_handler)
    previous_env = %w[AWS_REGION TASK_TOKENS_TABLE WALLET_URL AWS_EC2_METADATA_DISABLED].to_h do |key|
      [key, ENV[key]]
    end
    ENV["AWS_REGION"] = "us-east-2"
    ENV["TASK_TOKENS_TABLE"] = "energyshark-task-tokens"
    ENV["WALLET_URL"] = "https://wallet.example/v1"
    ENV["AWS_EC2_METADATA_DISABLED"] = "true"

    assert_same EnergySharkSaga.default_handler, EnergySharkSaga.default_handler
  ensure
    if original
      EnergySharkSaga.instance_variable_set(:@default_handler, original)
    elsif EnergySharkSaga.instance_variable_defined?(:@default_handler)
      EnergySharkSaga.remove_instance_variable(:@default_handler)
    end
    previous_env&.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end

  def test_token_store_sends_simple_ruby_values_to_dynamodb
    dynamo = StrictDynamo.new
    store = EnergySharkSaga::DynamoTaskTokenStore.new(
      client: dynamo, table_name: "energyshark-task-tokens", clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) }
    )

    store.save!(keys: ["accept-1", "swap-1"], task_token: "private-task-token", idempotency_key: "accept-1",
                expires_at: "2026-11-29T20:00:00Z")

    assert_equal %w[accept-1 swap-1], dynamo.puts.map { |item| item.fetch("token_key") }
    dynamo.puts.each do |item|
      assert_instance_of String, item.fetch("token_key")
      assert_equal "private-task-token", item.fetch("task_token")
      assert_equal "accept-1", item.fetch("idempotency_key")
      assert_instance_of Integer, item.fetch("expires_at")
      assert_equal Time.utc(2026, 11, 29, 21, 0, 0).to_i, item.fetch("expires_at")
    end
  end

  def test_token_store_with_real_sdk_client_sends_token_key_as_string_attribute
    require "aws-sdk-dynamodb"
    client = Aws::DynamoDB::Client.new(region: "us-east-1", stub_responses: true,
                                       credentials: Aws::Credentials.new("a", "b"))
    store = EnergySharkSaga::DynamoTaskTokenStore.new(
      client: client, table_name: "energyshark-task-tokens", clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) }
    )

    store.save!(keys: ["proposal-1"], task_token: "private-task-token", idempotency_key: "proposal-1")

    body = JSON.parse(client.api_requests.first[:context].http_request.body.read)
    assert_equal({ "S" => "proposal-1" }, body.dig("Item", "token_key"))
    assert_equal({ "S" => "private-task-token" }, body.dig("Item", "task_token"))
    assert_equal({ "N" => Time.utc(2026, 11, 29, 20, 0, 0).to_i.to_s }, body.dig("Item", "expires_at"))
  end

  # La Lambda guarda y el connector busca: ambos deben construir la misma token_key para el mismo evento.
  def test_connector_finds_every_token_key_the_lambda_saves
    proposed = Samples.message("swap-proposed")
    settled = Samples.message("swap-settled")
    cancelled = Samples.message("swap-cancelled")
    rejected = Samples.message("swap-rejected")
    expired = Samples.message("swap-expired")
    base = { "bidIdpk" => "bid-1", "expiresAt" => "2026-11-29T20:00:00Z" }

    cases = [
      [:propose, base.merge("proposalIdpk" => proposed.dig("data", "idpk"), "offerId" => "TK3-cycle",
                            "quantity" => 40, "amount" => 800), proposed],
      [:propose, base.merge("proposalIdpk" => rejected.dig("data", "idpk"), "offerId" => "TK3-cycle",
                            "quantity" => 40, "amount" => 800), rejected],
      [:accept, base.merge("swapId" => settled.dig("data", "swapId"), "acceptIdpk" => "accept-1"), settled],
      [:accept, base.merge("swapId" => "swap-x", "acceptIdpk" => rejected.dig("data", "idpk")), rejected],
      [:cancel, base.merge("swapId" => cancelled.dig("data", "swapId"), "proposalIdpk" => "proposal-1"), cancelled],
      [:notify_buyer, base.merge("bidMsgId" => "bid-message-1", "cycleId" => "cycle-1", "sellerCity" => "TK3",
                                 "buyerCity" => "COR", "offerId" => "TK3-cycle-1", "quantity" => 40,
                                 "pricePerEnergy" => 20, "amount" => 800,
                                 "proposalEvent" => { "data" => { "swapId" => expired.dig("data", "swapId"),
                                                                  "token" => "signed-token",
                                                                  "expiresAt" => "2026-11-29T20:00:00Z" } }),
       expired]
    ]

    cases.each do |task, input, wallet_event|
      dynamo = StrictDynamo.new
      step_functions = StepFunctionsRecorder.new
      @handler = EnergySharkSaga::TaskHandler.new(
        token_store: EnergySharkSaga::DynamoTaskTokenStore.new(
          client: dynamo, table_name: "energyshark-task-tokens", clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) }
        ),
        callbacks: @callbacks,
        wallet_factory: -> { @wallet },
        reservation_enabled: true,
        reservation_client_factory: -> { @rails },
        token_verifier: @token_verifier,
        clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) },
        logger: ->(message) { @logs << message }
      )
      @handler.public_send(task, "input" => input, "taskToken" => "task-#{task}")

      callback = SagaCallback.new(dynamodb: dynamo, step_functions: step_functions,
                                  table_name: "energyshark-task-tokens", log: ->(_line) {},
                                  clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) })
      assert_equal :done, callback.call(wallet_event)
      assert_equal ["task-#{task}"], step_functions.successes.map { |success| success[:task_token] },
                   "#{task} + #{wallet_event['type']}: el connector no encontró la token_key"
    end
  end

  private

  def handler(token_verifier: @token_verifier)
    EnergySharkSaga::TaskHandler.new(
      token_store: @tokens,
      callbacks: @callbacks,
      wallet_factory: -> { @wallet },
      token_verifier: token_verifier,
      reservation_enabled: true,
      reservation_client_factory: -> { @rails },
      clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) },
      logger: ->(message) { @logs << message }
    )
  end

  def reservation_handler(client, enabled: true)
    EnergySharkSaga::TaskHandler.new(
      token_store: @tokens,
      callbacks: @callbacks,
      wallet_factory: -> { @wallet },
      token_verifier: @token_verifier,
      reservation_enabled: enabled,
      reservation_client_factory: -> { client },
      logger: ->(message) { @logs << message }
    )
  end
end

class SagaDefinitionTest < Minitest::Test
  DEFINITIONS = %w[buyer seller].freeze

  def test_choice_states_use_only_safe_root_event_types
    seller = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/seller.asl.json")))
    buyer = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/buyer.asl.json")))

    proposal_choices = seller.dig("States", "EvaluarPropuesta", "Choices")
    # un 200 de clave conocida no trae type: se reconcilia, igual que en el comprador
    assert_equal({ "Not" => { "Variable" => "$.proposalEvent.type", "IsPresent" => true }, "Next" => "Reconciliar" },
                 proposal_choices.first)
    assert_equal [
      ["$.proposalEvent.type", "swap-proposed", "AvisarYEsperarCierre"]
    ], proposal_choices.drop(1).map { |choice| [choice["Variable"], choice["StringEquals"], choice["Next"]] }
    assert_equal [
      ["$.closureEvent.type", "swap-settled", "Reconciliar"],
      ["$.closureEvent.type", "swap-cancelled", "Compensar"],
      ["$.closureEvent.type", "swap-expired", "Compensar"],
      ["$.closureEvent.type", "swap-rejected", "Compensar"]
    ], seller.dig("States", "EvaluarCierre", "Choices").map { |choice| [choice["Variable"], choice["StringEquals"], choice["Next"]] }
    accept_choices = buyer.dig("States", "EvaluarAceptacion", "Choices")
    assert_equal({ "Not" => { "Variable" => "$.acceptEvent.type", "IsPresent" => true }, "Next" => "Reconciliar" },
                 accept_choices.first)
    assert_equal [
      ["$.acceptEvent.type", "swap-settled", "Reconciliar"],
      ["$.acceptEvent.type", "swap-rejected", "Rechazado"]
    ], accept_choices.drop(1).map { |choice| [choice["Variable"], choice["StringEquals"], choice["Next"]] }
    assert_equal "Reconciliar", buyer.dig("States", "EvaluarAceptacion", "Default")
  end

  def test_lambda_result_choices_and_callback_retries_follow_contracts
    seller = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/seller.asl.json")))
    buyer = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/buyer.asl.json")))

    assert_equal "EvaluarReserva", seller.dig("States", "Reservar", "Next")
    assert_equal "$.reservation.result.reserved", seller.dig("States", "EvaluarReserva", "Choices", 0, "Variable")
    assert_equal "$.reconciliation.result.status", seller.dig("States", "EvaluarReconciliacion", "Choices", 0, "Variable")
    assert_equal "$.verification.result.valid", buyer.dig("States", "TokenValido", "Choices", 0, "Variable")
    assert_equal "$.timeWindow.result.eligible", buyer.dig("States", "DentroDelPlazo", "Choices", 0, "Variable")
    assert_equal "$.reconciliation.result.status", buyer.dig("States", "EvaluarReconciliacion", "Choices", 0, "Variable")

    notify_retry = seller.dig("States", "AvisarYEsperarCierre", "Retry", 0, "ErrorEquals")
    assert_includes notify_retry, "Lambda.TooManyRequestsException"
    refute_includes notify_retry, "States.TaskFailed"
  end

  def test_seller_reservation_rejection_is_a_business_result_and_technical_failures_compensate
    seller = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/seller.asl.json")))
    states = seller.fetch("States")

    assert_equal "Rechazado", states.fetch("EvaluarReserva").fetch("Default")
    assert_equal "Compensar", states.fetch("Reservar").fetch("Catch").first.fetch("Next")
    assert_equal "EvaluarCompensacion", states.fetch("Compensar").fetch("Next")
    assert_equal "Cancelado", states.fetch("EvaluarCompensacion").fetch("Choices").first.fetch("Next")
    assert_equal "Falla", states.fetch("EvaluarCompensacion").fetch("Default")
    assert_includes states.fetch("Reservar").fetch("Retry").first.fetch("ErrorEquals"), "RailsReservationTransient"
    assert_includes states.fetch("Compensar").fetch("Retry").first.fetch("ErrorEquals"), "RailsReservationTransient"
    assert_includes states.fetch("Reservar").fetch("Retry").first.fetch("ErrorEquals"),
                    "Function<RailsReservationTransient>"
    assert_includes states.fetch("Compensar").fetch("Retry").first.fetch("ErrorEquals"),
                    "Function<RailsReservationTransient>"
  end

  # En una tarea síncrona (lambda:invoke) el error es la excepción lanzada, y el runtime de Ruby
  # la reporta como "Function<Clase>" (aws_lambda_ric, lambda_errors.rb). El nombre corto solo llega
  # por SendTaskFailure en las tareas callback.
  def test_synchronous_tasks_match_errors_with_the_ruby_runtime_error_type
    expected = {
      "buyer" => { "Reconciliar" => %w[WalletPermanent Wallet429 WalletTransient] },
      "seller" => {
        "Reconciliar" => %w[WalletPermanent Wallet429 WalletTransient],
        "Reservar" => %w[RailsReservationTransient],
        "Compensar" => %w[RailsReservationTransient]
      }
    }

    expected.each do |name, tasks|
      definition = JSON.parse(File.read(File.join(__dir__, "../../../step-functions/#{name}.asl.json")))
      tasks.each do |task, errors|
        state = definition.dig("States", task)
        refute state["Resource"].end_with?("waitForTaskToken"), "#{name}.#{task} debería ser síncrona"
        retriers = state.fetch("Retry")
        errors.each do |error|
          klass = Object.const_get(error)
          assert_operator klass, :<, WalletRequestError, "#{error} debe ser una clase de nivel superior"
          assert_equal error, klass.name
          retrier = retriers.find { |candidate| candidate.fetch("ErrorEquals").include?(error) }
          refute_nil retrier, "#{name}.#{task} no reintenta #{error}"
          assert_includes retrier.fetch("ErrorEquals"), "Function<#{error}>",
                          "#{name}.#{task}: #{error} y Function<#{error}> deben estar en el mismo retrier"
        end
      end
    end
  end

  def test_reconcile_raises_classes_named_like_the_asl_errors
    handler = EnergySharkSaga::TaskHandler.new(
      token_store: nil, callbacks: nil,
      wallet_factory: -> { raise Timeout::Error },
      logger: ->(_message) {}
    )

    error = assert_raises(WalletTransient) { handler.reconcile("swapId" => "swap-1") }
    assert_equal "WalletTransient", error.class.name
  end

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

# Contrato Rails -> Lambdas: con solo los campos del fixture (los que arma Rails en start_saga), cada
# handler de su máquina corre sin faltarle nada. El lado Rails está en test/services/saga_input_contract_test.rb.
class SagaInputContractTest < Minitest::Test
  FIXTURE = JSON.parse(File.read(File.join(__dir__, "fixtures/rails_saga_inputs.json")))
  Fakes = SagaHandlerTest

  def setup
    @wallet = Fakes::Wallet.new(EnergySharkSaga::Response.new(status: 202, body: "{}", headers: {}))
    @token_verifier = Fakes::TokenVerifier.new
    @rails = nil
  end

  def handler
    EnergySharkSaga::TaskHandler.new(
      token_store: Fakes::TokenStore.new, callbacks: Fakes::Callback.new, wallet_factory: -> { @wallet },
      token_verifier: @token_verifier, reservation_enabled: true, reservation_client_factory: -> { @rails },
      clock: -> { Time.utc(2026, 11, 29, 19, 0, 0) }, logger: ->(_message) {}
    )
  end

  def test_seller_handlers_run_with_the_rails_seller_input
    input = FIXTURE.fetch("seller")
    reservation = { "reserved" => true, "proposalIdpk" => "proposal-1" }
    @rails = Fakes::ReservationClient.new(
      reserve_response: EnergySharkSaga::Response.new(status: 200, body: JSON.generate(reservation), headers: {}),
      compensate_response: EnergySharkSaga::Response.new(
        status: 200, body: '{"compensated":true,"released":true,"remaining":0}', headers: {}
      ),
      bid_accepted_response: EnergySharkSaga::Response.new(status: 200, body: '{"enqueued":true}', headers: {})
    )
    seller = handler

    assert_equal reservation, seller.reserve(input)
    state = input.merge("reservation" => { "result" => reservation })
    seller.propose("input" => state, "taskToken" => "t1")
    assert_equal({ give: { asset: "KWH", amount: 5 }, take: { asset: "CR", amount: 10.0 },
                   memo: "TK3-cycle-1", expiresAt: "2026-11-29T19:01:00Z" }, @wallet.calls.last[:payload])
    proposal = { "type" => "swap-proposed",
                 "data" => { "swapId" => "swap-1", "token" => "jwt", "expiresAt" => "2026-11-29T19:01:00Z" } }
    seller.notify_buyer("input" => state.merge("proposalEvent" => proposal), "taskToken" => "t2")
    seller.cancel("input" => state.merge("proposalEvent" => proposal), "taskToken" => "t3")
    assert_equal true, seller.compensate(state)["compensated"]
    assert_equal [%w[bid-1 cycle-1]], @rails.calls.map { |_name, args| args.values_at(:bid_idpk, :cycle_id) }.uniq
  end

  def test_buyer_handlers_run_with_the_rails_buyer_input
    input = FIXTURE.fetch("buyer")
    buyer = handler

    verification = buyer.verify(input)
    assert_equal({ "valid" => true, "acceptIdpk" => "accept-1" }, verification)
    assert_equal({ token: "signed-token", swap_id: "swap-1", seller_city: "HGW", offer_id: "HGW-cycle-1",
                   quantity: 5, amount: 10.0 }, @token_verifier.calls.first)
    state = input.merge("verification" => { "result" => verification })
    assert_equal({ "eligible" => true }, buyer.revisar_plazo(state))
    buyer.accept("input" => state, "taskToken" => "t1")
    assert_equal ["/swaps/swap-1/accept", "accept-1"], @wallet.calls.last.values_at(:path, :idempotency_key)
  end
end
