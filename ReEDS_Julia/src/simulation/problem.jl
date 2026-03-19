"""
DecisionModel — single-year JuMP optimization problem for ReEDS.jl.

Analogous to `PowerSimulations.DecisionModel`: encapsulates the JuMP model,
the associated data, and the solve logic for one model year.

Workflow:
  1. Construct `DecisionModel(sys, template, t)`
  2. Call `build!(dm, td)` to declare variables and constraints
  3. Call `solve!(dm)` to run the optimizer
  4. Optionally call `solve_pcm!(dm, td)` for the production-cost model phase
  5. Call `write_results!(dm, out_dir)` to persist outputs

PCM mode (Sw_PCM=1) mirrors d_solvepcm.gms:
  - All capacity (CAP, CAPTRAN_ENERGY) variables are fixed to the
    investment-phase solution values
  - Only operational variables (GEN, FLOW, STORAGE_*) are free
  - Solves as LP (no integer variables)
  - Provides hourly dispatch shadow prices for Augur

MGA mode (Sw_MGA=1) is handled externally via run_mga_sequence().
"""

using JuMP, HiGHS, Logging

# ─────────────────────────────────────────────────────────────────────────────
# DecisionModel struct
# ─────────────────────────────────────────────────────────────────────────────

mutable struct DecisionModel
    system::ReEDSSystem
    template::ProblemTemplate
    year::Int
    year_prev::Union{Int,Nothing}

    # JuMP internals (set by build!)
    model::Union{JuMP.Model,Nothing}
    vars::Union{NamedTuple,Nothing}
    temporal::Union{TemporalResolution,Nothing}
    year_data::Union{YearTemporalData,Nothing}

    # PCM phase model (separate JuMP.Model with capacity fixed)
    pcm_model::Union{JuMP.Model,Nothing}
    pcm_vars::Union{NamedTuple,Nothing}

    # Solve metadata
    solve_status::Symbol      # :not_built | :built | :optimal | :infeasible | :error
    solve_time_s::Float64
    objective_value::Float64

    # PCM metadata
    pcm_status::Symbol
    pcm_solve_time_s::Float64

    # Previous-year solved capacity values, used for carry-forward constraints.
    # Populated by solve! and passed in from the sequence for subsequent years.
    captran_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}
    # Previous investment-vintage capacities: (name, Symbol(yr), area) => GW built
    cap_vin_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}
    # Previous storage power capacities: (name, v, area) => CAP_STOR GW
    cap_stor_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}
end

"""Construct an unbuilt DecisionModel for model year `t`."""
function DecisionModel(sys::ReEDSSystem, tmpl::ProblemTemplate,
                       t::Int; t_prev::Union{Int,Nothing}=nothing,
                       captran_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}(),
                       cap_vin_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}(),
                       cap_stor_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}())
    return DecisionModel(sys, tmpl, t, t_prev,
                         nothing, nothing, nothing, nothing,
                         nothing, nothing,
                         :not_built, 0.0, Inf,
                         :not_run, 0.0,
                         captran_prev_gw, cap_vin_prev_gw,
                         cap_stor_prev_gw)
end

# ─────────────────────────────────────────────────────────────────────────────
# Build phase  (investment + dispatch)
# ─────────────────────────────────────────────────────────────────────────────

"""
    build!(dm::DecisionModel, td::YearTemporalData)

Declare all JuMP variables and constraints for the year.  Must be called
before `solve!`.
"""
function build!(dm::DecisionModel, td::YearTemporalData)
    sw   = switches(dm.system)
    @info "Building model for year $(dm.year)…"

    optimizer = optimizer_with_attributes(
        HiGHS.Optimizer,
        "mip_rel_gap"                  => sw.mip_gap,
        "primal_feasibility_tolerance" => DEFAULT_FEASIBILITY_TOL,
        "dual_feasibility_tolerance"   => DEFAULT_OPTIMALITY_TOL,
        "log_to_console"               => false,
    )
    dm.model     = JuMP.Model(optimizer)
    dm.temporal  = td.temporal
    dm.year_data = td

    dm.vars = declare_variables!(dm.model, dm.system, dm.year, td.temporal,
                                  dm.cap_vin_prev_gw)
    vars_with_cf = merge(dm.vars, (; _cf_params = _build_cf_params(td)))

    add_capacity_constraints!(dm.model, dm.vars, dm.system, dm.year,
                               dm.year_prev,
                               dm.cap_vin_prev_gw, dm.captran_prev_gw)
    add_dispatch_constraints!(dm.model, vars_with_cf, dm.system, dm.year,
                               td, td.temporal)
    add_transmission_constraints!(dm.model, dm.vars, dm.system, dm.year)

    if dm.template.include_storage
        add_storage_constraints!(dm.model, dm.vars, dm.system, dm.year,
                                  dm.year_prev, td.temporal, dm.cap_stor_prev_gw)
    end

    add_ancillary_constraints!(dm.model, dm.vars, dm.system, dm.year,
                                td, td.temporal)
    set_objective!(dm.model, dm.vars, dm.system, dm.year, td.temporal)

    dm.solve_status = :built
    @info "Model built: $(num_variables(dm.model)) variables, " *
          "$(num_constraints(dm.model, count_variable_in_set_constraints=false)) constraints"
