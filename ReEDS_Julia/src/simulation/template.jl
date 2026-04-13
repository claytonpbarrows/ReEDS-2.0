"""
Problem template for ReEDS.jl.

Analogous to `PowerSimulations.ProblemTemplate`: specifies which formulation
types are active for each component category, without containing any data.

The template is composed by calling `set_formulation!` for each technology
abstract type.  At solve time, the formulation tokens are used to dispatch
to the correct `add_*_constraints!` specialisation.

This design allows users to swap formulations (e.g. `CopperPlate` instead of
`TransportNetwork`) without touching the data layer.
"""

# ─────────────────────────────────────────────────────────────────────────────
# Template struct
# ─────────────────────────────────────────────────────────────────────────────

"""
Specifies the mathematical formulations used for each component category.

Fields store formulation-type tokens (singleton structs from common/types.jl).
"""
mutable struct ProblemTemplate
    network_formulation::AbstractNetworkFormulation
    capacity_formulation::AbstractCapacityFormulation
    dispatch_formulations::Dict{Type,AbstractDispatchFormulation}
    reserve_formulation::AbstractReserveFormulation

    # Feature flags (mirror Sw_* switches but at the template level)
    include_emissions::Bool
    include_rps::Bool
    include_storage::Bool
    include_h2::Bool
    include_growth_constraints::Bool
end

"""Construct a default template: TransportNetwork + SupplyCurve capacity."""
function ProblemTemplate(;
        network     = TransportNetwork(),
        capacity    = SupplyCurveCapacityExpansion(),
        reserve     = PlanningReserveMargin(),
        include_emissions = false,
        include_rps       = true,
        include_storage   = true,
        include_h2        = false,
        include_growth    = true)

    dispatch = Dict{Type,AbstractDispatchFormulation}(
        AbstractThermalGenerator   => ThermalDispatch(),
        AbstractRenewableGenerator => RenewableCurtailable(),
        AbstractHydroGenerator     => HydroEnergyDispatch(),
        AbstractBatteryStorage     => BatteryDispatch(),
        AbstractDemandSideResource => DemandResponseShed(),
    )

    return ProblemTemplate(
        network, capacity, dispatch, reserve,
        include_emissions, include_rps, include_storage, include_h2,
        include_growth,
    )
end

"""Override the dispatch formulation for a specific technology abstract type."""
function set_formulation!(tmpl::ProblemTemplate,
                           tech_type::Type{<:AbstractTechnology},
                           formulation::AbstractDispatchFormulation)
    tmpl.dispatch_formulations[tech_type] = formulation
end

"""Override the network formulation."""
set_network!(tmpl::ProblemTemplate, f::AbstractNetworkFormulation) =
    (tmpl.network_formulation = f)

"""Override the capacity expansion formulation."""
set_capacity!(tmpl::ProblemTemplate, f::AbstractCapacityFormulation) =
    (tmpl.capacity_formulation = f)

# ─────────────────────────────────────────────────────────────────────────────
# Template ← switch synchronisation
# ─────────────────────────────────────────────────────────────────────────────

"""
Build a `ProblemTemplate` from the model switches in `sys`.

All Sw_* flags are respected so that the template matches the runtime config.
"""
function ProblemTemplate(sys::ReEDSSystem)
    sw = switches(sys)

    net = sw.Sw_Transmission == 0 ? CopperPlate() : TransportNetwork()

    return ProblemTemplate(;
        network           = net,
        include_emissions = sw.Sw_AnnualCap == 1,
        include_rps       = sw.Sw_RPS == 1,
        include_storage   = sw.Sw_Storage == 1,
        include_h2        = sw.Sw_H2 == 1,
        include_growth    = sw.Sw_GrowthConstraints == 1,
    )
end
