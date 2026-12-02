require 'json'
require 'aws-sdk-dynamodb'
require 'aws-sdk-states'

# Reanuda una tarea callback despues de que Rails persiste el evento.
class SagaCallback
  EVENT_TYPES = %w[swap-proposed swap-rejected swap-settled swap-cancelled swap-expired].freeze
  TRANSIENT_ERROR_CODES = %w[
    ThrottlingException
    TooManyRequestsException
    ProvisionedThroughputExceededException
    RequestLimitExceeded
    ServiceUnavailable
    InternalFailure
  ].freeze
  RETRY_DELAYS = [1, 2].freeze
  MAX_ATTEMPTS = RETRY_DELAYS.length + 1
  MAX_NON_TRANSIENT_DELIVERIES = 3
  MAX_TRANSIENT_DELIVERIES = 10
  MAX_TRACKED = 1000

  def initialize(dynamodb:, step_functions:, table_name:, log: ->(line) { puts line },
                 sleeper: ->(seconds) { sleep seconds }, clock: -> { Time.now })
    @dynamodb = dynamodb
    @step_functions = step_functions
    @table_name = table_name
    @log = log
    @sleeper = sleeper
    @clock = clock
    @failures = {}
  end

  # :done confirma el mensaje; :retry lo devuelve a RabbitMQ sin perderlo.
  def call(event)
    return :done unless EVENT_TYPES.include?(event['type'])

    key = token_key(event)
    unless key
      log_event('token_key_missing', event)
      clear_failures(event)
      return :done
    end

    attempts = 0
    begin
      attempts += 1
      item = nil
      task_token = nil
      item = @dynamodb.get_item(
        table_name: @table_name,
        key: { 'token_key' => key },
        consistent_read: true
      ).item

      unless item
        log_event('token_missing', event, tokenKey: key)
        clear_failures(event)
        return :done
      end

      task_token = item['task_token']
      if task_token.to_s.empty?
        log_event('task_token_missing', event, tokenKey: key)
        clear_failures(event)
        return :done
      end

      expires_at = item['expires_at'].to_i
      if expires_at.positive? && expires_at <= @clock.call.to_i
        delete_token(key, task_token)
        log_event('task_token_expired', event, tokenKey: key)
        clear_failures(event)
        return :done
      end

      @step_functions.send_task_success(task_token: task_token, output: JSON.generate(event))
      delete_token(key, task_token)
      log_event('callback_sent', event)
      clear_failures(event)
      :done
    rescue StandardError => error
      if stale_task?(error)
        begin
          delete_token(key, task_token) if task_token
        rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => cleanup_error
          return failed_delivery(event, cleanup_error)
        end
        log_event('task_already_closed', event, error: error_code(error))
        clear_failures(event)
        return :done
      end

      retryable = transient_error?(error)
      return failed_delivery(event, error) unless retryable

      if attempts < MAX_ATTEMPTS
        @sleeper.call(RETRY_DELAYS.fetch(attempts - 1))
        retry
      end

      failed_delivery(event, error)
    end
  end

  private

  def token_key(event)
    data = event['data']
    return unless data.is_a?(Hash)

    key = case event['type']
          when 'swap-proposed', 'swap-rejected' then data['idpk']
          when 'swap-settled', 'swap-cancelled', 'swap-expired' then data['swapId']
          end
    key.to_s unless key.to_s.empty?
  end

  # el cliente usa simple_attributes (por omision): valores Ruby, no { 'S' => ... }.
  # get_item devuelve igual valores Ruby (expires_at llega como BigDecimal).
  def delete_token(key, task_token)
    @dynamodb.delete_item(
      table_name: @table_name,
      key: { 'token_key' => key },
      condition_expression: 'task_token = :task_token',
      expression_attribute_values: { ':task_token' => task_token }
    )
  rescue StandardError => error
    return if error_code(error) == 'ConditionalCheckFailedException'

    raise
  end

  def stale_task?(error)
    %w[InvalidToken TaskDoesNotExist TaskTimedOut].include?(error_code(error))
  end

  def transient_error?(error)
    return true if error.is_a?(Seahorse::Client::NetworkingError)
    return true if TRANSIENT_ERROR_CODES.include?(error_code(error))

    error.respond_to?(:context) && error.context&.http_response&.status_code.to_s.to_i >= 500
  end

  def failed_delivery(event, error)
    msg_id = event['msgId'] || event['idpk'] || JSON.generate(event)
    retryable = transient_error?(error)
    failure = @failures[msg_id]
    count = failure && failure[:type] == (retryable ? :transient : :non_transient) ? failure[:count] + 1 : 1
    @failures[msg_id] = { type: retryable ? :transient : :non_transient, count: count }
    @failures.shift while @failures.size > MAX_TRACKED

    max_deliveries = retryable ? MAX_TRANSIENT_DELIVERIES : MAX_NON_TRANSIENT_DELIVERIES
    if count >= max_deliveries
      @failures.delete(msg_id)
      log_event(
        'callback_abandoned',
        event,
        level: 'error',
        delivery: count,
        maxDeliveries: max_deliveries,
        error: error_code(error)
      )
      return :done
    end

    log_event(
      retryable ? 'callback_retry' : 'callback_failed',
      event,
      delivery: count,
      maxDeliveries: max_deliveries,
      error: error_code(error)
    )
    :retry
  end

  def clear_failures(event)
    msg_id = event['msgId'] || event['idpk'] || JSON.generate(event)
    @failures.delete(msg_id)
  end

  def error_code(error)
    error.respond_to?(:code) ? error.code.to_s : error.class.name
  end

  def log_event(outcome, event, values = {})
    data = event['data'].is_a?(Hash) ? event['data'] : {}
    @log.call(JSON.generate(
      {
        event: 'saga.callback',
        outcome: outcome,
        cycleId: event['cycleId'],
        swapId: data['swapId'],
        idpk: data['idpk'] || event['idpk'],
        messageType: event['type']
      }.merge(values)
    ))
  end
end
