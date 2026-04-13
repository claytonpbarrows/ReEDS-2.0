"""
SimulationSequence — multi-year sequential solve orchestrator for ReEDS.jl.

Analogous to `PowerSimulations.SimulationSequence`.  Manages:
  - Year-by-year DecisionModel build/solve lifecycle
  - Stress-period iteration (mirrors d_solve_iterate.py)
  - Augur / PRAS reliability assessment subprocess
  - Capacity credit updates between iterations
  - MGA run (if Sw_MGA == 1, after final year)
  - Combined output assembly across all years

Stress-period convergence (per year):
  1. Solve investment model
  2. Run Augur → PRAS → identify stress periods
  3. If new stress periods found and iter < max, add them and re-solve
  4. Else break (converged or max iterations reached)

File layout expected by Augur (matches d_solve_iterate.py conventions):
  <case_path>/
    inputs_case/stress<year>i<iter>/   — stress-period sub-inputs
    ReEDS_Augur/augur_data/            — Augur intermediate files
    outputs/<year>/                    — per-year solution CSVs
"""

using Logging, Dates, CSV, DataFrames

# ─────────────────────────────────────────────────────────────────────────────
# SimulationSequence struct
# ─────────────────────────────────────────────────────────────────────────────

struct SimulationSequence
    system::ReEDSSystem
    template::ProblemTemplate
    output_dir::String
    max_stress_iterations::Int
    run_pcm::Bool
    run_mga::Bool
    mga_n_runs::Int
    keep_iteration_files::Bool
end

function SimulationSequence(sys::ReEDSSystem, tmpl::ProblemTemplate;
                             output_dir::String         = "outputs",
                             max_stress_iterations::Int = switches(sys).Sw_PRM_StressIterateMax,
                             run_pcm::Bool              = switches(sys).Sw_PCM == 1,
                             run_mga::Bool              = switches(sys).Sw_MGA == 1,
                             mga_n_runs::Int            = 4,
                             keep_iteration_files::Bool = false)
    return SimulationSequence(sys, tmpl, output_dir,
                               max_stress_iterations,
                               run_pcm, run_mga, mga_n_runs,
                               keep_iteration_files)
end

# ─────────────────────────────────────────────────────────────────────────────
# Main run loop
# ─────────────────────────────────────────────────────────────────────────────

"""
    run!(seq::SimulationSequence) → Dict{Int, Symbol}

Execute all model years sequentially.  Returns year → status mapping.
"""
function run!(seq::SimulationSequence)::Dict{Int,Symbol}
    sys     = seq.system
    tmpl    = seq.template
    years   = model_years(sys)
    sw      = switches(sys)
    statuses = Dict{Int,Symbol}()

    mkpath(seq.output_dir)
    log_path = joinpath(seq.output_dir, "reeds_run.log")
    @info "Starting ReEDS simulation" n_years=length(years) output_dir=seq.output_dir

    t_prev        = nothing
    captran_prev  = Dict{Tuple{Symbol,Symbol,Symbol},Float64}()
    cap_vin_prev  = Dict{Tuple{Symbol,Symbol,Symbol},Float64}()
    cap_stor_prev = Dict{Tuple{Symbol,Symbol,Symbol},Float64}()

    for (idx, t) in enumerate(years)
        @info "━━━ Model year $t ($(idx)/$(length(years))) ━━━"
        year_dir = joinpath(seq.output_dir, string(t))
        mkpath(year_dir)

        status, captran_prev, cap_vin_prev, cap_stor_prev =
            _solve_year!(seq, t, t_prev, year_dir, captran_prev, cap_vin_prev, cap_stor_prev)
        statuses[t] = status
        t_prev = status == :optimal ? t : t_prev

        _log_year_status(log_path, t, status)

        # Clean up intermediate g00-equivalent restart files unless requested
        seq.keep_iteration_files || _cleanup_stress_files(sys.case_path, t, sw)
    end

    # ── MGA phase (after all years optimal) ──────────────────────────────────
    if seq.run_mga && all(==(  :optimal), values(statuses))
        @info "Running MGA sequence…"
        _run_mga_phase!(seq, years[end])
    end

    # ── Combined outputs ──────────────────────────────────────────────────────
    write_combined_outputs(seq.output_dir,
                            Dict(t => joinpath(seq.output_dir, string(t))
                                 for t in years if get(statuses, t, :error) == :optimal))

    n_ok = count(==(  :optimal), values(statuses))
    @info "Simulation complete" optimal=n_ok failed=length(statuses)-n_ok
    return statuses
