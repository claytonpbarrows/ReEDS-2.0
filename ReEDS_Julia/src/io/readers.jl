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

"""
Load a CSV from `dir/filename` into a DataFrame; return empty DF if missing.
Column names are normalised: leading `*` stripped and lowercased (GAMS CSV convention).
Pass `normalise=false` to skip normalisation.
"""
function _load_csv(dir::String, filename::String; normalise::Bool=true, kw...)::DataFrame
    path = joinpath(dir, filename)
    isfile(path) || (return DataFrame())
    df = CSV.read(path, DataFrame; kw...)
    normalise && rename!(c -> lowercase(lstrip(string(c), '*')), df)
    return df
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
        Sw_SkipAugurYear        = Int(s("GSw_SkipAugurYear", 0)),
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
    # modeledyears.csv stores years as column headers (no data rows) — parse names
    years = sort([parse(Int, string(c)) for c in names(df)])
    return ModelYears(years)
end

# ─────────────────────────────────────────────────────────────────────────────
# Spatial hierarchy
# ─────────────────────────────────────────────────────────────────────────────

function load_hierarchy(case_path::String)::SpatialHierarchy
    df = _load_csv(case_path, "hierarchy.csv")
    return SpatialHierarchy(df)
end

# ─────────────────────────────────────────────────────────────────────────────
# Existing (initial) capacity
# ─────────────────────────────────────────────────────────────────────────────

"""
Read existing capacity and return a SparseParam.

Reads from `capnonrsc.csv` (non-RSC techs: coal, gas, nuclear, hydro) and
`caprsc.csv` (RSC techs: wind, solar) — both have columns `i`, `r`, `value` (GW).
All existing stock is assigned vintage `:init`.

Falls back to `cap_init.csv` (columns: `i`, `v`, `r`, `value`) if present.
"""
function load_initial_capacity(case_path::String)::SparseParam{3}
    param = SparseParam((:tech, :vintage, :area))

    # Primary: capnonrsc.csv and caprsc.csv (Python preprocessing output)
    for fname in ("capnonrsc.csv", "caprsc.csv")
        df = _load_csv(case_path, fname)
        isempty(df) && continue
        for row in eachrow(df)
            tech = Symbol(lowercase(string(row.i)))   # match load_technologies casing
            area = Symbol(row.r)
            val  = Float64(row.value)
            val > 0 || continue
            # Accumulate (multiple rows may exist for same tech/area in caprsc)
            existing = get(param.data, (tech, :init, area), 0.0)
            param[tech, :init, area] = existing + val / 1000.0   # MW → GW
        end
    end

    # Fallback: cap_init.csv with explicit vintage column
    if isempty(param.data)
        df = _load_csv(case_path, "cap_init.csv")
        for row in eachrow(df)
            tech    = Symbol(row.i)
            vintage = hasproperty(row, :v) ? Symbol(string(row.v)) : :init
            area    = Symbol(row.r)
            param[tech, vintage, area] = Float64(row.value)
        end
    end

    return param
end

# ─────────────────────────────────────────────────────────────────────────────
# Supply curves
# ─────────────────────────────────────────────────────────────────────────────

