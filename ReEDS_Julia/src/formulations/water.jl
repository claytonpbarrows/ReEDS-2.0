"""
Water availability and usage constraints for ReEDS.jl.

Mirrors the water equation blocks in c_supplymodel.gms (Sw_WaterMain).

Three nested activation levels:
  Sw_WaterMain     — enables WAT accounting variable
  Sw_WaterCapacity — also enforces capacity and seasonal use limits
  Sw_WaterUse      — also enforces per-season usage ≤ availability fraction

Variables declared here (appended to the main vars NamedTuple):
  WAT(i,v,w,r,h)              — water consumed [Mgal/hr]
  WATCAP(i,v,r,t)             — annual water capacity demand [Mgal/yr]
  WATER_CAPACITY_LIMIT_SLACK(wst,r,t) — slack for binding water limits [Mgal]

Water types (w): :withdrawal, :consumption (indexed as water source type)
Water supply types (wst): e.g., :fresh_surface, :fresh_ground, :saline

References: c_supplymodel.gms eq_water_* blocks
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Variable declarations
# ─────────────────────────────────────────────────────────────────────────────

"""
Declare water variables when Sw_WaterMain == 1.
"""
function declare_water_variables!(model::JuMP.Model, sys::ReEDSSystem,
                                   t::Int, temporal::TemporalResolution)
    sw = switches(sys)
    sw.Sw_WaterMain == 0 && return (;)

    areas  = area_names(sys)
    hours  = 1:temporal.n_hours
    wtypes = [:withdrawal, :consumption]
    wst    = water_supply_types(sys)

    # Water-using technologies
    water_ivr = water_using_ivr(sys, areas)
    isempty(water_ivr) && return (;)

    @variable(model, WAT[ivr = water_ivr, w = wtypes, h = hours] >= 0)

    if sw.Sw_WaterCapacity == 1
        @variable(model, WATCAP[ivr = water_ivr, h_t = [t]] >= 0)
        @variable(model, WATER_CAPACITY_LIMIT_SLACK[wst_sym = wst, r = areas, h_t = [t]] >= 0)
    end

    return (;
        WAT,
        WATCAP    = isdefined_v(model, :WATCAP),
        WATER_CAPACITY_LIMIT_SLACK = isdefined_v(model, :WATER_CAPACITY_LIMIT_SLACK),
        _water_ivr = water_ivr,
        _wtypes    = wtypes,
        _wst       = wst,
    )
end

# ─────────────────────────────────────────────────────────────────────────────
# Constraint dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""
Add all water constraints active for solve year `t`.
"""
function add_water_constraints!(model::JuMP.Model, vars, wvars,
                                 sys::ReEDSSystem, t::Int,
                                 temporal::TemporalResolution)
    sw = switches(sys)
    sw.Sw_WaterMain == 0 && return
    isnothing(wvars) || isempty(wvars) && return

    _add_water_accounting!(model, vars, wvars, sys, t, temporal)

    if sw.Sw_WaterCapacity == 1
        _add_water_capacity_total!(model, vars, wvars, sys, t, temporal)
        _add_water_capacity_limit!(model, wvars, sys, t)
        sw.Sw_WaterUse == 1 &&
            _add_water_use_limit!(model, wvars, sys, t, temporal)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_water_accounting(i,v,w,r,h,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
Define water consumption as a function of generation and technology water rate:
  WAT(i,v,w,r,h) = GEN(i,v,r,h) × water_rate(i,w) / 1e6

Units: Mgal/hr  (rate(i,w) in gal/MWh, GEN in GW → multiply by 1000 for MW)
Division by 1e6 converts gal → Mgal.
"""
function _add_water_accounting!(model, vars, wvars,
                                 sys::ReEDSSystem, t::Int,
                                 temporal::TemporalResolution)
    wp = sys.water_params

    for (name, v, area) in wvars._water_ivr
        for w in wvars._wtypes
            rate = water_rate(wp, name, w)   # gal/MWh
            rate == 0.0 && continue
            # Convert: GEN [GW] → MW × rate [gal/MWh] = gal/h → Mgal/h (÷1e6)
            coeff = rate * 1e3 / 1e6    # = rate / 1000

            for h in 1:temporal.n_hours
                gen = GEN_ref(vars.GEN, name, v, area, h)
                isnothing(gen) && continue
                @constraint(model,
                    wvars.WAT[(name, v, area), w, h] == coeff * gen,
                    base_name = "water_acct[$name,$v,$area,$w,$h,$t]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_water_capacity_total(i,v,r,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
Define WATCAP as the full-capacity-factor water demand (100% CF, all hours):
  WATCAP(i,v,r,t) = Σ_w [CAP(i,v,r,t) × water_rate(i,w)] × hours_per_yr / 1e6

This represents the maximum possible water demand if the unit ran continuously.
Used as the normalisation for seasonal availability constraints.
"""
function _add_water_capacity_total!(model, vars, wvars,
                                     sys::ReEDSSystem, t::Int,
                                     temporal::TemporalResolution)
    wp  = sys.water_params
    hrs = HOURS_PER_YEAR

    for (name, v, area) in wvars._water_ivr
        total_rate = sum(water_rate(wp, name, w) for w in wvars._wtypes)
        total_rate == 0.0 && continue
        coeff = total_rate * 1e3 / 1e6 * hrs   # Mgal/yr at 100% CF

        cap_var = vars.CAP[(name, v, area), t]
        @constraint(model,
            wvars.WATCAP[(name, v, area), t] == coeff * cap_var,
            base_name = "watcap_tot[$name,$v,$area,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_water_capacity_limit(wst,r,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
Total water capacity demand ≤ regional supply by water supply type plus slack:
  supply(wst,r,t) + SLACK(wst,r,t) ≥ Σ_{(i,v) | i_wst} WATCAP(i,v,r,t)
"""
function _add_water_capacity_limit!(model, wvars, sys::ReEDSSystem, t::Int)
    wp    = sys.water_params
    areas = area_names(sys)

    for wst in wvars._wst, area in areas
        supply_cap = get(wp.supply_capacity_mgal_yr, (wst, area, t), 0.0)
        supply_cap == 0.0 && continue

        demand = AffExpr()
        for (name, v, r) in wvars._water_ivr
            r == area || continue
            get(wp.tech_supply_type, name, :none) == wst || continue
            add_to_expression!(demand, wvars.WATCAP[(name, v, area), t])
        end
        iszero(demand) && continue

        @constraint(model,
            supply_cap + wvars.WATER_CAPACITY_LIMIT_SLACK[wst, area, t] >= demand,
            base_name = "water_cap_lim[$wst,$area,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# eq_water_use_limit(i,v,w,r,szn,t)
# ─────────────────────────────────────────────────────────────────────────────

"""
Seasonal water use ≤ WATCAP × seasonal availability fraction:
  WATCAP(i,v,r,t) × watsa(wst,r,szn,t) ≥ Σ_{h ∈ szn} WAT(i,v,w,r,h)

watsa = seasonal availability fraction from surface/groundwater data.
"""
function _add_water_use_limit!(model, wvars, sys::ReEDSSystem, t::Int,
                                temporal::TemporalResolution)
    wp = sys.water_params

    for (name, v, area) in wvars._water_ivr
        wst = get(wp.tech_supply_type, name, :none)
        wst == :none && continue

        for (szn, hours_in) in temporal.hours_in_season
            avail = get(wp.seasonal_availability, (wst, area, szn, t), 1.0)

            use_sum = AffExpr()
            for w in wvars._wtypes, h in hours_in
                add_to_expression!(use_sum, wvars.WAT[(name, v, area), w, h])
            end

            watcap_var = wvars.WATCAP[(name, v, area), t]
            @constraint(model,
                watcap_var * avail >= use_sum,
                base_name = "water_use_lim[$name,$v,$area,$szn,$t]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Slack penalty in objective
# ─────────────────────────────────────────────────────────────────────────────

"""
Return the water capacity limit slack penalty expression for inclusion in
the objective function.  Penalty = cost_water_access × Σ SLACK(wst,r,t).

This mirrors the inv_investment_water_access cost category in e_report.gms.
"""
function water_slack_penalty(wvars, sys::ReEDSSystem, t::Int)::AffExpr
    isnothing(wvars) || isempty(wvars) && return AffExpr()
    isnothing(wvars.WATER_CAPACITY_LIMIT_SLACK) && return AffExpr()

    cost = get(sys.water_params, :slack_penalty_per_mgal, 1000.0)
    expr = AffExpr()
    for wst in wvars._wst, area in area_names(sys)
        add_to_expression!(expr, cost, wvars.WATER_CAPACITY_LIMIT_SLACK[wst, area, t])
    end
    return expr
end

# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────

"""Return (i,v,r) triples for technologies that use water."""
function water_using_ivr(sys::ReEDSSystem, areas::Vector{Symbol})
    ivr = Tuple{Symbol,Symbol,Symbol}[]
    for tech in sys.technologies
        hasproperty(tech, :uses_water) && tech.uses_water || continue
        name = Symbol(get_name(tech))
        for a in areas
            push!(ivr, (name, :init, a))
        end
    end
    return ivr
end

"""Return water consumption/withdrawal rate [gal/MWh] for technology `name`."""
function water_rate(wp, name::Symbol, wtype::Symbol)::Float64
    key = (name, wtype)
    return get(wp.rate_gal_per_mwh, key, 0.0)
end

"""Return all water supply types present in the system."""
water_supply_types(sys::ReEDSSystem) =
    collect(keys(get(sys.water_params, :supply_types, Dict{Symbol,Any}())))
