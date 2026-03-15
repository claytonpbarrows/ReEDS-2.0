"""
ReEDS.jl — Regional Energy Deployment System in Julia/JuMP

A Julia re-implementation of the NREL ReEDS capacity expansion model,
replacing the GAMS dependency with JuMP following NREL-Sienna design principles:

  - Separation of data model (models/) from optimization logic (formulations/)
  - Type hierarchy enabling generic formulations across technology groups
  - Multiple dispatch for per-technology formulation specialisation
  - Template-based problem specification (ProblemTemplate)
  - Sequential year solve orchestration (SimulationSequence)
  - Backward-compatible CSV/HDF5 output for existing post-processing tools

# Quick start

```julia
using ReEDS
simulate("/path/to/inputs_case"; output_dir="outputs")
```

# Architecture

```
ReEDS.jl
├── common/
│   ├── types.jl        — abstract type hierarchy + formulation tokens
│   └── definitions.jl  — constants, SparseParam, set definitions
├── models/
│   ├── technology.jl   — concrete generator / storage data types
│   ├── region.jl       — spatial hierarchy (BAs, states, interconnects)
│   ├── transmission.jl — transmission corridor data types
│   ├── time_series.jl  — temporal data containers
│   └── system.jl       — ReEDSSystem top-level container + getters
├── io/
│   ├── readers.jl      — load_system() and per-file loaders
│   └── writers.jl      — write_year_outputs(), write_combined_outputs()
├── formulations/
│   ├── variables.jl    — JuMP variable declarations (declare_variables!)
│   ├── capacity.jl     — capacity tracking + supply curve constraints
│   ├── dispatch.jl     — energy balance + per-tech capacity limits
│   ├── transmission.jl — flow limits + PRM trade limits
│   ├── storage.jl      — SoC balance + storage power/energy limits
│   ├── ancillary.jl    — reserves, PRM, emissions, RPS, growth
│   └── objective.jl    — cost objective (set_objective!)
└── simulation/
    ├── template.jl     — ProblemTemplate
    ├── problem.jl      — DecisionModel (build! / solve! / write_results!)
    └── sequence.jl     — SimulationSequence (run!) + Augur bridge
```
"""
module ReEDS

# ─────────────────────────────────────────────────────────────────────────────
# Imports
# ─────────────────────────────────────────────────────────────────────────────

using CSV
using DataFrames
using Dates
using HDF5
using JuMP
using HiGHS
using JSON
using Logging
using OrderedCollections
using Statistics

import MathOptInterface as MOI

# ─────────────────────────────────────────────────────────────────────────────
# Core infrastructure (order matters — types before models before formulations)
# ─────────────────────────────────────────────────────────────────────────────

include("common/types.jl")
include("common/definitions.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Data models
# ─────────────────────────────────────────────────────────────────────────────

include("models/time_series.jl")
include("models/technology.jl")
include("models/region.jl")
include("models/transmission.jl")
include("models/system.jl")

# ─────────────────────────────────────────────────────────────────────────────
# I/O layer
# ─────────────────────────────────────────────────────────────────────────────

include("io/readers.jl")
include("io/writers.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Formulation layer (all depend on models + definitions)
# ─────────────────────────────────────────────────────────────────────────────

include("formulations/variables.jl")
include("formulations/capacity.jl")
include("formulations/dispatch.jl")
include("formulations/transmission.jl")
include("formulations/storage.jl")
include("formulations/h2.jl")
include("formulations/co2.jl")
include("formulations/water.jl")
include("formulations/ancillary.jl")
include("formulations/objective.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Simulation orchestration
# ─────────────────────────────────────────────────────────────────────────────

include("simulation/template.jl")
include("simulation/problem.jl")
include("simulation/sequence.jl")

# MGA depends on DecisionModel/ProblemTemplate from simulation/
include("formulations/mga.jl")

# ─────────────────────────────────────────────────────────────────────────────
# Public API exports
# ─────────────────────────────────────────────────────────────────────────────

# --- Types ---
export AbstractReEDSComponent, AbstractTechnology, AbstractTopology
export AbstractGenerator, AbstractThermalGenerator, AbstractRenewableGenerator
export AbstractHydroGenerator, AbstractStorageTechnology, AbstractBatteryStorage
export AbstractHydrogenTechnology, AbstractCCSTechnology
export AbstractDemandSideResource, AbstractTransmission

# Formulation tokens
export StandardCapacityExpansion, SupplyCurveCapacityExpansion, PrescribedCapacity
export ThermalDispatch, ThermalMinGenDispatch
export RenewableFixed, RenewableCurtailable
export HydroEnergyDispatch, PumpedStorageDispatch
export BatteryDispatch, DemandResponseShed, EVManagedCharging
export TransportNetwork, CopperPlate
export SpinningReserve, QuickstartReserve, PlanningReserveMargin

# Concrete data types
export ThermalGenerator, RenewableGenerator, HydroGenerator
export PumpedHydroGenerator, BatteryStorage, PVBatteryHybrid
export DemandResponse, EVManagedChargingResource
export TechCostParams, TechPerfParams, Vintage, TechVintage

export BalancingArea, StateRegion, CensusDivision, Interconnection, SpatialHierarchy
export TransmissionCorridor, TransmissionNetwork, ConverterStation
export LoadProfile, CapacityFactorProfile, HydroSeasonalCF
export TemporalResolution, StressPeriod, YearTemporalData, ModelYears

export SupplyCurveBin, FinancialParams, EmissionParams, RPSParams
export ReserveParams, PlanningReserveParams, GrowthConstraintParams
export ModelSwitches, ReEDSSystem

# --- Constants ---
export HOURS_PER_YEAR, COST_SCALE, DEFAULT_FEASIBILITY_TOL, DEFAULT_OPTIMALITY_TOL

# --- System getters ---
export get_name, get_id, get_tech_group
export get_components, get_component
export area_names, model_years, fuel_price, supply_curve_bins
export initial_capacity_gw, financials, switches
export areas_in_state, areas_in_interconnect
export existing_capacity, outgoing

# --- I/O ---
export load_system, load_switches, load_model_years, load_hierarchy
export load_initial_capacity, load_supply_curves, load_technologies
export load_transmission, load_fuel_prices, load_financial_params
export load_temporal_resolution, load_hourly_load, load_capacity_factors
export write_year_outputs, write_combined_outputs

# --- Formulations ---
export declare_variables!, active_ivr, active_corridors
export add_capacity_constraints!, add_dispatch_constraints!
export add_transmission_constraints!, add_storage_constraints!
export add_ancillary_constraints!, set_objective!
export GEN_ref, CURT_ref, OR_ref

# H₂ / CO₂ / Water
export add_h2_constraints!, declare_h2_variables!
export add_co2_constraints!, declare_co2_variables!
export add_water_constraints!, declare_water_variables!, water_slack_penalty
export emit_rate, capture_rate, water_rate
export co2_storage_sites, co2_trunk_routes, co2_spur_pairs
export water_using_ivr, water_supply_types

# MGA
export add_mga_cost_envelope!, set_mga_objective!, run_mga_sequence
export declare_mga_variable!, MGARun

# Writers
export write_pcm_outputs

# --- Simulation ---
export ProblemTemplate, set_formulation!, set_network!, set_capacity!
export DecisionModel, build!, solve!, write_results!
export SimulationSequence, run!
export simulate

# --- Utilities ---
export SparseParam

end # module ReEDS
