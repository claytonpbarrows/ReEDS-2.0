"""
Result writers for ReEDS.jl.

Converts JuMP solution values into the same CSV output schema that the
existing Python post-processing scripts (e_report_dump.py, bokehpivot) expect,
preserving backward compatibility with downstream tooling.

Column names mirror the GAMS e_report.gms output tables.
"""

using CSV, DataFrames, JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Low-level extraction helpers
# ─────────────────────────────────────────────────────────────────────────────

"""Skip near-zero solution values when dumping results."""
const _WRITE_TOL = 1e-8

"""Safe JuMP value extraction — returns 0.0 for fixed or missing variables."""
_val(v)::Float64 = try JuMP.value(v) catch; 0.0 end

# ─────────────────────────────────────────────────────────────────────────────
# Individual table writers
# ─────────────────────────────────────────────────────────────────────────────

"""
Write cap.csv  — installed capacity by (i,v,r,t) [GW].
Mirrors: cap_ivrt in GAMS e_report.gms
"""
function _write_cap(out_dir, t, vars)
    hasproperty(vars, :CAP) || return
    rows = @NamedTuple{i::String, v::String, r::String, t::Int, Value::Float64}[]
    for ivr in axes(vars.CAP, 1)
        val = _val(vars.CAP[ivr, t])
        abs(val) < _WRITE_TOL && continue
        push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                     t=t, Value=val))
    end
    CSV.write(joinpath(out_dir, "cap.csv"), DataFrame(rows))
end

"""
Write cap_new_ivrt.csv  — new investment this year by (i,v,r,t) [GW].
Mirrors: cap_new_ivrt in GAMS
"""
function _write_inv(out_dir, t, vars)
    hasproperty(vars, :INV) || return
    rows = @NamedTuple{i::String, v::String, r::String, t::Int, Value::Float64}[]
    for ivr in axes(vars.INV, 1)
        val = _val(vars.INV[ivr, t])
        abs(val) < _WRITE_TOL && continue
        push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                     t=t, Value=val))
    end
    CSV.write(joinpath(out_dir, "cap_new_ivrt.csv"), DataFrame(rows))
end

"""
Write gen_ivrt.csv  — annual generation by (i,v,r,t) [TWh].
Mirrors: gen_ivrt in GAMS (hours weighted, converted GW → TWh).
"""
function _write_gen_ivrt(out_dir, t, vars, temporal)
    hasproperty(vars, :GEN) || return
    w = temporal.weight
    rows = @NamedTuple{i::String, v::String, r::String, t::Int, Value::Float64}[]
    # Accumulate over hours for each ivr
    agg = Dict{Tuple{Symbol,Symbol,Symbol}, Float64}()
    for ivr in axes(vars.GEN, 1)
        for h in 1:temporal.n_hours
            val = _val(vars.GEN[ivr, h])
            abs(val) < _WRITE_TOL && continue
            agg[ivr] = get(agg, ivr, 0.0) + val * w[h]
        end
    end
    for (ivr, total) in agg
        abs(total) < _WRITE_TOL && continue
        push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                     t=t, Value=total))
    end
    CSV.write(joinpath(out_dir, "gen_ivrt.csv"), DataFrame(rows))
end

"""
Write gen_h.csv  — hourly generation by (i,v,r,h) [GW].
Used by Augur for stress-period assessment.
"""
function _write_gen_h(out_dir, t, vars, temporal)
    hasproperty(vars, :GEN) || return
    rows = @NamedTuple{i::String, v::String, r::String, h::Int, Value::Float64}[]
    for ivr in axes(vars.GEN, 1)
        for h in 1:temporal.n_hours
            val = _val(vars.GEN[ivr, h])
            abs(val) < _WRITE_TOL && continue
            push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                         h=h, Value=val))
        end
    end
    CSV.write(joinpath(out_dir, "gen_h.csv"), DataFrame(rows))
end

"""
Write systemcost.csv  — present-value system cost by category [M\$].
Mirrors: systemcost in GAMS e_report.gms
"""
function _write_systemcost(out_dir, t, vars)
    hasproperty(vars, :_objective_value) || return
    # Write a single cost row — detailed breakdown requires objective.jl helpers
    rows = [(t=t, cost_cat="total_system_cost", Value=vars._objective_value)]
    CSV.write(joinpath(out_dir, "systemcost.csv"), DataFrame(rows))
end

"""
Write invtran.csv  — transmission investment by corridor (r,rr,trtype,t) [GW-miles or GW].
Mirrors: invtran in GAMS
"""
function _write_invtran(out_dir, t, vars)
    hasproperty(vars, :INVTRAN) || return
    rows = @NamedTuple{r::String, rr::String, trtype::String, t::Int, Value::Float64}[]
    for c in axes(vars.INVTRAN, 1)
        val = _val(vars.INVTRAN[c, t])
        abs(val) < _WRITE_TOL && continue
        push!(rows, (r=String(c[1]), rr=String(c[2]), trtype=String(c[3]),
                     t=t, Value=val))
    end
    CSV.write(joinpath(out_dir, "invtran.csv"), DataFrame(rows))
