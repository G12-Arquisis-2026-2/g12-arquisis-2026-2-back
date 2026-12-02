class NewRelicWebhooksController < ApplicationController
    skip_before_action :authenticate_user!, raise: false
    before_action :verify_webhook_secret!

    # La plantilla del payload vive en el workflow de New Relic, no en el repo. Los workflows mandan
    # `state` (CREATED, ACTIVATED, CLOSED) y los canales antiguos `current_state` (open, acknowledged,
    # closed). Supuesto: también se acepta `currentState`, "resolved" y `closed: true`.
    CLOSED_STATES = %w[CLOSED RESOLVED].freeze
  
    # POST /events/newrelic-webhook
    def create
      data = JSON.parse(request.body.read) rescue {}
  
      alert_name  = data['conditionName'] || data['policyName'] || data['title'] || 'Alerta New Relic'
      severity    = (data['severity'] || data['priority'] || 'CRITICAL').to_s.upcase
      state       = (data['state'] || data['currentState'] || data['current_state'] || 'ACTIVATED').to_s.upcase
      resolved    = CLOSED_STATES.include?(state) || data['closed'].to_s.casecmp?('true')
      state       = 'CLOSED' if resolved && !CLOSED_STATES.include?(state)
      incident_id = data['incidentId'] || SecureRandom.uuid
      details     = data['details'] || 'Umbral superado en monitoreo'
      alert_code  = infer_alert_code(alert_name)
  
      StructuredLogger.warn(
        "Webhook New Relic: #{alert_name} (#{state})",
        incidentId: incident_id,
        alertCode: alert_code,
        severity: severity
      )
  
      # después del commit, como los demás eventos del feed (MarketFeed)
      event = MarketFeed.event(
        resolved ? 'alert-resolved' : 'alert-triggered',
        cycle_id: nil,
        alertCode: alert_code,
        title: alert_name,
        severity: severity,
        state: state,
        incidentId: incident_id,
        details: details
      )
  
      render json: { status: 'received', feedEventId: event.try(:id) }, status: :created
    end
  
    private
  
    def verify_webhook_secret!
      expected = ENV['NEW_RELIC_WEBHOOK_SECRET']
      provided = request.headers['X-Webhook-Secret']

      if expected.blank? || provided.blank? ||
         !ActiveSupport::SecurityUtils.secure_compare(provided, expected)
        render json: { error: 'UNAUTHORIZED_WEBHOOK' }, status: :unauthorized
      end
    end
  
    def infer_alert_code(name)
      n = name.to_s.downcase
      return 'WALLET_SLOW'       if n.include?('wallet')
      return 'CONSUMER_STOPPED'  if n.include?('consum') || n.include?('amqp')
      return 'LEDGER_DRIFT'      if n.include?('ledger') || n.include?('delta')
      return 'SAGA_STUCK_FAILED' if n.include?('saga') || n.include?('step')
      return 'OUTBOX_BACKLOG'    if n.include?('outbox')
  
      'SYSTEM_ALERT'
    end
end