end

# ─────────────────────────────────────────────────────────────────────────────
# Single-year solve with stress-period iteration
# ─────────────────────────────────────────────────────────────────────────────

function _solve_year!(seq::SimulationSequence, t::Int,
                       t_prev::Union{Int,Nothing}, year_dir::String,
                       captran_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64},
                       cap_vin_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64},
                       cap_stor_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64})::Tuple{Symbol,Dict{Tuple{Symbol,Symbol,Symbol},Float64},Dict{Tuple{Symbol,Symbol,Symbol},Float64},Dict{Tuple{Symbol,Symbol,Symbol},Float64}}
    sys  = seq.system
    sw   = switches(sys)
    tmpl = seq.template

    temporal = load_temporal_resolution(sys.case_path)
    status   = :not_solved
    last_dm  = nothing

    for iter in 0:(seq.max_stress_iterations - 1)
        @info "  Stress iteration $iter"

        # Load temporal data, injecting any stress periods from prior Augur run
        td = _load_td_with_stress(sys, t, iter, temporal)

        dm = DecisionModel(sys, tmpl, t; t_prev=t_prev,
                           captran_prev_gw=captran_prev_gw,
                           cap_vin_prev_gw=copy(cap_vin_prev_gw),
                           cap_stor_prev_gw=copy(cap_stor_prev_gw))
        build!(dm, td)
        status = solve!(dm)
        last_dm = dm
        status == :optimal || break

        # Optional PCM dispatch phase
        if seq.run_pcm
            pcm_status = solve_pcm!(dm, td)
            pcm_status != :optimal &&
                @warn "PCM solve returned $pcm_status for year $t iteration $iter"
        end

        write_results!(dm, year_dir)
        _write_iter_metadata(year_dir, t, iter, dm.solve_time_s,
                              dm.pcm_solve_time_s, dm.objective_value)

        # Run Augur reliability assessment
        skip_augur = (sw.Sw_PRM_CapCredit == 0) ||
                     (sw.Sw_SkipAugurYear > 0 && t >= sw.Sw_SkipAugurYear)
        if skip_augur
            @info "  Augur skipped for year $t"
            break
        end

        next_iter = iter + 1
        new_stress = _run_augur(sys, t, iter, year_dir, dm)

        if isempty(new_stress)
            @info "  Reliability converged at iteration $iter"
            break
        elseif next_iter >= seq.max_stress_iterations
            @warn "  Max iterations ($( seq.max_stress_iterations)) reached without convergence"
            break
        else
            @info "  $(length(new_stress)) new stress periods — iterating"
            _write_stress_periods(sys.case_path, t, next_iter, new_stress)
        end
    end

    new_captran  = (status == :optimal && !isnothing(last_dm)) ?
                   last_dm.captran_prev_gw : captran_prev_gw
    new_cap_vin  = (status == :optimal && !isnothing(last_dm)) ?
                   last_dm.cap_vin_prev_gw : cap_vin_prev_gw
    new_cap_stor = (status == :optimal && !isnothing(last_dm)) ?
                   last_dm.cap_stor_prev_gw : cap_stor_prev_gw
    return status, new_captran, new_cap_vin, new_cap_stor
end

# ─────────────────────────────────────────────────────────────────────────────
# Temporal data loader with stress-period injection
# ─────────────────────────────────────────────────────────────────────────────

