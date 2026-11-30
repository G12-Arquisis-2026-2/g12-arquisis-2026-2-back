require "aws-sdk-secretsmanager"
require "timeout"

class SagaReservationSecret
  CACHE_TTL_SECONDS = 300
  OPEN_TIMEOUT_SECONDS = 2
  READ_TIMEOUT_SECONDS = 3

  class Unavailable < StandardError; end

  @mutex = Mutex.new

  def self.fetch
    @mutex.synchronize do
      return @value if @value && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @expires_at

      secret_id = ENV["SAGA_RESERVATION_SECRET_ID"].to_s
      raise Unavailable, "SAGA_RESERVATION_SECRET_ID no está configurado" if secret_id.empty?

      value = client.get_secret_value(secret_id: secret_id).secret_string
      raise Unavailable, "El secreto de reservas no contiene SecretString" if value.to_s.empty?

      @value = value
      @expires_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CACHE_TTL_SECONDS
    end
  rescue Aws::SecretsManager::Errors::ServiceError, Seahorse::Client::NetworkingError, Timeout::Error => e
    raise Unavailable, "Secrets Manager no disponible: #{e.class.name}"
  end

  def self.reset_cache!
    @mutex.synchronize do
      @value = nil
      @expires_at = nil
    end
  end

  def self.client
    region = ENV["AWS_REGION"].to_s
    raise Unavailable, "AWS_REGION no está configurado" if region.empty?

    @client ||= Aws::SecretsManager::Client.new(
      region: region,
      http_open_timeout: OPEN_TIMEOUT_SECONDS,
      http_read_timeout: READ_TIMEOUT_SECONDS,
      retry_limit: 0
    )
  end
  private_class_method :client
end