"""
Read rsc_combined.csv (resource supply curves) and return a Dict.

The file is in long format: columns `i`, `r`, `sc_cat`, `rscbin`, `value`
where `sc_cat` ∈ {cap, cost, cost_cap, cost_trans} and `rscbin` ∈ {bin1, bin2, …}.
"""
function load_supply_curves(case_path::String)::Dict{Tuple{Symbol,Symbol},Vector{SupplyCurveBin}}
    result = Dict{Tuple{Symbol,Symbol}, Vector{SupplyCurveBin}}()
    df = _load_csv(case_path, "rsc_combined.csv")
    isempty(df) && return result

    # Parse "bin1", "bin2", ... → 1, 2, ...
    df.bin_int = [parse(Int, replace(string(b), r"[^\d]" => "")) for b in df.rscbin]

    # Pivot sc_cat → columns so each row is one (i, r, bin)
    wide = unstack(df, [:i, :r, :bin_int], :sc_cat, :value)

    for row in eachrow(wide)
        tech = Symbol(lowercase(string(row.i)))   # match load_technologies casing
        area = Symbol(row.r)
        bin  = SupplyCurveBin(
            area           = area,
            tech_group     = tech,
            resource_class = 1,
            bin            = row.bin_int,
            capacity_gw    = Float64(coalesce(hasproperty(row, :cap)  ? row.cap  : missing, 0.0)) / 1000.0,  # MW → GW
            cost_per_gw    = Float64(coalesce(hasproperty(row, :cost) ? row.cost : missing, 0.0)),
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

    # Plant characteristics — plantcharout.csv: long format (i, t, variable, value)
    # Units: capcost in $/MW, fom in $/MW-yr, vom in $/MWh, heatrate in MMBtu/MWh
    # All converted to M$/GW, M$/GW-yr, M$/GWh as needed.
    char_raw = _load_csv(case_path, "plantcharout.csv")

    # Build a lookup Dict{(lowercase_name, variable) => value} using the most
    # recent year available for each tech (costs change over time; we pick the
    # reference year that best represents new investment economics).
    char_lk = Dict{Tuple{String,String},Float64}()
    if !isempty(char_raw) && all(c in names(char_raw) for c in ("i","t","variable","value"))
        # Find the latest year in the data as the reference
        ref_yr = maximum(r.t for r in eachrow(char_raw))
        for row in eachrow(char_raw)
            row.t == ref_yr || continue
            name_lo = lowercase(string(row.i))
            char_lk[(name_lo, string(row.variable))] = Float64(row.value)
        end
    end

    # Helper: look up a characteristic, returning 0.0 if missing.
    # $/MW values are divided by 1000 to convert to M$/GW.
    _char(name_lo, var, per_mw=true) = begin
        v = get(char_lk, (name_lo, var), 0.0)
        per_mw ? v / 1000.0 : v
    end

    for row in eachrow(i_df)
        # Normalize to lowercase so names match capnonrsc/caprsc keys.
        # i.csv uses mixed-case (CoalOldScr, Gas-CC); capnonrsc uses lowercase.
        raw_name = String(row[1])
        startswith(raw_name, "*") && continue   # skip comment rows
        name     = lowercase(raw_name)
        tech_sym = Symbol(name)

        cost = TechCostParams(
            cap_cost_per_gw         = _char(name, "capcost"),   # $/MW → M$/GW
            fom_per_gw_yr           = _char(name, "fom"),       # $/MW-yr → M$/GW-yr
            vom_per_gwh             = _char(name, "vom", false), # $/MWh (no conversion)
            heat_rate_mmbtu_per_gwh = _char(name, "heatrate", false),  # MMBtu/MWh
            lifetime_yr             = 30,
        )
        perf = TechPerfParams(
            min_stable_level   = 0.0,
            forced_outage_rate = 0.0,
            capacity_credit    = 1.0,
        )

        # Classify using prefix matching (tech names use hyphens + resource-class
        # suffixes that don't match the abstract group symbols exactly).
        cat = _classify_tech(name)
        tech = if cat == :renewable
            RenewableGenerator(; name=name, tech_group=tech_sym,
                                 cost=cost, perf=perf)
        elseif cat == :pumped_hydro
            PumpedHydroGenerator(; name=name, cost=cost, perf=perf)
        elseif cat == :hydro
            HydroGenerator(; name=name, cost=cost, perf=perf)
        elseif cat == :storage
            dur = _infer_duration(tech_sym)
            BatteryStorage(; name=name, tech_group=tech_sym,
                             duration_hr=dur, cost=cost)
        elseif cat == :demand
            DemandResponse(; name=name, tech_group=tech_sym, cost=cost)
        else
            # Thermal (and unknown fallback)
            fuel = _infer_fuel(name)
            ThermalGenerator(; name=name, tech_group=tech_sym, fuel=fuel,
                               cost=cost, perf=perf)
        end

        push!(techs, tech)
    end
    return techs
end

"""
Classify a technology name into a broad category using prefix matching.

Names in i.csv use hyphens and resource-class numeric suffixes
(e.g. "wind-ons_1", "Gas-CC", "egs_allkm_3") that don't match the
abstract group symbols in RENEWABLE_TECHS/THERMAL_TECHS exactly.
This function normalises hyphens to underscores then checks startswith.
"""
function _classify_tech(name::String)::Symbol
    n = replace(lowercase(name), "-" => "_")

    # Pumped-storage hydro (must check before generic hydro)
    for p in ("pumped_hydro", "psh")
        (n == p || startswith(n, p * "_")) && return :pumped_hydro
    end

    # Conventional hydro (all hyd* variants)
    startswith(n, "hyd") && return :hydro

    # Renewable (VRE + geothermal)
    # Note: CSP names are like "csp1_1", "csp2_3" (digit directly after "csp"),
    # so we match any name starting with "csp" for that prefix.
    for p in ("wind_ons", "wind_ofs", "upv", "dupv", "distpv", "pvb",
              "geothermal", "egs", "geohydro", "mhkwave", "ocean")
        (n == p || startswith(n, p * "_")) && return :renewable
    end
    startswith(n, "csp") && return :renewable

    # Electrical storage
    for p in ("battery", "caes", "evmc_storage")
        (n == p || startswith(n, p * "_")) && return :storage
    end

    # Demand-side resources
    for p in ("dr_shed", "evmc_shape", "dac")
        (n == p || startswith(n, p * "_")) && return :demand
    end

    return :thermal
end

"""Infer fuel type from a (possibly hyphenated) technology name.

Returns a Symbol matching the column name in fprice.csv (e.g. :naturalgas, :coal,
:uranium) so that fuel_price() can look up the correct price.
"""
_infer_fuel(name::String) = begin
    n = replace(lowercase(name), "-" => "_")
    (startswith(n, "gas_cc") || startswith(n, "gas_ct") ||
     startswith(n, "h2_cc")  || startswith(n, "h2_ct")) && return :naturalgas
    (startswith(n, "lfill") || startswith(n, "o_g_s"))  && return :naturalgas
    startswith(n, "coal")    && return :coal
    startswith(n, "nuclear") && return :uranium
    (startswith(n, "biopower") || startswith(n, "beccs") ||
     startswith(n, "cofire"))  && return :biomass
    :other
end
_infer_fuel(tg::Symbol) = _infer_fuel(String(tg))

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

    cap_df  = _load_csv(case_path, "trancap_init_energy.csv")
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

        # trancap_init_energy.csv column is "mw" (after normalisation); MW → GW
        _cols = names(cap_df)
        cap_col = "mw" in _cols ? "mw" : ("value" in _cols ? "value" : _cols[end])
        push!(corridors, TransmissionCorridor(
            from_area          = from,
            to_area            = to,
            trtype             = tt,
            existing_capacity_gw = Float64(row[cap_col]) / 1000.0,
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
    if !isempty(df)
        # fprice.csv is wide: columns t, r, <fuel1>, <fuel2>, ...
        # stack fuel columns into long format
        fuel_cols = [c for c in names(df) if c ∉ ("t", "r")]
        # Collect per-year averages across all regions
        by_year = Dict{Int, Dict{String, Vector{Float64}}}()
        for row in eachrow(df)
            t = Int(row.t)
            yt = get!(by_year, t, Dict{String,Vector{Float64}}())
            for f in fuel_cols
                v = row[f]
                ismissing(v) && continue
                push!(get!(yt, f, Float64[]), Float64(v))
            end
        end
        for (t, yt) in by_year
            for (f, vals) in yt
                isempty(vals) && continue
                prices[(Symbol(f), t)] = sum(vals) / length(vals)
            end
        end
    end

    # Biomass fuel price from bio_supplycurve.csv
    # Columns: usda_region, bioclass, price [$/MMBtu], cap [GW]
    # Use national capacity-weighted average price as a representative biomass cost.
    bio_df = _load_csv(case_path, "bio_supplycurve.csv")
    if !isempty(bio_df) && all(c in names(bio_df) for c in ("price", "cap"))
        total_cap  = 0.0
        total_cost = 0.0
        for row in eachrow(bio_df)
            cap   = Float64(coalesce(row.cap,   0.0))
            price = Float64(coalesce(row.price, 0.0))
            cap <= 0.0 || price <= 0.0 && continue
            total_cap  += cap
            total_cost += price * cap
        end
        bio_avg = total_cap > 0 ? total_cost / total_cap : 4.0  # fallback $4/MMBtu
        # Apply to all model years that are present in fprice.csv
        yrs = !isempty(df) ? unique(Int(r.t) for r in eachrow(df)) : [2010]
        for yr in yrs
            prices[(:biomass, yr)] = bio_avg
        end
    end

    return prices
end

# ─────────────────────────────────────────────────────────────────────────────
# Financial parameters
# ─────────────────────────────────────────────────────────────────────────────

function load_financial_params(case_path::String,
                               years::Vector{Int})::Dict{Int,FinancialParams}
    result = Dict{Int,FinancialParams}()
    # Actual filenames differ from the generic names assumed above
    pvf_df = _load_csv(case_path, "pvf_cap.csv")       # columns: t, pvf_capital
    onm_df = _load_csv(case_path, "pvf_onm_int.csv")   # columns: t, pvf_onm
    crf_df = _load_csv(case_path, "crf.csv")            # columns: t, crf  (system-wide, no i)
    itc_df = _load_csv(case_path, "itc_fractions.csv")  # columns: i, country, t, itc_frac, ...
    # ptc_value_scaled incorporates monetization costs, tax grossup, and the
    # 10-year PTC duration discount — this is the value GAMS uses in the objective.
    # Fall back to ptc_values.csv if scaled file is absent (legacy).
    ptc_scaled_df = _load_csv(case_path, "ptc_value_scaled.csv")  # columns: i, v, t, ptc_value_scaled
    ptc_df = isempty(ptc_scaled_df) ?
             _load_csv(case_path, "ptc_values.csv") :   # fallback: columns: i, v, t, ptc_value
             ptc_scaled_df
    ptc_col = isempty(ptc_scaled_df) ? :ptc_value : :ptc_value_scaled

    pvf_cap = Dict(Int(r.t) => Float64(r.pvf_capital) for r in eachrow(pvf_df) if !isempty(pvf_df))
    pvf_onm = Dict(Int(r.t) => Float64(r.pvf_onm)     for r in eachrow(onm_df) if !isempty(onm_df))

    for yr in years
        # crf is system-wide per year (no tech dimension)
        crf_val = 0.0
        for row in eachrow(crf_df)
            Int(row.t) == yr || continue
            crf_val = Float64(row.crf)
            break
        end
        crf = Dict{Symbol,Float64}(:_system => crf_val)

        itc = Dict{Symbol,Float64}()
        for row in eachrow(itc_df)
            Int(row.t) == yr || continue
            itc[Symbol(row.i)] = Float64(row.itc_frac)
        end

        ptc = Dict{Symbol,Float64}()
        for row in eachrow(ptc_df)
            Int(row.t) == yr || continue
            ptc[Symbol(row.i)] = Float64(getproperty(row, ptc_col))
        end

        result[yr] = FinancialParams(
            year         = yr,
            pvf_capital  = get(pvf_cap, yr, 1.0),
            pvf_onm      = get(pvf_onm, yr, 1.0),
            crf          = crf,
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
Load the `TemporalResolution` from the representative-period CSV files in `rep/`.

Uses:
  - `rep/numhours.csv`  – columns `h`, `numhours` (one row per representative timeslice)
  - `rep/h_szn.csv`     – columns `h`, `season` (maps each timeslice to its rep period)
"""
function load_temporal_resolution(case_path::String)::TemporalResolution
    rep_dir = joinpath(case_path, "rep")
    num_df = _load_csv(rep_dir, "numhours.csv")    # h, numhours
    szn_df = _load_csv(rep_dir, "h_szn.csv")       # h, season

    if isempty(num_df)
        # Minimal fallback: single annual period
        return TemporalResolution(
            fill(:annual, 1), [1], [0], [8760.0], [false],
        )
    end

    # Build season lookup: h → season symbol
    szn_lk = Dict(string(r.h) => Symbol(r.season) for r in eachrow(szn_df))

    n = nrow(num_df)
    season      = [get(szn_lk, string(num_df.h[i]), :unknown) for i in 1:n]
    weight      = Float64.(num_df.numhours)
    # month and hour_of_day are not in these files; use placeholders
    month       = fill(1, n)
    hour_of_day = fill(0, n)
    is_stress   = fill(false, n)

    return TemporalResolution(season, month, hour_of_day, weight, is_stress)
end

"""
Read hourly load for model year `year`.

Primary source: `rep/load_allyear.csv` — columns `r`, `h`, `t`, `MW`.
Hours in this file use string labels (e.g. "y2012d001h003") that correspond
to the ordered rows of `rep/numhours.csv`.  We build the load vector by
matching the order from `numhours.csv` so that index `h` in the returned
`LoadProfile` aligns with `temporal.weight[h]`.

Falls back to `load_hourly.h5` (simple area→Vector HDF5) or `load_hourly.csv`.
"""
function load_hourly_load(case_path::String, year::Int,
                          temporal::TemporalResolution)::Dict{Symbol,LoadProfile}
    result = Dict{Symbol,LoadProfile}()
    rep_dir = joinpath(case_path, "rep")

    # ── Primary: rep/load_allyear.csv ────────────────────────────────────────
    rep_csv = joinpath(rep_dir, "load_allyear.csv")
    if isfile(rep_csv)
        # Build ordered h-label list from numhours.csv (same ordering as temporal)
        num_df  = _load_csv(rep_dir, "numhours.csv")
        h_order = string.(num_df.h)          # e.g. ["y2012d001h003", ...]
        h_index = Dict(h => i for (i, h) in enumerate(h_order))

        df = _load_csv(rep_dir, "load_allyear.csv")
        isempty(df) && return result

        # Filter to the requested model year (column may be :t or :year)
        t_col = "t" in names(df) ? "t" : "year"
        df = filter(r -> Int(r[t_col]) == year, df)
        isempty(df) && return result

        # MW → GW; accumulate into per-area vectors
        area_load = Dict{Symbol, Vector{Float64}}()
        for row in eachrow(df)
            area = Symbol(row.r)
            h_lbl = string(row.h)
            idx   = get(h_index, h_lbl, nothing)
            isnothing(idx) && continue
            vec = get!(area_load, area) do
                fill(0.0, temporal.n_hours)
            end
            vec[idx] = Float64(row["mw"]) / 1000.0   # MW → GW
        end

        for (area, vec) in area_load
            result[area] = LoadProfile(area, year, vec)
        end
        return result
    end

    # ── Fallback: load_hourly.h5 (simple area-keyed arrays) ──────────────────
    h5path = joinpath(case_path, "load_hourly.h5")
    if isfile(h5path)
        HDF5.h5open(h5path, "r") do fid
            for key in keys(fid)
                area = Symbol(key)
                data = read(fid[key])::Vector{Float64}
                vals = length(data) >= temporal.n_hours ?
                       data[1:temporal.n_hours] : data
                result[area] = LoadProfile(area, year, vals)
            end
        end
        return result
    end

    # ── Fallback: load_hourly.csv (wide format) ───────────────────────────────
    df = _load_csv(case_path, "load_hourly.csv")
    isempty(df) && return result
    for col in names(df)
        col == "h" && continue
        area = Symbol(col)
        result[area] = LoadProfile(area, year, Float64.(df[!, col]) ./ 1000.0)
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
Read hydro seasonal capacity factors from `rep/cf_hyd.csv`.

File columns: `i`, `szn`, `r`, `t`, `cf`
Returns Dict{Tuple{Symbol,Symbol}, HydroSeasonalCF} keyed by `(area, szn)`,
averaging CF across hydro technology subtypes per region-season pair.
"""
function load_hydro_cfs(case_path::String, year::Int,
                         _temporal::TemporalResolution
                         )::Dict{Tuple{Symbol,Symbol}, HydroSeasonalCF}
    result = Dict{Tuple{Symbol,Symbol}, HydroSeasonalCF}()
    df = _load_csv(joinpath(case_path, "rep"), "cf_hyd.csv")
    isempty(df) && return result

    # Accumulate sum and count for averaging across i types
    cf_sum   = Dict{Tuple{Symbol,Symbol,Int}, Float64}()
    cf_count = Dict{Tuple{Symbol,Symbol,Int}, Int}()

    for row in eachrow(df)
        t   = Int(row.t)
        t == year || continue
        area = Symbol(row.r)
        szn  = Symbol(row.szn)
        key  = (area, szn, t)
        cf_sum[key]   = get(cf_sum,   key, 0.0) + Float64(row.cf)
        cf_count[key] = get(cf_count, key, 0)   + 1
    end

    for ((area, szn, t), total) in cf_sum
        cf_avg = total / cf_count[(area, szn, t)]
        result[(area, szn)] = HydroSeasonalCF(area, szn, t, cf_avg, 0.0)
    end
    return result
end

"""
    load_system(case_path; name="reeds_case") → ReEDSSystem

Read all inputs from the `inputs_case/` directory at `case_path` and return
a fully-populated `ReEDSSystem`.

This is the primary public entry point for the I/O layer.
"""
function load_emissions(case_path::String, techs::Vector{AbstractTechnology})::EmissionParams
    """
    Load emission rates from emitrate.csv and construct EmissionParams.
    Stores CO2 rates by (tech_name, :init) key for compatibility with writers.
    """
    df = _load_csv(case_path, "emitrate.csv")
    isempty(df) && return EmissionParams()

    emit_rate = SparseParam((:tech, :vintage))

    # Iterate over rows, taking the 'process' entries (main emission rates)
    for row in eachrow(df)
        # Skip upstream entries (we only want the main process emissions)
        if row.etype != "process"
            continue
        end

        tech_name = row.i
        co2_val = get(row, :CO2, 0.0)

        # Store only non-zero CO2 rates
        if !ismissing(co2_val) && co2_val != 0.0
            tech_sym = Symbol(tech_name)
            # Use 'init' as the vintage key (represents all existing plants)
            emit_rate[(tech_sym, Symbol("init"))] = Float64(co2_val)
        end
    end

    return EmissionParams(emit_rate=emit_rate)
end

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
        load_emissions(case_path, techs),
        RPSParams(),
        ReserveParams(),
        PlanningReserveParams(),
        GrowthConstraintParams(),
        my,
        sw,
        case_path,
    )
end
