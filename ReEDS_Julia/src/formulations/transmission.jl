"""
Transmission constraints for ReEDS.jl.

Mirrors the GAMS equations in c_supplymodel.gms:
  eq_transmission_limit   – flow ≤ corridor capacity
  eq_PRMTRADE_limit       – planning-reserve capacity trade
  eq_transmission_hurdle  – (soft) hurdle cost via objective, not constraint

AC corridors are bi-directional (|FLOW| ≤ CAPTRAN).
LCC/VSC corridors are uni-directional.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Power flow limits (eq_transmission_limit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Limit power flow on each corridor to its installed capacity:

  FLOW(r,rr,trtype,h) ≤  CAPTRAN(r,rr,trtype,t)      (forward)
  FLOW(r,rr,trtype,h) ≥ -CAPTRAN(r,rr,trtype,t)       (reverse, AC only)

Mirrors GAMS: eq_transmission_limit
"""
function add_transmission_limits!(model::JuMP.Model, vars,
                                   sys::ReEDSSystem, t::Int)
    FLOW    = vars.FLOW
    CAPTRAN = vars.CAPTRAN_ENERGY
    net     = sys.transmission

    for c in vars._corridors
        corridor = get(net.corridors, c, nothing)
        isnothing(corridor) && continue

        cap = CAPTRAN[c, t]

        for h in vars._hours
            f = FLOW[c, h]

            # Forward limit
            @constraint(model, f <= cap,
                base_name = "tran_fwd[$(c),$(h)]")

            # Reverse limit (only if invertible / AC)
            if corridor.invertible
                @constraint(model, f >= -cap,
                    base_name = "tran_rev[$(c),$(h)]")
            else
                @constraint(model, f >= 0.0,
                    base_name = "tran_unidirect[$(c),$(h)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Planning-reserve capacity trading (eq_PRMTRADE_limit)
# ─────────────────────────────────────────────────────────────────────────────

"""
Planning-reserve margin trade is limited by the AC transmission capacity
(net peak-import limit).

  PRMTRADE(r,rr,t) ≤ peak_net_import_limit(r,rr,t)

Mirrors GAMS: eq_PRMTRADE_AC_energy, eq_PRMTRADE_limit
"""
function add_prm_trade_limits!(model::JuMP.Model, vars,
                                sys::ReEDSSystem, t::Int)
    sw = switches(sys)
    sw.Sw_PRM_CapCredit == 0 && return

    PRMTRADE = vars.PRMTRADE
    prm      = sys.planning_reserve

    for area in vars._areas
        import_cap = get(prm.peak_net_import_gw, (area, t), Inf)
        isfinite(import_cap) || continue

        for other_area in vars._areas
            other_area == area && continue
            haskey(PRMTRADE.data, (area, other_area, t)) || continue

            @constraint(model,
                PRMTRADE[area, other_area, t] <= import_cap,
                base_name = "prm_trade_lim[$(area),$(other_area),$(t)]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""Add all transmission constraints to `model` for solve year `t`."""
function add_transmission_constraints!(model::JuMP.Model, vars,
                                        sys::ReEDSSystem, t::Int)
    sw = switches(sys)
    sw.Sw_Transmission == 0 && return

    add_transmission_limits!(model, vars, sys, t)
    add_prm_trade_limits!(model, vars, sys, t)
end
