"""
Storage constraints for ReEDS.jl.

Mirrors the GAMS equations in c_supplymodel.gms:
  eq_storage_level        – intra-day state-of-charge evolution
  eq_storage_max_energy   – SoC ≤ energy capacity
  eq_storage_max_charge   – charging power ≤ power capacity
  eq_storage_max_discharge– discharging power ≤ power capacity
  eq_cap_sdbin_balance    – storage duration bin accounting
  eq_sdbin_power_energy_link – link power and energy investment for multi-duration

Battery storage is modelled with:
  - Power capacity CAP_STOR (GW) determined by INV_STOR
  - Energy capacity = CAP_STOR × duration_hr  (or INV_ENERGY for flexible duration)
  - Intra-period SoC balance (STORAGE_LEVEL)
  - Charging efficiency applied to STORAGE_IN

Pumped-storage hydro uses the same framework but with seasonal energy budget.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# State-of-charge evolution (eq_storage_level)
# ─────────────────────────────────────────────────────────────────────────────

"""
Intra-period state-of-charge balance:

  STORAGE_LEVEL(i,v,r,h) = STORAGE_LEVEL(i,v,r,h-1)
                           + η_charge × STORAGE_IN(i,v,r,h)
                           - GEN(i,v,r,h) / η_discharge
                           - self_discharge × STORAGE_LEVEL(i,v,r,h-1)

First hour of each season wraps back to the last hour (cyclic steady state).

Mirrors GAMS: eq_storage_level, eq_storage_interday_level
"""
function add_storage_level_balance!(model::JuMP.Model, vars,
                                     sys::ReEDSSystem,
                                     temporal::TemporalResolution)
    LEVEL = vars.STORAGE_LEVEL
    STOR_IN = vars.STORAGE_IN
    GEN   = vars.GEN

    for tech in get_components(AbstractBatteryStorage, sys)
        name   = Symbol(get_name(tech))
        η      = sqrt(tech.roundtrip_efficiency)   # split symmetrically
        δ      = tech.self_discharge_rate

        for (tname, v, area) in vars._storage_ivr
            tname == name || continue

            for (szn, hours_in_szn) in temporal.hours_in_season
                n = length(hours_in_szn)
                for (idx, h) in enumerate(hours_in_szn)
                    h_prev = hours_in_szn[idx == 1 ? n : idx - 1]

                    level_now  = LEVEL[(tname, v, area), h]
                    level_prev = LEVEL[(tname, v, area), h_prev]
                    charge     = STOR_IN[(tname, v, area), h]
                    discharge  = GEN[(tname, v, area), h]

                    @constraint(model,
                        level_now == (1.0 - δ) * level_prev
                                   + η * charge
                                   - discharge / η,
                        base_name = "stor_level[$(name),$(v),$(area),$(szn),$(idx)]")
                end
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Energy capacity limit (SoC ceiling)
# ─────────────────────────────────────────────────────────────────────────────

"""
State-of-charge must not exceed energy capacity:

  STORAGE_LEVEL(i,v,r,h) ≤ CAP_STOR(i,v,r,t) × duration(i)

Mirrors GAMS: eq_storage_max_energy
"""
function add_storage_energy_limit!(model::JuMP.Model, vars,
                                    sys::ReEDSSystem, t::Int)
    LEVEL = vars.STORAGE_LEVEL
    CAP   = vars.CAP_STOR

    for tech in get_components(AbstractBatteryStorage, sys)
        name = Symbol(get_name(tech))
        dur  = tech.duration_hr

        for (tname, v, area) in vars._storage_ivr
            tname == name || continue
            cap = CAP[(tname, v, area), t]

            for h in vars._hours
                @constraint(model,
                    LEVEL[(tname, v, area), h] <= dur * cap,
                    base_name = "stor_energy_lim[$(name),$(v),$(area),$(h)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Charge / discharge power limits
# ─────────────────────────────────────────────────────────────────────────────

"""
Charging power ≤ power capacity:
  STORAGE_IN(i,v,r,h) ≤ CAP_STOR(i,v,r,t)

Discharging power (GEN) ≤ power capacity:
  GEN(i,v,r,h) ≤ CAP_STOR(i,v,r,t)

