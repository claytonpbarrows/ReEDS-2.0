"""
I/O layer for ReEDS.jl: reads the `inputs_case/` directory produced by the
Python input-processing pipeline and constructs a `ReEDSSystem`.

Column naming follows the ReEDS CSV conventions exactly so that no renaming
is required in the Python preprocessing scripts.
"""

using CSV, DataFrames, HDF5, JSON

# ─────────────────────────────────────────────────────────────────────────────
# Helper utilities
# ─────────────────────────────────────────────────────────────────────────────

"""Load a CSV from `dir/filename` into a DataFrame; return empty DF if missing."""
function _load_csv(dir::String, filename::String; kw...)::DataFrame
    path = joinpath(dir, filename)
    isfile(path) || (return DataFrame())
    return CSV.read(path, DataFrame; kw...)
end

"""Return the value of a scalar switch from scalars.csv (or a default)."""
function _scalar(scalars::DataFrame, name::String, default=0)
    isempty(scalars) && return default
    hasproperty(scalars, :scalar_name) || return default
    idx = findfirst(==(name), scalars.scalar_name)
    isnothing(idx) && return default
    v = scalars.scalar_value[idx]
    return tryparse(Float64, string(v)) !== nothing ? parse(Float64, string(v)) : v
end

# ─────────────────────────────────────────────────────────────────────────────
# Switch loading
# ─────────────────────────────────────────────────────────────────────────────

"""
Read scalars.csv and gswitches.txt to populate `ModelSwitches`.
"""
function load_switches(case_path::String)::ModelSwitches
    scalars = _load_csv(case_path, "scalars.csv")
    gsw     = _load_csv(case_path, "gswitches.csv")   # may not exist; that's OK

    # Merge both sources
    all_sw = isempty(scalars) ? DataFrame() : scalars
    if !isempty(gsw)
        all_sw = vcat(all_sw, gsw; cols=:union)
    end

    s(name, def=0) = _scalar(all_sw, name, def)

    return ModelSwitches(
        solver                  = :HiGHS,
        mip_gap                 = s("mip_gap", 1e-4),
        Sw_TimeTemporal         = Int(s("GSw_TimeTemporal")),
        Sw_HourlyCluster        = Int(s("GSw_HourlyCluster")),
        Sw_Transmission         = Int(s("Sw_Transmission", 1)),
        Sw_TransIntraCost       = Int(s("Sw_TransIntraCost", 1)),
        Sw_TransSquiggle        = Int(s("Sw_TransSquiggle")),
        Sw_Storage              = Int(s("Sw_Storage", 1)),
        Sw_H2                   = Int(s("Sw_H2")),
        Sw_CO2_Storage          = Int(s("Sw_CO2_Storage")),
        Sw_PRM_CapCredit        = Int(s("GSw_PRM_CapCredit", 1)),
        Sw_PRM_StressIterateMax = Int(s("GSw_PRM_StressIterateMax", 3)),
        Sw_AnnualCap            = Int(s("Sw_AnnualCap")),
        Sw_CarbonTax            = Int(s("Sw_CarbonTax")),
        Sw_RPS                  = Int(s("Sw_RPS", 1)),
        Sw_MGA                  = Int(s("Sw_MGA")),
        Sw_MGA_CostDelta        = s("Sw_MGA_CostDelta", 0.1),
        Sw_GasCurve             = Int(s("Sw_GasCurve")),
        Sw_WaterMain            = Int(s("Sw_WaterMain")),
        Sw_GrowthConstraints    = Int(s("Sw_GrowthConstraints", 1)),
        Sw_PCM                  = Int(s("Sw_PCM")),
        Sw_Incentives           = Symbol(string(s("Sw_Incentives", "ira"))),
        Sw_FinancingCost        = Symbol(string(s("Sw_FinancingCost", "default"))),
    )
end

# ─────────────────────────────────────────────────────────────────────────────
# Model years
# ─────────────────────────────────────────────────────────────────────────────

