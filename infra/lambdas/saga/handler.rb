require "digest"
require "base64"
require "bigdecimal"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "socket"
require "time"
require "timeout"
require "uri"

require "bundler/setup" if File.directory?(File.join(__dir__, "vendor", "bundle"))
require "jwt"

class WalletRequestError < StandardError
  attr_reader :error_name

  def initialize(error_name, message)
    @error_name = error_name
    super(message)
  end
end

class WalletPermanent < WalletRequestError
  def initialize(message)
    super("WalletPermanent", message)
  end
end

class Wallet429 < WalletRequestError
  def initialize(message)
    super("Wallet429", message)
  end
end

class WalletTransient < WalletRequestError
  def initialize(message)
    super("WalletTransient", message)
  end
end

# Clases de nivel superior a propósito: el runtime de Ruby reporta errorType "Function<NombreDeClase>"
# y los ErrorEquals del ASL usan ese nombre (además del corto, que llega por SendTaskFailure).
class RailsReservationTransient < WalletRequestError
  def initialize(message)
    super("RailsReservationTransient", message)
  end
end

module EnergySharkSaga
  IDPK_NAMESPACE = "1b671a64-40d5-491e-99b0-da01ff1f3341".freeze
  CITY_CODE = /\A[A-Z0-9_-]{2,8}\z/
  TASK_TOKEN_TTL_SECONDS = 3600
  MAX_THROTTLE_RETRIES = 1
  MAX_RETRY_AFTER_SECONDS = 840
  MAX_RECONCILE_RETRY_AFTER_SECONDS = 4
  MAX_RECONCILE_RETRY_DELAY_SECONDS = 4
  RECONCILE_BACKOFF_SECONDS = [1].freeze
  RECONCILE_MAX_RETRIES = 1
  RECONCILE_REQUEST_TIMEOUT_SECONDS = 4
  RECONCILE_WALLET_FACTORY_TIMEOUT_SECONDS = 3
  RECONCILE_TOTAL_TIMEOUT_SECONDS = 15
  JWKS_CACHE_SECONDS = 3600
  JWKS_OPEN_TIMEOUT_SECONDS = 2
  JWKS_READ_TIMEOUT_SECONDS = 3

  Response = Struct.new(:status, :body, :headers, keyword_init: true)
  WalletRequestError = ::WalletRequestError
  WalletPermanent = ::WalletPermanent
  Wallet429 = ::Wallet429
  WalletTransient = ::WalletTransient
  RailsReservationTransient = ::RailsReservationTransient

  class WalletGateway
    NETWORK_ERRORS = [
      Net::OpenTimeout,
      Net::ReadTimeout,
      Net::WriteTimeout,
      EOFError,
      Errno::ECONNRESET,
      Errno::ETIMEDOUT,
      Errno::ECONNREFUSED,
      Errno::EHOSTUNREACH,
      Errno::EPIPE,
      OpenSSL::SSL::SSLError,
      SocketError,
      Timeout::Error
    ].freeze

    def initialize(base_url:, api_key:, sleeper: ->(seconds) { sleep(seconds) }, clock: -> { Time.now.utc })
      @base_url = base_url.to_s.chomp("/")
      @api_key = api_key
      @sleeper = sleeper
      @clock = clock
      raise ArgumentError, "WALLET_URL es obligatorio" if @base_url.empty?
      raise ArgumentError, "API key de la wallet vacía" if @api_key.to_s.empty?
    end

    def post(path:, payload:, idempotency_key:)
      raise ArgumentError, "Idempotency-Key vacía" if idempotency_key.to_s.empty?

      throttle_retries = 0
      loop do
        response = perform_post(path, payload, idempotency_key)
        return response unless response.status == 429 && throttle_retries < MAX_THROTTLE_RETRIES

        delay = retry_after_seconds(response.headers["retry-after"])
        raise Wallet429.new("Retry-After excede el presupuesto de la tarea") if
          delay > MAX_RETRY_AFTER_SECONDS

        @sleeper.call(delay)
        throttle_retries += 1
      end
    rescue *NETWORK_ERRORS => error
      raise WalletTransient.new(error.class.name)
    end

    def get(path:)
      retries = 0
      total_retry_delay = 0

      loop do
        response = perform_get(path)
        if response.status == 429
          delay = retry_after_seconds(response.headers["retry-after"])
          raise Wallet429.new("Retry-After excede el presupuesto de reconciliación") if
            delay > MAX_RECONCILE_RETRY_AFTER_SECONDS ||
            total_retry_delay + delay > MAX_RECONCILE_RETRY_DELAY_SECONDS

          if retries < RECONCILE_MAX_RETRIES
            @sleeper.call(delay)
            total_retry_delay += delay
            retries += 1
            next
          end
        end

        if [502, 503, 504].include?(response.status) && retries < RECONCILE_MAX_RETRIES
          delay = RECONCILE_BACKOFF_SECONDS.fetch(retries)
          return response if total_retry_delay + delay > MAX_RECONCILE_RETRY_DELAY_SECONDS

          @sleeper.call(delay)
          total_retry_delay += delay
          retries += 1
          next
        end

        return response
      rescue *NETWORK_ERRORS => error
        if retries < RECONCILE_MAX_RETRIES
          delay = RECONCILE_BACKOFF_SECONDS.fetch(retries)
          raise WalletTransient.new(error.class.name) if
            total_retry_delay + delay > MAX_RECONCILE_RETRY_DELAY_SECONDS

          @sleeper.call(delay)
          total_retry_delay += delay
          retries += 1
          next
        end

        raise WalletTransient.new(error.class.name)
      end
    end

    private

    def perform_post(path, payload, idempotency_key)
      uri = URI.join("#{@base_url}/", path.delete_prefix("/"))
      request = Net::HTTP::Post.new(uri)
      request["X-Api-Key"] = @api_key
      request["Content-Type"] = "application/json"
      request["Idempotency-Key"] = idempotency_key
      request.body = JSON.generate(payload)

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 5
      http.read_timeout = 10
      raw = http.request(request)

      Response.new(
        status: raw.code.to_i,
        body: raw.body.to_s,
        headers: raw.each_header.to_h
      )
    end

    def perform_get(path)
      uri = URI.join("#{@base_url}/", path.delete_prefix("/"))
      request = Net::HTTP::Get.new(uri)
      request["X-Api-Key"] = @api_key

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = RECONCILE_REQUEST_TIMEOUT_SECONDS
      http.read_timeout = RECONCILE_REQUEST_TIMEOUT_SECONDS
      raw = Timeout.timeout(RECONCILE_REQUEST_TIMEOUT_SECONDS) { http.request(request) }

      Response.new(
        status: raw.code.to_i,
        body: raw.body.to_s,
        headers: raw.each_header.to_h
      )
    end

    def retry_after_seconds(value)
      return 1 if value.to_s.empty?

      [Float(value), 0].max
    rescue ArgumentError, TypeError
      begin
        [Time.httpdate(value) - @clock.call, 0].max
      rescue ArgumentError, TypeError
        1
      end
    end
  end

  class DynamoTaskTokenStore
    def initialize(client:, table_name:, clock: -> { Time.now.utc })
      @client = client
      @table_name = table_name
      @clock = clock
    end

    def save!(keys:, task_token:, idempotency_key: nil, expires_at: nil)
      normalized_keys = keys.compact.map(&:to_s).reject(&:empty?).uniq
      raise ArgumentError, "Se requiere al menos una clave para el task token" if normalized_keys.empty?
      raise ArgumentError, "Task token vacío" if task_token.to_s.empty?

      ttl = token_expiry(expires_at)
      normalized_keys.each do |key|
        # Aws::DynamoDB::Client usa simple_attributes por omisión: recibe valores Ruby y hace el
        # marshalling él mismo. Un { "S" => ... } se mandaría como mapa (M) y la tabla espera S.
        item = {
          "token_key" => key,
          "task_token" => task_token.to_s,
          "expires_at" => ttl
        }
        item["idempotency_key"] = idempotency_key.to_s if idempotency_key
        @client.put_item(table_name: @table_name, item: item)
      end
    end

    private

    def token_expiry(expires_at)
      baseline = @clock.call.to_i + configured_ttl
      return baseline if expires_at.to_s.empty?

      [baseline, Time.iso8601(expires_at).to_i + configured_ttl].max
    end

    def configured_ttl
      ttl = Integer(ENV.fetch("TASK_TOKEN_TTL_SECONDS", TASK_TOKEN_TTL_SECONDS.to_s))
      raise ArgumentError, "TASK_TOKEN_TTL_SECONDS debe ser positivo" unless ttl.positive?

      ttl
    end
  end

  class StepFunctionsCallback
    def initialize(client:)
      @client = client
    end

    def succeed(task_token:, output:)
      @client.send_task_success(task_token: task_token, output: JSON.generate(output))
    end

    def fail(task_token:, error:, cause:)
      @client.send_task_failure(task_token: task_token, error: error, cause: JSON.generate(cause))
    end
  end

  class SecretReader
    def initialize(client:)
      @client = client
    end

    def fetch(secret_id)
      value = @client.get_secret_value(secret_id: secret_id).secret_string
      raise "Secret #{secret_id} has no SecretString" if value.to_s.empty?

      value
    end
  end

  class RailsReservationClient
    REQUEST_TIMEOUT_SECONDS = 6
    OPEN_TIMEOUT_SECONDS = 2
    READ_TIMEOUT_SECONDS = 4
    MAX_RETRIES = 1
    RETRY_DELAY_SECONDS = 1

    def initialize(base_url:, secret:, http_factory: nil, sleeper: ->(seconds) { sleep(seconds) })
      @base_url = base_url.to_s.chomp("/")
      @secret = secret.to_s
      @http_factory = http_factory || ->(uri) { Net::HTTP.new(uri.host, uri.port) }
      @sleeper = sleeper
      raise ArgumentError, "RAILS_INTERNAL_URL es obligatorio" if @base_url.empty?
      raise ArgumentError, "El secreto interno de saga está vacío" if @secret.empty?
    end

    def reserve(bid_idpk:, cycle_id:, swap_id: nil)
      post("/internal/saga/reservations/reserve", bid_idpk, cycle_id, swap_id)
    end

    def compensate(bid_idpk:, cycle_id:, swap_id: nil)
      post("/internal/saga/reservations/compensate", bid_idpk, cycle_id, swap_id)
    end

    private

    def post(path, bid_idpk, cycle_id, swap_id)
      uri = URI.join("#{@base_url}/", path.delete_prefix("/"))
      request_body = JSON.generate(
        "bidIdpk" => bid_idpk,
        "cycleId" => cycle_id,
        "swapId" => swap_id
      )
      attempts = 0

      loop do
        request = Net::HTTP::Post.new(uri)
        request["X-Saga-Internal-Secret"] = @secret
        request["Content-Type"] = "application/json"
        request.body = request_body

        http = @http_factory.call(uri)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = OPEN_TIMEOUT_SECONDS
        http.read_timeout = READ_TIMEOUT_SECONDS
        begin
          raw = Timeout.timeout(REQUEST_TIMEOUT_SECONDS) { http.request(request) }
        rescue *WalletGateway::NETWORK_ERRORS => error
          raise RailsReservationTransient.new(error.class.name) if attempts >= MAX_RETRIES

          attempts += 1
          @sleeper.call(RETRY_DELAY_SECONDS)
          next
        end

        response = Response.new(status: raw.code.to_i, body: raw.body.to_s, headers: raw.each_header.to_h)
        return response unless response.status == 429 || response.status >= 500
        raise RailsReservationTransient.new("HTTP #{response.status}") if
          attempts >= MAX_RETRIES

        attempts += 1
        @sleeper.call(RETRY_DELAY_SECONDS)
      end
    end
  end

  class SagaReservationDisabled < StandardError; end

  class WalletTokenVerifier
    NETWORK_ERRORS = WalletGateway::NETWORK_ERRORS.freeze

    def initialize(wallet_url:, jwks_fetcher: nil, clock: -> { Time.now.utc })
      @jwks_uri = URI.join("#{wallet_url.to_s.chomp("/")}/", "/.well-known/jwks.json")
      @jwks_fetcher = jwks_fetcher || method(:fetch_jwks)
      @clock = clock
      @cached_jwks = nil
      @jwks_expires_at = nil
      @jwks_mutex = Mutex.new
    end

    def verify(token:, swap_id:, seller_city:, offer_id:, quantity:, amount:)
      header = token_header(token)
      return invalid("malformed_token") unless header
      return invalid("invalid_algorithm") unless header["alg"] == "ES256"

      key_set = jwks
      kid = header["kid"]
      if kid && !key_set.keys.any? { |key| key.kid == kid }
        key_set = jwks(force_refresh: true)
        return invalid("unknown_kid") unless key_set.keys.any? { |key| key.kid == kid }
      end

      claims = begin
        decoded, = JWT.decode(token, nil, true, algorithms: ["ES256"], jwks: key_set)
        decoded
      rescue JWT::ExpiredSignature
        return invalid("expired_token")
      rescue JWT::VerificationError
        return invalid("invalid_signature")
      rescue JWT::IncorrectAlgorithm
        return invalid("invalid_algorithm")
      rescue JWT::JWKError => error
        raise WalletRequestError.new("JWKSUnavailable", "JWKS key could not be used: #{error.class.name}")
      rescue JWT::DecodeError
        return invalid("malformed_token")
      end

      validate_claims(
        claims,
        swap_id: swap_id,
        seller_city: seller_city,
        offer_id: offer_id,
        quantity: quantity,
        amount: amount
      )
    end

    private

    def jwks(force_refresh: false)
      @jwks_mutex.synchronize do
        return @cached_jwks if !force_refresh && @cached_jwks && @jwks_expires_at > @clock.call

        @cached_jwks = JWT::JWK::Set.new(@jwks_fetcher.call)
        @jwks_expires_at = @clock.call + JWKS_CACHE_SECONDS
        @cached_jwks
      end
    rescue WalletRequestError
      raise
    rescue *NETWORK_ERRORS => error
      raise WalletTransient.new("JWKS request failed: #{error.class.name}")
    rescue StandardError => error
      raise WalletRequestError.new("JWKSUnavailable", "JWKS response could not be used: #{error.class.name}")
    end

    def fetch_jwks
      http = Net::HTTP.new(@jwks_uri.host, @jwks_uri.port)
      http.use_ssl = @jwks_uri.scheme == "https"
      http.open_timeout = JWKS_OPEN_TIMEOUT_SECONDS
      http.read_timeout = JWKS_READ_TIMEOUT_SECONDS
      response = http.get(@jwks_uri.request_uri)
      unless response.is_a?(Net::HTTPSuccess)
        error_class = response.code.to_i == 429 || response.code.to_i >= 500 ? WalletTransient : WalletPermanent
        raise error_class.new("JWKS request failed with HTTP #{response.code}")
      end

      parsed = JSON.parse(response.body)
      raise JWT::DecodeError, "JWKS response must contain a keys array" unless parsed.is_a?(Hash) && parsed["keys"].is_a?(Array)

      parsed
    end

    def token_header(token)
      parts = token.to_s.split(".", -1)
      return unless parts.length == 3 && !parts[0].empty? && !parts[1].empty?

      header = JSON.parse(Base64.urlsafe_decode64(parts[0]))
      header if header.is_a?(Hash)
    rescue ArgumentError, JSON::ParserError
      nil
    end

    def validate_claims(claims, swap_id:, seller_city:, offer_id:, quantity:, amount:)
      return invalid("malformed_token") unless claims.is_a?(Hash)
      return invalid("subject_mismatch") unless claims["sub"] == swap_id
      return invalid("proposer_mismatch") unless claims["proposer"] == seller_city
      return invalid("give_mismatch") unless amount_matches?(claims["give"], "KWH", quantity)
      return invalid("take_mismatch") unless amount_matches?(claims["take"], "CR", amount)
      return invalid("memo_mismatch") unless claims["memo"] == offer_id
      return invalid("expired_or_missing_exp") unless claims["exp"].is_a?(Numeric) && claims["exp"] > @clock.call.to_i

      { "valid" => true }
    end

    def invalid(reason)
      { "valid" => false, "reason" => reason }
    end

    def amount_matches?(claim, asset, expected)
      return false unless claim.is_a?(Hash) && claim["asset"] == asset

      actual = BigDecimal(claim.fetch("amount").to_s)
      target = BigDecimal(expected.to_s)
      actual.finite? && target.finite? && actual == target
    rescue KeyError, ArgumentError, TypeError
      false
    end
  end

  class ConfirmedBrokerPublisher
    CONFIRM_TIMEOUT_SECONDS = 5

    def initialize(url:, exchange:)
      @url = url
      @exchange = exchange
    end

    def publish(message:, routing_key:, city_id:)
      require "bunny"
      raise ArgumentError, "exchange RabbitMQ vacío" if @exchange.to_s.empty?

      connection = Bunny.new(@url, verify_peer: true, tls_silence_warnings: true, heartbeat: 10).start
      channel = connection.create_channel
      channel.confirm_select
      channel.basic_publish(
        JSON.generate(message),
        @exchange,
        routing_key,
        user_id: "city.#{city_id}",
        content_type: "application/json",
        persistent: true
      )
      confirmed = Timeout.timeout(CONFIRM_TIMEOUT_SECONDS) { channel.wait_for_confirms }
      raise "RabbitMQ did not confirm the saga message" unless confirmed
    ensure
      channel&.close
      connection&.close
    end
  end

  class TaskHandler
    def initialize(token_store:, callbacks:, wallet_factory:, broker_factory: nil, token_verifier: nil,
                   reservation_client_factory: nil, reservation_enabled: false,
                   clock: -> { Time.now.utc }, logger: ->(message) { puts message })
      @token_store = token_store
      @callbacks = callbacks
      @wallet_factory = wallet_factory
      @broker_factory = broker_factory
      @token_verifier = token_verifier
      @reservation_client_factory = reservation_client_factory
      @reservation_enabled = reservation_enabled
      @clock = clock
      @logger = logger
    end

    def reserve(event)
      state = event
      data = saga_data(state)
      unless @reservation_enabled
        emit_log("reservar", state, correlation_idpk(data, state), "disabled")
        raise SagaReservationDisabled, "SAGA_RESERVATION_ENABLED está apagado"
      end

      response = @reservation_client_factory.call.reserve(
        bid_idpk: required(data, "bidIdpk"),
        cycle_id: required(data, "cycleId", state["cycleId"]),
        swap_id: data["swapId"] || state["swapId"]
      )
      body = parse_body(response.body)
      if response.status.to_i.between?(400, 499) && body["reserved"] == false
        emit_log("reservar", state, correlation_idpk(data, state), "reservation_rejected",
                 reason: body["reason"], status: response.status)
        return body
      end
      unless response.status.to_i.between?(200, 299) && body["reserved"] == true
        raise WalletRequestError.new("RailsReservationFailed", "Reserva interna respondió HTTP #{response.status}")
      end

      emit_log("reservar", state, body["proposalIdpk"] || correlation_idpk(data, state), "reserved")
      body
    rescue SagaReservationDisabled
      raise
    rescue StandardError => error
      emit_log("reservar", state, correlation_idpk(data || {}, state), "request_failed",
               error: error.respond_to?(:error_name) ? error.error_name : error.class.name)
      raise
    end

    def compensate(event)
      state = event
      data = saga_data(state)
      unless @reservation_enabled
        emit_log("compensar", state, correlation_idpk(data, state), "disabled")
        raise SagaReservationDisabled, "SAGA_RESERVATION_ENABLED está apagado"
      end

      response = @reservation_client_factory.call.compensate(
        bid_idpk: required(data, "bidIdpk"),
        cycle_id: required(data, "cycleId", state["cycleId"]),
        swap_id: data["swapId"] || state["swapId"]
      )
      body = parse_body(response.body)
      unless response.status.to_i.between?(200, 299) &&
             [true, false].include?(body["compensated"]) &&
             body["remaining"].is_a?(Numeric)
        raise WalletRequestError.new("RailsReservationFailed", "Compensación interna respondió HTTP #{response.status}")
      end

      emit_log("compensar", state, correlation_idpk(data, state), "compensated",
               released: body["released"], remaining: body["remaining"])
      body
    rescue SagaReservationDisabled
      raise
    rescue StandardError => error
      emit_log("compensar", state, correlation_idpk(data || {}, state), "request_failed",
               error: error.respond_to?(:error_name) ? error.error_name : error.class.name)
      raise
    end

    def propose(event)
      state, token = callback_input(event)
      data = workflow_data(state)
      proposal_idpk = required(data, "proposalIdpk")
      task_token_store(token, [proposal_idpk], proposal_idpk, data["expiresAt"])

      execute_wallet(
        token,
        @wallet_factory.call,
        path: "/swaps",
        payload: {
          give: { asset: "KWH", amount: integer(data, "quantity") },
          take: { asset: "CR", amount: number(data, "amount") },
          memo: required(data, "offerId"),
          expiresAt: required(data, "expiresAt")
        },
        idempotency_key: proposal_idpk,
        task: "proponer",
        state: state
      )
    end

    def accept(event)
      state, token = callback_input(event)
      data = workflow_data(state)
      swap_id = required(data, "swapId")
      accept_idpk = data["acceptIdpk"] || stable_id("accept:#{required(data, 'bidIdpk')}:#{swap_id}")
      task_token_store(token, [accept_idpk, swap_id], accept_idpk, data["expiresAt"])

      execute_wallet(
        token,
        @wallet_factory.call,
        path: "/swaps/#{URI::DEFAULT_PARSER.escape(swap_id)}/accept",
        payload: {},
        idempotency_key: accept_idpk,
        task: "aceptar",
        state: state
      )
    end

    def verify(event)
      state = event
      data = saga_data(state)
      swap_id = required(data, "swapId")
      seller_city = data["sellerCity"] || state["sellerCity"] || state["cityId"]
      return log_invalid_verification(state, data, "invalid_input") if seller_city.to_s.empty?

      result = @token_verifier.verify(
        token: data["swapToken"].to_s,
        swap_id: swap_id,
        seller_city: seller_city,
        offer_id: required(data, "offerId"),
        quantity: integer(data, "quantity"),
        amount: number(data, "amount")
      )

      return log_invalid_verification(state, data, result["reason"] || "invalid_token") unless result["valid"]

      accept_idpk = data["acceptIdpk"] || stable_id("accept:#{required(data, 'bidIdpk')}:#{swap_id}")
      emit_log("verificar", state, accept_idpk, "verified")
      { "valid" => true, "acceptIdpk" => accept_idpk }
    rescue WalletRequestError => error
      emit_log("verificar", state, correlation_idpk(data, state), "verification_failed", error: error.class.name)
      raise
    rescue KeyError, ArgumentError, TypeError => error
      log_invalid_verification(state, data || {}, "invalid_input")
    end

    def revisar_plazo(event)
      state = event
      data = saga_data(state)
      latency_seconds = Integer(ENV.fetch("WALLET_LATENCY_SECONDS", "5"))
      raise ArgumentError, "WALLET_LATENCY_SECONDS debe ser positivo" if latency_seconds.negative?

      deadlines = [data["expiresAt"], data["closesAt"]].compact.filter_map do |value|
        Time.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end
      eligible = !deadlines.empty? && deadlines.all? { |deadline| @clock.call + latency_seconds < deadline }
      idpk = correlation_idpk(data, state)
      emit_log("revisar-plazo", state, idpk, eligible ? "eligible" : "ineligible",
               walletLatencySeconds: latency_seconds)
      { "eligible" => eligible }
    rescue KeyError, ArgumentError, TypeError => error
      state ||= event
      data ||= saga_data(state)
      emit_log("revisar-plazo", state, correlation_idpk(data, state), "request_failed",
               error: error.class.name)
      raise
    end

    def reconcile(event)
      state = event
      data = saga_data(state)
      closure_event = state["closureEvent"].is_a?(Hash) ? state["closureEvent"] : {}
      proposal_event = state["proposalEvent"].is_a?(Hash) ? state["proposalEvent"] : {}
      swap_id = state["swapId"] ||
                closure_event.dig("data", "swapId") ||
                proposal_event.dig("data", "swapId") ||
                proposal_event["swapId"] ||
                state.dig("data", "swapId")
      swap_id = required({ "swapId" => swap_id }, "swapId")
      response = Timeout.timeout(RECONCILE_TOTAL_TIMEOUT_SECONDS) do
        wallet = Timeout.timeout(RECONCILE_WALLET_FACTORY_TIMEOUT_SECONDS) { @wallet_factory.call }
        wallet.get(path: "/swaps/#{URI::DEFAULT_PARSER.escape(swap_id)}")
      end
      http_status = response.status.to_i
      raise WalletPermanent.new("Wallet GET returned HTTP 401") if http_status == 401

      body = http_status.between?(200, 299) ? parse_body(response.body) : {}
      wallet_status = if http_status == 404
                        "not_found"
                      else
                        body["status"] || "unknown"
                      end
      if wallet_status == "unknown"
        @logger.call(JSON.generate(
          level: "warn",
          event: "saga.reconcile.unknown_status",
          rawStatus: body["status"],
          swapId: swap_id,
          cycleId: data["cycleId"] || state["cycleId"],
          idpk: correlation_idpk(data, state)
        ))
      end
      idpk = data["acceptIdpk"] || data["proposalIdpk"] || data["idpk"] || state["idpk"]
      emit_log("reconciliar", state, idpk, "reconciled", status: http_status)
      { "status" => wallet_status, "swapId" => swap_id, "httpStatus" => http_status }
    rescue Timeout::Error => error
      state ||= event
      data ||= saga_data(state)
      emit_log("reconciliar", state, correlation_idpk(data, state), "request_failed", error: error.class.name)
      raise WalletTransient.new(error.class.name)
    rescue WalletRequestError, KeyError, ArgumentError, TypeError => error
      state ||= event
      data ||= saga_data(state)
      emit_log("reconciliar", state, correlation_idpk(data, state), "request_failed", error: error.class.name)
      raise
    end

    def cancel(event)
      state, token = callback_input(event)
      data = workflow_data(state)
      swap_id = required(data, "swapId")
      cancel_idpk = data["cancelIdpk"] || stable_id("cancel:#{required(data, 'proposalIdpk')}:#{swap_id}")
      task_token_store(token, [cancel_idpk, swap_id], cancel_idpk, data["expiresAt"])

      execute_wallet(
        token,
        @wallet_factory.call,
        path: "/swaps/#{URI::DEFAULT_PARSER.escape(swap_id)}/cancel",
        payload: {},
        idempotency_key: cancel_idpk,
        task: "cancelar",
        state: state
      )
    end

    def notify_buyer(event)
      state, task_token = callback_input(event)
      data = workflow_data(state)
      proposal = state.fetch("proposalEvent")
      raise ArgumentError, "proposalEvent debe ser un objeto" unless proposal.is_a?(Hash)

      proposal = proposal.fetch("data", proposal)
      city_id = required(data, "sellerCity", ENV.fetch("CITY_ID", "TK3"))
      buyer_city = required(data, "buyerCity")
      raise ArgumentError, "sellerCity inválida" unless city_id.match?(CITY_CODE)
      raise ArgumentError, "buyerCity inválida" unless buyer_city.match?(CITY_CODE)
      swap_id = required(proposal, "swapId")
      task_token_store(task_token, [swap_id, data["proposalIdpk"]], nil, proposal["expiresAt"])

      message_idpk = data["bidAcceptedIdpk"] || stable_id("bid-accepted:#{required(data, 'bidIdpk')}")
      message = {
        "msgId" => SecureRandom.uuid,
        "idpk" => message_idpk,
        "type" => "bid-accepted",
        "timestamp" => @clock.call.utc.iso8601,
        "cityId" => city_id,
        "cycleId" => required(data, "cycleId"),
        "data" => {
          "target" => required(data, "bidMsgId"),
          "offerId" => required(data, "offerId"),
          "quantity" => integer(data, "quantity"),
          "pricePerEnergy" => number(data, "pricePerEnergy"),
          "amount" => number(data, "amount"),
          "swapId" => swap_id,
          "swapToken" => required(proposal, "token"),
          "expiresAt" => required(proposal, "expiresAt")
        }
      }

      begin
        @broker_factory.call.publish(
          message: message,
          routing_key: "city.#{buyer_city}",
          city_id: city_id
        )
      rescue StandardError => error
        emit_log("avisar", state, message_idpk, "publish_failed", error: error.class.name)
        raise
      end
      emit_log("avisar", state, message_idpk, "published")
      { "waitingFor" => swap_id, "idpk" => message_idpk }
    end

    private

    def execute_wallet(task_token, wallet, path:, payload:, idempotency_key:, task:, state:)
      response = wallet.post(path: path, payload: payload, idempotency_key: idempotency_key)
      case response.status
      when 202
        emit_log(task, state, idempotency_key, "waiting_for_event", status: response.status)
        { "waitingForWalletEvent" => true }
      when 200
        body = parse_body(response.body)
        @callbacks.succeed(task_token: task_token, output: body)
        emit_log(task, state, idempotency_key, "completed_synchronously", status: response.status)
        { "completedFromWalletResponse" => true }
      else
        fail_wallet_task(task_token, response, task, state, idempotency_key)
      end
    rescue WalletRequestError => error
      @callbacks.fail(
        task_token: task_token,
        error: error.error_name,
        cause: { "message" => error.message }
      )
      emit_log(task, state, idempotency_key, "request_failed", error: error.error_name)
      { "walletFailure" => error.error_name }
    end

    def fail_wallet_task(task_token, response, task, state, idempotency_key)
      body = parse_body(response.body)
      wallet_code = body["code"] || body["error"]
      error = case response.status
              when 429 then "Wallet429"
              when 502, 503, 504 then "WalletTransient"
              when 422
                if wallet_code == "IDEMPOTENCY_MISMATCH"
                  "IDEMPOTENCY_MISMATCH"
                elsif wallet_code == "SWAP_NOT_PROPOSED"
                  "SWAP_NOT_PROPOSED"
                else
                  "WalletRejected"
                end
              when 401, 404 then "WalletPermanent"
              else "WalletRejected"
              end
      @callbacks.fail(
        task_token: task_token,
        error: error,
        cause: { "status" => response.status, "code" => wallet_code }
      )
      emit_log(task, state, idempotency_key, "request_failed", status: response.status, error: error)
      { "walletFailure" => error }
    end

    def parse_body(body)
      parsed = body.to_s.empty? ? {} : JSON.parse(body)
      raise ArgumentError, "La wallet respondió con un JSON que no es un objeto" unless parsed.is_a?(Hash)

      parsed
    rescue JSON::ParserError
      raise ArgumentError, "La wallet respondió con JSON inválido"
    end

    def task_token_store(task_token, keys, idempotency_key, expires_at)
      @token_store.save!(
        keys: keys,
        task_token: task_token,
        idempotency_key: idempotency_key,
        expires_at: expires_at
      )
    end

    def callback_input(event)
      state = event.fetch("input")
      token = event.fetch("taskToken")
      raise ArgumentError, "input debe ser un objeto" unless state.is_a?(Hash)
      raise ArgumentError, "taskToken vacío" if token.to_s.empty?

      [state, token]
    end

    def workflow_data(state)
      state.each_with_object({}) do |(key, value), merged|
        if %w[reservation verification timeWindow].include?(key) && value.is_a?(Hash)
          value = value["result"] if value["result"].is_a?(Hash)
          merged.merge!(value)
        elsif %w[proposalEvent acceptEvent closureEvent cancellationEvent].include?(key) && value.is_a?(Hash)
          event_data = value["data"].is_a?(Hash) ? value["data"] : value
          merged.merge!(event_data)
        end
        merged[key] = value unless %w[reservation verification timeWindow proposalEvent acceptEvent closureEvent
                                     cancellationEvent].include?(key)
      end
    end

    def saga_data(state)
      nested_data = state["data"]
      workflow_data(state).merge(nested_data.is_a?(Hash) ? nested_data : {})
    end

    def correlation_idpk(data, state)
      data["acceptIdpk"] || data["proposalIdpk"] || data["bidIdpk"] || data["idpk"] || state["idpk"]
    end

    def log_invalid_verification(state, data, reason)
      emit_log("verificar", state, correlation_idpk(data, state), "verification_failed", reason: reason)
      { "valid" => false, "reason" => reason }
    end

    def required(data, key, fallback = nil)
      value = data[key] || fallback
      raise ArgumentError, "#{key} es obligatorio" if value.to_s.empty?

      value.to_s
    end

    def number(data, key)
      value = data.fetch(key)
      number = Float(value)
      raise ArgumentError, "#{key} debe ser un número finito" unless number.finite?

      number
    rescue KeyError, ArgumentError, TypeError
      raise ArgumentError, "#{key} debe ser un número finito"
    end

    def integer(data, key)
      value = number(data, key)
      raise ArgumentError, "#{key} debe ser un entero positivo" unless value.positive? && value == value.to_i

      value.to_i
    end

    def stable_id(name)
      namespace = [IDPK_NAMESPACE.delete("-")].pack("H*")
      bytes = Digest::SHA1.digest(namespace + name)[0, 16].bytes
      bytes[6] = (bytes[6] & 0x0f) | 0x50
      bytes[8] = (bytes[8] & 0x3f) | 0x80
      hex = bytes.pack("C*").unpack1("H*")
      [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join("-")
    end

    def emit_log(task, state, idpk, outcome, values = {})
      data = saga_data(state)
      record = {
        event: "saga.task",
        task: task,
        outcome: outcome,
        cycleId: data["cycleId"],
        swapId: data["swapId"],
        idpk: idpk
      }.merge(values).compact
      @logger.call(JSON.generate(record))
    end
  end

  def self.default_handler
    return @default_handler if @default_handler

    DEFAULT_HANDLER_MUTEX.synchronize do
      @default_handler ||= build_default_handler
    end
  end

  def self.build_default_handler
    require "aws-sdk-dynamodb"
    require "aws-sdk-secretsmanager"
    require "aws-sdk-states"

    region = ENV.fetch("AWS_REGION")
    secret_client = Aws::SecretsManager::Client.new(region: region)
    secret_reader = SecretReader.new(client: secret_client)
    reservation_secret_client = Aws::SecretsManager::Client.new(
      region: region,
      http_open_timeout: 2,
      http_read_timeout: 3,
      retry_limit: 0
    )
    reservation_secret_reader = SecretReader.new(client: reservation_secret_client)
    token_client = Aws::DynamoDB::Client.new(region: region)
    callback_client = Aws::States::Client.new(region: region)

    TaskHandler.new(
      token_store: DynamoTaskTokenStore.new(
        client: token_client,
        table_name: ENV.fetch("TASK_TOKENS_TABLE")
      ),
      callbacks: StepFunctionsCallback.new(client: callback_client),
      token_verifier: WalletTokenVerifier.new(wallet_url: ENV.fetch("WALLET_URL")),
      reservation_enabled: ENV.fetch("SAGA_RESERVATION_ENABLED", "false") == "true",
      reservation_client_factory: lambda {
        RailsReservationClient.new(
          base_url: ENV.fetch("RAILS_INTERNAL_URL"),
          secret: reservation_secret_reader.fetch(ENV.fetch("SAGA_RESERVATION_SECRET_ID"))
        )
      },
      wallet_factory: lambda {
        api_key = secret_reader.fetch(ENV.fetch("WALLET_API_KEY_SECRET_ID"))
        begin
          parsed = JSON.parse(api_key)
          api_key = parsed.fetch("api_key") if parsed.is_a?(Hash)
        rescue JSON::ParserError
          # SecretString may also contain the raw API key.
        end
        WalletGateway.new(base_url: ENV.fetch("WALLET_URL"), api_key: api_key)
      },
      broker_factory: lambda {
        raw = secret_reader.fetch(ENV.fetch("BROKER_SECRET_ID"))
        config = JSON.parse(raw)
        raise ArgumentError, "El secreto del broker debe contener un objeto JSON" unless config.is_a?(Hash)

        ConfirmedBrokerPublisher.new(
          url: config.fetch("url"),
          exchange: ENV.fetch("RABBITMQ_EXCHANGE", config.fetch("exchange", ""))
        )
      }
    )
  end

  DEFAULT_HANDLER_MUTEX = Mutex.new
end

def proponer(event:, context:)
  EnergySharkSaga.default_handler.propose(event)
end

def avisar(event:, context:)
  EnergySharkSaga.default_handler.notify_buyer(event)
end

def cancelar(event:, context:)
  EnergySharkSaga.default_handler.cancel(event)
end

def aceptar(event:, context:)
  EnergySharkSaga.default_handler.accept(event)
end

def verificar(event:, context:)
  EnergySharkSaga.default_handler.verify(event)
end

def reconciliar(event:, context:)
  EnergySharkSaga.default_handler.reconcile(event)
end

def reservar(event:, context:)
  EnergySharkSaga.default_handler.reserve(event)
end

def compensar(event:, context:)
  EnergySharkSaga.default_handler.compensate(event)
end

def revisar_plazo(event:, context:)
  EnergySharkSaga.default_handler.revisar_plazo(event)
end

