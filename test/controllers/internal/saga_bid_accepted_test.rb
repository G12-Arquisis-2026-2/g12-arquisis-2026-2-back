require "test_helper"

# Lambda avisar → Rails: bid-accepted sale por el outbox (G04), sin dobles en el servicio.
module Internal
  class SagaBidAcceptedTest < ActionDispatch::IntegrationTest
    setup do
      @env = ENV.to_h.slice("SAGA_RESERVATION_ENABLED", "SAGA_START_ENABLED", "CITY_ID")
      ENV["SAGA_RESERVATION_ENABLED"] = "true"
      ENV["SAGA_START_ENABLED"] = "true"
      ENV["CITY_ID"] = "TK3"
      @bid = MarketBid.create!(cycle_id: "c-acc", offer_id: "TK3-c-acc", bid_idpk: SecureRandom.uuid,
                               bid_msg_id: SecureRandom.uuid, side: "sell", buyer_city: "COR", seller_city: "TK3",
                               quantity: 5, price_per_energy: 2, amount: 10, status: "proposed", swap_id: "swap-9",
                               proposal_idpk: SecureRandom.uuid, expires_at: 1.minute.from_now)
      @idpk = SecureRandom.uuid
    end

    teardown do
      %w[SAGA_RESERVATION_ENABLED SAGA_START_ENABLED CITY_ID].each do |key|
        @env.key?(key) ? ENV[key] = @env[key] : ENV.delete(key)
      end
    end

    test "enqueues bid-accepted once in the outbox, built from the bid, and publishes the feed event" do
      2.times { post_bid_accepted }

      assert_response :ok
      assert_equal true, response.parsed_body["duplicate"], "el reintento no encola de nuevo"
      row = OutboxMessage.where(message_type: "bid-accepted").sole
      assert_equal [@idpk, "city.COR", @bid.bid_idpk], [row.idpk, row.routing_key, row.reply_to_idpk]
      assert_equal({ "target" => @bid.bid_msg_id, "offerId" => "TK3-c-acc", "quantity" => 5, "swapId" => "swap-9",
                     "swapToken" => "signed-token" },
                   row.payload["data"].slice("target", "offerId", "quantity", "swapId", "swapToken"))
      assert_equal 10.0, row.payload.dig("data", "amount").to_f
      assert_equal ["bid-accepted"], FeedEvent.where(idpk: @bid.bid_idpk).pluck(:event_type)
    end

    test "a bid that is no longer proposed is a 409 and nothing is enqueued" do
      @bid.update!(status: "proposing")

      post_bid_accepted

      assert_response :conflict
      assert_equal "BID_NOT_PROPOSED", response.parsed_body["reason"]
      assert_empty OutboxMessage.where(message_type: "bid-accepted")
    end

    test "requires the internal secret and the flag" do
      post_bid_accepted(secret: "wrong")
      assert_response :unauthorized

      ENV["SAGA_RESERVATION_ENABLED"] = "false"
      post_bid_accepted
      assert_response :not_found
      assert_empty OutboxMessage.where(message_type: "bid-accepted")
    end

    test "with the seller saga on, swap-proposed leaves bid-accepted to the Lambda" do
      @bid.update!(status: "proposing", swap_id: nil)
      claims = { "sub" => "swap-9", "proposer" => "TK3", "memo" => "TK3-c-acc", "exp" => 1.minute.from_now.to_i,
                 "give" => { "asset" => "KWH", "amount" => 5 }, "take" => { "asset" => "CR", "amount" => 10 } }
      with_singleton_stub(WalletTokenValidator, :verify!, claims) do
        ApplicationRecord.transaction do
          MarketSwapEventService.call("type" => "swap-proposed", "cycleId" => "c-acc",
                                      "data" => { "idpk" => @bid.proposal_idpk, "swapId" => "swap-9",
                                                  "token" => "signed-token", "expiresAt" => 1.minute.from_now.iso8601 })
        end
      end

      assert_equal "proposed", @bid.reload.status
      assert_empty OutboxMessage.where(message_type: "bid-accepted")
      assert_empty FeedEvent.where(event_type: "bid-accepted")
    end

    private

    def post_bid_accepted(secret: "internal-secret")
      with_singleton_stub(SagaReservationSecret, :fetch, "internal-secret") do
        post "/internal/saga/bid-accepted",
             params: { bidIdpk: @bid.bid_idpk, cycleId: "c-acc", swapId: "swap-9", swapToken: "signed-token",
                       expiresAt: 1.minute.from_now.iso8601, idpk: @idpk },
             headers: { "X-Saga-Internal-Secret" => secret },
             as: :json
      end
    end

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
