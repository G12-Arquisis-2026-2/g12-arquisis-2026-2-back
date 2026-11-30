require "test_helper"

module Internal
  class SagaReservationsControllerTest < ActionDispatch::IntegrationTest
    self.fixture_table_names = []

    setup do
      @previous_enabled = ENV["SAGA_RESERVATION_ENABLED"]
      SagaReservationSecret.reset_cache!
    end

    teardown do
      ENV["SAGA_RESERVATION_ENABLED"] = @previous_enabled
      SagaReservationSecret.reset_cache!
    end

    test "is disabled by default" do
      ENV.delete("SAGA_RESERVATION_ENABLED")

      post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }.to_json,
                                                  headers: json_headers

      assert_response :not_found
    end

    test "rejects a wrong secret and permits only matching runtime secret" do
      ENV["SAGA_RESERVATION_ENABLED"] = "true"

      with_secret("expected-secret") do
        post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }.to_json,
                                                    headers: secret_headers("wrong")
        assert_response :unauthorized

        post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }.to_json,
                                                    headers: secret_headers("expected-secret")
        assert_response :not_found, "authenticated request passes to route action/model lookup"
      end
    end

    test "returns service unavailable when Secrets Manager cannot provide the secret" do
      ENV["SAGA_RESERVATION_ENABLED"] = "true"
      ENV.delete("SAGA_RESERVATION_SECRET_ID")

      post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }.to_json,
                                                  headers: secret_headers("anything")

      assert_response :service_unavailable
    end

    test "an authenticated reservation request invokes the reservation service" do
      ENV["SAGA_RESERVATION_ENABLED"] = "true"
      result = SagaReservationService::Result.new(
        http_status: 200,
        body: { "reserved" => true, "proposalIdpk" => "proposal-1" }
      )
      with_secret("expected-secret") do
        with_reservation_result(result) do
          post "/internal/saga/reservations/reserve", params: { bidIdpk: "bid-1" }.to_json,
                                                      headers: {
                                                        **json_headers,
                                                        "X-Saga-Internal-Secret" => "expected-secret"
                                                      }
        end
      end

      assert_response :ok
      assert_equal({ "reserved" => true, "proposalIdpk" => "proposal-1" }, response.parsed_body)
    end

    private

    def json_headers
      { "CONTENT_TYPE" => "application/json" }
    end

    def secret_headers(value)
      json_headers.merge("X-Saga-Internal-Secret" => value)
    end

    def with_secret(value)
      original = SagaReservationSecret.method(:fetch)
      SagaReservationSecret.define_singleton_method(:fetch) { value }
      yield
    ensure
      SagaReservationSecret.define_singleton_method(:fetch, original)
    end

    def with_reservation_result(result)
      original = SagaReservationService.method(:reserve!)
      SagaReservationService.define_singleton_method(:reserve!) do |bid_idpk:|
        raise "unexpected bid id" unless bid_idpk == "bid-1"

        result
      end
      yield
    ensure
      SagaReservationService.define_singleton_method(:reserve!, original)
    end
  end
end
