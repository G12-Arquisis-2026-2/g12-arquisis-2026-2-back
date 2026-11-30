# Decide qué rol pasa por las sagas de Step Functions (AD7).
# SAGA_START_ENABLED enciende las sagas en general; SAGA_SELLER_ENABLED y SAGA_BUYER_ENABLED
# (por omisión "true") permiten apagar un rol y dejarlo en el camino directo a la wallet.
module SagaFlags
  def self.seller?
    enabled? && ENV.fetch("SAGA_SELLER_ENABLED", "true") == "true"
  end

  def self.buyer?
    enabled? && ENV.fetch("SAGA_BUYER_ENABLED", "true") == "true"
  end

  def self.enabled?
    ENV["SAGA_START_ENABLED"] == "true"
  end
  private_class_method :enabled?
end
