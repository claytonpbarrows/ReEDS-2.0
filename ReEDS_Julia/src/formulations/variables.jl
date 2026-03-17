"""
JuMP variable declarations for the ReEDS capacity-expansion model.

Mirrors the GAMS variable declarations in c_supplymodel.gms.

All variables are created on the JuMP `model` and stored in a `ModelVars`
NamedTuple that is passed to constraint and objective functions, keeping the
formulation code independent of how variables are named internally.

Naming convention follows GAMS exactly so that GAMS↔Julia diffs are readable:
  CAP, INV, GEN, FLOW, STORAGE_LEVEL, OPRES, etc.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Index set helper (builds ordered arrays of valid keys for each variable)
# ─────────────────────────────────────────────────────────────────────────────

"""
Compute the active (i, v, r) technology-vintage-area triples for the current
solve year `t`, including both new investment vintages and existing capacity.
"""
function active_ivr(sys::ReEDSSystem, t::Int)
    triples = Tuple{Symbol,Symbol,Symbol}[]
    areas   = area_names(sys)

    for tech in sys.technologies
        name = Symbol(get_name(tech))

        for area in areas
            # Existing capacity (init vintage)
            sys.initial_capacity[name, :init, area] > 0 &&
                push!(triples, (name, :init, area))

            # Investment vintages up to and including t
            for yr in sys.model_years.years
                yr > t && break
                sys.initial_capacity[name, Symbol(yr), area] > 0 &&
                    push!(triples, (name, Symbol(yr), area))
            end
        end
    end
    return unique!(triples)
end

"""
Return all (r, rr, trtype) transmission corridor keys for the network.
Both directed and (for AC) their reverse are included.
"""
function active_corridors(sys::ReEDSSystem)
    return collect(keys(sys.transmission.corridors))
end

# ─────────────────────────────────────────────────────────────────────────────
# Variable declaration
# ─────────────────────────────────────────────────────────────────────────────

"""
    declare_variables!(model, sys, t, temporal) → NamedTuple

Declare all JuMP decision variables for a single model-year solve.

Returns a NamedTuple of variable containers, grouped by category, which
is passed to every constraint-building function (no global state).
"""
function declare_variables!(model::JuMP.Model,
                             sys::ReEDSSystem,
                             t::Int,
                             temporal::TemporalResolution)

    areas      = area_names(sys)
    hours      = 1:temporal.n_hours
    seasons    = collect(keys(temporal.hours_in_season))
    ortypes    = collect(RESERVE_TYPES)
    corridors  = active_corridors(sys)
    sw         = switches(sys)

    # Collect index sets by technology category.
    # NOTE: use nested `for ... for ...` (not comma-separated) to produce
    # a flat Vector instead of a Matrix.
    thermal_ivr   = [(Symbol(get_name(t2)), :init, a)
                     for t2 in get_components(AbstractThermalGenerator, sys)
                     for a  in areas]
    vre_ivr       = [(Symbol(get_name(t2)), :init, a)
                     for t2 in get_components(AbstractRenewableGenerator, sys)
                     for a  in areas]
    storage_ivr   = [(Symbol(get_name(t2)), :init, a)
                     for t2 in get_components(AbstractBatteryStorage, sys)
                     for a  in areas]
    hydro_ivr     = [(Symbol(get_name(t2)), :init, a)
                     for t2 in get_components(AbstractHydroGenerator, sys)
                     for a  in areas]
    all_gen_ivr   = vcat(thermal_ivr, vre_ivr, hydro_ivr, storage_ivr)

    # ── Capacity variables (GW) ───────────────────────────────────────────────

    # Total installed capacity: CAP(i, v, r, t)
    @variable(model, CAP[ivr = all_gen_ivr, h_t = [t]] >= 0)

    # New investment: INV(i, v, r, t)
    @variable(model, INV[ivr = all_gen_ivr, h_t = [t]] >= 0)

    # Storage power capacity (tracked separately)
    @variable(model, CAP_STOR[ivr = storage_ivr, h_t = [t]] >= 0)
    @variable(model, INV_STOR[ivr = storage_ivr, h_t = [t]] >= 0)

    # Storage energy capacity (GWh): separate decision for multi-duration storage
    @variable(model, INV_ENERGY[ivr = storage_ivr, h_t = [t]] >= 0)

    # Transmission capacity (GW): indexed by corridor
    @variable(model, CAPTRAN_ENERGY[c = corridors, h_t = [t]] >= 0)

    # New transmission investment
    @variable(model, INVTRAN[c = corridors, h_t = [t]] >= 0)

    # ── Operational variables ─────────────────────────────────────────────────

    # Generation (GWh per hour): GEN(i, v, r, h, t)
    @variable(model, GEN[ivr = all_gen_ivr, h = hours] >= 0)

    # Curtailment of VRE: CURT(i, v, r, h, t)
    @variable(model, CURT[ivr = vre_ivr, h = hours] >= 0)

    # Storage charging (GW): STORAGE_IN(i, v, r, h)
    @variable(model, STORAGE_IN[ivr = storage_ivr, h = hours] >= 0)

    # Storage state-of-charge (GWh): STORAGE_LEVEL(i, v, r, h)
    @variable(model, STORAGE_LEVEL[ivr = storage_ivr, h = hours] >= 0)

    # Transmission power flow (GW, signed +/- for direction): FLOW(r, rr, trtype, h)
    @variable(model, FLOW[c = corridors, h = hours])

    # ── Reserve variables (GW headroom) ──────────────────────────────────────

    # Operating reserve provision: OPRES(ortype, i, v, r, h)
    @variable(model, OPRES[ot = ortypes, ivr = all_gen_ivr, h = hours] >= 0)

    # ── Planning reserve margin trade (GW) ───────────────────────────────────

    @variable(model, PRMTRADE[r = areas, rr = areas, h_t = [t]] >= 0)

    # ── Load/flex variables (GW) ──────────────────────────────────────────────

    # Dropped load (involuntary curtailment; heavily penalised)
    @variable(model, DROPPED[r = areas, h = hours] >= 0)

    # Excess generation (spilled energy; lightly penalised)
    @variable(model, EXCESS[r = areas, h = hours] >= 0)

    # Flexible load shift (demand response, EV flex)
    @variable(model, FLEX[r = areas, h = hours] >= 0)

    # ── Growth-constraint slack bins ──────────────────────────────────────────

    if sw.Sw_GrowthConstraints == 1
        tech_states = [
            (Symbol(get_name(tc)), Symbol(st))
            for tc in sys.technologies
            for st in keys(sys.hierarchy.states)
        ]
        @variable(model, GROWTH_BIN[ts = tech_states, b = 1:sys.growth.n_bins] >= 0)
    end

    return (;
        # Capacity
        CAP, INV, CAP_STOR, INV_STOR, INV_ENERGY,
        CAPTRAN_ENERGY, INVTRAN,
        # Operations
        GEN, CURT, STORAGE_IN, STORAGE_LEVEL, FLOW,
        # Reserves
        OPRES, PRMTRADE,
        # Load
        DROPPED, EXCESS, FLEX,
        # Index sets (passed along for constraint building)
        _areas      = areas,
        _hours      = hours,
        _seasons    = seasons,
        _ortypes    = ortypes,
        _corridors  = corridors,
        _all_ivr    = all_gen_ivr,
        _thermal_ivr = thermal_ivr,
        _vre_ivr    = vre_ivr,
        _storage_ivr = storage_ivr,
        _hydro_ivr  = hydro_ivr,
    )
end
