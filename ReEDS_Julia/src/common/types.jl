"""
Abstract type hierarchy for ReEDS.jl following NREL-Sienna design principles.

The hierarchy separates data identity (what a component IS) from mathematical
representation (how it is formulated in the optimization), enabling:
  - Generic formulation code across technology groups
  - Extension to new technologies without breaking changes
  - Separation of data model from optimization model
"""

# ─────────────────────────────────────────────────────────────────────────────
# Top-level infrastructure types
# ─────────────────────────────────────────────────────────────────────────────

"""Root abstract type for all ReEDS infrastructure components."""
abstract type AbstractReEDSComponent end

"""Abstract type for physical power-system technologies."""
abstract type AbstractTechnology <: AbstractReEDSComponent end

"""Abstract type for spatial topology components."""
abstract type AbstractTopology <: AbstractReEDSComponent end

"""Abstract type for temporal data attached to a component."""
abstract type AbstractTimeSeries <: AbstractReEDSComponent end

# ─────────────────────────────────────────────────────────────────────────────
# Technology subtree
# ─────────────────────────────────────────────────────────────────────────────

"""Generation technologies (dispatchable, must-run, or VRE)."""
abstract type AbstractGenerator <: AbstractTechnology end

"""Thermal combustion or nuclear generators."""
abstract type AbstractThermalGenerator <: AbstractGenerator end

"""Variable renewable energy generators (wind, solar)."""
abstract type AbstractRenewableGenerator <: AbstractGenerator end

"""Hydropower generators (conventional and pumped storage)."""
abstract type AbstractHydroGenerator <: AbstractGenerator end

"""Storage technologies (electrical, hydrogen, thermal)."""
abstract type AbstractStorageTechnology <: AbstractTechnology end

"""Electrical battery storage."""
abstract type AbstractBatteryStorage <: AbstractStorageTechnology end

"""Hydrogen production and storage infrastructure."""
abstract type AbstractHydrogenTechnology <: AbstractTechnology end

"""Carbon capture and storage (CCS) infrastructure."""
abstract type AbstractCCSTechnology <: AbstractTechnology end

"""Demand-side resources (DR, managed EV charging)."""
abstract type AbstractDemandSideResource <: AbstractTechnology end

"""Transmission infrastructure."""
abstract type AbstractTransmission <: AbstractTechnology end

# ─────────────────────────────────────────────────────────────────────────────
# Formulation abstract types (dispatch key for JuMP model construction)
#
# Following Sienna: the formulation type carries NO data.  It is used purely
# as a dispatch token so that methods can specialise constraint / variable
# generation per (TechType, FormulationType) pair.
# ─────────────────────────────────────────────────────────────────────────────

"""Abstract formulation token for capacity-expansion decisions."""
abstract type AbstractCapacityFormulation end

"""Abstract formulation token for operational dispatch decisions."""
abstract type AbstractDispatchFormulation end

"""Abstract formulation token for transmission network representations."""
abstract type AbstractNetworkFormulation end

"""Abstract formulation token for reserve requirements."""
abstract type AbstractReserveFormulation end

# ── Capacity-expansion formulations ──────────────────────────────────────────

"""Standard greenfield investment + retirement model."""
struct StandardCapacityExpansion <: AbstractCapacityFormulation end

"""Capacity expansion with supply-curve resource bins."""
struct SupplyCurveCapacityExpansion <: AbstractCapacityFormulation end

"""Exogenously prescribed builds (no optimisation of investment)."""
struct PrescribedCapacity <: AbstractCapacityFormulation end

# ── Dispatch formulations ─────────────────────────────────────────────────────

"""Fully dispatchable thermal unit (no commitment binary)."""
struct ThermalDispatch <: AbstractDispatchFormulation end

"""Economic dispatch with must-run minimum generation floor."""
struct ThermalMinGenDispatch <: AbstractDispatchFormulation end

"""Fixed-profile variable renewable (CF from weather year)."""
struct RenewableFixed <: AbstractDispatchFormulation end

"""Curtailable renewable dispatch."""
struct RenewableCurtailable <: AbstractDispatchFormulation end

"""Hydropower with seasonal energy budget."""
struct HydroEnergyDispatch <: AbstractDispatchFormulation end

"""Pumped hydro with full storage inventory tracking."""
struct PumpedStorageDispatch <: AbstractDispatchFormulation end

"""Battery storage with intra-day energy balance."""
struct BatteryDispatch <: AbstractDispatchFormulation end

"""Demand-response load-shedding resource."""
struct DemandResponseShed <: AbstractDispatchFormulation end

"""EV managed charging (flexible load + storage)."""
struct EVManagedCharging <: AbstractDispatchFormulation end

# ── Network formulations ──────────────────────────────────────────────────────

"""Transport (copper-plate within zone, line limits between zones)."""
struct TransportNetwork <: AbstractNetworkFormulation end

"""No inter-zone transmission (isolated balancing areas)."""
struct CopperPlate <: AbstractNetworkFormulation end

# ── Reserve formulations ──────────────────────────────────────────────────────

"""Requirement met by any online capacity with headroom."""
struct SpinningReserve <: AbstractReserveFormulation end

"""Requirement that can be met by offline (quick-start) units."""
struct QuickstartReserve <: AbstractReserveFormulation end

"""Planning-reserve-margin (capacity adequacy)."""
struct PlanningReserveMargin <: AbstractReserveFormulation end

# ─────────────────────────────────────────────────────────────────────────────
# Interface contract (mandatory methods for all AbstractReEDSComponent)
# ─────────────────────────────────────────────────────────────────────────────

"""Return the canonical string name of a component."""
function get_name end

"""Return the unique string identifier of a component."""
function get_id end

"""Return the technology group symbol (e.g. :wind_ons, :upv, :coal)."""
function get_tech_group end