function load_model_years(case_path::String)::ModelYears
    df = _load_csv(case_path, "modeledyears.csv")
    years = sort(unique(Int.(df[!, 1])))
    return ModelYears(years)
end

# ─────────────────────────────────────────────────────────────────────────────
# Spatial hierarchy
# ─────────────────────────────────────────────────────────────────────────────

function load_hierarchy(case_path::String)::SpatialHierarchy
    df = _load_csv(case_path, "hierarchy.csv")
    # Normalise column names (case-insensitive)
    rename!(lowercase, df)
    return SpatialHierarchy(df)
end

# ─────────────────────────────────────────────────────────────────────────────
# Existing (initial) capacity
# ─────────────────────────────────────────────────────────────────────────────

"""
Read cap_init CSV (exogenous existing capacity) and return a SparseParam.

Expected columns: `i` (tech), `v` (vintage year or "init"), `r` (area), `value` (GW)
"""
function load_initial_capacity(case_path::String)::SparseParam{3}
    param = SparseParam((:tech, :vintage, :area))
    df = _load_csv(case_path, "cap_init.csv")
    isempty(df) && return param

    for row in eachrow(df)
        tech    = Symbol(row.i)
        vintage = Symbol(string(row.v))
        area    = Symbol(row.r)
        param[tech, vintage, area] = Float64(row.value)
    end
    return param
end

# ─────────────────────────────────────────────────────────────────────────────
# Supply curves
# ─────────────────────────────────────────────────────────────────────────────

"""
Read rsc_combined.csv (resource supply curves) and return a Dict.

Expected columns: `i`, `r`, `sc_cat`, `bin`, `cap` (GW), `cost` (M\$/GW)
"""
function load_supply_curves(case_path::String)::Dict{Tuple{Symbol,Symbol},Vector{SupplyCurveBin}}
    result = Dict{Tuple{Symbol,Symbol}, Vector{SupplyCurveBin}}()
    df = _load_csv(case_path, "rsc_combined.csv")
    isempty(df) && return result

    for row in eachrow(df)
        tech = Symbol(row.i)
        area = Symbol(row.r)
        bin  = SupplyCurveBin(
            area          = area,
            tech_group    = tech,
            resource_class = hasproperty(row, :resource_class) ? Int(row.resource_class) : 1,
            bin           = Int(row.bin),
            capacity_gw   = Float64(get(row, :cap, 0.0)),
            cost_per_gw   = Float64(get(row, :cost, 0.0)),
        )
        push!(get!(result, (tech, area), SupplyCurveBin[]), bin)
    end
    return result
end

# ─────────────────────────────────────────────────────────────────────────────
# Technology catalog (cost/performance from plant_char CSV files)
# ─────────────────────────────────────────────────────────────────────────────

