# Marca durable para dejar de comprar en un ciclo: la pone un swap-rejected INSUFFICIENT_ASSET
# de nuestro accept y la respeta MarketCycleJob (ver MarketSwapEventService#halt_buying).
class AddBuyHaltToCycles < ActiveRecord::Migration[8.1]
  def change
    add_column :cycles, :buy_halted_at, :datetime
    add_column :cycles, :buy_halt_reason, :string
  end
end
