Rails.application.config.middleware.insert_before 0, Rack::Cors do
  allow do
    # Lista de orígenes permitidos
    origins [
      # Desarrollo local (Vite/React suele correr en 5173, Next/CRA en 3000)
      'http://localhost:5173',
      'http://127.0.0.1:5173',
      'http://localhost:3000',
      'http://127.0.0.1:3000',

      # Producción: dominio oficial del frontend
      'https://app.sofiaguerrero.me',

      # Respaldo opcional para URL directa de CloudFront
      %r{\Ahttps://.*\.cloudfront\.net\z}
    ]

    resource '*',
      headers: :any,
      methods: [:get, :post, :put, :patch, :delete, :options, :head],
      credentials: false # Déjalo en false si usarás Bearer tokens estándar con Auth0/Cognito
  end
end