end

# ─────────────────────────────────────────────────────────────────────────────
# Solve phase  (investment)
# ─────────────────────────────────────────────────────────────────────────────

"""
    solve!(dm::DecisionModel) → Symbol

Run the investment-phase optimizer and return the termination status.
"""
function solve!(dm::DecisionModel)::Symbol
    dm.solve_status == :built || error("Call build! before solve!")
    @info "Solving year $(dm.year)…"

    t0 = time()
    JuMP.optimize!(dm.model)
    dm.solve_time_s = time() - t0

    status = JuMP.termination_status(dm.model)
    @info "Solver finished in $(round(dm.solve_time_s; digits=2))s — status: $status"

    if status in (MOI.OPTIMAL, MOI.ALMOST_OPTIMAL, MOI.LOCALLY_SOLVED)
        dm.solve_status    = :optimal
        dm.objective_value = JuMP.objective_value(dm.model)
        # Persist CAPTRAN values so the next year can carry them forward
        dm.captran_prev_gw = Dict{Tuple{Symbol,Symbol,Symbol},Float64}(
            c => JuMP.value(dm.vars.CAPTRAN_ENERGY[c, dm.year])
            for c in dm.vars._corridors
        )
        # Persist this year's new investment vintages into cap_vin_prev_gw.
        # Previous vintages are already in dm.cap_vin_prev_gw (passed in);
        # add the current year's vintage capacity.
        t_sym = Symbol(dm.year)
        for (name, v, area) in dm.vars._all_ivr
            v == t_sym || continue
            val = JuMP.value(dm.vars.CAP[(name, v, area), dm.year])
            val > 0.0 && (dm.cap_vin_prev_gw[(name, v, area)] = val)
        end
        # Persist storage power capacities for all vintages so the next year's
        # add_storage_capacity_tracking! can carry them forward without
        # accessing stale JuMP variables from this model.
        dm.cap_stor_prev_gw = Dict{Tuple{Symbol,Symbol,Symbol},Float64}(
            (name, v, area) => JuMP.value(dm.vars.CAP_STOR[(name, v, area), dm.year])
            for (name, v, area) in dm.vars._storage_ivr
        )
    elseif status == MOI.INFEASIBLE
        dm.solve_status = :infeasible
        @error "Model is INFEASIBLE for year $(dm.year)"
    else
        dm.solve_status = :error
        @warn "Unexpected termination status: $status"
    end

    return dm.solve_status
end

# ─────────────────────────────────────────────────────────────────────────────
# PCM phase  (mirrors d_solvepcm.gms)
# ─────────────────────────────────────────────────────────────────────────────

