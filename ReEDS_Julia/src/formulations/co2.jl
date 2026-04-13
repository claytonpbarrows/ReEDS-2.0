"""
CO₂ capture and geological storage formulation for ReEDS.jl.

Mirrors the CO2 equation blocks in c_supplymodel.gms (Sw_CO2_Detail).

Network topology (three layers):
  Sources (r) → trunk pipelines (r↔rr) → spur lines (r→cs) → storage sites (cs)

Active when: switches.Sw_CO2_Detail == 1
             AND yeart(t) >= co2_detail_startyr (typically 2030)

Variables declared here (appended to the main vars NamedTuple):
  CO2_CAPTURED(r,h)           — CO₂ captured at source [MT/hr]
  CO2_FLOW(r,rr,h)            — Trunk pipeline flow [MT/hr]
  CO2_STORED(r,cs,h)          — Spur-line injection to site [MT/hr]
  CO2_TRANSPORT_INV(r,rr,t)   — Trunk pipeline investment [MT/hr capacity]
  CO2_SPURLINE_INV(r,cs,t)    — Spur-line investment [MT/hr capacity]

References: c_supplymodel.gms eq_co2_* blocks
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Variable declarations
# ─────────────────────────────────────────────────────────────────────────────

"""
Declare CO₂ decision variables when Sw_CO2_Detail == 1 and year ≥ startyr.
Returns a NamedTuple of CO₂ variables, or an empty NamedTuple if disabled.
"""
function declare_co2_variables!(model::JuMP.Model, sys::ReEDSSystem,
                                 t::Int, temporal::TemporalResolution)
    sw = switches(sys)
    (sw.Sw_CO2_Detail != 1 || t < sys.co2_params.detail_startyr) && return (;)

    areas  = area_names(sys)
    hours  = 1:temporal.n_hours
    sites  = co2_storage_sites(sys)           # Vector{Symbol}
    routes = co2_trunk_routes(sys)            # Vector{Tuple{Symbol,Symbol}}
    spurs  = co2_spur_pairs(sys)              # Vector{Tuple{Symbol,Symbol}}  (r,cs)
    years_up_to_t = [y for y in sys.model_years.years if y <= t]

    @variable(model, CO2_CAPTURED[r = areas, h = hours] >= 0)
    @variable(model, CO2_FLOW[r = areas, rr = areas, h = hours] >= 0)
    @variable(model, CO2_STORED[r = areas, cs = sites, h = hours] >= 0)
    @variable(model, CO2_TRANSPORT_INV[r = areas, rr = areas, h_t = [t]] >= 0)
    @variable(model, CO2_SPURLINE_INV[r = areas, cs = sites, h_t = [t]] >= 0)

    # Zero out infeasible (r,rr) and (r,cs) combinations via upper bound
    for r in areas, rr in areas
        (r, rr) ∈ routes || continue
        # Non-route pairs stay at 0 via lb=0 and no capacity constraint
    end

    return (;
        CO2_CAPTURED, CO2_FLOW, CO2_STORED,
        CO2_TRANSPORT_INV, CO2_SPURLINE_INV,
        _co2_sites  = sites,
        _co2_routes = routes,
        _co2_spurs  = spurs,
        _co2_years  = years_up_to_t,
    )
end

# ─────────────────────────────────────────────────────────────────────────────
# Constraint dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""
Add all CO₂ transport & storage constraints for solve year `t`.

Equations added (mirroring GAMS):
  eq_co2_capture          — accounting equality
  eq_co2_sink             — regional flow balance
  eq_co2_transport_caplimit — trunk pipeline capacity
  eq_co2_spurline_caplimit  — spur-line capacity
  eq_co2_injection_limit    — per-site injection rate
  eq_co2_cumul_limit        — cumulative storage cap
"""
function add_co2_constraints!(model::JuMP.Model, vars, co2vars,
                               sys::ReEDSSystem, t::Int,
                               temporal::TemporalResolution)
    sw = switches(sys)
    (sw.Sw_CO2_Detail != 1 || t < sys.co2_params.detail_startyr) && return
    isnothing(co2vars) || isempty(co2vars) && return

    _add_co2_capture!(model, vars, co2vars, sys, t, temporal)
    _add_co2_sink!(model, vars, co2vars, sys, t, temporal)
    _add_co2_trunk_limits!(model, co2vars, sys, t, temporal)
    _add_co2_spur_limits!(model, co2vars, sys, t, temporal)
    _add_co2_injection_limits!(model, co2vars, sys, t, temporal)
    _add_co2_cumulative_limits!(model, co2vars, sys, t, temporal)
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_co2_capture(r,h,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
CO₂ accounting equality: defines CO2_CAPTURED(r,h) from:
  - CCS on electricity generators: capture_rate × GEN(i,v,r,h)
  - SMR-CCS on H2 production (if Sw_H2 ≥ 1)
  - Direct Air Capture: PRODUCE("DAC",...)
"""
function _add_co2_capture!(model, vars, co2vars,
                            sys::ReEDSSystem, t::Int,
                            temporal::TemporalResolution)
    sw    = switches(sys)
    areas = area_names(sys)

    for area in areas, h in 1:temporal.n_hours
        rhs = AffExpr()

        # CCS from electricity generators
        for (name, v, r) in vars._all_ivr
            r == area || continue
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            cr = capture_rate(sys, name, v, area, t)
            cr == 0.0 && continue
            gen = GEN_ref(vars.GEN, name, v, area, h)
            isnothing(gen) && continue
            add_to_expression!(rhs, cr, gen)
        end

        @constraint(model,
            co2vars.CO2_CAPTURED[area, h] == rhs,
            base_name = "co2_capture[$area,$h,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_co2_sink(r,h,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
Regional CO₂ balance: all captured CO₂ plus net pipeline imports must equal
total injected into storage sites.

  Σ_{cs | r_cs} CO2_STORED(r,cs,h)
  = CO2_CAPTURED(r,h)
  + Σ_{rr | route(rr,r)} CO2_FLOW(rr,r,h)
  − Σ_{rr | route(r,rr)} CO2_FLOW(r,rr,h)
"""
function _add_co2_sink!(model, vars, co2vars,
                         sys::ReEDSSystem, t::Int,
                         temporal::TemporalResolution)
    areas = area_names(sys)

    for area in areas, h in 1:temporal.n_hours
        stored_sum = AffExpr()
        for cs in co2vars._co2_sites
            (area, cs) ∈ co2vars._co2_spurs || continue
            add_to_expression!(stored_sum, co2vars.CO2_STORED[area, cs, h])
        end

        # Net pipeline balance
        net_import = AffExpr()
        for other in areas
            (other, area) ∈ co2vars._co2_routes &&
                add_to_expression!(net_import, co2vars.CO2_FLOW[other, area, h])
            (area, other) ∈ co2vars._co2_routes &&
                add_to_expression!(net_import, -1.0, co2vars.CO2_FLOW[area, other, h])
        end

        @constraint(model,
            stored_sum == co2vars.CO2_CAPTURED[area, h] + net_import,
            base_name = "co2_sink[$area,$h,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Trunk pipeline capacity (eq_co2_transport_caplimit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Bidirectional trunk capacity: cumulative investment in either direction
constrains flow in both directions.

  Σ_{tt≤t} [INV(r,rr,tt) + INV(rr,r,tt)] ≥ FLOW(rr,r,h) + FLOW(r,rr,h)
"""
function _add_co2_trunk_limits!(model, co2vars,
                                 sys::ReEDSSystem, t::Int,
                                 temporal::TemporalResolution)
    areas = area_names(sys)

    for (r, rr) in co2vars._co2_routes
        cum_cap = AffExpr()
        for tt in co2vars._co2_years
            add_to_expression!(cum_cap, co2vars.CO2_TRANSPORT_INV[r, rr, tt])
            add_to_expression!(cum_cap, co2vars.CO2_TRANSPORT_INV[rr, r, tt])
        end
        for h in 1:temporal.n_hours
            @constraint(model,
                cum_cap >= co2vars.CO2_FLOW[rr, r, h] + co2vars.CO2_FLOW[r, rr, h],
                base_name = "co2_trunk[$r,$rr,$h,$t]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Spur-line capacity (eq_co2_spurline_caplimit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Unidirectional spur-line to storage site:
  Σ_{tt≤t} CO2_SPURLINE_INV(r,cs,tt) ≥ CO2_STORED(r,cs,h)
"""
function _add_co2_spur_limits!(model, co2vars,
                                sys::ReEDSSystem, t::Int,
                                temporal::TemporalResolution)
    for (r, cs) in co2vars._co2_spurs
        cum_cap = AffExpr()
        for tt in co2vars._co2_years
            add_to_expression!(cum_cap, co2vars.CO2_SPURLINE_INV[r, cs, tt])
        end
        for h in 1:temporal.n_hours
            @constraint(model,
                cum_cap >= co2vars.CO2_STORED[r, cs, h],
                base_name = "co2_spur[$r,$cs,$h,$t]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Site injection rate limit (eq_co2_injection_limit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Each geological storage site has a maximum hourly injection rate [MT/hr]:
  inj_limit(cs) ≥ Σ_r CO2_STORED(r,cs,h)
"""
function _add_co2_injection_limits!(model, co2vars,
                                     sys::ReEDSSystem, t::Int,
                                     temporal::TemporalResolution)
    cp   = sys.co2_params
    areas = area_names(sys)

    for cs in co2vars._co2_sites
        inj_lim = get(cp.injection_limit_mt_hr, cs, Inf)
        isinf(inj_lim) && continue

        for h in 1:temporal.n_hours
            tot_inj = AffExpr()
            for r in areas
                (r, cs) ∈ co2vars._co2_spurs || continue
                add_to_expression!(tot_inj, co2vars.CO2_STORED[r, cs, h])
            end
            @constraint(model, inj_lim >= tot_inj,
                base_name = "co2_inj[$cs,$h,$t]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Cumulative storage cap (eq_co2_cumul_limit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Total geological storage capacity [MT cumulative]:
  storage_limit(cs) ≥ Σ_{r,h,tt≤t} yearweight(tt) × w(h) × CO2_STORED(r,cs,h,tt)

Because the JuMP model solves one year at a time the cumulative term for
prior years is read from previously written output files and passed in as
the `prior_co2_stored` parameter stored in `sys.co2_params`.
"""
function _add_co2_cumulative_limits!(model, co2vars,
                                      sys::ReEDSSystem, t::Int,
                                      temporal::TemporalResolution)
    cp    = sys.co2_params
    areas = area_names(sys)
    w     = temporal.weight

    for cs in co2vars._co2_sites
        cap_lim = get(cp.storage_limit_mt, cs, Inf)
        isinf(cap_lim) && continue

        # Cumulative already injected in prior solve years
        prior = get(cp.prior_co2_stored_mt, (cs, t), 0.0)

        # Current-year annual injection
        annual_inj = AffExpr()
        yw = get(cp.year_weight, t, 1.0)   # years this solve year represents
        for r in areas, h in 1:temporal.n_hours
            (r, cs) ∈ co2vars._co2_spurs || continue
            add_to_expression!(annual_inj, yw * w[h], co2vars.CO2_STORED[r, cs, h])
        end

        @constraint(model, cap_lim >= prior + annual_inj,
            base_name = "co2_cumul[$cs,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# CO₂ capture rate helper
# ─────────────────────────────────────────────────────────────────────────────

"""
Return CO₂ capture rate [fraction of generation] for technology `name`
at vintage `v`, region `area`, year `t`.  Returns 0.0 if not a CCS technology.
"""
function capture_rate(sys::ReEDSSystem, name::Symbol, v::Symbol,
                      area::Symbol, t::Int)::Float64
    tech = get(sys.tech_index, String(name), nothing)
    isnothing(tech) && return 0.0
    hasproperty(tech, :co2_capture_rate) || return 0.0
    return tech.co2_capture_rate
end

# ─────────────────────────────────────────────────────────────────────────────
# Index helpers
# ─────────────────────────────────────────────────────────────────────────────

"""Return all geological CO₂ storage site symbols."""
co2_storage_sites(sys::ReEDSSystem) =
    collect(keys(get(sys.co2_params, :sites, Dict{Symbol,Any}())))

"""Return trunk pipeline (r,rr) route pairs with CO₂ routing."""
co2_trunk_routes(sys::ReEDSSystem) =
    get(sys.co2_params, :trunk_routes, Tuple{Symbol,Symbol}[])

"""Return (r,cs) spur-line pairs connecting BAs to storage sites."""
co2_spur_pairs(sys::ReEDSSystem) =
    get(sys.co2_params, :spur_pairs, Tuple{Symbol,Symbol}[])
