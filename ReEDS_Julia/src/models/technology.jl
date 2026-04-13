"""
Concrete technology data types for ReEDS.jl.

Each struct corresponds to a class of generator in the GAMS model's set `i`.
Structs carry only DATA (costs, performance characteristics).  The mathematical
representation is determined at solve-time by the (TechType, FormulationType)
dispatch pair in the formulations/ sub-tree.

Following Sienna: field accessors are auto-generated via `@accessors` macro-like
pattern using explicit `get_*` functions; structs are keyword-constructable and
JSON-serialisable.
"""

using Dates

# ─────────────────────────────────────────────────────────────────────────────
# Vintage key
# ─────────────────────────────────────────────────────────────────────────────

"""
A (technology, vintage) pair identifying a specific cohort of capacity.
Mirrors the GAMS set `(i, v)`.
"""
struct Vintage
    tech::Symbol    # e.g. :wind_ons
    year::Int       # investment year (or "init" → 0)
end

Base.show(io::IO, v::Vintage) = print(io, "$(v.tech)/$(v.year == 0 ? "init" : v.year)")

# ─────────────────────────────────────────────────────────────────────────────
# Shared performance & cost fields (mixed into all concrete types via Base.@kwdef)
# ─────────────────────────────────────────────────────────────────────────────

"""
Cost and performance parameters for a single (technology, vintage) cohort,
analogous to the GAMS parameters defined in b_inputs.gms for a given `(i,v,t)`.

All monetary values in million 2004-USD (M\$); capacity in GW; energy in GWh.
"""
Base.@kwdef struct TechCostParams
    cap_cost_per_gw::Float64   = 0.0   # overnight capital cost [\$/kW → M\$/GW]
    fom_per_gw_yr::Float64     = 0.0   # fixed O&M [M\$/GW/yr]
    vom_per_gwh::Float64       = 0.0   # variable O&M [M\$/GWh]
    heat_rate_mmbtu_per_gwh::Float64 = 0.0  # heat rate [MMBtu/GWh]
    construction_time_yr::Int  = 1     # years to build (for financial calcs)
    lifetime_yr::Int           = 30    # economic lifetime
    crp_yr::Int                = 20    # capital recovery period
end

"""
Performance envelope parameters shared by all dispatchable technologies.
"""
Base.@kwdef struct TechPerfParams
    min_stable_level::Float64  = 0.0   # minimum generation as fraction of capacity
    ramp_rate_per_hr::Float64  = 1.0   # max ramp [fraction of capacity per hour]
    forced_outage_rate::Float64 = 0.0  # EFORd
    planned_outage_rate::Float64 = 0.0 # scheduled outage fraction
    start_cost_per_gw::Float64 = 0.0   # cold-start cost [M\$/GW-start]
    capacity_credit::Float64   = 1.0   # planning reserve capacity credit
end

# ─────────────────────────────────────────────────────────────────────────────
# Concrete technology types
# ─────────────────────────────────────────────────────────────────────────────

"""Thermal dispatchable generator (gas CC/CT, coal, oil, biomass, H₂)."""
Base.@kwdef struct ThermalGenerator <: AbstractThermalGenerator
    name::String
    tech_group::Symbol             # :gas_cc, :coal, :nuclear, etc.
    fuel::Symbol                   # :ng, :coal, :uranium, :biomass, :h2
    cost::TechCostParams           = TechCostParams()
    perf::TechPerfParams           = TechPerfParams()
    emit_rate_ton_co2_per_gwh::Float64 = 0.0
    ccs_capture_rate::Float64      = 0.0  # 0 if no CCS
    can_retire::Bool               = true
    must_run::Bool                 = false
end

"""Variable renewable generator (wind onshore/offshore, UPV, DUPV, CSP)."""
Base.@kwdef struct RenewableGenerator <: AbstractRenewableGenerator
    name::String
    tech_group::Symbol             # :wind_ons, :upv, :csp_s, etc.
    cost::TechCostParams           = TechCostParams()
    perf::TechPerfParams           = TechPerfParams()
    resource_class::Int            = 1    # supply-curve resource bin
    supply_curve_cost_per_gw::Float64 = 0.0   # interconnection / spur-line cost
    curtailable::Bool              = true
end

