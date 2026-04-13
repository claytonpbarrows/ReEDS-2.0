"""
ReEDSSystem – the top-level data container.

Analogous to PowerSystems.jl `System`, this struct holds:
  - Spatial hierarchy  (regions, states, interconnections)
  - Technology catalog (all generators, storage, and DR)
  - Existing capacity  (initial stock by (tech, vintage, area))
  - Transmission network
  - Resource supply curves
  - Financial parameters
  - Model-year sequence
  - Per-year temporal data (loaded on demand)
  - Switch settings (`Sw_*` from scalars.csv)

All components are accessed through typed getter functions that dispatch on
the abstract technology type, following the Sienna `get_components` pattern.
"""

# ─────────────────────────────────────────────────────────────────────────────
# Resource supply-curve bin
# ─────────────────────────────────────────────────────────────────────────────

"""
One bin in a technology's supply curve.

Mirrors the GAMS parameter `rsc_dat(r,sc_cat,rscbin,i)` and `m_rsc_dat`.
"""
Base.@kwdef struct SupplyCurveBin
    area::Symbol
    tech_group::Symbol
    resource_class::Int
    bin::Int                        # supply-curve step index
    capacity_gw::Float64 = 0.0      # available capacity in this bin
    cost_per_gw::Float64 = 0.0      # cost of bin (interconnection + dev)
    cf_improvement::Float64 = 0.0   # fractional CF uplift from siting
end

# ─────────────────────────────────────────────────────────────────────────────
# Financial parameters
# ─────────────────────────────────────────────────────────────────────────────

"""
System-wide and technology-specific financial parameters for one model year.

Mirrors data loaded by `d1_financials.gms`.
"""
Base.@kwdef struct FinancialParams
    year::Int
    discount_rate::Float64          = 0.05
    inflation_rate::Float64         = 0.025
    pvf_capital::Float64            = 1.0
    pvf_onm::Float64                = 1.0
    # Capital recovery factors by technology group
    crf::Dict{Symbol,Float64}       = Dict{Symbol,Float64}()
    # Incentives active this year (ITC fraction, PTC value per GWh)
    itc_fraction::Dict{Symbol,Float64}  = Dict{Symbol,Float64}()
    ptc_per_gwh::Dict{Symbol,Float64}   = Dict{Symbol,Float64}()
    h2_ptc_per_tonne::Dict{Symbol,Float64} = Dict{Symbol,Float64}()
end

# ─────────────────────────────────────────────────────────────────────────────
# Emission parameters
# ─────────────────────────────────────────────────────────────────────────────

"""
Emission rate and cap parameters.

Mirrors GAMS parameters `emit_rate`, `co2_cap`, `co2_tax`, `emit_tax`.
"""
Base.@kwdef struct EmissionParams
    # Emission rates by (tech_group, vintage_year) → t CO₂/GWh
    emit_rate::SparseParam{2}     = SparseParam((:tech, :vintage))
    # Annual caps by (pollutant, year) → Mt
    annual_cap::Dict{Tuple{Symbol,Int}, Float64}  = Dict()
    # Carbon price by year (M\$/Mt)
    co2_tax_per_mt::Dict{Int,Float64}             = Dict()
end

# ─────────────────────────────────────────────────────────────────────────────
# RPS / clean-energy standard parameters
# ─────────────────────────────────────────────────────────────────────────────

"""
RPS and clean-energy-standard requirement parameters.

Mirrors GAMS parameters for state and national RPS/CES constraints.
"""
Base.@kwdef struct RPSParams
    # Fraction of retail load that must come from RPS-eligible sources
    # by (state, year)
    rps_fraction::Dict{Tuple{Symbol,Int}, Float64}  = Dict()
    # Alternative-compliance-payment price (M\$/GWh) by (state, year)
    acp_price::Dict{Tuple{Symbol,Int}, Float64}     = Dict()
    # Set of RPS-eligible technologies
    eligible_techs::Set{Symbol}                     = Set{Symbol}()
