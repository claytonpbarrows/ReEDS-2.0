"""
Ancillary constraints for ReEDS.jl:
  - Operating reserves (eq_OpRes_requirement, eq_OpRes_supply)
  - Planning reserve margin (eq_reserve_margin)
  - Emissions caps and carbon pricing (eq_emit_accounting)
  - RPS / clean-energy standard (eq_RPS_*)
  - Growth-penalty slack bins (eq_growthbin_limit)

Mirrors the corresponding GAMS equations in c_supplymodel.gms.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Operating reserves (eq_OpRes_requirement, eq_OpRes_supply)
# ─────────────────────────────────────────────────────────────────────────────

"""
Operating-reserve requirement by type and hour:

  Σ_{i,v,r ∈ area} OPRES(ortype,i,v,r,h) ≥ orperc(ortype) × LOAD(area,h)

And supply limits (headroom available from online capacity):

  OPRES(ortype,i,v,r,h) ≤ reserve_headroom_fraction × CAP(i,v,r,t)

Mirrors GAMS: eq_OpRes_requirement, eq_OpRes_supply
"""
function add_reserve_constraints!(model::JuMP.Model, vars,
                                   sys::ReEDSSystem, t::Int,
                                   td::YearTemporalData)
    OPRES  = vars.OPRES
    GEN    = vars.GEN
    CAP    = vars.CAP
    rp     = sys.reserves

    for ot in vars._ortypes
        req_frac = get(rp.requirement_frac, ot, 0.0)
        max_frac = get(rp.max_fraction,     ot, 1.0)
        req_frac == 0.0 && continue

        for area in vars._areas
            load_prof = get(td.load, area, nothing)

            for h in vars._hours
                load_gw  = isnothing(load_prof) ? 0.0 : load_prof.load_gw[h]
                min_prov = req_frac * load_gw

                prov_sum = AffExpr()
                for (name, v, r) in vars._all_ivr
                    r == area || continue
                    key = (ot, (name, v, r), h)
                    haskey(OPRES.data, key) || continue
                    add_to_expression!(prov_sum, OPRES[ot, (name, v, r), h])
                end

                @constraint(model, prov_sum >= min_prov,
                    base_name = "opres_req[$(ot),$(area),$(h)]")
            end
        end

        # Supply: reserve provision ≤ available headroom
        for (name, v, area) in vars._all_ivr
            cap = CAP[(name, v, area), t]
            for h in vars._hours
                key = (ot, (name, v, area), h)
                haskey(OPRES.data, key) || continue
                or_var = OPRES[ot, (name, v, area), h]
                gen_var = GEN_ref(GEN, name, v, area, h)

                if !isnothing(gen_var)
                    @constraint(model,
                        or_var + gen_var <= max_frac * cap,
                        base_name = "opres_supply[$(ot),$(name),$(v),$(area),$(h)]")
                else
                    @constraint(model,
                        or_var <= max_frac * cap,
                        base_name = "opres_supply[$(ot),$(name),$(v),$(area),$(h)]")
                end
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Planning reserve margin (eq_reserve_margin)
# ─────────────────────────────────────────────────────────────────────────────

"""
Capacity-adequacy requirement per balancing area:

  Σ_{i,v} CAP(i,v,r,t) × CapCredit(i,r,szn,t)
    + Σ_rr PRMTRADE(rr,r,t) - Σ_rr PRMTRADE(r,rr,t)
  ≥ (1 + PRM_fraction) × peak_load(r,t)

Mirrors GAMS: eq_reserve_margin, eq_PRMTRADE_*
"""
function add_planning_reserve_margin!(model::JuMP.Model, vars,
                                       sys::ReEDSSystem, t::Int,
                                       td::YearTemporalData)
    sw  = switches(sys)
    prm = sys.planning_reserve
    CAP = vars.CAP

    sw.Sw_PRM_CapCredit == 0 && return

    for area in vars._areas
        prm_frac = get(prm.prm_fraction, (area, t), 0.15)

        # Peak load in this area
        load_prof = get(td.load, area, nothing)
        peak_load = isnothing(load_prof) ? 0.0 : maximum(load_prof.load_gw)
        peak_load == 0.0 && continue

        cap_sum = AffExpr()
        for (name, v, r) in vars._all_ivr
            r == area || continue
            # Use summer season capacity credit as the planning-reserve credit
            cc = prm.cap_credit[name, area, :summer, Symbol(t)]
            cc == 0.0 && (cc = 1.0)  # default to 1.0 if not specified
            add_to_expression!(cap_sum, cc, CAP[(name, v, area), t])
        end

        # PRMTRADE net imports
        for other_area in vars._areas
            other_area == area && continue
            if haskey(vars.PRMTRADE.data, (other_area, area, t))
                add_to_expression!(cap_sum, vars.PRMTRADE[other_area, area, t])
            end
            if haskey(vars.PRMTRADE.data, (area, other_area, t))
                add_to_expression!(cap_sum, -1.0, vars.PRMTRADE[area, other_area, t])
            end
        end

        @constraint(model,
            cap_sum >= (1.0 + prm_frac) * peak_load,
            base_name = "prm[$(area),$(t)]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Emissions accounting and cap (eq_emit_accounting, eq_annual_cap)
# ─────────────────────────────────────────────────────────────────────────────

"""
Annual CO₂ emission cap:

  Σ_{i,v,r,h} emit_rate(i,v) × GEN(i,v,r,h,t) × weight(h)
  ≤ co2_cap(e,t)    [if Sw_AnnualCap == 1]