"""Conventional hydropower generator."""
Base.@kwdef struct HydroGenerator <: AbstractHydroGenerator
    name::String
    tech_group::Symbol             = :hydro
    cost::TechCostParams           = TechCostParams()
    perf::TechPerfParams           = TechPerfParams()
    seasonal_energy_budget::Bool   = true
    min_generation_frac::Float64   = 0.0
    capacity_credit::Float64       = 0.9
end

"""Pumped-storage hydro (generation + pumping)."""
Base.@kwdef struct PumpedHydroGenerator <: AbstractHydroGenerator
    name::String
    tech_group::Symbol             = :psh
    cost::TechCostParams           = TechCostParams()
    perf::TechPerfParams           = TechPerfParams()
    roundtrip_efficiency::Float64  = 0.80
    energy_to_power_ratio::Float64 = 8.0  # hours of storage at rated power
    capacity_credit::Float64       = 1.0
end

"""Electrical battery storage (lithium-ion, CAES, etc.)."""
Base.@kwdef struct BatteryStorage <: AbstractBatteryStorage
    name::String
    tech_group::Symbol             # :battery_4, :caes, etc.
    duration_hr::Float64           = 4.0
    roundtrip_efficiency::Float64  = 0.85
    cost::TechCostParams           = TechCostParams()
    energy_cost_per_gwh::Float64   = 0.0  # additional cost for energy capacity
    capacity_credit::Float64       = 0.0  # computed endogenously via PRAS
    self_discharge_rate::Float64   = 0.0  # per hour
end

"""PV+Battery hybrid resource (shares DC bus)."""
Base.@kwdef struct PVBatteryHybrid <: AbstractRenewableGenerator
    name::String
    tech_group::Symbol             = :pvb
    pv_cost::TechCostParams        = TechCostParams()
    battery_cost::TechCostParams   = TechCostParams()
    battery_duration_hr::Float64   = 4.0
    roundtrip_efficiency::Float64  = 0.85
    inverter_loading_ratio::Float64 = 1.3
    resource_class::Int            = 1
end

"""Demand-response shed resource (interruptible load)."""
Base.@kwdef struct DemandResponse <: AbstractDemandSideResource
    name::String
    tech_group::Symbol             = :dr_shed
    cost::TechCostParams           = TechCostParams()
    max_shed_fraction::Float64     = 0.05
    max_duration_hr::Float64       = 4.0
end

"""EV managed charging (flexible load + distributed storage)."""
Base.@kwdef struct EVManagedChargingResource <: AbstractDemandSideResource
    name::String
    tech_group::Symbol             = :evmc_storage
    # shape/storage profiles provided via time series
end

"""
Aggregate technology descriptor returned when loading the system.
Associates a Vintage with its cost+performance snapshots over all model years.
"""
struct TechVintage
    vintage::Vintage
    cost_by_year::Dict{Int,TechCostParams}
    perf_by_year::Dict{Int,TechPerfParams}
end

# ─────────────────────────────────────────────────────────────────────────────
# Interface implementations
# ─────────────────────────────────────────────────────────────────────────────

for T in (ThermalGenerator, RenewableGenerator, HydroGenerator,
          PumpedHydroGenerator, BatteryStorage, PVBatteryHybrid,
          DemandResponse, EVManagedChargingResource)
    @eval get_name(t::$T)       = t.name
    @eval get_id(t::$T)         = t.name
    @eval get_tech_group(t::$T) = t.tech_group
end

# ─────────────────────────────────────────────────────────────────────────────
# Helper: classify a tech_group symbol into its abstract parent
# ─────────────────────────────────────────────────────────────────────────────

function tech_abstract_type(tg::Symbol)::Type
    tg in THERMAL_TECHS    && return AbstractThermalGenerator
    tg in RENEWABLE_TECHS  && return AbstractRenewableGenerator
    tg == :hydro           && return AbstractHydroGenerator
    tg == :psh             && return AbstractHydroGenerator
    tg in STORAGE_TECHS    && return AbstractBatteryStorage
    tg in DEMAND_SIDE_TECHS && return AbstractDemandSideResource
    tg in HYDROGEN_TECHS   && return AbstractHydrogenTechnology
    error("Unknown technology group: $tg")
end