"""
Load YearTemporalData for year `t`, merging any stress periods from
`inputs_case/stress{t}i{iter}/` if present (mirrors GAMS stress period loading).
"""
function _load_td_with_stress(sys::ReEDSSystem, t::Int, iter::Int,
                               base_temporal::TemporalResolution)::YearTemporalData
    cp         = sys.case_path
    stress_dir = joinpath(cp, "stress$(t)i$(iter)")

    temporal = if isdir(stress_dir) && iter > 0
        @info "  Loading stress periods from $stress_dir"
        load_temporal_with_stress(cp, stress_dir, base_temporal)
    else
        base_temporal
    end

    load  = load_hourly_load(cp, t, temporal)
    cfs   = load_capacity_factors(cp, t, temporal)
    hydro = load_hydro_cfs(cp, t, temporal)
    sps   = _read_stress_period_list(stress_dir)

    return YearTemporalData(t, temporal, load, cfs, hydro, sps)
end

"""
Extend `base_temporal` with stress-period hours from `stress_dir/period_szn.csv`.
Returns a new TemporalResolution that includes the extra hours.
"""
function load_temporal_with_stress(case_path::String, stress_dir::String,
                                    base::TemporalResolution)::TemporalResolution
    period_file = joinpath(stress_dir, "period_szn.csv")
    isfile(period_file) || return base

    df = CSV.read(period_file, DataFrame)
    # Each row = one representative stress period with its season label
    extra_seasons = [Symbol(r.season) for r in eachrow(df)]
    n_extra       = length(extra_seasons)
    n_extra == 0  && return base

    # Stress periods are appended after representative periods.
    # Weight = 0 for planning; they affect reliability assessment, not cost.
    new_season   = vcat(base.season,    extra_seasons)
    new_month    = vcat(base.month,     fill(0, n_extra))
    new_hour_of_day = vcat(base.hour_of_day, fill(0, n_extra))
    new_weight   = vcat(base.weight,    fill(0.0, n_extra))

    return TemporalResolution(new_season, new_month, new_hour_of_day, new_weight)
end

function _read_stress_period_list(stress_dir::String)::Vector{StressPeriod}
    isdir(stress_dir) || return StressPeriod[]
    f = joinpath(stress_dir, "period_szn.csv")
    isfile(f) || return StressPeriod[]
    df = CSV.read(f, DataFrame)
    sps = StressPeriod[]
    for (i, row) in enumerate(eachrow(df))
        push!(sps, StressPeriod(
            0, i,
            collect(hasproperty(row, :h) ? (row.h:row.h) : (1:1)),
            hasproperty(row, :year) ? Int(row.year) : 0,
            hasproperty(row, :peak_net_load_gw) ? Float64(row.peak_net_load_gw) : 0.0,
        ))
    end
    return sps
end

# ─────────────────────────────────────────────────────────────────────────────
# Augur / PRAS reliability bridge
# ─────────────────────────────────────────────────────────────────────────────

"""
    _run_augur(sys, t, iter, year_dir, dm) → Vector{StressPeriod}

Run the Augur reliability assessment for solve year `t` at iteration `iter`.

Writes intermediate data to `<case_path>/ReEDS_Augur/augur_data/` and reads
back any new stress periods identified for the next iteration.

Calls `Augur.main()` if the Julia Augur module is available in the case path;
otherwise falls back to the Python Augur CLI.
"""
function _run_augur(sys::ReEDSSystem, t::Int, iter::Int,
                    year_dir::String, dm::DecisionModel)::Vector{StressPeriod}
    cp = sys.case_path

    # ── Write ReEDS solution to Augur data directory ──────────────────────────
    augur_dir = joinpath(cp, "..", "ReEDS_Augur", "augur_data")
    mkpath(augur_dir)
    _write_augur_inputs(augur_dir, t, iter, dm)

    # ── Try Julia-native Augur first ──────────────────────────────────────────
    augur_jl = joinpath(cp, "..", "ReEDS_Augur", "augur_main.jl")
    if isfile(augur_jl)
        return _run_augur_julia(augur_jl, sys, t, iter, augur_dir, year_dir)
    end

    # ── Fall back to Python Augur (Augur.py) ──────────────────────────────────
    augur_py = joinpath(cp, "..", "Augur.py")
    if isfile(augur_py)
        return _run_augur_python(augur_py, sys, t, iter, augur_dir)
    end

    @warn "No Augur implementation found; skipping reliability assessment"
    return StressPeriod[]
