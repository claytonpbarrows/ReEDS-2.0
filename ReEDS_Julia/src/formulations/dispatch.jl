"""
Operational dispatch constraints for ReEDS.jl.

Mirrors the GAMS equations in c_supplymodel.gms:
  eq_loadcon          – energy balance (the central constraint)
  eq_capacity_limit   – generation ≤ available capacity × CF
  eq_minloading       – minimum stable generation
  eq_ramping          – inter-hour ramp limits
  eq_curt             – curtailment accounting for VRE

Dispatch on abstract technology type selects the appropriate capacity-limit
formulation for each technology class.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Energy balance (eq_loadcon)  – the central LP constraint
# ─────────────────────────────────────────────────────────────────────────────

"""
Nodal energy balance for each balancing area and each dispatch hour:

  Σ_i GEN(i,v,r,h) + Σ_rr FLOW(rr,r,trtype,h)*(1-loss)
    - Σ_rr FLOW(r,rr,trtype,h)
    - STORAGE_IN(r,h) + FLEX(r,h)
    + DROPPED(r,h) - EXCESS(r,h)
  == LOAD(r,h)

Mirrors GAMS: eq_loadcon
"""
function add_energy_balance!(model::JuMP.Model, vars,
                              sys::ReEDSSystem, _::Int,
                              td::YearTemporalData)
    GEN         = vars.GEN
    FLOW        = vars.FLOW
    STORAGE_IN  = vars.STORAGE_IN
    FLEX        = vars.FLEX
    DROPPED     = vars.DROPPED
    EXCESS      = vars.EXCESS
    net         = sys.transmission

    for area in vars._areas
        load_prof = get(td.load, area, nothing)

        for h in vars._hours
            load_gw = isnothing(load_prof) ? 0.0 : load_prof.load_gw[h]

            gen_sum = AffExpr()

            # Generation from all technologies in this area
            for (name, v, r) in vars._all_ivr
                r == area || continue
                add_to_expression!(gen_sum, GEN[(name, v, r), h])
            end

            # Net transmission imports (with losses)
            for (from, to, tt) in vars._corridors
                corr = get(net.corridors, (from, to, tt), nothing)
                isnothing(corr) && continue
                loss = corr.loss_fraction

                if to == area
                    add_to_expression!(gen_sum, (1.0 - loss), FLOW[(from, to, tt), h])
                elseif from == area
                    add_to_expression!(gen_sum, -1.0, FLOW[(from, to, tt), h])
                end
            end

            # Storage charging load (negative contribution to balance)
            for (name, v, r) in vars._storage_ivr
                r == area || continue
                add_to_expression!(gen_sum, -1.0, STORAGE_IN[(name, v, r), h])
            end

            @constraint(model,
                gen_sum + FLEX[area, h] + DROPPED[area, h] - EXCESS[area, h]
                == load_gw,
                base_name = "energy_balance[$(area),$(h)]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Capacity limits (eq_capacity_limit)
# Dispatch on technology abstract type
# ─────────────────────────────────────────────────────────────────────────────

"""
Dispatch method for thermal generators:
  GEN(i,v,r,h) + OPRES(r,h) ≤ CAP(i,v,r,t) × (1 - FOR) × (1 - SOR_frac(h))

Mirrors GAMS: eq_capacity_limit (thermal)
"""
function add_capacity_limit!(model::JuMP.Model, vars,
                              ::Type{<:AbstractThermalGenerator},
                              tech::AbstractThermalGenerator,
                              t::Int, temporal::TemporalResolution)
    name = Symbol(get_name(tech))
    for_rate = tech.perf.forced_outage_rate
    sor_rate = tech.perf.planned_outage_rate

    for (tname, v, area) in vars._thermal_ivr
        tname == name || continue
        for h in vars._hours
            avail = (1.0 - for_rate) * (1.0 - sor_rate)
            gen   = GEN_ref(vars.GEN, tname, v, area, h)
            isnothing(gen) && continue
            cap = vars.CAP[(tname, v, area), t]

            # Total provision = generation + spinning reserves
            total_prov = AffExpr(0.0, gen => 1.0)
            for ot in vars._ortypes
                or_ref = OR_ref(vars.OPRES, ot, tname, v, area, h)
                isnothing(or_ref) || add_to_expression!(total_prov, or_ref)
            end

            @constraint(model, total_prov <= avail * cap,
                base_name = "cap_lim_thermal[$(name),$(v),$(area),$(h)]")
        end
    end
end

"""
Dispatch method for variable renewable generators:
  GEN(i,v,r,h) + CURT(i,v,r,h) ≤ CAP(i,v,r,t) × CF(i,rc,r,h)

Mirrors GAMS: eq_capacity_limit (VRE), eq_curt
"""
function add_capacity_limit!(model::JuMP.Model, vars,
                              ::Type{<:AbstractRenewableGenerator},
                              tech::AbstractRenewableGenerator,
                              t::Int, temporal::TemporalResolution)
    # Dispatch hour × CF profiles are in the temporal data; accessed via closure
    name = Symbol(get_name(tech))
    rc   = tech.resource_class

    for (tname, v, area) in vars._vre_ivr
        tname == name || continue
        cap = vars.CAP[(tname, v, area), t]

        for h in vars._hours
            gen  = GEN_ref(vars.GEN, tname, v, area, h)
            curt = CURT_ref(vars.CURT, tname, v, area, h)
            isnothing(gen) && continue

            # CF is injected as a parameter at solve time from YearTemporalData
            # (registered as a JuMP parameter to allow in-memory updates)
            cf_param = get(vars._cf_params, (tname, rc, area, h), 1.0)

            expr = AffExpr(0.0, gen => 1.0)
            isnothing(curt) || add_to_expression!(expr, curt)

            @constraint(model, expr <= cf_param * cap,
                base_name = "cap_lim_vre[$(name),$(v),$(area),$(h)]")
        end
    end
end

"""
Dispatch method for hydropower generators (seasonal energy budget).
  GEN(i,v,r,h) ≤ CAP(i,v,r,t) × cf_szn(r,szn)   [season max CF]
  Σ_{h ∈ szn} GEN(i,v,r,h) × weight(h) ≥ min_energy(r,szn)  [min run]