"""
Read the list of active technologies from `i.csv` and load their cost/performance
data from `plant_char_*.csv` files inside the case directory.
"""
function load_technologies(case_path::String)::Vector{AbstractTechnology}
    techs = AbstractTechnology[]

    # Active technology set
    i_df = _load_csv(case_path, "i.csv")
    isempty(i_df) && return techs

    # Plant characteristics (aggregated single-file format if available)
    char_df = _load_csv(case_path, "plant_char.csv")

    for row in eachrow(i_df)
        tech_sym = Symbol(row[1])
        name     = String(row[1])

        # Look up characteristics
        if !isempty(char_df)
            cidx = findfirst(==(name), char_df.i)
        else
            cidx = nothing
        end

        cost = TechCostParams(
            cap_cost_per_gw = isnothing(cidx) ? 0.0 : Float64(get(char_df[cidx,:], :cost_cap, 0.0)),
            fom_per_gw_yr   = isnothing(cidx) ? 0.0 : Float64(get(char_df[cidx,:], :cost_fom, 0.0)),
            vom_per_gwh     = isnothing(cidx) ? 0.0 : Float64(get(char_df[cidx,:], :cost_vom, 0.0)),
            heat_rate_mmbtu_per_gwh = isnothing(cidx) ? 0.0 :
                Float64(get(char_df[cidx,:], :heat_rate, 0.0)),
            lifetime_yr     = isnothing(cidx) ? 30 : Int(get(char_df[cidx,:], :lifetime, 30)),
        )
        perf = TechPerfParams(
            min_stable_level   = isnothing(cidx) ? 0.0 :
                Float64(get(char_df[cidx,:], :minloadfrac, 0.0)),
            forced_outage_rate = isnothing(cidx) ? 0.0 :
                Float64(get(char_df[cidx,:], :forced_outage_rate, 0.0)),
            capacity_credit    = 1.0,
        )

        # Classify and construct
        tech = if tech_sym in THERMAL_TECHS
            fuel = _infer_fuel(tech_sym)
            ThermalGenerator(; name=name, tech_group=tech_sym, fuel=fuel,
                               cost=cost, perf=perf)
        elseif tech_sym in RENEWABLE_TECHS
            RenewableGenerator(; name=name, tech_group=tech_sym,
                                 cost=cost, perf=perf)
        elseif tech_sym == :hydro
            HydroGenerator(; name=name, cost=cost, perf=perf)
        elseif tech_sym == :psh
            PumpedHydroGenerator(; name=name, cost=cost, perf=perf)
        elseif tech_sym in STORAGE_TECHS
            dur = _infer_duration(tech_sym)
            BatteryStorage(; name=name, tech_group=tech_sym,
                             duration_hr=dur, cost=cost)
        elseif tech_sym in DEMAND_SIDE_TECHS
            DemandResponse(; name=name, tech_group=tech_sym, cost=cost)
        else
            # Fall back to ThermalGenerator for unknown types
            ThermalGenerator(; name=name, tech_group=tech_sym,
                               fuel=:other, cost=cost, perf=perf)
        end

        push!(techs, tech)
    end
    return techs
end

_infer_fuel(tg::Symbol) = begin
    tg in (:gas_cc, :gas_ct, :gas_cc_ccs, :gas_ct_ccs, :h2_cc, :h2_ct) && return :ng
    tg in (:coal, :coal_ccs) && return :coal
    tg in (:nuclear, :nuclear_smr) && return :uranium
    tg in (:biopower, :beccs) && return :biomass
    :other
end

_infer_duration(tg::Symbol) = begin
    s = String(tg)
    m = match(r"battery_(\d+)", s)
    m !== nothing && return parse(Float64, m[1])
    tg == :caes && return 12.0
    4.0
end

# ─────────────────────────────────────────────────────────────────────────────
# Transmission network
# ─────────────────────────────────────────────────────────────────────────────

"""
Read transmission capacity and cost files to build a `TransmissionNetwork`.

Sources (all in case_path/):
  - trancap_init.csv  – existing capacity by (r, rr, trtype)
  - trancost.csv      – overnight cost (M\$/GW) by (r, rr, trtype)
  - distance.csv      – corridor distance (miles)
  - tranhurdle.csv    – hurdle cost (M\$/GWh)
"""
function load_transmission(case_path::String)::TransmissionNetwork
    corridors = TransmissionCorridor[]

    cap_df  = _load_csv(case_path, "trancap_init.csv")
    cost_df = _load_csv(case_path, "trancost.csv")
    dist_df = _load_csv(case_path, "distance.csv")
    hur_df  = _load_csv(case_path, "tranhurdle.csv")

    # Build lookup dicts for cost/distance/hurdle
    cost_lk  = Dict{NTuple{3,Symbol}, Float64}()
    dist_lk  = Dict{NTuple{3,Symbol}, Float64}()
    hur_lk   = Dict{NTuple{3,Symbol}, Float64}()

    for (df, lk) in ((cost_df, cost_lk), (dist_df, dist_lk), (hur_df, hur_lk))
        isempty(df) && continue
        vcol = hasproperty(df, :value) ? :value : names(df)[end]
        for row in eachrow(df)
            k = (Symbol(row.r), Symbol(row.rr), Symbol(row.trtype))
            lk[k] = Float64(row[vcol])
        end
    end

    for row in eachrow(cap_df)
        from = Symbol(row.r)
        to   = Symbol(row.rr)
        tt   = Symbol(row.trtype)
        k    = (from, to, tt)

        push!(corridors, TransmissionCorridor(
            from_area          = from,
            to_area            = to,
            trtype             = tt,
            existing_capacity_gw = Float64(row.value),
            distance_miles     = get(dist_lk, k, 0.0),
            cost_cap_per_gw    = get(cost_lk, k, 0.0),
            hurdle_cost_per_gwh = get(hur_lk, k, 0.0),
        ))
    end

    return TransmissionNetwork(corridors)
