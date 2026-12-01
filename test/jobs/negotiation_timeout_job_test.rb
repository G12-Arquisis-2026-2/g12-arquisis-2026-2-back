require "test_helper"

class NegotiationTimeoutJobTest < ActiveJob::TestCase
  self.fixture_table_names = []

  CYCLE_ID = "cycle-timeout-1".freeze

  setup do
    @previous_city = ENV["CITY_ID"]
    ENV["CITY_ID"] = "TK3"
    @cycle = Cycle.create!(cycle_id: CYCLE_ID, generation_capacity: 1000, consumption: 400, generation_cost: 10,
                           valid_until: 1.hour.from_now)
    @proposal = Proposal.create!(idpk: "timeout-idpk-1", cycle_id: CYCLE_ID, direction: "give", quantity: 100,
                                 price_per_energy: 10.5, generation_cost: 10, status: :pending)
  end

  teardown { ENV["CITY_ID"] = @previous_city }

  test "a closed window marks the proposal expired by timeout and stops retrying" do
    @cycle.update!(valid_until: 1.minute.ago)
    pending_retry = OutboxMessage.create!(msg_id: SecureRandom.uuid, idpk: @proposal.idpk,
                                          message_type: "negotiation-proposal", payload: { "type" => "negotiation-proposal" })

    assert_no_difference -> { OutboxMessage.count } do
      NegotiationTimeoutJob.perform_now(@proposal.idpk)
    end

    @proposal.reload
    assert @proposal.expired?
    assert_equal "EXPIRED", @proposal.status_before_type_cast
    assert_match(/Expirada por timeout/, @proposal.status_reason)
    assert_equal "failed", pending_retry.reload.status
    assert_no_enqueued_jobs only: NegotiationTimeoutJob
  end

  test "an unknown cycle also expires the proposal" do
    @cycle.destroy!

    NegotiationTimeoutJob.perform_now(@proposal.idpk)

    assert @proposal.reload.expired?
  end

  # negotiation-proposal está retirado (49d6a78): el timeout ya no arma un reintento, así que un
  # error al armarlo no puede ocurrir; la propuesta se cierra como failed con el motivo del retiro.
  test "a pending proposal closes as failed without building a retry" do
    with_build_proposal_raising(NegotiationService::OverCapacityError.new("sin capacidad")) do
      assert_nothing_raised { NegotiationTimeoutJob.perform_now(@proposal.idpk) }
    end

    @proposal.reload
    assert @proposal.failed?
    assert_equal "FAILED", @proposal.status_before_type_cast
    assert_equal "Propuesta no retirada a tiempo; negotiation-proposal está retirado", @proposal.status_reason
    assert_no_enqueued_jobs only: NegotiationTimeoutJob
  end

  test "a proposal that is no longer pending is not retried" do
    %i[rejected expired failed confirmed paid].each do |status|
      @proposal.update!(status: status)

      assert_no_difference -> { OutboxMessage.count } do
        NegotiationTimeoutJob.perform_now(@proposal.idpk)
      end
      assert_equal status.to_s, @proposal.reload.status
    end
    # el bucle de propuesta pendiente no se reagenda (pasar el give a confirmed sí agenda, aparte,
    # la espera del transfer: ver GiveTransferWaitTest)
    pending_loop = enqueued_jobs.select { |job| job["job_class"] == "NegotiationTimeoutJob" && job["arguments"] == [@proposal.idpk] }
    assert_empty pending_loop
  end

  test "a pending proposal in an open window is not republished and the loop stops" do
    NegotiationTimeoutJob.perform_now(@proposal.idpk)

    assert_equal 0, OutboxMessage.where(message_type: "negotiation-proposal").count
    assert @proposal.reload.failed?
    assert_no_enqueued_jobs only: NegotiationTimeoutJob
  end

  test "the original proposal is not sent again and keeps its energy" do
    first = NegotiationService.build_proposal(cycle_id: CYCLE_ID, direction: "give", energy: 100,
                                              existing_idpk: @proposal.idpk)
    first_msg_id = publish_outbox(first)

    assert_no_difference -> { OutboxMessage.where(message_type: "negotiation-proposal").count } do
      NegotiationTimeoutJob.perform_now(@proposal.idpk)
    end

    assert_equal [first_msg_id], OutboxMessage.where(message_type: "negotiation-proposal").pluck(:msg_id)
    assert_equal 100, @proposal.reload.quantity
    assert @proposal.failed?
  end

  test "a take above own capacity also closes without being republished" do
    @proposal.update!(direction: "take", quantity: 5000, price_per_energy: 10)

    assert_nothing_raised { NegotiationTimeoutJob.perform_now(@proposal.idpk) }

    assert_equal 0, OutboxMessage.where(message_type: "negotiation-proposal").count
    assert @proposal.reload.failed?
  end

  private

  def with_build_proposal_raising(error)
    original = NegotiationService.method(:build_proposal)
    NegotiationService.define_singleton_method(:build_proposal) { |**_args| raise error }
    yield
  ensure
    NegotiationService.define_singleton_method(:build_proposal, original)
  end
end