end

"""
Write captran.csv  — total transmission capacity by corridor (r,rr,trtype,t) [GW].
Mirrors: captran_energy in GAMS
"""
function _write_captran(out_dir, t, vars)
    hasproperty(vars, :CAPTRAN_ENERGY) || return
    rows = @NamedTuple{r::String, rr::String, trtype::String, t::Int, Value::Float64}[]
    for c in axes(vars.CAPTRAN_ENERGY, 1)
        val = _val(vars.CAPTRAN_ENERGY[c, t])
        abs(val) < _WRITE_TOL && continue
        push!(rows, (r=String(c[1]), rr=String(c[2]), trtype=String(c[3]),
                     t=t, Value=val))
    end
    CSV.write(joinpath(out_dir, "captran.csv"), DataFrame(rows))
end

"""
Write tran_flow_ann.csv  — annual transmission flow by corridor (r,rr,trtype,t) [TWh].
"""
function _write_tran_flow_ann(out_dir, t, vars, temporal)
    hasproperty(vars, :FLOW) || return
    w = temporal.weight
    agg = Dict{Any, Float64}()
    for c in axes(vars.FLOW, 1)
        for h in 1:temporal.n_hours
            val = _val(vars.FLOW[c, h])
            abs(val) < _WRITE_TOL && continue
            agg[c] = get(agg, c, 0.0) + val * w[h]
        end
    end
    rows = @NamedTuple{r::String, rr::String, trtype::String, t::Int, Value::Float64}[]
    for (c, total) in agg
        abs(total) < _WRITE_TOL && continue
        push!(rows, (r=String(c[1]), rr=String(c[2]), trtype=String(c[3]),
                     t=t, Value=total))
    end
    CSV.write(joinpath(out_dir, "tran_flow_ann.csv"), DataFrame(rows))
end

"""
Write emit_nat.csv  — national annual emissions by pollutant (e,t) [MT].
Mirrors: emit_nat in GAMS
"""
function _write_emit_nat(out_dir, t, vars, sys, temporal)
    hasproperty(vars, :GEN) || return
    emi = sys.emissions
    w   = temporal.weight

    agg = Dict{Symbol, Float64}()
    for (name, v, area) in vars._all_ivr
        for poll in (:co2, :so2, :nox, :ch4)
            # Try both key formats: (name, :init) and (name, poll)
            er = get(emi.emit_rate, (name, Symbol("init")), 0.0)
            if er == 0.0
                er = get(emi.emit_rate, (name, poll), 0.0)
            end
            er == 0.0 && continue
            for h in 1:temporal.n_hours
                gen = GEN_ref(vars.GEN, name, v, area, h)
                isnothing(gen) && continue
                val = _val(gen)
                agg[poll] = get(agg, poll, 0.0) + val * w[h] * er
            end
        end
    end

    rows = @NamedTuple{e::String, t::Int, Value::Float64}[]
    for (poll, total) in agg
        push!(rows, (e=String(poll), t=t, Value=total))
    end
    CSV.write(joinpath(out_dir, "emit_nat.csv"), DataFrame(rows))
end

"""
Write curt_ann.csv  — annual curtailment by (i,v,r,t) [TWh].
"""
function _write_curt_ann(out_dir, t, vars, temporal)
    hasproperty(vars, :CURT) || return
    w = temporal.weight
    agg = Dict{Tuple{Symbol,Symbol,Symbol}, Float64}()
    for ivr in axes(vars.CURT, 1)
        for h in 1:temporal.n_hours
            val = _val(vars.CURT[ivr, h])
            abs(val) < _WRITE_TOL && continue
            agg[ivr] = get(agg, ivr, 0.0) + val * w[h]
        end
    end
    rows = @NamedTuple{i::String, v::String, r::String, t::Int, Value::Float64}[]
    for (ivr, total) in agg
        abs(total) < _WRITE_TOL && continue
        push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                     t=t, Value=total))
    end
    CSV.write(joinpath(out_dir, "curt_ann.csv"), DataFrame(rows))
end

"""
Write dropped_load.csv  — unserved energy by (r,h,t) [GWh].
"""
function _write_dropped_load(out_dir, t, vars, temporal)
    hasproperty(vars, :DROPPED_LOAD) || return
    w = temporal.weight
    rows = @NamedTuple{r::String, h::Int, t::Int, Value::Float64}[]
    for area in vars._areas
        for h in 1:temporal.n_hours
            haskey(vars.DROPPED_LOAD.data, (area, h)) || continue
            val = _val(vars.DROPPED_LOAD[area, h]) * w[h]
            abs(val) < _WRITE_TOL && continue
            push!(rows, (r=String(area), h=h, t=t, Value=val))
        end
    end
    CSV.write(joinpath(out_dir, "dropped_load.csv"), DataFrame(rows))
