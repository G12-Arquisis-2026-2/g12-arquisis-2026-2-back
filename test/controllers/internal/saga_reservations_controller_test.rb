require "test_helper"

module Internal
  class SagaReservationsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @old_enabled = ENV["SAGA_RESERVATION_ENABLED"]
      ENV["SAGA_RESERVATION_ENABLED"] = "true"
    end

    teardown do
      @old_enabled ? ENV["SAGA_RESERVATION_ENABLED"] = @old_enabled : ENV.delete("SAGA_RESERVATION_ENABLED")
    end

    test "reserve requires the shared internal secret and renders the service result" do
      result = SagaReservationService::Result.new(http_status: 200, body: { reserved: true })
      with_singleton_stub(SagaReservationSecret, :fetch, "internal-secret") do
        with_singleton_stub(SagaReservationService, :reserve!, result) do
          post "/internal/saga/reservations/reserve",
               params: { bidIdpk: "bid-1" },
               headers: { "X-Saga-Internal-Secret" => "internal-secret" },
               as: :json
        end
      end

      assert_response :ok
      assert_equal true, response.parsed_body.fetch("reserved")
    end

    test "reserve rejects an invalid internal secret" do
      with_singleton_stub(SagaReservationSecret, :fetch, "internal-secret") do
        post "/internal/saga/reservations/reserve",
             params: { bidIdpk: "bid-1" },
             headers: { "X-Saga-Internal-Secret" => "wrong-secret" },
             as: :json
      end

      assert_response :unauthorized
    end

    test "compensate dispatches to the idempotent reservation service" do
      result = SagaReservationService::Result.new(
        http_status: 200,
        body: { compensated: true, released: true, remaining: 100 }
      )
      with_singleton_stub(SagaReservationSecret, :fetch, "internal-secret") do
        with_singleton_stub(SagaReservationService, :compensate!, result) do
          post "/internal/saga/reservations/compensate",
               params: { bidIdpk: "bid-1" },
               headers: { "X-Saga-Internal-Secret" => "internal-secret" },
               as: :json
        end
      end

      assert_response :ok
      assert_equal true, response.parsed_body.fetch("compensated")
      assert_equal 100, response.parsed_body.fetch("remaining")
    end

    test "reservation endpoint is unavailable until explicitly enabled" do
      ENV["SAGA_RESERVATION_ENABLED"] = "false"

      post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }, as: :json

      assert_response :not_found
    end

    private

    def with_singleton_stub(owner, name, replacement)
      singleton = owner.singleton_class
      backup = :"original_#{name}_#{object_id}"
      singleton.alias_method(backup, name)
      singleton.define_method(name) { |*| replacement }
      yield
    ensure
      singleton.alias_method(name, backup)
      singleton.remove_method(backup)
    end
  end
end
