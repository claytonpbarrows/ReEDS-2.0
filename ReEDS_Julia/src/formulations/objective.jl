"""
Objective function for ReEDS.jl.

Mirrors the GAMS equations in c_supplyobjective.gms.

The objective minimises the present value of total system cost:

  Z = Σ_t [ pvf_capital(t) × Z_inv(t) + pvf_onm(t) × Z_op(t) ]

where Z_inv captures all capital expenditures and Z_op captures all
operating costs.  Tax credits enter as negative costs (incentives).

This function builds the JuMP objective expression and sets it on `model`.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Investment cost component  (Z_inv)
# ─────────────────────────────────────────────────────────────────────────────

"""
Build the investment-cost expression for solve year `t`:

  Z_inv = Σ_{i,v,r} crf(i) × cost_cap(i,v,t) × INV(i,v,r,t)
        + Σ_{i,v,r} crf_stor × energy_cost × INV_ENERGY(i,v,r,t)
        + Σ_{r,rr,tt} crf_tran × tran_cost × INVTRAN(r,rr,tt,t)
        - Σ_{i,v,r} itc_fraction(i,t) × cost_cap × INV       [ITC credit]

All values in M\$ (2004 USD).

Mirrors GAMS: c_supplyobjective.gms (investment cost block)
"""
function investment_cost_expr(vars, sys::ReEDSSystem, t::Int)::AffExpr
    fin  = financials(sys, t)
    expr = AffExpr()

    # System-wide CRF (single value stored under :_system key)
    crf_sys = get(fin.crf, :_system, 0.07)

    # ── Generation capacity capital ──────────────────────────────────────────
    for (name, v, area) in vars._all_ivr
        tech   = sys.tech_index[String(name)]
        tg     = get_tech_group(tech)
        # Use tech-specific CRF if available, else system-wide
        crf    = get(fin.crf, tg, crf_sys)
        itc    = get(fin.itc_fraction, tg, 0.0)
        cc     = hasproperty(tech, :cost) ? tech.cost.cap_cost_per_gw : 0.0
        cc == 0.0 && continue

        net_cost = cc * crf * (1.0 - itc)
        inv_var  = vars.INV[(name, v, area), t]
        add_to_expression!(expr, net_cost, inv_var)
    end

    # ── Storage energy capacity capital ──────────────────────────────────────
    for tech in get_components(AbstractBatteryStorage, sys)
        name   = Symbol(get_name(tech))
        tg     = get_tech_group(tech)
        crf    = get(fin.crf, tg, 0.0)
        ec     = tech.energy_cost_per_gwh

        for (tname, v, area) in vars._storage_ivr
            tname == name || continue
            inv_e = vars.INV_ENERGY[(tname, v, area), t]
            add_to_expression!(expr, ec * crf, inv_e)
        end
    end

    # ── Transmission capital ─────────────────────────────────────────────────
    crf_tran = get(fin.crf, :transmission, 0.05)
    for c in vars._corridors
        corridor = get(sys.transmission.corridors, c, nothing)
        isnothing(corridor) && continue
        cost_gw = corridor.cost_cap_per_gw
        cost_gw == 0.0 && continue
        add_to_expression!(expr, cost_gw * crf_tran, vars.INVTRAN[c, t])
    end

    return expr
end

# ─────────────────────────────────────────────────────────────────────────────
# Operating cost component  (Z_op)
# ─────────────────────────────────────────────────────────────────────────────

"""
Build the operating-cost expression for solve year `t`:

  Z_op = Σ_{i,v,r}   cost_fom(i,v,t) × CAP(i,v,r,t)                 [FOM]
       + Σ_{i,v,r,h}  cost_vom(i,v,t) × GEN(i,v,r,h) × weight(h)    [VOM]
       + Σ_{i,v,r,h}  fuel_price(f,t) × heat_rate(i,v) × GEN × w(h) [Fuel]
       - Σ_{i,v,r,h}  ptc_value(i,t) × GEN × weight(h)              [PTC]
       + Σ_{r,h}       cost_dropped × DROPPED(r,h) × weight(h)       [VOLL]
       + Σ_{r,rr,tt,h} hurdle_cost × FLOW × weight(h)                [Hurdle]
       + Σ_{ot,i,v,r,h} cost_opres(ot) × OPRES × weight(h)          [OpRes]