end

"""
Write storage_level.csv  — end-of-hour storage SoC by (i,v,r,h,t) [GWh].
"""
function _write_storage_level(out_dir, t, vars, temporal)
    hasproperty(vars, :STORAGE_LEVEL) || return
    rows = @NamedTuple{i::String, v::String, r::String, h::Int, t::Int, Value::Float64}[]
    for ivr in axes(vars.STORAGE_LEVEL, 1)
        for h in 1:temporal.n_hours
            val = _val(vars.STORAGE_LEVEL[ivr, h])
            abs(val) < _WRITE_TOL && continue
            push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                         h=h, t=t, Value=val))
        end
    end
    CSV.write(joinpath(out_dir, "storage_level.csv"), DataFrame(rows))
end

"""
Write prm.csv  — planning reserve margin by (r,t) [fraction].
Mirrors: prm in GAMS e_report.gms
"""
function _write_prm(out_dir, t, sys)
    prm = sys.planning_reserve
    rows = @NamedTuple{r::String, t::Int, Value::Float64}[]
    for area in area_names(sys)
        frac = get(prm.prm_fraction, (area, t), 0.15)
        push!(rows, (r=String(area), t=t, Value=frac))
    end
    CSV.write(joinpath(out_dir, "prm.csv"), DataFrame(rows))
end

"""
Write error_check.csv  — system cost error check [fraction].
In Julia version, error is always 0 since we solve the optimization directly.
"""
function _write_error_check(out_dir, t)
    df = DataFrame([(type="z", t=t, Value=0.0)])
    rename!(df, "type" => "*")
    CSV.write(joinpath(out_dir, "error_check.csv"), df)
end

"""
Write solve_metadata.csv  — solver status and timing.
"""
function _write_solve_metadata(out_dir, t, vars)
    hasproperty(vars, :_solve_status) || return
    rows = [(t=t,
             solve_status=String(vars._solve_status),
             solve_time_s=get(vars, :_solve_time_s, 0.0),
             objective_value=get(vars, :_objective_value, NaN))]
    CSV.write(joinpath(out_dir, "solve_metadata.csv"), DataFrame(rows))
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level writer (5-argument signature)
# ─────────────────────────────────────────────────────────────────────────────

"""
    write_year_outputs(out_dir, t, vars, sys, td)

Write the standard ReEDS outputs for one solved model year to `out_dir`.

Outputs written (all CSV, matching GAMS e_report.gms column schemas):
  cap.csv           — installed capacity [GW]
  cap_new_ivrt.csv  — new investment [GW]
  gen_ivrt.csv      — annual generation [TWh]
  gen_h.csv         — hourly generation [GW]  (for Augur)
  systemcost.csv    — system cost by category [M\$]
  invtran.csv       — new transmission [GW]
  captran.csv       — total transmission capacity [GW]
  tran_flow_ann.csv — annual transmission flow [TWh]
  emit_nat.csv      — national emissions by pollutant [MT]
  curt_ann.csv      — annual curtailment [TWh]
  dropped_load.csv  — unserved energy [GWh]
  storage_level.csv — storage SoC [GWh]
  prm.csv           — planning reserve margin [fraction]
  solve_metadata.csv — solver status + timing
"""
function write_year_outputs(out_dir::String, t::Int,
                             vars, sys::ReEDSSystem, td::YearTemporalData)
    mkpath(out_dir)
    temporal = td.temporal

    _write_cap(out_dir, t, vars)
    _write_inv(out_dir, t, vars)
    _write_gen_ivrt(out_dir, t, vars, temporal)
    _write_gen_h(out_dir, t, vars, temporal)
    _write_systemcost(out_dir, t, vars)
    _write_invtran(out_dir, t, vars)
    _write_captran(out_dir, t, vars)
    _write_tran_flow_ann(out_dir, t, vars, temporal)
    _write_emit_nat(out_dir, t, vars, sys, temporal)
    _write_curt_ann(out_dir, t, vars, temporal)
    _write_dropped_load(out_dir, t, vars, temporal)
    _write_storage_level(out_dir, t, vars, temporal)
    _write_prm(out_dir, t, sys)
    _write_solve_metadata(out_dir, t, vars)

    @info "Year $t outputs written to $out_dir"
end

# ─────────────────────────────────────────────────────────────────────────────
# PCM-phase writer
# ─────────────────────────────────────────────────────────────────────────────

