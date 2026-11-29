require "digest"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "socket"
require "time"
require "timeout"
require "uri"

require "bundler/setup" if File.directory?(File.join(__dir__, "vendor", "bundle"))

module EnergySharkSaga
  IDPK_NAMESPACE = "1b671a64-40d5-491e-99b0-da01ff1f3341".freeze
  CITY_CODE = /\A[A-Z0-9_-]{2,8}\z/
  TASK_TOKEN_TTL_SECONDS = 3600
  MAX_THROTTLE_RETRIES = 1
  MAX_RETRY_AFTER_SECONDS = 840

  Response = Struct.new(:status, :body, :headers, keyword_init: true)

  class WalletRequestError < StandardError
    attr_reader :error_name

    def initialize(error_name, message)
      @error_name = error_name
      super(message)
    end
  end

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
      SocketError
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
        raise WalletRequestError.new("Wallet429", "Retry-After excede el presupuesto de la tarea") if
          delay > MAX_RETRY_AFTER_SECONDS

        @sleeper.call(delay)
        throttle_retries += 1
      end
    rescue *NETWORK_ERRORS => error
      raise WalletRequestError.new("WalletTransient", error.class.name)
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
        item = {
          "token_key" => { "S" => key },
          "task_token" => { "S" => task_token },
          "expires_at" => { "N" => ttl.to_s }
        }
        item["idempotency_key"] = { "S" => idempotency_key } if idempotency_key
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
    def initialize(token_store:, callbacks:, wallet_factory:, broker_factory: nil, clock: -> { Time.now.utc },
                   logger: ->(message) { puts message })
      @token_store = token_store
      @callbacks = callbacks
      @wallet_factory = wallet_factory
      @broker_factory = broker_factory
      @clock = clock
      @logger = logger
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
      data = workflow_data(state)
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
    require "aws-sdk-dynamodb"
    require "aws-sdk-secretsmanager"
    require "aws-sdk-states"

    region = ENV.fetch("AWS_REGION")
    secret_client = Aws::SecretsManager::Client.new(region: region)
    secret_reader = SecretReader.new(client: secret_client)
    token_client = Aws::DynamoDB::Client.new(region: region)
    callback_client = Aws::States::Client.new(region: region)

    TaskHandler.new(
      token_store: DynamoTaskTokenStore.new(
        client: token_client,
        table_name: ENV.fetch("TASK_TOKENS_TABLE")
      ),
      callbacks: StepFunctionsCallback.new(client: callback_client),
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

