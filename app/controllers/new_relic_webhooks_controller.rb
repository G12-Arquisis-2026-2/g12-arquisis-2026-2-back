class NewRelicWebhooksController < ApplicationController
    skip_before_action :authenticate_user!, raise: false
    before_action :verify_webhook_secret!
  
    # POST /events/newrelic-webhook
    def create
      data = JSON.parse(request.body.read) rescue {}
  
      alert_name  = data['conditionName'] || data['policyName'] || data['title'] || 'Alerta New Relic'
      severity    = (data['severity'] || data['priority'] || 'CRITICAL').to_s.upcase
      state       = (data['state'] || 'ACTIVATED').to_s.upcase
      incident_id = data['incidentId'] || SecureRandom.uuid
      details     = data['details'] || 'Umbral superado en monitoreo'
      alert_code  = infer_alert_code(alert_name)
  
      StructuredLogger.warn(
        "Webhook New Relic: #{alert_name} (#{state})",
        incidentId: incident_id,
        alertCode: alert_code,
        severity: severity
      )
  
      event = FeedEvent.publish(
        event_type: state == 'CLOSED' ? 'alert-resolved' : 'alert-triggered',
        payload: {
          alertCode: alert_code,
          title: alert_name,
          severity: severity,
          state: state,
          incidentId: incident_id,
          details: details
        }
      )
  
      render json: { status: 'received', feedEventId: event&.id }, status: :created
    end
  
    private
  
    def verify_webhook_secret!
      expected = ENV['NEW_RELIC_WEBHOOK_SECRET']
      return if expected.blank?
  
      provided = request.headers['X-Webhook-Secret'] || params[:secret]
      unless ActiveSupport::SecurityUtils.secure_compare(provided.to_s, expected.to_s)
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