Mirrors GAMS: eq_storage_max_charge, eq_capacity_limit (storage)
"""
function add_storage_power_limits!(model::JuMP.Model, vars,
                                    sys::ReEDSSystem, t::Int)
    STOR_IN = vars.STORAGE_IN
    GEN     = vars.GEN
    CAP     = vars.CAP_STOR

    for tech in get_components(AbstractBatteryStorage, sys)
        name = Symbol(get_name(tech))

        for (tname, v, area) in vars._storage_ivr
            tname == name || continue
            cap = CAP[(tname, v, area), t]

            for h in vars._hours
                @constraint(model,
                    STOR_IN[(tname, v, area), h] <= cap,
                    base_name = "stor_charge_lim[$(name),$(v),$(area),$(h)]")

                @constraint(model,
                    GEN[(tname, v, area), h] <= cap,
                    base_name = "stor_discharge_lim[$(name),$(v),$(area),$(h)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Storage capacity tracking (CAP_STOR ← INV_STOR)
# ─────────────────────────────────────────────────────────────────────────────

"""
Storage power capacity accumulation:
  CAP_STOR(i,v,r,t) = CAP_STOR(i,v,r,t_prev) + INV_STOR(i,v,r,t)

`cap_stor_prev_gw` maps (name, v, area) → CAP_STOR value from the previous
solve year (populated by solve! and passed through the sequence).

Mirrors GAMS: eq_cap_new_ivrt (for storage technologies)
"""
function add_storage_capacity_tracking!(model::JuMP.Model, vars,
                                         sys::ReEDSSystem, t::Int,
                                         t_prev::Union{Int,Nothing},
                                         cap_stor_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64})
    CAP_STOR = vars.CAP_STOR
    INV_STOR = vars.INV_STOR

    INV = vars.INV
    inv_axis = Set(axes(INV, 1))

    for (name, v, area) in vars._storage_ivr
        if v == :init
            fix(CAP_STOR[(name, v, area), t],
                initial_capacity_gw(sys, name, v, area); force=true)
            # Fix INV_STOR for init vintage to zero (no new investment of existing stock)
            (name, v, area) ∈ inv_axis && fix(INV_STOR[(name, v, area), t], 0.0; force=true)
        elseif !isnothing(t_prev)
            # Look up previous capacity from the carry-forward dict (not the old model variables)
            prev_cap = get(cap_stor_prev_gw, (name, v, area), 0.0)
            @constraint(model,
                CAP_STOR[(name, v, area), t] == prev_cap + INV_STOR[(name, v, area), t],
                base_name = "stor_cap_carry[$(name),$(v),$(area),$(t)]")
            # Link INV_STOR to INV so power capacity investment carries capital cost
            if (name, v, area) ∈ inv_axis
                @constraint(model,
                    INV_STOR[(name, v, area), t] == INV[(name, v, area), t],
                    base_name = "stor_inv_link[$(name),$(v),$(area),$(t)]")
            end
        else
            @constraint(model,
                CAP_STOR[(name, v, area), t] == INV_STOR[(name, v, area), t],
                base_name = "stor_cap_init[$(name),$(v),$(area),$(t)]")
            # Link INV_STOR to INV so power capacity investment carries capital cost
            if (name, v, area) ∈ inv_axis
                @constraint(model,
                    INV_STOR[(name, v, area), t] == INV[(name, v, area), t],
                    base_name = "stor_inv_link[$(name),$(v),$(area),$(t)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""Add all storage constraints to `model` for solve year `t`."""
function add_storage_constraints!(model::JuMP.Model, vars,
                                   sys::ReEDSSystem, t::Int,
                                   t_prev::Union{Int,Nothing},
                                   temporal::TemporalResolution,
                                   cap_stor_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}())
    sw = switches(sys)
    sw.Sw_Storage == 0 && return

    add_storage_capacity_tracking!(model, vars, sys, t, t_prev, cap_stor_prev_gw)
    add_storage_level_balance!(model, vars, sys, temporal)
    add_storage_energy_limit!(model, vars, sys, t)
    add_storage_power_limits!(model, vars, sys, t)
end
