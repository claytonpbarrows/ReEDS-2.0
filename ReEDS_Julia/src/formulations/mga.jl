"""
Modeling to Generate Alternatives (MGA) for ReEDS.jl.

Mirrors c_mga.gms.

MGA generates a family of near-optimal solutions by:
  1. Solving the cost-optimal base case (Z*)
  2. Adding a cost-envelope constraint: total cost ≤ Z* × (1 + Sw_MGA_CostDelta)
  3. Re-solving with an alternative objective (capacity, transmission, etc.)

Controlled by ModelSwitches:
  Sw_MGA            — 0 = disabled, 1 = enabled
  Sw_MGA_CostDelta  — fractional cost slack (e.g. 0.02 = allow +2% cost)
  Sw_MGA_Objective  — which alternative objective to use:
      :capacity       maximise diverse technology deployment
      :transmission   maximise transmission expansion
      :flow           maximise flow diversity across stress periods
      :co2            maximise CO₂ emissions reduction

Usage:
  1. Solve the reference model → record z_rep_inv, z_rep_op
  2. Call `add_mga_cost_envelope!(model, vars, sys, t, z_ref)`
  3. Call `set_mga_objective!(model, vars, sys, t, temporal)`
  4. Re-solve

References: c_mga.gms
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# MGA variable (the scalar objective to maximise/minimise)
# ─────────────────────────────────────────────────────────────────────────────

"""
Declare the MGA_OBJ scalar variable used as the alternative objective.
Called alongside the main variable set when Sw_MGA == 1.
"""
function declare_mga_variable!(model::JuMP.Model, sys::ReEDSSystem)
    switches(sys).Sw_MGA == 0 && return
    @variable(model, MGA_OBJ)
end

# ─────────────────────────────────────────────────────────────────────────────
# Cost-envelope constraint  (eq_MGA_CostEnvelope)
# ─────────────────────────────────────────────────────────────────────────────

"""
    add_mga_cost_envelope!(model, vars, sys, t, z_ref_inv, z_ref_op)

Add the cost-envelope constraint that keeps the MGA solution within
`Sw_MGA_CostDelta` of the reference optimal cost.

  (z_ref_inv + z_ref_op) × (1 + delta) ≥ Z_inv(t) + Z_op(t)

`z_ref_inv` and `z_ref_op` are the investment and operating cost values from
the immediately-prior cost-optimal solve (stored as model attributes).

Mirrors: eq_MGA_CostEnvelope(t) in c_mga.gms
"""
function add_mga_cost_envelope!(model::JuMP.Model, vars,
                                 sys::ReEDSSystem, t::Int,
                                 temporal::TemporalResolution,
                                 z_ref_inv::Float64, z_ref_op::Float64)
    sw = switches(sys)
    sw.Sw_MGA == 0 && return

    fin   = financials(sys, t)
    delta = sw.Sw_MGA_CostDelta
    rhs   = (z_ref_inv + z_ref_op) * (1.0 + delta)

    z_inv = investment_cost_expr(vars, sys, t)
    z_op  = operating_cost_expr(vars, sys, t, temporal)

    @constraint(model,
        rhs >= fin.pvf_capital * z_inv + fin.pvf_onm * z_op,
        base_name = "mga_envelope[$t]")
end

# ─────────────────────────────────────────────────────────────────────────────
# Alternative objective  (eq_MGA_Objective)
# ─────────────────────────────────────────────────────────────────────────────

"""
    set_mga_objective!(model, vars, sys, t, temporal)

Replace the standard cost-minimisation objective with the MGA alternative
objective specified by `Sw_MGA_Objective`.

The objective maximises diversity relative to the prior solution:
  :capacity     — Σ CAP(i,v,r,t) for technologies in MGA sub-objective set
  :transmission — Σ CAPTRAN_ENERGY(r,rr,trtype,t) for all corridors
  :flow         — Σ_{h} FLOW(r,rr,h) × w(h) for all corridors  [GWh]
  :co2          — total CO₂ captured (negative → maximise capture)