end

"""Write solution variables needed by Augur to `augur_dir`."""
function _write_augur_inputs(augur_dir::String, t::Int, iter::Int,
                              dm::DecisionModel)
    # Capacity by technology and region
    cap_rows = NamedTuple[]
    for ivr in axes(dm.vars.CAP, 1)
        name, v, area = ivr
        val = JuMP.value(dm.vars.CAP[ivr, t])
        val > 1e-6 || continue
        push!(cap_rows, (; tech=name, vintage=v, r=area, year=t,
                           cap_gw=round(val; digits=6)))
    end
    CSV.write(joinpath(augur_dir, "cap_$(t)i$(iter).csv"), DataFrame(cap_rows))

    # Hourly generation (for stress-period identification)
    if !isnothing(dm.pcm_vars) && dm.pcm_status == :optimal
        gen_rows = NamedTuple[]
        for ivr in axes(dm.pcm_vars.GEN, 1)
            name, v, area = ivr
            for h in axes(dm.pcm_vars.GEN, 2)
                val = JuMP.value(dm.pcm_vars.GEN[ivr, h])
                val > 1e-6 || continue
                push!(gen_rows, (; tech=name, r=area, h=h,
                                   gen_gw=round(val; digits=6)))
            end
        end
        CSV.write(joinpath(augur_dir, "gen_h_$(t)i$(iter).csv"), DataFrame(gen_rows))
    end
end

"""Run Augur via the Julia module at `augur_jl`."""
function _run_augur_julia(augur_jl::String, sys::ReEDSSystem, t::Int, iter::Int,
                           augur_dir::String, year_dir::String)::Vector{StressPeriod}
    pras_script = joinpath(dirname(augur_jl), "run_pras.jl")
    isfile(pras_script) || return StressPeriod[]

    sw = switches(sys)
    cmd = `$(Base.julia_cmd()) --project=$(dirname(sys.case_path))
              $pras_script
              --reeds_path=$(dirname(sys.case_path))
              --reedscase=$(basename(sys.case_path))
              --solve_year=$t
              --iteration=$iter
              --samples=$(sw.pras_samples)
              --overwrite=1`
    @info "  Running PRAS: $cmd"
    try
        result = run(ignorestatus(cmd))
        result.exitcode != 0 &&
            @warn "PRAS exited with code $(result.exitcode)"
    catch e
        @warn "Could not spawn PRAS ($(typeof(e))): $e"
    end

    return _read_new_stress_periods(sys.case_path, t, iter + 1)
end

"""Run Augur via the Python CLI."""
function _run_augur_python(augur_py::String, sys::ReEDSSystem,
                            t::Int, iter::Int, augur_dir::String)::Vector{StressPeriod}
    cp   = sys.case_path
    root = dirname(cp)
    py   = get(ENV, "PYTHON", "python")

    cmd = `$py $augur_py
             --casepath $cp
             --t $t
             --iteration $iter`
    @info "  Running Python Augur: $cmd"
    try
        result = run(ignorestatus(cmd))
        result.exitcode != 0 &&
            @warn "Augur.py exited with $(result.exitcode)"
    catch e
        @warn "Could not spawn Augur.py ($(typeof(e))): $e"
    end

    return _read_new_stress_periods(cp, t, iter + 1)
end

"""Read stress periods written by Augur for the next iteration."""
function _read_new_stress_periods(case_path::String, t::Int,
                                   next_iter::Int)::Vector{StressPeriod}
    stress_dir = joinpath(case_path, "stress$(t)i$(next_iter)")
    isdir(stress_dir) || return StressPeriod[]
    return _read_stress_period_list(stress_dir)
end