end

# ─────────────────────────────────────────────────────────────────────────────
# Fuel prices
# ─────────────────────────────────────────────────────────────────────────────

function load_fuel_prices(case_path::String)::Dict{Tuple{Symbol,Int},Float64}
    prices = Dict{Tuple{Symbol,Int},Float64}()
    df = _load_csv(case_path, "fprice.csv")
    isempty(df) && return prices
    for row in eachrow(df)
        prices[(Symbol(row.f), Int(row.t))] = Float64(row.value)
    end
    return prices
end

# ─────────────────────────────────────────────────────────────────────────────
# Financial parameters
# ─────────────────────────────────────────────────────────────────────────────

function load_financial_params(case_path::String,
                               years::Vector{Int})::Dict{Int,FinancialParams}
    result = Dict{Int,FinancialParams}()
    pvf_df = _load_csv(case_path, "pvf_capital.csv")
    onm_df = _load_csv(case_path, "pvf_onm.csv")
    crf_df = _load_csv(case_path, "crf.csv")
    itc_df = _load_csv(case_path, "itc_fractions.csv")
    ptc_df = _load_csv(case_path, "ptc_values.csv")

    pvf_cap = Dict(Int(r.t) => Float64(r.value) for r in eachrow(pvf_df))
    pvf_onm = Dict(Int(r.t) => Float64(r.value) for r in eachrow(onm_df))

    for yr in years
        crf = Dict{Symbol,Float64}()
        for row in eachrow(crf_df)
            Int(row.t) == yr || continue
            crf[Symbol(row.i)] = Float64(row.value)
        end

        itc = Dict{Symbol,Float64}()
        for row in eachrow(itc_df)
            Int(row.t) == yr || continue
            itc[Symbol(row.i)] = Float64(row.value)
        end

        ptc = Dict{Symbol,Float64}()
        for row in eachrow(ptc_df)
            Int(row.t) == yr || continue
            ptc[Symbol(row.i)] = Float64(row.value)
        end

        result[yr] = FinancialParams(
            year        = yr,
            pvf_capital = get(pvf_cap, yr, 1.0),
            pvf_onm     = get(pvf_onm, yr, 1.0),
            crf         = crf,
            itc_fraction = itc,
            ptc_per_gwh  = ptc,
        )
    end
    return result
end

# ─────────────────────────────────────────────────────────────────────────────
# Temporal data (hourly load and capacity factors)
# ─────────────────────────────────────────────────────────────────────────────

"""
Load the `TemporalResolution` from the hour-mapping CSV.

Expected file: `h_dt_szn.csv` with columns `h`, `season`, `month`, `hour`,`weight`
"""
function load_temporal_resolution(case_path::String)::TemporalResolution
    df = _load_csv(case_path, "h_dt_szn.csv")

    if isempty(df)
        # Minimal fallback: 8760 uniform hours, all in one season
        n = 8760
        return TemporalResolution(
            fill(:annual, n),
            repeat(1:12, inner=730)[1:n],
            repeat(0:23, 365)[1:n],
            fill(1.0, n),
            fill(false, n),
        )
    end

    n = nrow(df)
    season     = [Symbol(df.season[i]) for i in 1:n]
    month      = Int.(df.month)
    hour_of_day = Int.(df.hour)
    weight     = Float64.(df.weight)
    is_stress  = hasproperty(df, :is_stress) ? Bool.(df.is_stress) : fill(false, n)

    return TemporalResolution(season, month, hour_of_day, weight, is_stress)