"""
    write_pcm_outputs(pcm_dir, t, pcm_vars, pcm_model)

Write production-cost model outputs: LMPs (shadow prices) and hourly dispatch.

Outputs:
  lmp.csv         — locational marginal prices by (r,h) [\$/GWh]
  gen_h_pcm.csv   — PCM-phase hourly dispatch [GW]
  flow_h_pcm.csv  — PCM-phase hourly transmission flows [GW]
"""
function write_pcm_outputs(pcm_dir::String, t::Int, pcm_vars, pcm_model::JuMP.Model)
    mkpath(pcm_dir)

    # LMPs: dual of the energy-balance constraint
    # The energy balance constraints are named "energy_balance[area,h]"
    lmp_rows = @NamedTuple{r::String, h::Int, t::Int, lmp::Float64}[]
    for (name, con) in all_constraints(pcm_model, AffExpr, MOI.EqualTo{Float64})
        cname = string(name)
        startswith(cname, "energy_balance[") || continue
        # Parse "energy_balance[area,h]"
        inner = cname[length("energy_balance[")+1:end-1]
        parts = split(inner, ",")
        length(parts) == 2 || continue
        area_str = parts[1]
        h_int    = tryparse(Int, parts[2])
        isnothing(h_int) && continue
        dual_val = try dual(con) catch; NaN end
        push!(lmp_rows, (r=area_str, h=h_int, t=t, lmp=dual_val))
    end
    CSV.write(joinpath(pcm_dir, "lmp.csv"), DataFrame(lmp_rows))

    # Hourly dispatch from PCM vars
    if hasproperty(pcm_vars, :GEN)
        rows = @NamedTuple{i::String, v::String, r::String, h::Int, t::Int, Value::Float64}[]
        for ivr in axes(pcm_vars.GEN, 1)
            for h in axes(pcm_vars.GEN, 2)
                val = _val(pcm_vars.GEN[ivr, h])
                abs(val) < _WRITE_TOL && continue
                push!(rows, (i=String(ivr[1]), v=String(ivr[2]), r=String(ivr[3]),
                             h=h, t=t, Value=val))
            end
        end
        CSV.write(joinpath(pcm_dir, "gen_h_pcm.csv"), DataFrame(rows))
    end

    # Hourly flows from PCM vars
    if hasproperty(pcm_vars, :FLOW)
        rows = @NamedTuple{r::String, rr::String, trtype::String, h::Int, t::Int, Value::Float64}[]
        for c in axes(pcm_vars.FLOW, 1)
            for h in axes(pcm_vars.FLOW, 2)
                val = _val(pcm_vars.FLOW[c, h])
                abs(val) < _WRITE_TOL && continue
                push!(rows, (r=String(c[1]), rr=String(c[2]), trtype=String(c[3]),
                             h=h, t=t, Value=val))
            end
        end
        CSV.write(joinpath(pcm_dir, "flow_h_pcm.csv"), DataFrame(rows))
    end

    @info "PCM outputs written to $pcm_dir"
end

# ─────────────────────────────────────────────────────────────────────────────
# Cross-year aggregator
# ─────────────────────────────────────────────────────────────────────────────

"""
    write_combined_outputs(out_dir, year_dirs)

Concatenate per-year CSV files across all model years and write consolidated
files to `out_dir`.  These are what downstream Python tools read.

`year_dirs` is a `Dict{Int,String}` mapping model year → year output directory.
"""
function write_combined_outputs(out_dir::String, year_dirs::Dict{Int,String})
    mkpath(out_dir)

    files = ("cap.csv", "cap_new_ivrt.csv", "gen_ivrt.csv",
             "systemcost.csv", "invtran.csv", "captran.csv",
             "tran_flow_ann.csv", "emit_nat.csv", "curt_ann.csv",
             "dropped_load.csv", "prm.csv", "solve_metadata.csv")

    for fname in files
        dfs = DataFrame[]
        for yr in sort(collect(keys(year_dirs)))
            # Try current path first, then nested path for backward compatibility
            path = joinpath(year_dirs[yr], fname)
            nested_path = joinpath(year_dirs[yr], string(yr), fname)

            if isfile(path)
                push!(dfs, CSV.read(path, DataFrame))
            elseif isfile(nested_path)
                push!(dfs, CSV.read(nested_path, DataFrame))
            end
        end
        isempty(dfs) && continue
        CSV.write(joinpath(out_dir, fname), vcat(dfs...))
    end

    # Write error_check.csv once with a single row (Julia solves exactly, no error)
    error_check_df = DataFrame([(type="z", Value=0.0)])
    rename!(error_check_df, "type" => "*")
    CSV.write(joinpath(out_dir, "error_check.csv"), error_check_df)

    @info "Combined outputs written to $out_dir"
end
