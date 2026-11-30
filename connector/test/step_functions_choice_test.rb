require 'minitest/autorun'
require 'json'
require_relative 'support/samples'

class StepFunctionsChoiceTest < Minitest::Test
  MISSING = Object.new.freeze
  EVENTS = %w[swap-proposed swap-rejected swap-settled swap-cancelled swap-expired].freeze
  CHOICES = [
    {
      file: 'seller.asl.json',
      name: 'EvaluarPropuesta',
      result_path: 'proposalEvent',
      expected: {
        'swap-proposed' => 'AvisarYEsperarCierre',
        'swap-rejected' => 'Compensar',
        'swap-settled' => 'Compensar',
        'swap-cancelled' => 'Compensar',
        'swap-expired' => 'Compensar'
      }
    },
    {
      file: 'seller.asl.json',
      name: 'EvaluarCierre',
      result_path: 'closureEvent',
      expected: {
        'swap-proposed' => 'Cancelar',
        'swap-rejected' => 'Compensar',
        'swap-settled' => 'Reconciliar',
        'swap-cancelled' => 'Compensar',
        'swap-expired' => 'Compensar'
      }
    },
    {
      file: 'buyer.asl.json',
      name: 'EvaluarAceptacion',
      result_path: 'acceptEvent',
      expected: {
        'swap-proposed' => 'Reconciliar',
        'swap-rejected' => 'Rechazado',
        'swap-settled' => 'Reconciliar',
        'swap-cancelled' => 'Reconciliar',
        'swap-expired' => 'Reconciliar'
      }
    }
  ].freeze

  def test_wallet_event_envelopes_follow_choice_rules_without_missing_path_failures
    results = []
    mismatches = []

    CHOICES.each do |choice|
      asl = load_asl(choice.fetch(:file))
      state = asl.fetch('States').fetch(choice.fetch(:name))
      EVENTS.each do |event_type|
        event = Samples.message(event_type)
        envelope = { choice.fetch(:result_path) => event }
        actual = evaluate_choice(state, envelope)
        expected = choice.fetch(:expected).fetch(event_type)
        results << [event_type, choice.fetch(:name), actual]
        mismatches << "#{event_type} × #{choice.fetch(:name)}: expected #{expected}, got #{actual}" unless actual == expected
      end
    end

    puts "event | Choice | result"
    results.each { |event_type, choice_name, result| puts "#{event_type} | #{choice_name} | #{result}" }
    assert_empty mismatches, mismatches.join("\n")
  end

  # una respuesta 200 sincrona de la wallet completa la tarea con su body, que no trae type:
  # el comprador le pregunta el estado real a la wallet en vez de fallar
  def test_buyer_sync_wallet_body_without_type_goes_to_reconcile
    state = load_asl('buyer.asl.json').fetch('States').fetch('EvaluarAceptacion')
    envelope = { 'acceptEvent' => { 'swapId' => 'swap-1', 'status' => 'settled' } }

    assert_equal 'Reconciliar', evaluate_choice(state, envelope)
  end

  private

  def load_asl(filename)
    path = File.expand_path("../../infra/step-functions/#{filename}", __dir__)
    JSON.parse(File.read(path))
  end

  def evaluate_choice(state, input)
    state.fetch('Choices').each do |rule|
      return rule.fetch('Next') if evaluate_rule(rule, input)
    end
    state.fetch('Default')
  rescue StatesRuntime
    'States.Runtime'
  end

  def evaluate_rule(rule, input)
    return rule.fetch('And').all? { |child| evaluate_rule(child, input) } if rule.key?('And')
    return rule.fetch('Or').any? { |child| evaluate_rule(child, input) } if rule.key?('Or')
    return !evaluate_rule(rule.fetch('Not'), input) if rule.key?('Not')

    value = json_path_value(input, rule.fetch('Variable'))
    return value != MISSING if rule['IsPresent'] == true
    return value == MISSING if rule['IsPresent'] == false
    raise StatesRuntime, "Missing Choice path: #{rule.fetch('Variable')}" if value == MISSING

    return value == rule.fetch('StringEquals') if rule.key?('StringEquals')

    raise "Unsupported Choice comparator: #{rule.keys.inspect}"
  end

  def json_path_value(input, path)
    path.delete_prefix('$.').split('.').reduce(input) do |value, segment|
      return MISSING unless value.is_a?(Hash) && value.key?(segment)

      value.fetch(segment)
    end
  end

  class StatesRuntime < StandardError; end
end
