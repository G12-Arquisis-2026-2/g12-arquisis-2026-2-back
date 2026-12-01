# Plazo (expiresAt) de la propuesta de swap que hacemos al aceptar un bid de venta.
#
# El contrato v3.0.2 dice que la wallet acepta a lo sumo 60 s desde la petición
# (energyshark-contracts/schemas/wallet/propose-swap-request.schema.json:20), así que no
# conviene subir SWAP_EXPIRES_SECONDS sobre 60 sin confirmar antes que la wallet lo admite.
module SwapExpiry
  DEFAULT_SECONDS = 60
  # La propuesta vence al menos 30 s antes del cierre, para que la saga alcance a compensar.
  CLOSE_MARGIN = 30.seconds
  # Con menos plazo que esto el comprador no alcanza a aceptar: se rechaza el bid (MARKET_CLOSED).
  MIN_WINDOW = 20.seconds

  def self.seconds
    Integer(ENV.fetch("SWAP_EXPIRES_SECONDS", DEFAULT_SECONDS))
  end

  # Devuelve el expiresAt, o nil si no queda plazo suficiente antes del cierre.
  def self.for(cycle, now: Time.current)
    expires_at = [now + seconds, cycle.closes_at&.-(CLOSE_MARGIN)].compact.min
    expires_at if expires_at - now >= MIN_WINDOW
  end
end