Mirrors GAMS: eq_emit_accounting, eq_annual_cap
"""
function add_emissions_constraints!(model::JuMP.Model, vars,
                                     sys::ReEDSSystem, t::Int,
                                     temporal::TemporalResolution)
    sw   = switches(sys)
    emi  = sys.emissions
    GEN  = vars.GEN

    sw.Sw_AnnualCap == 0 && return

    annual_cap = get(emi.annual_cap, (:co2, t), Inf)
    isfinite(annual_cap) || return

    emit_sum = AffExpr()
    for (name, v, area) in vars._all_ivr
        er = emi.emit_rate[name, v]
        er == 0.0 && continue
        for h in vars._hours
            gen = GEN_ref(GEN, name, v, area, h)
            isnothing(gen) && continue
            add_to_expression!(emit_sum, er * temporal.weight[h], gen)
        end
    end

    @constraint(model, emit_sum <= annual_cap,
        base_name = "co2_cap[$(t)]")
end

# ─────────────────────────────────────────────────────────────────────────────
# RPS / clean-energy standard (eq_RPS_*)
# ─────────────────────────────────────────────────────────────────────────────

"""
State-level RPS requirement:

  Σ_{i ∈ eligible, v, r ∈ state, h} GEN(i,v,r,h,t) × weight(h)
  + ACP_PURCHASES(state,t)
  ≥ rps_fraction(state,t) × Σ_{r ∈ state, h} LOAD(r,h) × weight(h)

Mirrors GAMS: eq_RPS_*
"""
function add_rps_constraints!(model::JuMP.Model, vars,
                               sys::ReEDSSystem, t::Int,
                               td::YearTemporalData,
                               temporal::TemporalResolution)
    sw  = switches(sys)
    rps = sys.rps
    GEN = vars.GEN

    sw.Sw_RPS == 0 && return

    for (state_sym, state) in sys.hierarchy.states
        frac = get(rps.rps_fraction, (state_sym, t), 0.0)
        frac == 0.0 && continue

        # Total load in state
        total_load = sum(
            sum(td.load[area].load_gw .* temporal.weight
                for area in state.areas if haskey(td.load, area);
                init=0.0)
        )
        total_load == 0.0 && continue

        gen_sum = AffExpr()
        for area in state.areas
            for (name, v, r) in vars._all_ivr
                r == area || continue
                get_tech_group(sys.tech_index[String(name)]) in rps.eligible_techs || continue
                for h in vars._hours
                    gen = GEN_ref(GEN, name, v, area, h)
                    isnothing(gen) && continue
                    add_to_expression!(gen_sum, temporal.weight[h], gen)
                end
            end
        end

        @constraint(model, gen_sum >= frac * total_load,
            base_name = "rps[$(state_sym),$(t)]")
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""Add all ancillary constraints to `model` for solve year `t`."""
function add_ancillary_constraints!(model::JuMP.Model, vars,
                                     sys::ReEDSSystem, t::Int,
                                     td::YearTemporalData,
                                     temporal::TemporalResolution)
    add_reserve_constraints!(model, vars, sys, t, td)
    add_planning_reserve_margin!(model, vars, sys, t, td)
    add_emissions_constraints!(model, vars, sys, t, temporal)
    add_rps_constraints!(model, vars, sys, t, td, temporal)

    # H₂ infrastructure (Sw_H2 ≥ 1)
    h2vars = get(vars, :_h2vars, nothing)
    add_h2_constraints!(model, vars, h2vars, sys, t, temporal)

    # CO₂ capture / geological storage (Sw_CO2_Detail == 1)
    co2vars = get(vars, :_co2vars, nothing)
    add_co2_constraints!(model, vars, co2vars, sys, t, temporal)

    # Water availability (Sw_WaterMain == 1)
    wvars = get(vars, :_wvars, nothing)
    add_water_constraints!(model, vars, wvars, sys, t, temporal)
end
