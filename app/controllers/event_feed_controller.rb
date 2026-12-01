class EventFeedController < ApplicationController
    include ActionController::Live
  
    skip_before_action :authenticate_user!, only: [:stream], raise: false
  
    # POST /events/ticket
    # Protegido por JWT (Auth0 + API Gateway). Devuelve un ticket de un solo uso válido por 30s.
    def ticket
      user_sub = respond_to?(:current_user) ? current_user&.dig('sub') : nil
      token = FeedTicket.issue(user_sub: user_sub)
  
      render json: {
        ticket: token,
        expiresIn: FeedTicket::TTL.to_i
      }, status: :created
    end
  
    # GET /events/feed
    # Hidratación inicial de eventos recientes (protegido por JWT)
    def index
      limit = [params.fetch(:limit, 50).to_i, 100].min
      events = FeedEvent.recent(limit).reverse
  
      render json: {
        events: events.map do |e|
          {
            id: e.id,
            type: e.event_type,
            cycleId: e.cycle_id,
            swapId: e.swap_id,
            idpk: e.idpk,
            payload: e.payload,
            timestamp: e.created_at.iso8601
          }
        end
      }, status: :ok
    end
  
    # GET /events/stream?ticket=<TOKEN>
    # Stream en tiempo real vía Server-Sent Events (SSE).
    #
    # Cada stream ocupa un hilo de Puma (el que entrega el body) y un hilo de Live mientras está abierto,
    # así que nunca queda abierto indefinidamente:
    # - dura a lo sumo SSE_MAX_SECONDS (25 s, bajo el corte de 30 s de API Gateway); al cerrar, el
    #   front pide un ticket nuevo y reconecta con lastEventId sin perder eventos;
    # - termina apenas una escritura falla (cliente desconectado);
    # - el proceso acepta a lo sumo SSE_MAX_STREAMS a la vez; el resto recibe 503 con Retry-After,
    #   para que los streams no agoten los hilos que atienden /cycles y las demás rutas.
    def stream
      return render_streams_busy unless self.class.acquire_stream_slot

      slot_taken = true
      ticket_data = FeedTicket.consume!(params[:ticket])

      unless ticket_data
        return render json: {
          error: 'INVALID_OR_EXPIRED_TICKET',
          detail: 'El ticket SSE es inválido, ya fue utilizado o expiró (TTL 30s).'
        }, status: :unauthorized
      end

      response.headers['Content-Type']      = 'text/event-stream'
      response.headers['Cache-Control']     = 'no-cache'
      response.headers['X-Accel-Buffering'] = 'no'

      deadline = monotonic_now + self.class.stream_max_seconds
      last_id = (request.headers['Last-Event-ID'] || params[:lastEventId]).to_i
      sse = SSE.new(response.stream, retry: RETRY_MS)

      # La primera escritura envía los headers (Live los manda con el primer byte): sin esto, un
      # stream sin eventos no respondía nada hasta el primer heartbeat.
      response.stream.write("retry: #{RETRY_MS}\n\n")

      # 1. Re-enviar eventos perdidos desde Last-Event-ID (o últimos 20 si es primera conexión)
      initial_events = if last_id.positive?
                         FeedEvent.since_id(last_id).limit(100)
                       else
                         FeedEvent.recent(20).reverse
                       end

      initial_events.each do |ev|
        sse.write(ev.to_sse_json, id: ev.id, event: ev.event_type)
        last_id = ev.id
      end

      # 2. Loop en vivo hasta el tiempo máximo. El heartbeat también sirve para notar pronto un
      #    cliente que se fue: la escritura siguiente a la desconexión levanta ClientDisconnected.
      last_write = monotonic_now
      while (remaining = deadline - monotonic_now).positive?
        new_events = FeedEvent.since_id(last_id).limit(50).to_a

        if new_events.any?
          new_events.each do |ev|
            sse.write(ev.to_sse_json, id: ev.id, event: ev.event_type)
            last_id = ev.id
          end
          last_write = monotonic_now
        elsif monotonic_now - last_write >= HEARTBEAT_SECONDS
          response.stream.write(": heartbeat #{Time.current.iso8601}\n\n")
          last_write = monotonic_now
        end

        # Sin conexión a la base mientras duerme
        release_db_connection
        sleep [POLL_SECONDS, remaining].min
      end
    rescue ActionController::Live::ClientDisconnected, IOError, Errno::EPIPE, Errno::ECONNRESET
      # El cliente se fue: se termina sin seguir consultando la base
    ensure
      begin
        sse&.close
      rescue StandardError
        nil
      end
      release_db_connection
      self.class.release_stream_slot if slot_taken
    end

    RETRY_MS = 3000
    POLL_SECONDS = 1.5
    HEARTBEAT_SECONDS = 5

    @open_streams = Concurrent::AtomicFixnum.new(0)

    class << self
      def stream_max_seconds
        ENV.fetch('SSE_MAX_SECONDS', 25).to_f
      end

      # Por defecto, la mitad de los hilos de Puma (al menos 1): la otra mitad queda para el resto.
      def max_streams
        ENV.fetch('SSE_MAX_STREAMS') { [ENV.fetch('RAILS_MAX_THREADS', 3).to_i / 2, 1].max }.to_i
      end

      def open_streams
        @open_streams.value
      end

      def acquire_stream_slot
        loop do
          current = @open_streams.value
          return false if current >= max_streams
          return true if @open_streams.compare_and_set(current, current + 1)
        end
      end

      def release_stream_slot
        @open_streams.decrement
      end
    end

    private

    def render_streams_busy
      response.headers['Retry-After'] = '5'
      render json: {
        error: 'TOO_MANY_STREAMS',
        detail: 'Hay demasiados streams abiertos; reintente en unos segundos.'
      }, status: :service_unavailable
    end

    # El stream corre en un hilo propio de Live: se devuelve su conexión al pool apenas no la usa.
    def release_db_connection
      ActiveRecord::Base.connection_handler.clear_active_connections!
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
end