Mirrors: eq_MGA_Objective in c_mga.gms
"""
function set_mga_objective!(model::JuMP.Model, vars,
                             sys::ReEDSSystem, t::Int,
                             temporal::TemporalResolution)
    sw = switches(sys)
    sw.Sw_MGA == 0 && return

    obj_mode = sw.Sw_MGA_Objective
    w        = temporal.weight
    mga_obj  = AffExpr()

    if obj_mode == :capacity
        # Maximise deployment of technologies in the MGA sub-objective set.
        # The set is specified by Sw_MGA_TechSet in switches (defaults to all).
        tech_set = sw.Sw_MGA_TechSet   # Vector{Symbol} of tech_group tokens
        for (name, v, area) in vars._all_ivr
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            isempty(tech_set) || get_tech_group(tech) ∈ tech_set || continue
            add_to_expression!(mga_obj, vars.CAP[(name, v, area), t])
        end
        @objective(model, Max, mga_obj)

    elseif obj_mode == :transmission
        # Maximise total transmission capacity across all corridors.
        for c in vars._corridors
            add_to_expression!(mga_obj, vars.CAPTRAN_ENERGY[c, t])
        end
        @objective(model, Max, mga_obj)

    elseif obj_mode == :flow
        # Maximise total energy throughput on all transmission corridors [GWh].
        for c in vars._corridors, h in vars._hours
            add_to_expression!(mga_obj, w[h], vars.FLOW[c, h])
        end
        @objective(model, Max, mga_obj)

    elseif obj_mode == :co2
        # Minimise total process CO₂ emissions (maximise capture).
        # Proxy via fuel consumption × emission rate summed across thermal fleet.
        for (name, v, area) in vars._thermal_ivr
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            hr   = hasproperty(tech, :cost) ? tech.cost.heat_rate_mmbtu_per_gwh : 0.0
            rate = emit_rate(sys, name, :co2)   # MT CO₂ / MMBtu
            coeff = hr * rate
            coeff == 0.0 && continue
            for h in vars._hours
                gen = GEN_ref(vars.GEN, name, v, area, h)
                isnothing(gen) && continue
                add_to_expression!(mga_obj, coeff * w[h], gen)
            end
        end
        @objective(model, Min, mga_obj)   # minimise emissions = maximise capture

    else
        @warn "Unknown Sw_MGA_Objective=$(obj_mode); no MGA objective set"
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# MGA orchestration helpers (called from problem.jl / sequence.jl)
# ─────────────────────────────────────────────────────────────────────────────

"""
Struct carrying MGA run metadata.
"""
struct MGARun
    iteration::Int
    objective_mode::Symbol
    cost_delta::Float64
    z_ref_inv::Float64
    z_ref_op::Float64
    objective_value::Float64
    solve_status::Symbol
end

"""
    run_mga_sequence(sys, tmpl, t, td, n_runs; cost_delta) → Vector{MGARun}

Solve the cost-optimal base case, then generate `n_runs` MGA solutions by
cycling through the available alternative objectives.

Returns a vector of `MGARun` structs.  The caller writes each solution to
`out_dir/mga_<iteration>/`.
"""
function run_mga_sequence(sys::ReEDSSystem, tmpl::ProblemTemplate,
                           t::Int, td, n_runs::Int;
                           cost_delta::Float64 = switches(sys).Sw_MGA_CostDelta,
                           out_dir::String = "outputs")::Vector{MGARun}

    modes   = [:capacity, :transmission, :flow, :co2]
    results = MGARun[]

    # ── Step 1: cost-optimal base solve ──────────────────────────────────────
    dm_ref = DecisionModel(sys, tmpl, t)
    build!(dm_ref, td)
    solve!(dm_ref)
    dm_ref.solve_status == :optimal || error("MGA base solve failed for year $t")

    fin = financials(sys, t)
    z_ref_inv = fin.pvf_capital * JuMP.value(
        investment_cost_expr(dm_ref.vars, sys, t))
    z_ref_op  = fin.pvf_onm    * JuMP.value(
        operating_cost_expr(dm_ref.vars, sys, t, td.temporal))

    @info "MGA base solve: Z = $(round(z_ref_inv + z_ref_op; digits=2)) M\$"

    # ── Step 2: MGA iterations ────────────────────────────────────────────────
    for iter in 1:n_runs
        mode = modes[mod(iter - 1, length(modes)) + 1]
        @info "MGA iteration $iter / $n_runs (mode=$mode)"

        # Build fresh model (same structure as base)
        dm = DecisionModel(sys, tmpl, t)
        build!(dm, td)

        # Add envelope + set alternative objective
        add_mga_cost_envelope!(dm.model, dm.vars, sys, t, td.temporal,
                                z_ref_inv, z_ref_op)
        set_mga_objective!(dm.model, dm.vars, sys, t, td.temporal)

        status = solve!(dm)
        obj_v  = status == :optimal ? dm.objective_value : Inf

        push!(results, MGARun(iter, mode, cost_delta,
                               z_ref_inv, z_ref_op, obj_v, status))

        if status == :optimal
            mga_dir = joinpath(out_dir, "mga_$(iter)")
            write_results!(dm, mga_dir)
        end
    end

    return results
end

# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────

"""Return CO₂ emission rate [MT/MMBtu] for technology `name`."""
function emit_rate(sys::ReEDSSystem, name::Symbol, pollutant::Symbol)::Float64
    tech = get(sys.tech_index, String(name), nothing)
    isnothing(tech) && return 0.0
    hasproperty(tech, :emit_rate) || return 0.0
    return get(tech.emit_rate, pollutant, 0.0)
end
