class CyclesController < ApplicationController
  DEFAULT_LIMIT = 30
  MAX_LIMIT = 100

  # GET /cycles (Historial de ciclos, del más reciente al más antiguo)
  #   limit:  cuántos ciclos devolver (por omisión 30, máximo 100).
  #   before: cycleId o fecha ISO 8601; devuelve solo los ciclos anteriores (para paginar, se pasa el
  #           cycleId del último ciclo recibido).
  def index
    cycles = Cycle.where.not(valid_until: nil).order(valid_until: :desc, id: :desc)
    cycles = apply_before(cycles, params[:before]) if params[:before].present?
    return if performed?

    render json: { cycles: CyclePresenter.format_many(cycles.limit(index_limit)) }, status: :ok
  end

  # GET /cycles/current (Obtiene el ciclo activo actual)
  def current
    cycle = Cycle.where.not(valid_until: nil).order(valid_until: :desc).first

    if cycle
      render json: { cycle: CyclePresenter.format(cycle) }, status: :ok
    else
      render json: { error: "NO_ACTIVE_CYCLE", detail: "No hay un ciclo registrado aún" }, status: :not_found
    end
  end

  # GET /cycles/:id (Detalle de un ciclo específico por cycle_id)
  def show
    cycle = Cycle.find_by(cycle_id: params[:id])

    if cycle
      render json: { cycle: CyclePresenter.format(cycle) }, status: :ok
    else
      render json: { error: "NOT_FOUND", detail: "Ciclo #{params[:id]} no encontrado" }, status: :not_found
    end
  end

  private

  def index_limit
    limit = params[:limit].to_i
    limit.positive? ? [limit, MAX_LIMIT].min : DEFAULT_LIMIT
  end

  def apply_before(cycles, before)
    if (anchor = Cycle.where.not(valid_until: nil).find_by(cycle_id: before))
      cycles.where("(cycles.valid_until, cycles.id) < (?, ?)", anchor.valid_until, anchor.id)
    elsif (time = parse_time(before))
      cycles.where("cycles.valid_until < ?", time)
    else
      render json: { error: "INVALID_BEFORE", detail: "before debe ser un cycleId existente o una fecha ISO 8601" },
             status: :bad_request
      cycles
    end
  end

  def parse_time(value)
    Time.iso8601(value)
  rescue ArgumentError
    nil
  end
end
