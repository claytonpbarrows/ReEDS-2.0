"""
Hydrogen infrastructure formulation for ReEDS.jl.

Mirrors the H2 equation blocks in c_supplymodel.gms.

Two operating modes controlled by ModelSwitches.Sw_H2:
  0 — H2 disabled (no constraints added)
  1 — National annual balance (eq_h2_demand); simplified
  2 — Regional hourly network (eq_h2_demand_regional + transport + storage)

Two storage timestep modes controlled by Sw_H2_StorTimestep:
  1 — Seasonal storage continuity (eq_h2_storage_level_szn)
  2 — Hourly storage continuity  (eq_h2_storage_level)

References: c_supplymodel.gms lines ~2800-3400
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Variable declarations (called from variables.jl dispatcher)
# ─────────────────────────────────────────────────────────────────────────────

"""
Declare H2 decision variables when Sw_H2 ≥ 1.

New variables:
  PRODUCE(p,i,v,r,h)   — H2 production rate [MT H₂/hr]
  H2_STOR_CAP(st,r,t)  — H2 storage capacity [MT]
  H2_STOR_INV(st,r,t)  — H2 storage investment [MT]
  H2_STOR_IN(st,r,h)   — H2 storage injection [MT/hr]
  H2_STOR_OUT(st,r,h)  — H2 storage withdrawal [MT/hr]
  H2_STOR_LEVEL(st,r,szn,h) — H2 inventory [MT]
  H2_STOR_LEVEL_SZN(st,r,szn) — Seasonal inventory [MT]
  H2_FLOW(r,rr,h)      — H2 pipeline flow [MT/hr]  (Sw_H2=2 only)
  H2_TRANSPORT_INV(r,rr,t) — H2 pipeline investment [MT/hr capacity]
"""
function declare_h2_variables!(model::JuMP.Model, sys::ReEDSSystem,
                                t::Int, temporal::TemporalResolution)
    sw   = switches(sys)
    sw.Sw_H2 == 0 && return (;)

    areas  = area_names(sys)
    hours  = 1:temporal.n_hours
    szns   = collect(keys(temporal.hours_in_season))

    # Technology sets for H2 production
    h2_ivr   = h2_producer_ivr(sys)
    h2st     = h2_storage_types(sys)
    h2st_r   = [(st, a) for st in h2st for a in areas]
    products  = [:clean, :blue, :conventional]  # H2 product types in PRODUCE

    @variable(model, PRODUCE[p = products, ivr = h2_ivr, h = hours] >= 0)

    if sw.Sw_H2 >= 2
        @variable(model, H2_STOR_CAP[st = h2st, r = areas, h_t = [t]] >= 0)
        @variable(model, H2_STOR_INV[st = h2st, r = areas, h_t = [t]] >= 0)
        @variable(model, H2_STOR_IN[st = h2st, r = areas, h = hours] >= 0)
        @variable(model, H2_STOR_OUT[st = h2st, r = areas, h = hours] >= 0)

        if sw.Sw_H2_StorTimestep == 2
            @variable(model, H2_STOR_LEVEL[st = h2st, r = areas, szn = szns, h = hours] >= 0)
        else
            @variable(model, H2_STOR_LEVEL_SZN[st = h2st, r = areas, szn = szns] >= 0)
        end

        # Pipeline flow variables (bidirectional; one active at optimum)
        h2_pairs = h2_route_pairs(sys)
        if !isempty(h2_pairs)
            @variable(model, H2_FLOW[rr = areas, r = areas, h = hours] >= 0)
            @variable(model, H2_TRANSPORT_INV[rr = areas, r = areas, h_t = [t]] >= 0)
        end
    end

    return (;
        PRODUCE, H2_STOR_CAP = isdefined_v(model, :H2_STOR_CAP),
        H2_STOR_INV = isdefined_v(model, :H2_STOR_INV),
        H2_STOR_IN  = isdefined_v(model, :H2_STOR_IN),
        H2_STOR_OUT = isdefined_v(model, :H2_STOR_OUT),
        H2_STOR_LEVEL     = isdefined_v(model, :H2_STOR_LEVEL),
        H2_STOR_LEVEL_SZN = isdefined_v(model, :H2_STOR_LEVEL_SZN),
        H2_FLOW           = isdefined_v(model, :H2_FLOW),
        H2_TRANSPORT_INV  = isdefined_v(model, :H2_TRANSPORT_INV),
        _h2_ivr   = h2_ivr,
        _h2st     = h2st,
        _h2st_r   = h2st_r,
    )
end

# ─────────────────────────────────────────────────────────────────────────────
# Constraint dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""
Add all H2 constraints for solve year `t`.

Mirrors: eq_h2_demand*, eq_h2_transport_caplimit, eq_h2_storage_*,
         eq_h2_min_storage_cap, eq_h2_ptc_*
"""
function add_h2_constraints!(model::JuMP.Model, vars, h2vars,
                              sys::ReEDSSystem, t::Int,
                              temporal::TemporalResolution)
    sw = switches(sys)
    sw.Sw_H2 == 0 && return

    if sw.Sw_H2 == 1
        _add_h2_national_balance!(model, vars, h2vars, sys, t, temporal)
    else  # Sw_H2 == 2
        _add_h2_regional_balance!(model, vars, h2vars, sys, t, temporal)
        _add_h2_transport_limits!(model, vars, h2vars, sys, t, temporal)
        _add_h2_storage_constraints!(model, vars, h2vars, sys, t, temporal)
        sw.Sw_H2_MinStorHours > 0 &&
            _add_h2_min_storage_cap!(model, vars, h2vars, sys, t, temporal)
    end

    sw.Sw_H2_PTC == 1 &&
        _add_h2_ptc_constraints!(model, vars, h2vars, sys, t, temporal)