Mirrors GAMS: c_supplyobjective.gms (operations cost block)
"""
function operating_cost_expr(vars, sys::ReEDSSystem, t::Int,
                              temporal::TemporalResolution)::AffExpr
    fin  = financials(sys, t)
    expr = AffExpr()

    # Pre-build weight vector
    w = temporal.weight

    # ── Fixed O&M ─────────────────────────────────────────────────────────────
    for (name, v, area) in vars._all_ivr
        tech = sys.tech_index[String(name)]
        fom  = hasproperty(tech, :cost) ? tech.cost.fom_per_gw_yr : 0.0
        fom == 0.0 && continue
        add_to_expression!(expr, fom, vars.CAP[(name, v, area), t])
    end

    # ── Variable O&M + Fuel + PTC (all hour-indexed) ─────────────────────────
    for (name, v, area) in vars._all_ivr
        tech   = sys.tech_index[String(name)]
        vom    = hasproperty(tech, :cost) ? tech.cost.vom_per_gwh     : 0.0
        hr     = hasproperty(tech, :cost) ? tech.cost.heat_rate_mmbtu_per_gwh : 0.0
        tg     = get_tech_group(tech)
        ptc    = get(fin.ptc_per_gwh, tg, 0.0)

        # Fuel price
        fuel   = hasproperty(tech, :fuel) ? tech.fuel : :other
        fp     = fuel_price(sys, fuel, t)
        fuel_cost_per_gwh = hr * fp

        net_op = vom + fuel_cost_per_gwh - ptc

        for h in vars._hours
            gen = GEN_ref(vars.GEN, name, v, area, h)
            isnothing(gen) && continue
            add_to_expression!(expr, net_op * w[h], gen)
        end
    end

    # ── Transmission hurdle costs ─────────────────────────────────────────────
    sw = switches(sys)
    if sw.Sw_TransSquiggle == 1
        for c in vars._corridors
            corridor = get(sys.transmission.corridors, c, nothing)
            isnothing(corridor) && continue
            hc = corridor.hurdle_cost_per_gwh
            hc == 0.0 && continue
            for h in vars._hours
                f = vars.FLOW[c, h]
                # Hurdle applies to the absolute value of flow; use positive
                # flow reference (the model penalises flow in either direction)
                add_to_expression!(expr, hc * w[h], f)
            end
        end
    end

    # ── Transmission FOM ─────────────────────────────────────────────────────
    for c in vars._corridors
        corridor = get(sys.transmission.corridors, c, nothing)
        isnothing(corridor) && continue
        fom = corridor.cost_fom_per_gw_yr
        fom == 0.0 && continue
        add_to_expression!(expr, fom, vars.CAPTRAN_ENERGY[c, t])
    end

    # ── Operating reserve costs ───────────────────────────────────────────────
    rp = sys.reserves
    for ot in vars._ortypes
        cr = get(rp.cost_per_gw_h, ot, 0.0)
        cr == 0.0 && continue
        for (name, v, area) in vars._all_ivr
            for h in vars._hours
                key = (ot, (name, v, area), h)
                haskey(vars.OPRES.data, key) || continue
                add_to_expression!(expr, cr * w[h], vars.OPRES[ot, (name, v, area), h])
            end
        end
    end

    # ── Dropped load penalty (Value of Lost Load) ─────────────────────────────
    cost_voll = 50.0   # M\$/GWh (~\$50,000/MWh) — matches ReEDS convention
    for area in vars._areas
        for h in vars._hours
            add_to_expression!(expr, cost_voll * w[h], vars.DROPPED[area, h])
        end
    end

    # ── Excess generation penalty (curtailment / spilling) ────────────────────
    # A small penalty prevents the model from treating free excess as a revenue
    # source when net_op < 0 (e.g. high-PTC plants with zero fuel cost).
    # Value must exceed |min(net_op)| across all techs. Use VOLL as upper bound.
    cost_excess = cost_voll  # M\$/GWh — symmetric with VOLL to prevent arbitrage
    for area in vars._areas
        for h in vars._hours
            add_to_expression!(expr, cost_excess * w[h], vars.EXCESS[area, h])
        end
    end

    return expr
end

# ─────────────────────────────────────────────────────────────────────────────
# Set objective (called once per solve)
# ─────────────────────────────────────────────────────────────────────────────

"""
    set_objective!(model, vars, sys, t, temporal)

Assemble and set the minimise-cost objective on `model` for solve year `t`.

The present-value factors `pvf_capital` and `pvf_onm` from `FinancialParams`
scale investment and operating costs respectively.

Mirrors GAMS: eq_obj in c_supplyobjective.gms
"""
function set_objective!(model::JuMP.Model, vars,
                         sys::ReEDSSystem, t::Int,
                         temporal::TemporalResolution)
    fin = financials(sys, t)

    z_inv = investment_cost_expr(vars, sys, t)
    z_op  = operating_cost_expr(vars, sys, t, temporal)

    @objective(model, Min,
        COST_SCALE * (fin.pvf_capital * z_inv + fin.pvf_onm * z_op))
end
