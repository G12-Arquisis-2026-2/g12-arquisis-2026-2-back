require "json"
require "minitest/autorun"
require_relative "../handler"
require_relative "../../../../connector/test/support/samples"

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
    attr_reader :reserve_calls, :compensate_calls

    def initialize(reserve_response: nil, compensate_response: nil)
      @reserve_response = reserve_response || EnergySharkSaga::Response.new(
        status: 200,
        body: JSON.generate(
          "reserved" => true,
          "bidIdpk" => "bid-1",
          "proposalIdpk" => "proposal-1",
          "cycleId" => "cycle-1",
          "offerId" => "offer-1",
          "quantity" => 40,
          "pricePerEnergy" => 20.0,
          "amount" => 800.0,
          "expiresAt" => "2026-11-30T14:00:00Z"
        ),
        headers: {}
      )
      @compensate_response = compensate_response || EnergySharkSaga::Response.new(
        status: 200,
        body: JSON.generate("compensated" => true, "released" => true, "remaining" => 100),
        headers: {}
      )
      @reserve_calls = []
      @compensate_calls = []
    end

    def reserve(**arguments)
      @reserve_calls << arguments
      @reserve_response
    end

    def compensate(**arguments)
      @compensate_calls << arguments
      @compensate_response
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
    @token_verifier = TokenVerifier.new
    @reservation_client = ReservationClient.new
    @handler = handler
  end

  def test_reserve_calls_internal_rails_endpoint_and_returns_parameters_for_propose
    @handler = handler

    result = @handler.reserve(
      "cycleId" => "cycle-1",
      "bidIdpk" => "bid-1",
      "idpk" => "bid-1",
      "data" => {}
    )

    assert_equal [{ bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: nil }],
                 @reservation_client.reserve_calls
    assert_equal true, result.fetch("reserved")
    assert_equal "proposal-1", result.fetch("proposalIdpk")
    assert_equal 40, result.fetch("quantity")
    assert_equal "cycle-1", JSON.parse(@logs.last).fetch("cycleId")
    assert_equal "proposal-1", JSON.parse(@logs.last).fetch("idpk")
  end

  def test_reserve_returns_a_terminal_rejection_when_rails_cannot_reserve
    @reservation_client = ReservationClient.new(
      reserve_response: EnergySharkSaga::Response.new(
        status: 409,
        body: JSON.generate(
          "reserved" => false,
          "reason" => "QUANTITY_UNAVAILABLE",
          "code" => 409
        ),
        headers: {}
      )
    )
    @handler = handler

    result = @handler.reserve("cycleId" => "cycle-1", "bidIdpk" => "bid-1")

    assert_equal(
      { "reserved" => false, "reason" => "QUANTITY_UNAVAILABLE", "code" => 409 },
      result
    )
    assert_equal "reservation_rejected", JSON.parse(@logs.last).fetch("outcome")
  end

  def test_seller_asl_sends_business_rejection_to_failure_and_technical_failures_to_compensation
    asl_path = File.expand_path("../../../step-functions/seller.asl.json", __dir__)
    states = JSON.parse(File.read(asl_path)).fetch("States")

    reserve = states.fetch("Reservar")
    assert_equal 45, reserve.fetch("TimeoutSeconds")
    assert_equal "EvaluarReserva", reserve.fetch("Next")
    assert_equal "Compensar", reserve.fetch("Catch").first.fetch("Next")
    reservation_choice = states.fetch("EvaluarReserva")
    assert_equal(
      [["$.reservation.result.reserved", true, "Proponer"],
       ["$.reservation.result.reserved", false, "Falla"]],
      reservation_choice.fetch("Choices").map do |choice|
        [choice.fetch("Variable"), choice.fetch("BooleanEquals"), choice.fetch("Next")]
      end
    )

    compensation = states.fetch("Compensar")
    assert_equal 45, compensation.fetch("TimeoutSeconds")
    assert_includes compensation.fetch("Retry").first.fetch("ErrorEquals"), "States.TaskFailed"
    assert_equal "EvaluarCompensacion", compensation.fetch("Next")
    assert_equal(
      [["$.compensation.result.compensated", true, "Cancelado"],
       ["$.compensation.result.compensated", false, "Falla"]],
      states.fetch("EvaluarCompensacion").fetch("Choices").map do |choice|
        [choice.fetch("Variable"), choice.fetch("BooleanEquals"), choice.fetch("Next")]
      end
    )
  end

  def test_compensate_returns_remaining_from_rails_and_logs_identifiers
    @handler = handler

    result = @handler.compensate(
      "cycleId" => "cycle-1",
      "bidIdpk" => "bid-1",
      "idpk" => "bid-1"
    )

    assert_equal [{ bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: nil }],
                 @reservation_client.compensate_calls
    assert_equal({ "compensated" => true, "released" => true, "remaining" => 100 }, result)
    log = JSON.parse(@logs.last)
    assert_equal ["cycle-1", "bid-1", "compensated"], log.values_at("cycleId", "idpk", "outcome")
  end

  def test_reservation_handlers_are_disabled_by_default
    @handler = handler(reservation_enabled: false)

    assert_raises(EnergySharkSaga::SagaReservationDisabled) do
      @handler.reserve("cycleId" => "cycle-1", "bidIdpk" => "bid-1")
    end
    assert_empty @reservation_client.reserve_calls
  end

  def test_rails_reservation_client_sends_secret_header_and_existing_bid_idpk
    raw_response = Struct.new(:code, :body) do
      def each_header
        {}.each
      end
    end.new("200", '{"reserved":true}')
    http = Object.new
    http.define_singleton_method(:request) do |request|
      @request = request
      raw_response
    end
    http.define_singleton_method(:request_seen) { @request }
    http.define_singleton_method(:use_ssl=) { |_value| }
    http.define_singleton_method(:open_timeout=) { |_value| }
    http.define_singleton_method(:read_timeout=) { |_value| }
    client = EnergySharkSaga::RailsReservationClient.new(
      base_url: "http://rails.private",
      secret: "runtime-secret",
      http_factory: ->(_uri) { http }
    )

    response = client.reserve(bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: "swap-1")

    request = http.request_seen
    assert_equal 200, response.status
    assert_equal "/internal/saga/reservations/reserve", request.path
    assert_equal "runtime-secret", request["X-Saga-Internal-Secret"]
    assert_equal(
      { "bidIdpk" => "bid-1", "cycleId" => "cycle-1", "swapId" => "swap-1" },
      JSON.parse(request.body)
    )
  end

  def test_rails_reservation_client_retries_a_transient_response_once_with_the_same_bid_idpk
    raw_response = Struct.new(:code, :body) do
      def each_header
        {}.each
      end
    end
    http = Object.new
    responses = [raw_response.new("503", "{}"), raw_response.new("200", '{"reserved":true}')]
    requests = []
    http.define_singleton_method(:request) do |request|
      requests << request
      responses.shift
    end
    http.define_singleton_method(:use_ssl=) { |_value| }
    http.define_singleton_method(:open_timeout=) { |_value| }
    http.define_singleton_method(:read_timeout=) { |_value| }
    sleeps = []
    client = EnergySharkSaga::RailsReservationClient.new(
      base_url: "http://rails.private",
      secret: "runtime-secret",
      http_factory: ->(_uri) { http },
      sleeper: ->(seconds) { sleeps << seconds }
    )

    response = client.reserve(bid_idpk: "bid-1", cycle_id: "cycle-1", swap_id: "swap-1")

    assert_equal 200, response.status
    assert_equal [1], sleeps
    assert_equal 2, requests.length
    assert_equal ["bid-1", "bid-1"], requests.map { |request| JSON.parse(request.body).fetch("bidIdpk") }
    assert_equal ["cycle-1", "cycle-1"], requests.map { |request| JSON.parse(request.body).fetch("cycleId") }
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

    assert_equal "WalletPermanent", error.error_name
    assert_equal 1, @wallet.get_calls.length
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

  private

  def handler(token_verifier: @token_verifier, reservation_enabled: true)
    EnergySharkSaga::TaskHandler.new(
      token_store: @tokens,
      callbacks: @callbacks,
      wallet_factory: -> { @wallet },
      broker_factory: -> { @broker },
      token_verifier: token_verifier,
      reservation_client_factory: -> { @reservation_client },
      reservation_enabled: reservation_enabled,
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