end

# ─────────────────────────────────────────────────────────────────────────────
# Operational reserve requirements
# ─────────────────────────────────────────────────────────────────────────────

"""
Operating reserve requirement parameters.

Mirrors GAMS parameters `orperc`, `ramptime`, cost_opres.
"""
Base.@kwdef struct ReserveParams
    # Fraction of load that each reserve type must cover, by type
    requirement_frac::Dict{Symbol,Float64}    = Dict()
    # Maximum fraction of capacity that can provide each reserve type
    max_fraction::Dict{Symbol,Float64}        = Dict()
    # Cost of procuring reserves [M\$/GW-h], by type
    cost_per_gw_h::Dict{Symbol,Float64}       = Dict()
end

# ─────────────────────────────────────────────────────────────────────────────
# Planning reserve margin parameters
# ─────────────────────────────────────────────────────────────────────────────

"""
Planning reserve margin (capacity-adequacy) requirement.

Mirrors GAMS parameters `prm`, `cap_credit`, `cap_credit_szn`.
"""
Base.@kwdef struct PlanningReserveParams
    # Required reserve margin above peak load (fraction) by (area, year)
    prm_fraction::Dict{Tuple{Symbol,Int}, Float64}  = Dict()
    # Capacity credit by (tech_group, area, season, year)
    cap_credit::SparseParam{4}   = SparseParam((:tech, :area, :szn, :year))
    # Peak net import limit by (area, year)
    peak_net_import_gw::Dict{Tuple{Symbol,Int}, Float64} = Dict()
end

# ─────────────────────────────────────────────────────────────────────────────
# Growth constraint parameters
# ─────────────────────────────────────────────────────────────────────────────

"""
Technology deployment growth constraints.

Mirrors GAMS parameters `growth_limit_absolute`, `growth_penalty`.
"""
Base.@kwdef struct GrowthConstraintParams
    # Max absolute new capacity per year by (tech_group, state, year) [GW]
    limit_gw::SparseParam{3}  = SparseParam((:tech, :state, :year))
    # Growth-bin penalty cost [M\$/GW] applied if limit exceeded
    penalty_per_gw::SparseParam{2} = SparseParam((:tech, :state))
    # Number of growth bins (slack allowed at cost)
    n_bins::Int = 3
end

# ─────────────────────────────────────────────────────────────────────────────
# Switch settings
# ─────────────────────────────────────────────────────────────────────────────

"""
Runtime switch settings (the `Sw_*` and `GSw_*` scalars from scalars.csv).

Fields mirror the most frequently used GAMS switches.
"""
Base.@kwdef struct ModelSwitches
    # Solver
    solver::Symbol                  = :HiGHS
    mip_gap::Float64                = 1e-4

    # Temporal
    Sw_TimeTemporal::Int            = 0   # 0=representative, 1=full 8760
    Sw_HourlyCluster::Int           = 0

    # Transmission
    Sw_Transmission::Int            = 1
    Sw_TransIntraCost::Int          = 1
    Sw_TransSquiggle::Int           = 0   # 1=use hurdle rates

    # Storage / H2
    Sw_Storage::Int                 = 1
    Sw_H2::Int                      = 0
    Sw_CO2_Storage::Int             = 0

    # Reliability
    Sw_PRM_CapCredit::Int           = 1
    Sw_PRM_StressIterateMax::Int    = 3
    Sw_SkipAugurYear::Int           = 0   # 0=never skip; >0=skip Augur for years >= this

    # Emissions
    Sw_AnnualCap::Int               = 0   # 1=enforce CO₂ cap
    Sw_CarbonTax::Int               = 0   # 1=apply CO₂ price

    # RPS / policy
    Sw_RPS::Int                     = 1
    Sw_MGA::Int                     = 0   # modeling-to-generate-alternatives
    Sw_MGA_CostDelta::Float64       = 0.1

    # Financial
    Sw_FinancingCost::Symbol        = :default
    Sw_Incentives::Symbol           = :ira

    # Gas supply curve
    Sw_GasCurve::Int                = 0   # 0=flat price, 1-3=supply curve forms

    # Climate / water
    Sw_WaterMain::Int               = 0
    Sw_WaterCapacity::Int           = 0   # 1=enforce capacity + seasonal limits
    Sw_WaterUse::Int                = 0   # 1=also enforce per-season use limits

    # CO₂ detail
    Sw_CO2_Detail::Int              = 0   # alias for Sw_CO2_Storage (detailed network)

    # Growth constraints
    Sw_GrowthConstraints::Int       = 1

    # Production cost model mode (fixes investment)
    Sw_PCM::Int                     = 0
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level system container
# ─────────────────────────────────────────────────────────────────────────────

