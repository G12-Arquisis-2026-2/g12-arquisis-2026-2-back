# Índices para GET /cycles (solo índices, sin cambios de datos). CONCURRENTLY para no bloquear las
# tablas en producción mientras se crean.
class AddCyclesHistoryIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    # Historial ordenado por validUntil y paginación con before.
    add_index :cycles, [:valid_until, :id], algorithm: :concurrently, if_not_exists: true

    # imbalanceSettlement: audit_logs no tenía índices y se recorría completa por cada ciclo.
    add_index :audit_logs, "(raw_payload ->> 'cycleId'), created_at",
              name: "index_audit_logs_imbalance_settlement_on_cycle_id",
              where: "event_type = 'IMBALANCE_SETTLEMENT'",
              algorithm: :concurrently, if_not_exists: true

    # finalBalances.energy: el NOT EXISTS busca el transfer que paga cada give por becauseOf.
    add_index :transactions, "(raw_data -> 'data' ->> 'becauseOf')",
              name: "index_transactions_transfer_on_because_of",
              where: "operation_type = 'transfer'",
              algorithm: :concurrently, if_not_exists: true
  end
end
