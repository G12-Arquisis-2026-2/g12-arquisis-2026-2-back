require 'minitest/autorun'
require 'json'
require 'bigdecimal'
require 'aws-sdk-dynamodb'
require 'aws-sdk-states'
require_relative '../lib/saga_callback'
require_relative '../lib/message_processor'
require_relative '../lib/master_client'
require_relative 'support/samples'

class SagaCallbackTest < Minitest::Test
  # imita Aws::DynamoDB::Client con simple_attributes (por omision): recibe y devuelve valores Ruby.
  # si le llega un { 'S' => ... } falla como la tabla real (token_key es S, no M)
  class FakeDynamoDB
    Response = Struct.new(:item)
    ValidationException = Class.new(StandardError)

    attr_reader :items, :lookups, :deletions

    def initialize
      @items = {}
      @lookups = []
      @deletions = []
    end

    def put_item(table_name:, item:)
      token_key = string_key!(item)
      item.each { |name, value| simple_value!(name, value) }
      @items[token_key] = item.transform_values { |value| value.is_a?(Integer) ? BigDecimal(value) : value }
    end

    def get_item(table_name:, key:, consistent_read:)
      token_key = string_key!(key)
      @lookups << token_key
      Response.new(@items[token_key])
    end

    def delete_item(table_name:, key:, condition_expression:, expression_attribute_values:)
      token_key = string_key!(key)
      expected_token = expression_attribute_values.fetch(':task_token')
      simple_value!(':task_token', expected_token)
      @deletions << token_key
      item = @items[token_key]
      @items.delete(token_key) if item && item['task_token'] == expected_token
    end

    private

    def string_key!(attributes)
      value = attributes.fetch('token_key')
      unless value.is_a?(String)
        raise ValidationException, "Type mismatch for key token_key expected: S actual: #{value.class}"
      end

      value
    end

    def simple_value!(name, value)
      return if value.is_a?(String) || value.is_a?(Integer) || value.is_a?(BigDecimal)

      raise ValidationException, "#{name} debe ser un valor Ruby simple, no #{value.class}"
    end
  end

  class FakeStepFunctions
    attr_reader :successes

    def initialize(errors: [])
      @errors = errors.dup
      @successes = []
    end

    def add_error(error)
      @errors << error
    end

    def send_task_success(task_token:, output:)
      error = @errors.shift
      raise error if error

      @successes << { task_token: task_token, output: output }
    end
  end

  class FakeMaster
    attr_reader :delivered

    def initialize(statuses)
      @statuses = statuses
      @delivered = []
    end

    def deliver(message)
      @delivered << message
      MasterClient::Result.new(@statuses.shift || 200, '{}')
    end
  end

  class FakePublisher
    attr_reader :acks

    def initialize
      @acks = []
    end

    def ack(message, to_city: nil)
      @acks << message
    end
  end

  def setup
    @dynamodb = FakeDynamoDB.new
    @step_functions = FakeStepFunctions.new
    @logs = []
    @sleeps = []
    @callback = SagaCallback.new(
      dynamodb: @dynamodb,
      step_functions: @step_functions,
      table_name: 'energyshark-task-tokens',
      log: ->(line) { @logs << JSON.parse(line) },
      sleeper: ->(seconds) { @sleeps << seconds }
    )
  end

  def save_token(key, task_token, expires_at: 2_000_000_000)
    @dynamodb.put_item(
      table_name: 'energyshark-task-tokens',
      item: {
        'token_key' => key,
        'task_token' => task_token,
        'expires_at' => expires_at
      }
    )
  end

  def swap_event(type, data)
    { 'type' => type, 'cycleId' => 'cycle-1', 'data' => data }
  end

  def test_finds_token_by_data_idpk_and_sends_original_event_as_output
    event = swap_event('swap-proposed', { 'idpk' => 'proposal-key', 'swapId' => 'swap-1', 'token' => 'jwt' })
    save_token('proposal-key', 'task-token')

    assert_equal :done, @callback.call(event)
    assert_equal ['proposal-key'], @dynamodb.lookups
    assert_equal 'task-token', @step_functions.successes.first[:task_token]
    assert_equal event, JSON.parse(@step_functions.successes.first[:output])
    assert_empty @dynamodb.items
  end

  def test_missing_token_is_logged_and_acknowledged_without_callback
    event = swap_event('swap-settled', { 'swapId' => 'swap-1', 'idpk' => 'settlement-id' })

    assert_equal :done, @callback.call(event)
    assert_empty @step_functions.successes
    assert_equal 'swap-1', @dynamodb.lookups.first
    assert_equal 'token_missing', @logs.first['outcome']
    assert_equal ['cycle-1', 'swap-1', 'settlement-id'], @logs.first.values_at('cycleId', 'swapId', 'idpk')
  end

  def test_task_does_not_exist_is_logged_and_acknowledged
    event = swap_event('swap-rejected', { 'idpk' => 'accept-key', 'swapId' => 'swap-1' })
    save_token('accept-key', 'closed-token')
    step_functions = FakeStepFunctions.new(errors: [aws_error('TaskDoesNotExist')])
    callback = callback_with(step_functions)

    assert_equal :done, callback.call(event)
    assert_equal 'task_already_closed', @logs.first['outcome']
    assert_equal ['cycle-1', 'swap-1', 'accept-key'], @logs.first.values_at('cycleId', 'swapId', 'idpk')
    assert_empty @dynamodb.items
  end

  def test_task_timed_out_is_logged_and_acknowledged
    event = swap_event('swap-settled', { 'swapId' => 'swap-1' })
    save_token('swap-1', 'timed-out-token')
    callback = callback_with(FakeStepFunctions.new(errors: [aws_error('TaskTimedOut')]))

    assert_equal :done, callback.call(event)
    assert_equal 'task_already_closed', @logs.first['outcome']
    assert_empty @dynamodb.items
  end

  def test_invalid_token_is_logged_and_acknowledged
    event = Samples.message('swap-settled')
    save_token(event.dig('data', 'swapId'), 'invalid-token')
    callback = callback_with(FakeStepFunctions.new(errors: [aws_error('InvalidToken')]))

    assert_equal :done, callback.call(event)
    assert_equal 'task_already_closed', @logs.first['outcome']
    assert_equal 'InvalidToken', @logs.first['error']
    assert_empty @dynamodb.items
  end

  def test_expired_token_is_removed_without_calling_step_functions
    event = swap_event('swap-expired', { 'swapId' => 'swap-1' })
    save_token('swap-1', 'expired-token', expires_at: 1_000)
    callback = SagaCallback.new(
      dynamodb: @dynamodb,
      step_functions: @step_functions,
      table_name: 'energyshark-task-tokens',
      log: ->(line) { @logs << JSON.parse(line) },
      clock: -> { Time.at(2_000) }
    )

    assert_equal :done, callback.call(event)
    assert_empty @step_functions.successes
    assert_empty @dynamodb.items
    assert_equal 'task_token_expired', @logs.first['outcome']
  end

  def test_duplicate_event_after_callback_is_acknowledged_without_a_second_success
    event = swap_event('swap-expired', { 'swapId' => 'swap-1' })
    save_token('swap-1', 'task-token')

    assert_equal :done, @callback.call(event)
    assert_equal :done, @callback.call(event)
    assert_equal 1, @step_functions.successes.size
    assert_equal 'token_missing', @logs.last['outcome']
  end

  def test_transient_aws_error_retries_with_backoff_for_current_delivery
    event = swap_event('swap-cancelled', { 'swapId' => 'swap-1' })
    save_token('swap-1', 'task-token')
    errors = Array.new(3) { aws_error('ThrottlingException') }
    callback = callback_with(FakeStepFunctions.new(errors: errors))

    assert_equal :retry, callback.call(event)
    assert_equal [1, 2], @sleeps
    assert_equal 3, @dynamodb.lookups.size
    assert_equal 'callback_retry', @logs.last['outcome']
    assert_equal 1, @logs.last['delivery']
    assert @dynamodb.items.key?('swap-1')
  end

  def test_access_denied_is_abandoned_after_three_deliveries
    event = Samples.message('swap-proposed')
    save_token(event.dig('data', 'idpk'), 'task-token')
    callback = callback_with(FakeStepFunctions.new(errors: Array.new(3) { aws_error('AccessDeniedException') }))

    assert_equal [:retry, :retry, :done], 3.times.map { callback.call(event) }
    abandoned = @logs.last
    assert_equal 'callback_abandoned', abandoned['outcome']
    assert_equal 'error', abandoned['level']
    assert_equal 3, abandoned['delivery']
    assert @dynamodb.items.key?(event.dig('data', 'idpk'))
  end

  def test_successful_callback_clears_the_failed_delivery_counter
    event = Samples.message('swap-proposed')
    token_key = event.dig('data', 'idpk')
    save_token(token_key, 'first-token')
    step_functions = FakeStepFunctions.new(errors: [aws_error('AccessDeniedException'), aws_error('AccessDeniedException')])
    callback = callback_with(step_functions)

    assert_equal :retry, callback.call(event)
    assert_equal :retry, callback.call(event)

    save_token(token_key, 'successful-token')
    assert_equal :done, callback.call(event)

    3.times do |index|
      save_token(token_key, "failed-token-#{index}")
      step_functions.add_error(aws_error('AccessDeniedException'))
      result = callback.call(event)
      assert_equal(index == 2 ? :done : :retry, result)
    end

    assert_equal 3, @logs.last['delivery']
    assert_equal 'callback_abandoned', @logs.last['outcome']
  end

  def test_throttling_is_abandoned_after_ten_deliveries
    event = Samples.message('swap-settled')
    save_token(event.dig('data', 'swapId'), 'task-token')
    callback = callback_with(
      FakeStepFunctions.new(errors: Array.new(30) { aws_error('ThrottlingException') })
    )

    results = 10.times.map { callback.call(event) }

    assert_equal Array.new(9, :retry) + [:done], results
    assert_equal 'callback_abandoned', @logs.last['outcome']
    assert_equal 'error', @logs.last['level']
    assert_equal 10, @logs.last['delivery']
    assert_equal 30, @dynamodb.lookups.size
    assert @dynamodb.items.key?(event.dig('data', 'swapId'))
  end

  def test_shared_swap_id_uses_the_latest_token_written_by_avisar_then_cancelar
    swap_id = 'swap-1'
    save_token(swap_id, 'avisar-task-token')
    save_token(swap_id, 'cancelar-task-token')
    event = swap_event('swap-cancelled', { 'swapId' => swap_id, 'idpk' => 'cancel-idpk' })

    assert_equal :done, @callback.call(event)
    assert_equal 'cancelar-task-token', @step_functions.successes.first[:task_token]
    assert_equal ['swap-1'], @dynamodb.deletions
  end

  def test_callback_runs_after_rails_success_and_duplicate_delivery_retries_only_the_callback
    event = Samples.message('swap-settled').merge('cycleId' => 'cycle-1')
    save_token(event.dig('data', 'swapId'), 'task-token')
    master = FakeMaster.new([201, 200])
    publisher = FakePublisher.new
    deliveries = 0
    callback = Object.new
    callback.define_singleton_method(:call) do |_message|
      deliveries += 1
      deliveries == 1 ? :retry : :done
    end
    sleeps = []
    processor = MessageProcessor.new(
      master: master,
      publisher: publisher,
      saga_callbacks: callback,
      log: ->(_) {},
      sleeper: ->(seconds) { sleeps << seconds }
    )

    assert_equal :retry, processor.process(JSON.generate(event), 'central', nil)
    assert_empty publisher.acks
    assert_equal :done, processor.process(JSON.generate(event), 'central', nil)
    assert_equal 2, master.delivered.size
    assert_equal 2, deliveries
    assert_equal 1, publisher.acks.size
    assert_equal [MessageProcessor::WAIT_DELAY], sleeps
  end

  def test_success_outputs_match_seller_and_buyer_choice_jsonpaths
    cases = [
      {
        event: Samples.message('swap-proposed'),
        result_path: 'proposalEvent',
        asl_path: '../../infra/step-functions/seller.asl.json',
        choice: 'EvaluarPropuesta',
        present: {
          '$.proposalEvent.type' => 'swap-proposed',
          '$.proposalEvent.state' => nil,
          '$.proposalEvent.status' => nil,
          '$.proposalEvent.swapId' => nil
        }
      },
      {
        event: Samples.message('swap-settled'),
        result_path: 'closureEvent',
        asl_path: '../../infra/step-functions/seller.asl.json',
        choice: 'EvaluarCierre',
        present: {
          '$.closureEvent.type' => 'swap-settled',
          '$.closureEvent.state' => nil
        }
      },
      {
        event: Samples.message('swap-rejected'),
        result_path: 'acceptEvent',
        asl_path: '../../infra/step-functions/buyer.asl.json',
        choice: 'EvaluarAceptacion',
        present: {
          '$.acceptEvent.type' => 'swap-rejected',
          '$.acceptEvent.state' => nil,
          '$.acceptEvent.status' => nil
        }
      }
    ]

    cases.each do |test_case|
      event = test_case.fetch(:event)
      token_key = if event['type'] == 'swap-settled'
                    event.dig('data', 'swapId')
                  else
                    event.dig('data', 'idpk')
                  end
      save_token(token_key, "token-#{event['type']}")

      assert_equal :done, @callback.call(event)
      output = JSON.parse(@step_functions.successes.last.fetch(:output))
      assert_equal event, output
      envelope = { test_case.fetch(:result_path) => output }
      asl = JSON.parse(
        File.read(File.expand_path(test_case.fetch(:asl_path), __dir__))
      )
      # las reglas Not (guardas IsPresent) también leen un JSONPath del evento
      paths = asl.dig('States', test_case.fetch(:choice), 'Choices')
                 .map { |choice| choice.key?('Not') ? choice.fetch('Not').fetch('Variable') : choice.fetch('Variable') }
                 .uniq

      paths.each do |path|
        expected_value = test_case.fetch(:present)[path]
        assert test_case.fetch(:present).key?(path), "Unexpected ASL JSONPath #{path}"
        value = json_path_value(envelope, path)
        if expected_value.nil?
          assert_same :missing, value, "#{path} should not exist in the wallet event envelope"
        else
          assert_equal expected_value, value
        end
      end
    end
  end

  def test_rejects_low_level_attribute_values_like_the_real_table
    assert_raises(FakeDynamoDB::ValidationException) do
      @dynamodb.get_item(table_name: 't', key: { 'token_key' => { 'S' => 'proposal-key' } }, consistent_read: true)
    end
  end

  # con el cliente real del SDK: lo que viaja a DynamoDB debe ser token_key {S}, no {M}
  def test_real_sdk_client_sends_token_key_as_string_attribute
    client = Aws::DynamoDB::Client.new(region: 'us-east-1', stub_responses: true, credentials: Aws::Credentials.new('a', 'b'))
    client.stub_responses(:get_item, { item: { 'task_token' => 'task-token', 'expires_at' => 2_000_000_000 } })
    step_functions = FakeStepFunctions.new
    callback = SagaCallback.new(dynamodb: client, step_functions: step_functions, table_name: 'energyshark-task-tokens',
                                log: ->(_line) {}, sleeper: ->(_seconds) {})

    event = swap_event('swap-proposed', { 'idpk' => 'proposal-key', 'swapId' => 'swap-1' })
    assert_equal :done, callback.call(event)
    assert_equal 'task-token', step_functions.successes.first[:task_token]

    get_request, delete_request = client.api_requests.map { |request| JSON.parse(request[:context].http_request.body.read) }
    assert_equal({ 'token_key' => { 'S' => 'proposal-key' } }, get_request.fetch('Key'))
    assert_equal({ 'token_key' => { 'S' => 'proposal-key' } }, delete_request.fetch('Key'))
    assert_equal({ ':task_token' => { 'S' => 'task-token' } }, delete_request.fetch('ExpressionAttributeValues'))
  end

  private

  def json_path_value(envelope, path)
    path.delete_prefix('$.').split('.').reduce(envelope) do |value, segment|
      return :missing unless value.is_a?(Hash) && value.key?(segment)

      value.fetch(segment)
    end
  end

  def aws_error(code)
    Class.new(Aws::Errors::ServiceError) do
      define_method(:initialize) do
        super(nil, code)
      end
      define_method(:code) { code }
    end.new
  end

  def callback_with(step_functions)
    SagaCallback.new(
      dynamodb: @dynamodb,
      step_functions: step_functions,
      table_name: 'energyshark-task-tokens',
      log: ->(line) { @logs << JSON.parse(line) },
      sleeper: ->(seconds) { @sleeps << seconds }
    )
  end
end
