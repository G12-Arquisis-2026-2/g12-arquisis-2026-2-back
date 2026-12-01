module Internal
  class SagaReservationsController < ApplicationController
    before_action :ensure_enabled
    before_action :authenticate_internal_request

    def reserve
      render_result(SagaReservationService.reserve!(bid_idpk: bid_idpk))
    end

    def compensate
      render_result(SagaReservationService.compensate!(bid_idpk: bid_idpk))
    end

    # Lambda avisar: deja bid-accepted en el outbox (G04)
    def bid_accepted
      render_result(SagaReservationService.enqueue_bid_accepted!(
        bid_idpk: bid_idpk,
        swap_id: params.require(:swapId),
        swap_token: params.require(:swapToken),
        expires_at: params.require(:expiresAt),
        idpk: params.require(:idpk)
      ))
    rescue ArgumentError
      head :unprocessable_entity
    end

    private

    def ensure_enabled
      head :not_found unless ENV.fetch("SAGA_RESERVATION_ENABLED", "false") == "true"
    end

    def authenticate_internal_request
      expected = SagaReservationSecret.fetch
      provided = request.headers["X-Saga-Internal-Secret"].to_s
      return if provided.present? && ActiveSupport::SecurityUtils.secure_compare(provided, expected)

      head :unauthorized
    rescue SagaReservationSecret::Unavailable => e
      StructuredLogger.error(
        "saga_reservation_secret_unavailable",
        cycle_id: params[:cycleId],
        swap_id: params[:swapId],
        idpk: params[:bidIdpk],
        error: e.message
      )
      head :service_unavailable
    end

    def bid_idpk
      params.require(:bidIdpk)
    end

    def render_result(result)
      render json: result.body, status: result.http_status
    end
  end
end