"""
ReEDSSystem – the master data container for a ReEDS case.

Analogous to `PowerSystems.System`; all data needed to construct the
optimisation model lives here.  Formulation code accesses data through
typed getter functions, never by directly indexing internals.
"""
struct ReEDSSystem
    name::String

    # Spatial
    hierarchy::SpatialHierarchy

    # Technologies (heterogeneous collection; dispatch on abstract type)
    technologies::Vector{AbstractTechnology}
    tech_index::Dict{String, AbstractTechnology}  # name → component

    # Transmission
    transmission::TransmissionNetwork

    # Existing (initial) capacity [GW] by (tech_name, vintage_year, area)
    initial_capacity::SparseParam{3}   # (:tech, :vintage_year_sym, :area)

    # Resource supply curves
    supply_curves::Dict{Tuple{Symbol,Symbol}, Vector{SupplyCurveBin}}  # (tech,area) → bins

    # Fuel prices [M\$/MMBtu] by (fuel, year)
    fuel_prices::Dict{Tuple{Symbol,Int}, Float64}

    # Parameters
    financial::Dict{Int, FinancialParams}        # year → params
    emissions::EmissionParams
    rps::RPSParams
    reserves::ReserveParams
    planning_reserve::PlanningReserveParams
    growth::GrowthConstraintParams

    # Model configuration
    model_years::ModelYears
    switches::ModelSwitches

    # Case path (for resolving relative data files)
    case_path::String
end

# ─────────────────────────────────────────────────────────────────────────────
# Typed getters (Sienna-style `get_components` pattern)
# ─────────────────────────────────────────────────────────────────────────────

"""Return all technologies of concrete or abstract type `T`."""
function get_components(::Type{T}, sys::ReEDSSystem) where T <: AbstractTechnology
    return filter(t -> t isa T, sys.technologies)
end

"""Return a single technology by name (throws if not found)."""
function get_component(::Type{T}, sys::ReEDSSystem, name::String) where T
    comp = get(sys.tech_index, name, nothing)
    comp isa T || error("Component '$name' not found or wrong type (expected $T)")
    return comp::T
end

"""Return all balancing area names."""
area_names(sys::ReEDSSystem) = area_names(sys.hierarchy)

"""Return all model years."""
model_years(sys::ReEDSSystem) = sys.model_years.years

"""Return fuel price [M\$/MMBtu] for a given fuel and year."""
fuel_price(sys::ReEDSSystem, fuel::Symbol, year::Int) =
    get(sys.fuel_prices, (fuel, year), 0.0)

"""Return supply-curve bins for a technology in a given area."""
supply_curve_bins(sys::ReEDSSystem, tech_group::Symbol, area::Symbol) =
    get(sys.supply_curves, (tech_group, area), SupplyCurveBin[])

"""Return initial (pre-existing) capacity [GW] for a tech cohort in an area."""
function initial_capacity_gw(sys::ReEDSSystem,
                              tech::Symbol, vintage::Symbol, area::Symbol)
    return sys.initial_capacity[tech, vintage, area]
end

"""Return the financial parameters for a given model year."""
financials(sys::ReEDSSystem, year::Int) = sys.financial[year]

"""Return the ModelSwitches."""
switches(sys::ReEDSSystem) = sys.switches