"""
    solve_pcm!(dm::DecisionModel, td::YearTemporalData) → Symbol

Production-cost model phase: build a fresh LP with all capacity variables
fixed to their investment-phase values, then solve for optimal dispatch.

This provides:
  - Dual variables (LMPs) for each hour and region
  - Hourly dispatch profiles for all technologies
  - Hourly transmission flows for Augur reliability assessment

Mirrors: d_solvepcm.gms (fix CAP → d2_varfix.gms, solve as LP)
"""
function solve_pcm!(dm::DecisionModel, td::YearTemporalData)::Symbol
    dm.solve_status == :optimal || error("Run solve! before solve_pcm!")
    sw = switches(dm.system)
    @info "Building PCM (dispatch-only) model for year $(dm.year)…"

    # Build a new LP model; reuse the same optimizer but with LP settings
    optimizer = optimizer_with_attributes(
        HiGHS.Optimizer,
        "primal_feasibility_tolerance" => DEFAULT_FEASIBILITY_TOL,
        "dual_feasibility_tolerance"   => DEFAULT_OPTIMALITY_TOL,
        "log_to_console"               => false,
        "solver"                       => "ipm",  # interior-point for duals
    )
    pcm = JuMP.Model(optimizer)
    dm.pcm_model = pcm

    # Declare the same variable set
    pvars = declare_variables!(pcm, dm.system, dm.year, td.temporal)
    pvars_with_cf = merge(pvars, (; _cf_params = _build_cf_params(td)))
    dm.pcm_vars = pvars_with_cf

    # Fix all capacity variables to investment-phase values
    _fix_capacity_to_solution!(pcm, pvars, dm.vars, dm.year)

    # Dispatch constraints only (no investment/supply-curve constraints)
    add_dispatch_constraints!(pcm, pvars_with_cf, dm.system, dm.year, td, td.temporal)
    add_transmission_constraints!(pcm, pvars, dm.system, dm.year)

    if dm.template.include_storage
        add_storage_constraints!(pcm, pvars, dm.system, dm.year,
                                  dm.year_prev, td.temporal)
    end

    # Operating reserves (no PRM; capacity adequacy assessed via Augur)
    add_operating_reserve_constraints!(pcm, pvars, dm.system, dm.year, td.temporal)

    # Simple cost objective (VOM + fuel; no capital)
    _set_pcm_objective!(pcm, pvars, dm.system, dm.year, td.temporal)

    n_var = num_variables(pcm)
    n_con = num_constraints(pcm, count_variable_in_set_constraints=false)
    @info "PCM model built: $n_var variables, $n_con constraints"

    t0 = time()
    JuMP.optimize!(pcm)
    dm.pcm_solve_time_s = time() - t0

    status = JuMP.termination_status(pcm)
    @info "PCM solver: $(round(dm.pcm_solve_time_s; digits=2))s — $status"

    dm.pcm_status = status in (MOI.OPTIMAL, MOI.ALMOST_OPTIMAL) ? :optimal : :error
    return dm.pcm_status
end

"""Fix all CAP and CAPTRAN_ENERGY variables in `pcm` to values from `inv_vars`."""
function _fix_capacity_to_solution!(pcm::JuMP.Model, pvars, inv_vars, t::Int)
    cap_axis = axes(inv_vars.CAP, 1)
    for ivr in cap_axis
        val = JuMP.value(inv_vars.CAP[ivr, t])
        fix(pvars.CAP[ivr, t], val; force=true)
        fix(pvars.INV[ivr, t], 0.0; force=true)   # no new investment in PCM
    end
    tran_axis = axes(inv_vars.CAPTRAN_ENERGY, 1)
    for c in tran_axis
        val = JuMP.value(inv_vars.CAPTRAN_ENERGY[c, t])
        fix(pvars.CAPTRAN_ENERGY[c, t], val; force=true)
        fix(pvars.INVTRAN[c, t],         0.0; force=true)
    end
end

"""Dispatch-only (VOM + fuel) objective for PCM model."""
function _set_pcm_objective!(pcm::JuMP.Model, pvars,
                              sys::ReEDSSystem, t::Int,
                              temporal::TemporalResolution)
    expr = operating_cost_expr(pvars, sys, t, temporal)
    @objective(pcm, Min, expr)
end

# ─────────────────────────────────────────────────────────────────────────────
# Output phase
# ─────────────────────────────────────────────────────────────────────────────

"""
    write_results!(dm, out_dir)

Write investment-phase and (if run) PCM-phase outputs to CSV files.
"""
function write_results!(dm::DecisionModel, out_dir::String)
    dm.solve_status == :optimal || error("No optimal solution to write")

    year_dir = joinpath(out_dir, string(dm.year))
    mkpath(year_dir)

    # Investment-phase outputs
    write_year_outputs(year_dir, dm.year, dm.vars, dm.system, dm.year_data)

    # PCM-phase outputs (LMPs, hourly dispatch)
    if dm.pcm_status == :optimal
        pcm_dir = joinpath(year_dir, "pcm")
        mkpath(pcm_dir)
        write_pcm_outputs(pcm_dir, dm.year, dm.pcm_vars, dm.pcm_model)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Internal helpers
# ─────────────────────────────────────────────────────────────────────────────

function _build_cf_params(td::YearTemporalData)::Dict
    d = Dict()
    for ((tech, rc, area), prof) in td.capacity_factors
        for (h, cf) in enumerate(prof.cf)
            d[(tech, rc, area, h)] = cf
        end
    end
    return d
end