"""Write stress periods to `inputs_case/stress{t}i{iter}/period_szn.csv`."""
function _write_stress_periods(case_path::String, t::Int, iter::Int,
                                sps::Vector{StressPeriod})
    out_dir = joinpath(case_path, "stress$(t)i$(iter)")
    mkpath(out_dir)
    rows = [(; period_id=sp.period_id,
               season=sp.representative_szn,
               peak_net_load_gw=sp.peak_net_load_gw,
               year=sp.weather_year) for sp in sps]
    CSV.write(joinpath(out_dir, "period_szn.csv"), DataFrame(rows))
end

# ─────────────────────────────────────────────────────────────────────────────
# MGA phase
# ─────────────────────────────────────────────────────────────────────────────

function _run_mga_phase!(seq::SimulationSequence, final_year::Int)
    sys  = seq.system
    tmpl = seq.template
    td   = _load_td_with_stress(sys, final_year, 0,
                                  load_temporal_resolution(sys.case_path))
    mga_dir = joinpath(seq.output_dir, "mga")
    mkpath(mga_dir)
    results = run_mga_sequence(sys, tmpl, final_year, td, seq.mga_n_runs;
                                out_dir=mga_dir)
    @info "MGA complete: $(count(r -> r.solve_status == :optimal, results)) / $(length(results)) optimal"
end

# ─────────────────────────────────────────────────────────────────────────────
# Metadata and cleanup
# ─────────────────────────────────────────────────────────────────────────────

function _write_iter_metadata(year_dir::String, t::Int, iter::Int,
                               inv_time::Float64, pcm_time::Float64, obj::Float64)
    meta = [(; year=t, iteration=iter,
               inv_solve_s=round(inv_time; digits=2),
               pcm_solve_s=round(pcm_time; digits=2),
               objective_M=round(obj; digits=4),
               timestamp=string(now()))]
    path = joinpath(year_dir, "solve_metadata.csv")
    if isfile(path)
        existing = CSV.read(path, DataFrame)
        CSV.write(path, vcat(existing, DataFrame(meta)))
    else
        CSV.write(path, DataFrame(meta))
    end
end

function _log_year_status(log_path::String, t::Int, status::Symbol)
    open(log_path, "a") do io
        println(io, "$(now()) | year=$t | status=$status")
    end
end

function _cleanup_stress_files(case_path::String, t::Int, sw::ModelSwitches)
    sw.Sw_PRM_CapCredit == 0 && return
    # Remove stress directories from previous iterations (keep final only)
    for iter in 0:(sw.Sw_PRM_StressIterateMax - 2)
        d = joinpath(case_path, "stress$(t)i$(iter)")
        isdir(d) && rm(d; recursive=true, force=true)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Convenience entry point
# ─────────────────────────────────────────────────────────────────────────────

"""
    simulate(case_path; output_dir, kwargs...) → Dict{Int, Symbol}

High-level entry point: load system, build template, run.

```julia
using ReEDS
simulate("/path/to/inputs_case"; output_dir="outputs")
```
"""
function simulate(case_path::String;
                  output_dir::String = joinpath(case_path, "..", "outputs"),
                  kwargs...)
    # Validate that case_path is a preprocessed inputs_case/ directory
    if !isdir(case_path)
        if isfile(case_path) && endswith(case_path, ".csv")
            error("""
simulate() expects a preprocessed inputs_case/ directory, not a CSV file.

To generate an inputs_case/ directory from your cases_*.csv file, run the
Python input_processing pipeline first:

    conda activate reeds2
    python input_processing/copy_files.py cases_small.csv

Then call simulate() with the generated directory:

    simulate("path/to/inputs_case"; output_dir="outputs")
""")
        else
            error("simulate(): path does not exist or is not a directory: $case_path")
        end
    end
    if !isfile(joinpath(case_path, "switches.csv")) &&
       !isfile(joinpath(case_path, "scalars.csv"))
        error("""
simulate(): '$case_path' does not appear to be a valid inputs_case/ directory.
Expected to find switches.csv or scalars.csv inside it.
Run the Python input_processing pipeline to generate a valid inputs_case/ directory.
""")
    end
    sys  = load_system(case_path)
    tmpl = ProblemTemplate(sys)
    seq  = SimulationSequence(sys, tmpl; output_dir=output_dir, kwargs...)
    return run!(seq)
end