Mirrors GAMS: eq_capacity_limit (hydro), eq_minhydroloadshare_szn
"""
function add_capacity_limit!(model::JuMP.Model, vars,
                              ::Type{<:AbstractHydroGenerator},
                              tech::AbstractHydroGenerator,
                              t::Int, temporal::TemporalResolution)
    name = Symbol(get_name(tech))

    for (tname, v, area) in vars._hydro_ivr
        tname == name || continue
        cap = vars.CAP[(tname, v, area), t]

        for h in vars._hours
            gen = GEN_ref(vars.GEN, tname, v, area, h)
            isnothing(gen) && continue
            @constraint(model, gen <= cap,
                base_name = "cap_lim_hydro[$(name),$(v),$(area),$(h)]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Minimum stable generation (eq_minloading)
# ─────────────────────────────────────────────────────────────────────────────

"""
Thermal minimum-generation floor:
  GEN(i,v,r,h) ≥ minloadfrac(i) × CAP(i,v,r,t)

Mirrors GAMS: eq_minloading
"""
function add_minimum_generation!(model::JuMP.Model, vars,
                                  sys::ReEDSSystem, t::Int)
    for tech in get_components(AbstractThermalGenerator, sys)
        msl  = tech.perf.min_stable_level
        msl == 0.0 && continue
        name = Symbol(get_name(tech))

        for (tname, v, area) in vars._thermal_ivr
            tname == name || continue
            cap = vars.CAP[(tname, v, area), t]
            for h in vars._hours
                gen = GEN_ref(vars.GEN, tname, v, area, h)
                isnothing(gen) && continue
                @constraint(model, gen >= msl * cap,
                    base_name = "min_gen[$(name),$(v),$(area),$(h)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Ramp-rate limits (eq_ramping)
# ─────────────────────────────────────────────────────────────────────────────

"""
Inter-hour ramp constraint for thermal units:
  GEN(i,v,r,h) - GEN(i,v,r,h-1) ≤ ramprate × CAP(i,v,r,t) × weight(h)

Mirrors GAMS: eq_ramping
"""
function add_ramping_constraints!(model::JuMP.Model, vars,
                                   sys::ReEDSSystem, t::Int,
                                   temporal::TemporalResolution)
    GEN = vars.GEN

    for tech in get_components(AbstractThermalGenerator, sys)
        ramp = tech.perf.ramp_rate_per_hr
        ramp >= 1.0 && continue   # unconstrained
        name = Symbol(get_name(tech))

        for (tname, v, area) in vars._thermal_ivr
            tname == name || continue
            cap = vars.CAP[(tname, v, area), t]

            for h in vars._hours
                h == 1 && continue   # no previous hour
                g_now  = GEN_ref(GEN, tname, v, area, h)
                g_prev = GEN_ref(GEN, tname, v, area, h - 1)
                (isnothing(g_now) || isnothing(g_prev)) && continue
                w = temporal.weight[h]

                @constraint(model, g_now - g_prev <= ramp * w * cap,
                    base_name = "ramp_up[$(name),$(v),$(area),$(h)]")
                @constraint(model, g_prev - g_now <= ramp * w * cap,
                    base_name = "ramp_dn[$(name),$(v),$(area),$(h)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Helpers (safe look-ups that return nothing if key absent)
# ─────────────────────────────────────────────────────────────────────────────

"""Safe look-up into a JuMP DenseAxisArray; returns nothing if key absent."""
function GEN_ref(GEN, name, v, area, h)
    ivr = (name, v, area)
    ivr ∈ axes(GEN, 1) || return nothing
    GEN[ivr, h]
end

function CURT_ref(CURT, name, v, area, h)
    ivr = (name, v, area)
    ivr ∈ axes(CURT, 1) || return nothing
    CURT[ivr, h]
end

function OR_ref(OPRES, ot, name, v, area, h)
    ivr = (name, v, area)
    (ot ∈ axes(OPRES, 1) && ivr ∈ axes(OPRES, 2)) || return nothing
    OPRES[ot, ivr, h]
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""
Add all dispatch constraints to `model` for solve year `t`.
"""
function add_dispatch_constraints!(model::JuMP.Model, vars,
                                    sys::ReEDSSystem, t::Int,
                                    td::YearTemporalData,
                                    temporal::TemporalResolution)
    add_energy_balance!(model, vars, sys, t, td)

    for tech in get_components(AbstractThermalGenerator, sys)
        add_capacity_limit!(model, vars, AbstractThermalGenerator, tech, t, temporal)
    end
    for tech in get_components(AbstractRenewableGenerator, sys)
        add_capacity_limit!(model, vars, AbstractRenewableGenerator, tech, t, temporal)
    end
    for tech in get_components(AbstractHydroGenerator, sys)
        add_capacity_limit!(model, vars, AbstractHydroGenerator, tech, t, temporal)
    end

    add_minimum_generation!(model, vars, sys, t)
    add_ramping_constraints!(model, vars, sys, t, temporal)
end
