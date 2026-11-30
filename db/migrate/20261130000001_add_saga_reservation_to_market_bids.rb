class AddSagaReservationToMarketBids < ActiveRecord::Migration[8.1]
  def change
    add_column :market_bids, :saga_reservation, :jsonb, null: false, default: {}
  end
end