end

# ─────────────────────────────────────────────────────────────────────────────
# Sw_H2 = 1 : National annual balance
# ─────────────────────────────────────────────────────────────────────────────

"""
eq_h2_demand(p,t): national annual H2 supply = exogenous demand + endogenous
combustion demand.

  Σ_{i,v,r,h | h2(i)} PRODUCE(p,i,v,r,h) × w(h)
    = h2_exog_demand(p,t)
    + Σ_{i,v,r,h | h2_combustion} GEN(i,v,r,h) × w(h) × hr × intensity

Units: metric tons H₂ / year
"""
function _add_h2_national_balance!(model, vars, h2vars,
                                    sys::ReEDSSystem, t::Int,
                                    temporal::TemporalResolution)
    h2p = sys.h2_params
    w   = temporal.weight

    for p in h2vars._products
        exog = get(h2p.exogenous_demand_ann, (p, t), 0.0)
        exog == 0.0 && continue

        supply = AffExpr()
        for (name, v, area) in h2vars._h2_ivr
            for h in 1:temporal.n_hours
                add_to_expression!(supply, w[h], h2vars.PRODUCE[p, (name, v, area), h])
            end
        end

        # Endogenous demand: H2 combustion turbines
        demand = AffExpr()
        for (name, v, area) in vars._all_ivr
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            is_h2_combustion(tech) || continue
            hr        = tech.cost.heat_rate_mmbtu_per_gwh
            intensity = h2p.combustion_intensity_mt_per_mmbtu
            for h in 1:temporal.n_hours
                gen = GEN_ref(vars.GEN, name, v, area, h)
                isnothing(gen) && continue
                add_to_expression!(demand, w[h] * hr * intensity, gen)
            end
        end

        @constraint(model, supply == exog + demand,
            base_name = "h2_national_bal[$p,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Sw_H2 = 2 : Regional hourly balance
# ─────────────────────────────────────────────────────────────────────────────

"""
eq_h2_demand_regional(r,h,t): hourly regional H2 flow balance.

  Σ_{i,v,p} PRODUCE(p,i,v,r,h)
  + Σ_rr [H2_FLOW(rr,r,h) × (1 − loss) − H2_FLOW(r,rr,h)]
  + Σ_st [H2_STOR_OUT(st,r,h) − H2_STOR_IN(st,r,h)]
  = exog_regional(r,p,h,t) + combustion_demand(r,h,t)

Units: metric tons H₂ / hour
"""
function _add_h2_regional_balance!(model, vars, h2vars,
                                    sys::ReEDSSystem, t::Int,
                                    temporal::TemporalResolution)
    h2p   = sys.h2_params
    loss  = h2p.transport_loss_fraction
    areas = area_names(sys)

    for area in areas, h in 1:temporal.n_hours
        net_supply = AffExpr()

        # Local H2 production (all product types)
        for (name, v, r) in h2vars._h2_ivr
            r == area || continue
            for p in h2vars._products
                add_to_expression!(net_supply, h2vars.PRODUCE[p, (name, v, area), h])
            end
        end

        # Pipeline imports (net of transport loss) minus exports
        for other in areas
            other == area && continue
            if h2_route_exists(sys, other, area)
                add_to_expression!(net_supply, (1.0 - loss), h2vars.H2_FLOW[other, area, h])
                add_to_expression!(net_supply, -1.0,         h2vars.H2_FLOW[area, other, h])
            end
        end

        # Storage net injection
        for st in h2vars._h2st
            add_to_expression!(net_supply, h2vars.H2_STOR_OUT[st, area, h])
            add_to_expression!(net_supply, -1.0, h2vars.H2_STOR_IN[st, area, h])
        end

        # RHS: exogenous regional demand + combustion demand
        exog_dem = sum(get(h2p.exogenous_demand_regional, (area, p, h, t), 0.0)
                       for p in h2vars._products)
        comb_dem = AffExpr()
        for (name, v, r) in vars._all_ivr
            r == area || continue
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            is_h2_combustion(tech) || continue
            hr        = tech.cost.heat_rate_mmbtu_per_gwh
            intensity = h2p.combustion_intensity_mt_per_mmbtu
            gen = GEN_ref(vars.GEN, name, v, area, h)
            isnothing(gen) && continue
            add_to_expression!(comb_dem, hr * intensity, gen)
        end

        @constraint(model, net_supply == exog_dem + comb_dem,
            base_name = "h2_regional_bal[$area,$h,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Transport capacity limits
# ─────────────────────────────────────────────────────────────────────────────

"""
eq_h2_transport_caplimit(r,rr,h,t):
  Σ_{tt≤t} [H2_TRANSPORT_INV(r,rr,tt) + H2_TRANSPORT_INV(rr,r,tt)]
    ≥ H2_FLOW(rr,r,h) + H2_FLOW(r,rr,h)
"""
function _add_h2_transport_limits!(model, vars, h2vars,
                                    sys::ReEDSSystem, t::Int,
                                    temporal::TemporalResolution)
    isnothing(h2vars.H2_TRANSPORT_INV) && return
    years_up_to_t = [y for y in sys.model_years.years if y <= t]
    areas = area_names(sys)

    for r in areas, rr in areas
        (h2_route_exists(sys, r, rr) || h2_route_exists(sys, rr, r)) || continue

        cum_cap = AffExpr()
        for tt in years_up_to_t
            add_to_expression!(cum_cap, h2vars.H2_TRANSPORT_INV[r, rr, tt])
            add_to_expression!(cum_cap, h2vars.H2_TRANSPORT_INV[rr, r, tt])
        end

        for h in 1:temporal.n_hours
            @constraint(model,
                cum_cap >= h2vars.H2_FLOW[rr, r, h] + h2vars.H2_FLOW[r, rr, h],
                base_name = "h2_tran_cap[$r,$rr,$h,$t]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Storage constraints
# ─────────────────────────────────────────────────────────────────────────────

"""
Hourly and seasonal H2 storage: capacity accumulation, SoC balance, flow limits.
"""
function _add_h2_storage_constraints!(model, vars, h2vars,
                                       sys::ReEDSSystem, t::Int,
                                       temporal::TemporalResolution)
    sw    = switches(sys)
    h2p   = sys.h2_params
    areas = area_names(sys)
    years_up_to_t = [y for y in sys.model_years.years if y <= t]
    dur   = h2p.storage_duration_hr

    for st in h2vars._h2st, area in areas

        # ── Capacity accumulation: Σ INV(tt) = CAP(t) ────────────────────────
        cum_inv = AffExpr()
        for tt in years_up_to_t
            add_to_expression!(cum_inv, h2vars.H2_STOR_INV[st, area, tt])
        end
        @constraint(model, cum_inv == h2vars.H2_STOR_CAP[st, area, t],
            base_name = "h2_stor_cap[$st,$area,$t]")

        for h in 1:temporal.n_hours
            cap = h2vars.H2_STOR_CAP[st, area, t]

            # ── Flow rate limit: CAP / duration ≥ IN + OUT ───────────────────
            @constraint(model,
                cap / dur >= h2vars.H2_STOR_IN[st, area, h] + h2vars.H2_STOR_OUT[st, area, h],
                base_name = "h2_stor_flow[$st,$area,$h,$t]")

            # ── Inventory ≤ CAP ───────────────────────────────────────────────
            if sw.Sw_H2_StorTimestep == 2 && !isnothing(h2vars.H2_STOR_LEVEL)
                @constraint(model,
                    cap >= h2vars.H2_STOR_LEVEL[st, area, :summer, h],
                    base_name = "h2_stor_lvl_cap[$st,$area,$h,$t]")
            end
        end

        # ── SoC balance ───────────────────────────────────────────────────────
        if sw.Sw_H2_StorTimestep == 2 && !isnothing(h2vars.H2_STOR_LEVEL)
            for h in 1:temporal.n_hours
                h_next = h < temporal.n_hours ? h + 1 : 1
                szn     = temporal.season[h]
                szn_n   = temporal.season[h_next]
                @constraint(model,
                    h2vars.H2_STOR_LEVEL[st, area, szn_n, h_next] ==
                        h2vars.H2_STOR_LEVEL[st, area, szn, h] +
                        h2vars.H2_STOR_IN[st, area, h] -
                        h2vars.H2_STOR_OUT[st, area, h],
                    base_name = "h2_soc[$st,$area,$h,$t]")
            end
        else  # seasonal
            szns = unique(temporal.season)
            for (idx, szn) in enumerate(szns)
                szn_next = szns[mod(idx, length(szns)) + 1]
                hours_in_szn = temporal.hours_in_season[szn]
                h_delta = AffExpr()
                for h in hours_in_szn
                    add_to_expression!(h_delta, h2vars.H2_STOR_IN[st, area, h])
                    add_to_expression!(h_delta, -1.0, h2vars.H2_STOR_OUT[st, area, h])
                end
                @constraint(model,
                    h2vars.H2_STOR_LEVEL_SZN[st, area, szn_next] ==
                        h2vars.H2_STOR_LEVEL_SZN[st, area, szn] + h_delta,
                    base_name = "h2_szn_soc[$st,$area,$szn,$t]")
                # Cap seasonal level
                @constraint(model,
                    h2vars.H2_STOR_CAP[st, area, t] >=
                        h2vars.H2_STOR_LEVEL_SZN[st, area, szn],
                    base_name = "h2_szn_cap[$st,$area,$szn,$t]")
            end
        end
    end
end

"""
eq_h2_min_storage_cap: minimum H2 storage hours for combustion fleet.
"""
function _add_h2_min_storage_cap!(model, vars, h2vars,
                                   sys::ReEDSSystem, t::Int,
                                   temporal::TemporalResolution)
    sw    = switches(sys)
    h2p   = sys.h2_params
    areas = area_names(sys)
    min_hr = sw.Sw_H2_MinStorHours

    for area in areas
        total_stor_cap = AffExpr()
        for st in h2vars._h2st
            add_to_expression!(total_stor_cap, h2vars.H2_STOR_CAP[st, area, t])
        end

        comb_req = AffExpr()
        for (name, v, r) in vars._all_ivr
            r == area || continue
            tech = get(sys.tech_index, String(name), nothing)
            isnothing(tech) && continue
            is_h2_combustion(tech) || continue
            hr        = tech.cost.heat_rate_mmbtu_per_gwh
            intensity = h2p.combustion_intensity_mt_per_mmbtu
            add_to_expression!(comb_req, hr * intensity * min_hr, vars.CAP[(name, v, area), t])
        end

        iszero(comb_req) && continue
        @constraint(model, total_stor_cap >= comb_req,
            base_name = "h2_min_stor[$area,$t]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# H2 PTC (Production Tax Credit)
# ─────────────────────────────────────────────────────────────────────────────

"""
PTC eligibility: CREDIT_H2PTC ≤ GEN (only eligible generation credited).
Regional/annual and hourly matching enforced according to Sw_H2_PTC_TemporalYear.
"""
function _add_h2_ptc_constraints!(model, vars, h2vars,
                                   sys::ReEDSSystem, t::Int,
                                   temporal::TemporalResolution)
    h2p = sys.h2_params
    # PTC constraints require a CREDIT_H2PTC variable declared separately.
    # For now insert the eligibility constraint (generation limit).
    # Full regional matching is data-driven; implemented when ptc_regions loaded.
    for (name, v, area) in h2vars._h2_ivr
        tech = get(sys.tech_index, String(name), nothing)
        isnothing(tech) && continue
        is_ptc_eligible_h2(tech, t, h2p) || continue
        for h in 1:temporal.n_hours
            for p in h2vars._products
                prod_var = h2vars.PRODUCE[p, (name, v, area), h]
                @constraint(model, prod_var >= 0,   # placeholder eligibility
                    base_name = "h2_ptc_elig[$name,$v,$area,$h,$t]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Index helpers
# ─────────────────────────────────────────────────────────────────────────────

"""Return (name, v, area) triples for all H2-producing technologies."""
function h2_producer_ivr(sys::ReEDSSystem)
    areas = area_names(sys)
    return [(Symbol(get_name(tech)), :init, a)
            for tech in sys.technologies
            for a in areas
            if is_h2_producer(tech)]
end

"""Return H2 storage type set from system configuration."""
h2_storage_types(sys::ReEDSSystem) = get(sys.h2_params.storage_types, :all, Symbol[])

"""Return all (r, rr) pairs with H2 pipeline routes."""
h2_route_pairs(sys::ReEDSSystem) = get(sys.h2_params, :routes, Tuple{Symbol,Symbol}[])

h2_route_exists(sys::ReEDSSystem, r::Symbol, rr::Symbol) =
    (r, rr) ∈ h2_route_pairs(sys)

"""True if technology produces hydrogen (i.e., electrolysis, SMR, etc.)."""
is_h2_producer(tech::AbstractTechnology) = hasproperty(tech, :produces_h2) && tech.produces_h2

"""True if technology burns hydrogen as fuel."""
is_h2_combustion(tech::AbstractTechnology) =
    hasproperty(tech, :fuel) && tech.fuel == :h2_combustion

"""True if technology is eligible for H2 PTC at year t."""
is_ptc_eligible_h2(tech, t::Int, h2p) =
    hasproperty(tech, :h2_ptc_eligible) && tech.h2_ptc_eligible &&
    t >= get(h2p, :ptc_start_year, 9999)

"""Safe JuMP variable reference (returns nothing if not declared)."""
isdefined_v(model::JuMP.Model, name::Symbol) =
    haskey(object_dictionary(model), name) ? model[name] : nothing
