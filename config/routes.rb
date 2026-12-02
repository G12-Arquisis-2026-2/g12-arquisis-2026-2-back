Rails.application.routes.draw do
  root to: 'history#index'
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Defines the root path route ("/")
  # root "posts#index"

  # Healthcheck para RNF7
  get '/healthz', to: proc { [200, {}, ['ok']] }

  # Recepción desde el connector
  post '/events', to: 'events#create'
  post '/events/rejected', to: 'events#rejected'

  # Mensajes por enviar a la central (los pide y los marca el connector)
  get  '/events/outbox',               to: 'outbox#pending'
  post '/events/outbox/claim',         to: 'outbox#claim'
  get  '/events/outbox/current-offer', to: 'outbox#current_offer'
  get  '/events/outbox/lag',           to: 'outbox#lag'
  post '/events/outbox/:id',           to: 'outbox#result'

  # Endpoints requeridos (RF1, RF2, RF3, RF4)
  get '/history', to: 'history#index'
  get '/history/:id', to: 'history#show'


  # --- ENDPOINTS E1 PARA EL FRONTEND ---

  # RF01: Historial de ciclos
  get '/cycles',     to: 'cycles#index'
  get '/cycles/current', to: 'cycles#current'
  get '/cycles/:id', to: 'cycles#show'

  # RF02: Tabla de conectividad vigente
  get '/connectivity', to: 'connectivity#index'

  # Configuración versionada de la estrategia de mercado
  get  '/market-strategy', to: 'market_strategies#show'
  put  '/market-strategy', to: 'market_strategies#update'
  patch '/market-strategy', to: 'market_strategies#update'

  # RF04: Negociaciones voluntarias (listar y proponer)
  get  '/proposals', to: 'proposals#index'

  get '/market/live', to: 'market_api#live'
  get '/market/swaps', to: 'market_api#swaps'
  get '/experiments/span', to: 'market_api#span'

  # RF05: Auditoría de anomalías (duplicados, descartes y NACKs)
  get '/audit-logs', to: 'audit_logs#index'

  namespace :api do
    namespace :v1 do
      get "ledger/:cycle_id", to: "ledger#show", as: :ledger
      get "distances", to: "distances#index", as: :distances
      get "audit-logs", to: "audit_logs#index", as: :audit_logs
    end
  end

  # RF01 - Feed de eventos en tiempo real (E3)
  post '/events/ticket', to: 'event_feed#ticket'
  get  '/events/feed',   to: 'event_feed#index'
  get  '/events/stream', to: 'event_feed#stream'
  post '/events/newrelic-webhook', to: 'new_relic_webhooks#create'

  namespace :internal do
    post 'saga/reservations/reserve', to: 'saga_reservations#reserve'
    post 'saga/reservations/compensate', to: 'saga_reservations#compensate'
    post 'saga/bid-accepted', to: 'saga_reservations#bid_accepted'
  end
end
