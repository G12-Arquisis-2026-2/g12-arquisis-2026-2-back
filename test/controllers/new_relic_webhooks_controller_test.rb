require "test_helper"

class NewRelicWebhooksControllerTest < ActionDispatch::IntegrationTest
  SECRET = "test-webhook-secret".freeze

  setup do
    @old_secret = ENV["NEW_RELIC_WEBHOOK_SECRET"]
    ENV["NEW_RELIC_WEBHOOK_SECRET"] = SECRET
  end

  teardown do
    @old_secret ? ENV["NEW_RELIC_WEBHOOK_SECRET"] = @old_secret : ENV.delete("NEW_RELIC_WEBHOOK_SECRET")
  end

  test "an open incident publishes alert-triggered" do
    post_webhook({ "conditionName" => "Outbox con atraso", "state" => "ACTIVATED", "incidentId" => "inc-1",
                   "priority" => "critical" })

    assert_response :created
    event = FeedEvent.sole
    assert_equal "alert-triggered", event.event_type
    assert_equal event.id, response.parsed_body["feedEventId"]
    assert_equal "OUTBOX_BACKLOG", event.payload["alertCode"]
    assert_equal "ACTIVATED", event.payload["state"]
    assert_equal "CRITICAL", event.payload["severity"]
    assert_equal "inc-1", event.payload["incidentId"]
  end

  test "a legacy acknowledged incident is still an alert-triggered" do
    post_webhook({ "conditionName" => "Wallet lenta", "current_state" => "acknowledged" })

    assert_response :created
    assert_equal "alert-triggered", FeedEvent.sole.event_type
  end

  test "a closed incident publishes alert-resolved" do
    [
      { "state" => "CLOSED" },
      { "state" => "closed" },
      { "currentState" => "RESOLVED" },
      { "current_state" => "closed" },
      { "closed" => true }
    ].each_with_index do |closing, index|
      post_webhook({ "conditionName" => "Outbox con atraso", "incidentId" => "inc-#{index}" }.merge(closing))

      assert_response :created
      event = FeedEvent.order(:id).last
      assert_equal "alert-resolved", event.event_type, closing.inspect
      assert_equal "inc-#{index}", event.payload["incidentId"]
      assert_includes %w[CLOSED RESOLVED], event.payload["state"]
    end
    assert_equal 5, FeedEvent.count
  end

  test "without the secret, a wrong one, or no secret configured it is 401 and nothing is published" do
    post "/events/newrelic-webhook", params: { "state" => "CLOSED" }.to_json,
                                     headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized

    post_webhook({ "state" => "CLOSED" }, secret: "otro")
    assert_response :unauthorized

    ENV.delete("NEW_RELIC_WEBHOOK_SECRET")
    post_webhook({ "state" => "CLOSED" })
    assert_response :unauthorized

    assert_equal "UNAUTHORIZED_WEBHOOK", response.parsed_body["error"]
    assert_equal 0, FeedEvent.count
  end

  private

  def post_webhook(payload, secret: SECRET)
    post "/events/newrelic-webhook", params: payload.to_json,
                                     headers: { "Content-Type" => "application/json", "X-Webhook-Secret" => secret }
  end
end
