require "test_helper"

# Feed SSE: CORS para el front, tiempo máximo por conexión, desconexión y tope de streams.
class EventFeedStreamTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  FRONT = "https://app.sofiaguerrero.me".freeze
  # rack-test manda HTTP/1.0 y con eso ActionController::Live no hace streaming (responde todo junto).
  # Producción llega por HTTP/1.1 (nginx con proxy_http_version 1.1): se prueba ese camino.
  HTTP11 = { "SERVER_PROTOCOL" => "HTTP/1.1", "HTTP_VERSION" => "HTTP/1.1" }.freeze

  # Simula lo que hace Puma cuando el cliente se fue: cierra el body (Response#abort). La escritura
  # siguiente levanta ClientDisconnected, igual que en producción.
  module FakeClientGone
    class << self
      attr_accessor :after_writes
    end

    def write(string)
      @fake_writes = (@fake_writes || 0) + 1
      abort if FakeClientGone.after_writes && @fake_writes > FakeClientGone.after_writes
      super
    end
  end
  ActionController::Live::Buffer.prepend(FakeClientGone)

  setup do
    # En test el cache es :null_store y el ticket nunca se encontraría
    @cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @env = ENV.to_h.slice("SSE_MAX_SECONDS", "SSE_MAX_STREAMS")
    ENV["SSE_MAX_SECONDS"] = "1"
    ENV.delete("SSE_MAX_STREAMS")
  end

  teardown do
    Rails.cache = @cache
    FakeClientGone.after_writes = nil
    %w[SSE_MAX_SECONDS SSE_MAX_STREAMS].each { |key| @env.key?(key) ? ENV[key] = @env[key] : ENV.delete(key) }
  end

  test "the stream answers the front origin with its CORS header and closes at the max lifetime" do
    event = FeedEvent.create!(event_type: "bid-placed", cycle_id: "c-1", payload: {})

    elapsed = timed { get "/events/stream", params: { ticket: FeedTicket.issue }, headers: { "Origin" => FRONT }, env: HTTP11 }

    assert_response :success
    assert_equal FRONT, response.headers["access-control-allow-origin"]
    assert_nil response.headers["access-control-allow-credentials"]
    assert_equal "text/event-stream", response.media_type
    assert response.body.start_with?("retry: 3000\n\n")
    assert_includes response.body, "id: #{event.id}\n"
    assert_operator elapsed, :>=, 0.9
    assert_operator elapsed, :<, 3
    assert_equal 0, EventFeedController.open_streams
  end

  test "another origin does not get the CORS header" do
    get "/events/stream", params: { ticket: FeedTicket.issue }, headers: { "Origin" => "https://evil.example" }, env: HTTP11

    assert_response :success
    assert_nil response.headers["access-control-allow-origin"]
  end

  test "the ticket endpoint also answers the front origin" do
    post "/events/ticket", headers: { "Origin" => FRONT }

    assert_response :created
    assert_equal FRONT, response.headers["access-control-allow-origin"]
  end

  test "a client that disconnects ends the stream at once and releases the database connection" do
    ENV["SSE_MAX_SECONDS"] = "20"
    FeedEvent.create!(event_type: "bid-placed", cycle_id: "c-1", payload: {})
    FakeClientGone.after_writes = 1 # se va después del "retry:"
    releases = count_connection_releases do
      elapsed = timed { get "/events/stream", params: { ticket: FeedTicket.issue }, headers: { "Origin" => FRONT }, env: HTTP11 }
      assert_operator elapsed, :<, 3
    end

    assert_operator releases, :>=, 1
    assert_equal 0, EventFeedController.open_streams
  end

  test "an invalid ticket answers 401 and frees its slot" do
    get "/events/stream", params: { ticket: "no-existe" }, headers: { "Origin" => FRONT }, env: HTTP11

    assert_response :unauthorized
    assert_equal FRONT, response.headers["access-control-allow-origin"]
    assert_equal 0, EventFeedController.open_streams
  end

  test "over the stream limit it answers 503 with Retry-After and keeps the ticket" do
    ENV["SSE_MAX_STREAMS"] = "0"
    ticket = FeedTicket.issue

    get "/events/stream", params: { ticket: ticket }, headers: { "Origin" => FRONT }, env: HTTP11

    assert_response :service_unavailable
    assert_equal "5", response.headers["retry-after"]
    assert_equal FRONT, response.headers["access-control-allow-origin"]
    assert_equal "TOO_MANY_STREAMS", response.parsed_body["error"]
    assert FeedTicket.consume!(ticket), "el ticket no se gasta si el stream no se abrió"
  end

  private

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def count_connection_releases
    handler = ActiveRecord::Base.connection_handler
    calls = Concurrent::AtomicFixnum.new(0)
    original = handler.method(:clear_active_connections!)
    handler.define_singleton_method(:clear_active_connections!) do |*args|
      calls.increment
      original.call(*args)
    end
    yield
    calls.value
  ensure
    handler.singleton_class.remove_method(:clear_active_connections!)
  end
end
