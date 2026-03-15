"""
Temporal data structures for ReEDS.jl.

ReEDS operates on two interacting time axes:
  - Model years (`t`): the investment horizon (e.g. 2026, 2028, … 2050)
  - Dispatch hours (`h`): representative or actual operating hours within a year

This module defines containers for:
  1. The model-year sequence and associated financial weights
  2. The temporal mapping (hour → season, hour → representative period)
  3. Time-series parameter arrays (load, capacity factors, fuel prices)
  4. Stress-period definitions used by the reliability assessment
"""

using Dates

# ─────────────────────────────────────────────────────────────────────────────
# Model-year sequence
# ─────────────────────────────────────────────────────────────────────────────

"""
The sequence of investment years over which the model is solved.

`years`     – ordered vector of calendar years, e.g. [2026, 2028, 2030, …]
`year_span` – number of calendar years each model year represents (may vary)
`pvf_capital[t]` – present-value factor for capital costs in year t
`pvf_onm[t]`     – present-value factor for O&M costs in year t
"""
struct ModelYears
    years::Vector{Int}
    year_span::Dict{Int,Int}        # model_year → years spanned
    pvf_capital::Dict{Int,Float64}
    pvf_onm::Dict{Int,Float64}
end

ModelYears(years::Vector{Int}) = ModelYears(
    sort(years),
    Dict(y => (i < length(years) ? years[i+1]-y : 2)
         for (i, y) in enumerate(sort(years))),
    Dict{Int,Float64}(), Dict{Int,Float64}()
)

first_year(my::ModelYears) = first(my.years)
last_year(my::ModelYears)  = last(my.years)
n_years(my::ModelYears)    = length(my.years)

# ─────────────────────────────────────────────────────────────────────────────
# Temporal resolution (dispatch hours / representative periods)
# ─────────────────────────────────────────────────────────────────────────────

"""
Maps each dispatch time-slice index `h` to calendar metadata.

`h`         – integer hour index (1-based)
`szn`       – season symbol (:winter, :spring, :summer, :fall, :stress_*)
`month`     – calendar month (1-12)
`hour_of_day` – 0-23
`weight`    – number of real hours this representative hour represents
`is_stress` – true if this slice is a reliability-stress period

Mirrors GAMS sets `h`, `szn`, and parameter `hours`.
"""
struct TemporalResolution
    n_hours::Int                         # total dispatch hours per year
    season::Vector{Symbol}               # length n_hours
    month::Vector{Int}                   # length n_hours
    hour_of_day::Vector{Int}             # length n_hours
    weight::Vector{Float64}              # length n_hours (sums to 8760)
    is_stress::Vector{Bool}              # length n_hours

    # Derived index sets
    hours_in_season::Dict{Symbol,Vector{Int}}
    stress_hours::Vector{Int}
    non_stress_hours::Vector{Int}
end

function TemporalResolution(season::Vector{Symbol},
                             month::Vector{Int},
                             hour_of_day::Vector{Int},
                             weight::Vector{Float64},
                             is_stress::Vector{Bool}=fill(false, length(season)))
    n = length(season)
    @assert length(month) == n && length(hour_of_day) == n && length(weight) == n

    hours_in_season = Dict{Symbol,Vector{Int}}()
    for (i, s) in enumerate(season)
        push!(get!(hours_in_season, s, Int[]), i)
    end

    stress_h     = findall(is_stress)
    nonstress_h  = findall(.!is_stress)

    return TemporalResolution(n, season, month, hour_of_day, weight, is_stress,
                               hours_in_season, stress_h, nonstress_h)
end

# ─────────────────────────────────────────────────────────────────────────────
# Time-series parameter containers
# ─────────────────────────────────────────────────────────────────────────────

"""
Hourly load profile for a balancing area over one model year.

`area`  – BalancingArea name
`year`  – model year
`load_gw` – vector of length `n_hours` in GW
"""
struct LoadProfile
    area::Symbol
    year::Int
    load_gw::Vector{Float64}
end

"""
Capacity factor profile for a (technology, resource-class, area) tuple.

`tech_group` – e.g. :wind_ons
`resource_class` – supply-curve bin (1-indexed)
`area`  – BalancingArea name
`year`  – weather year
`cf`    – vector of length `n_hours`, values in [0,1]
"""
struct CapacityFactorProfile
    tech_group::Symbol
    resource_class::Int
    area::Symbol
    year::Int
    cf::Vector{Float64}
end

"""
Hydro seasonal energy budget expressed as a fraction of annual capacity.

`area`   – BalancingArea name
`season` – season symbol
`year`   – model year
`cf_szn` – maximum seasonal energy fraction
`cf_min` – minimum generation fraction (must-run)
"""
struct HydroSeasonalCF
    area::Symbol
    season::Symbol
    year::Int
    cf_szn::Float64
    cf_min::Float64
end

# ─────────────────────────────────────────────────────────────────────────────
# Stress period specification
# ─────────────────────────────────────────────────────────────────────────────

"""
A reliability stress period identified by the PRAS/Augur reliability analysis.

`iteration` – Augur iteration number (1-based)
`period_id` – unique identifier within iteration
`hours`     – subset of hour indices active during this stress period
`weather_year` – the weather year from which this stress period is drawn
"""
struct StressPeriod
    iteration::Int
    period_id::Int
    hours::Vector{Int}
    weather_year::Int
    peak_net_load_gw::Float64
end

# ─────────────────────────────────────────────────────────────────────────────
# All temporal data bundled together
# ─────────────────────────────────────────────────────────────────────────────

"""
Container for all temporal data associated with a single model-year solve.

Analogous to the data loaded by `d1_temporal_params.gms` in the GAMS model.
"""
struct YearTemporalData
    year::Int
    temporal::TemporalResolution
    load::Dict{Symbol, LoadProfile}                    # area → profile
    capacity_factors::Dict{Tuple{Symbol,Int,Symbol}, CapacityFactorProfile}
    hydro_cf::Dict{Tuple{Symbol,Symbol}, HydroSeasonalCF}  # (area,szn) → params
    stress_periods::Vector{StressPeriod}
end

n_hours(d::YearTemporalData)   = d.temporal.n_hours
load_gw(d::YearTemporalData, area::Symbol) = d.load[area].load_gw

function cf_profile(d::YearTemporalData,
                    tech_group::Symbol, resource_class::Int, area::Symbol)
    key = (tech_group, resource_class, area)
    haskey(d.capacity_factors, key) || return nothing
    return d.capacity_factors[key].cf
end
