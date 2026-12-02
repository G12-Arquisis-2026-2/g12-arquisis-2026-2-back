class AddReconciliationDetailsToCycles < ActiveRecord::Migration[8.1]
  def change
    add_column :cycles, :reconciliation_details, :jsonb, null: false, default: {}
  end
end