end

"""
Read hourly load from `load_hourly.h5` (or CSV fallback).

Returns Dict{Symbol, LoadProfile} keyed by area name.
"""
function load_hourly_load(case_path::String, year::Int,
                          temporal::TemporalResolution)::Dict{Symbol,LoadProfile}
    result = Dict{Symbol,LoadProfile}()

    h5path = joinpath(case_path, "load_hourly.h5")
    if isfile(h5path)
        HDF5.h5open(h5path, "r") do fid
            for key in keys(fid)
                area = Symbol(key)
                data = read(fid[key])::Vector{Float64}
                # slice to temporal resolution if needed
                vals = length(data) >= temporal.n_hours ?
                       data[1:temporal.n_hours] : data
                result[area] = LoadProfile(area, year, vals)
            end
        end
    else
        # CSV fallback: columns = areas, rows = hours
        df = _load_csv(case_path, "load_hourly.csv")
        isempty(df) && return result
        for col in names(df)
            col == "h" && continue
            area = Symbol(col)
            result[area] = LoadProfile(area, year, Float64.(df[!, col]))
        end
    end
    return result
end

"""
Read capacity factor time series from `recf.h5` (or CSV fallback).
"""
function load_capacity_factors(case_path::String, year::Int,
                                temporal::TemporalResolution
                                )::Dict{Tuple{Symbol,Int,Symbol},CapacityFactorProfile}
    result = Dict{Tuple{Symbol,Int,Symbol},CapacityFactorProfile}()

    h5path = joinpath(case_path, "recf.h5")
    if isfile(h5path)
        HDF5.h5open(h5path, "r") do fid
            for key in keys(fid)
                # key format: "tech_rclass_area", e.g. "wind_ons_1_p1"
                parts = split(key, "_")
                length(parts) < 3 && continue
                tech  = Symbol(join(parts[1:end-2], "_"))
                rc    = tryparse(Int, parts[end-1])
                area  = Symbol(parts[end])
                (rc === nothing) && continue
                cf    = read(fid[key])::Vector{Float64}
                n     = min(length(cf), temporal.n_hours)
                result[(tech, rc, area)] = CapacityFactorProfile(
                    tech, rc, area, year, cf[1:n])
            end
        end
    end
    return result
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level system loader
# ─────────────────────────────────────────────────────────────────────────────

"""
    load_system(case_path; name="reeds_case") → ReEDSSystem

Read all inputs from the `inputs_case/` directory at `case_path` and return
a fully-populated `ReEDSSystem`.

This is the primary public entry point for the I/O layer.
"""
function load_system(case_path::String; name::String="reeds_case")::ReEDSSystem
    @info "Loading ReEDS system from: $case_path"

    sw       = load_switches(case_path)
    my       = load_model_years(case_path)
    hier     = load_hierarchy(case_path)
    cap_init = load_initial_capacity(case_path)
    sc       = load_supply_curves(case_path)
    techs    = load_technologies(case_path)
    tnet     = load_transmission(case_path)
    fprice   = load_fuel_prices(case_path)
    fin      = load_financial_params(case_path, my.years)

    tech_index = Dict(get_name(t) => t for t in techs)

    return ReEDSSystem(
        name,
        hier,
        techs,
        tech_index,
        tnet,
        cap_init,
        sc,
        fprice,
        fin,
        EmissionParams(),
        RPSParams(),
        ReserveParams(),
        PlanningReserveParams(),
        GrowthConstraintParams(),
        my,
        sw,
        case_path,
    )
end
