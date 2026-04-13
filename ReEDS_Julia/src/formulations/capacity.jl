"""
Capacity-evolution constraints for ReEDS.jl.

Mirrors the GAMS equations in c_supplymodel.gms:
  eq_cap_init         – initial stock accounting
  eq_cap_new_ivrt     – capacity accumulation with investments
  eq_cap_rsc          – resource supply-curve investment accounting
  eq_rsc_INVlim       – supply-curve bin limit
  eq_growthlimit_*    – state-level deployment growth constraints

All functions follow the Sienna dispatch pattern:
    add_capacity_constraints!(model, vars, sys, t, temporal)

and dispatch on technology abstract type where formulation differs.
"""

using JuMP

# ─────────────────────────────────────────────────────────────────────────────
# Capacity tracking (eq_cap_new_ivrt)
# ─────────────────────────────────────────────────────────────────────────────

"""
Capacity balance: total installed capacity = initial + cumulative investment
minus retirements (retirements modelled as endogenous in later extension).

  CAP(i,v,r,t) = CAP(i,v,r,t_prev) + INV(i,v,r,t)  ∀ new vintages
  CAP(i,:init,r,t) = cap_init(i,:init,r)             ∀ existing stock

Mirrors GAMS: eq_cap_new_ivrt, eq_cap_init_noret, eq_cap_init_retmo
"""
function add_capacity_tracking!(model::JuMP.Model, vars, sys::ReEDSSystem,
                                 t::Int,
                                 cap_vin_prev::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}())
    CAP = vars.CAP
    INV = vars.INV
    t_sym = Symbol(t)

    for (name, v, area) in vars._all_ivr
        if v == :init
            # Existing stock: fix capacity to the pre-processed initial value
            fix(CAP[(name, v, area), t],
                initial_capacity_gw(sys, name, v, area);
                force=true)
        elseif v == t_sym
            # Current year's investment vintage: capacity = new investment only
            @constraint(model,
                CAP[(name, v, area), t] == INV[(name, v, area), t],
                base_name = "cap_new[$(name),$(v),$(area),$(t)]")
        else
            # Previous vintage: fix to the carried-forward value (no further investment)
            prev_cap = get(cap_vin_prev, (name, v, area), 0.0)
            fix(CAP[(name, v, area), t], prev_cap; force=true)
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Resource supply-curve investment limits (eq_rsc_INVlim)
# ─────────────────────────────────────────────────────────────────────────────

"""
Limit cumulative investment in each supply-curve bin to its available capacity.

  Σ_{t'≤t} INV_RSC(i,r,bin,t') ≤ rsc_cap(i,r,bin)

Mirrors GAMS: eq_rsc_INVlim
"""
function add_supply_curve_limits!(model::JuMP.Model, vars, sys::ReEDSSystem, t::Int)
    INV = vars.INV

    for tech in get_components(AbstractRenewableGenerator, sys)
        tg   = get_tech_group(tech)
        name = Symbol(get_name(tech))

        for area in vars._areas
            bins = supply_curve_bins(sys, tg, area)
            isempty(bins) && continue

            # Group bins by resource class
            by_class = Dict{Int,Float64}()
            for bin in bins
                by_class[bin.resource_class] =
                    get(by_class, bin.resource_class, 0.0) + bin.capacity_gw
            end

            for (rc, cap_gw) in by_class
                cap_gw == 0.0 && continue
                # Sum investment across all vintages for this tech/area/class
                inv_terms = AffExpr()
                ivr_axis  = Set(axes(INV, 1))
                for v in [:init; [Symbol(y) for y in sys.model_years.years if y <= t]]
                    key = (name, v, area)
                    key ∈ ivr_axis || continue
                    add_to_expression!(inv_terms, INV[key, t])
                end
                @constraint(model, inv_terms <= cap_gw,
                    base_name = "rsc_lim[$(name),$(area),$(rc),$(t)]")
            end
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Growth constraints (eq_growthlimit_*)
# ─────────────────────────────────────────────────────────────────────────────

"""
Limit new deployment by technology and state within a solve year.

  Σ_{r ∈ state} INV(i,:t_vintage,r,t) ≤ growth_limit(i,state,t) + GROWTH_BIN_slack

Mirrors GAMS: eq_growthlimit_absolute, eq_growthbin_limit
"""
function add_growth_constraints!(model::JuMP.Model, vars, sys::ReEDSSystem, t::Int)
    sw = switches(sys)
    sw.Sw_GrowthConstraints == 0 && return

    INV  = vars.INV
    hier = sys.hierarchy

    for tech in sys.technologies
        name  = Symbol(get_name(tech))
        tg    = get_tech_group(tech)

        for (state_sym, state) in hier.states
            limit = sys.growth.limit_gw[tg, state_sym, Symbol(t)]
            limit == 0.0 && continue

            inv_in_state = AffExpr()
            for area in state.areas
                key = (name, Symbol(t), area)
                haskey(INV.data, (key, t)) || continue
                add_to_expression!(inv_in_state, INV[(key, t)])
            end

            @constraint(model, inv_in_state <= limit,
                base_name = "growth_lim[$(name),$(state_sym),$(t)]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Transmission capacity accounting (eq_INVTRAN_*)
# ─────────────────────────────────────────────────────────────────────────────

"""
Transmission capacity balance: existing + cumulative investment.

  CAPTRAN(r,rr,trtype,t) = CAPTRAN(r,rr,trtype,t_prev) + INVTRAN(r,rr,trtype,t)

For the first year, CAPTRAN is fixed to the existing network.

Mirrors GAMS: eq_INVTRAN_AC_branch, eq_CAPTRAN_energy
"""
function add_transmission_capacity_tracking!(model::JuMP.Model, vars,
                                              sys::ReEDSSystem, t::Int,
                                              t_prev::Union{Int,Nothing},
                                              captran_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64})
    CAPTRAN = vars.CAPTRAN_ENERGY
    INVTRAN = vars.INVTRAN
    net     = sys.transmission

    for c in vars._corridors
        corridor = get(net.corridors, c, nothing)
        isnothing(corridor) && continue

        if isnothing(t_prev)
            # First year: initial capacity
            @constraint(model,
                CAPTRAN[c, t] == corridor.existing_capacity_gw + INVTRAN[c, t],
                base_name = "captran_init[$(c),$(t)]")
        else
            # Use solved value stored from the previous year's model
            prev_cap = get(captran_prev_gw, c, corridor.existing_capacity_gw)
            @constraint(model,
                CAPTRAN[c, t] == prev_cap + INVTRAN[c, t],
                base_name = "captran_carry[$(c),$(t)]")
        end

        # Maximum buildable cap (policy/siting limit)
        if isfinite(corridor.max_buildable_gw)
            @constraint(model, CAPTRAN[c, t] <= corridor.max_buildable_gw,
                base_name = "captran_max[$(c),$(t)]")
        end
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Top-level dispatcher
# ─────────────────────────────────────────────────────────────────────────────

"""
Add all capacity-related constraints to `model` for solve year `t`.
"""
function add_capacity_constraints!(model::JuMP.Model, vars,
                                    sys::ReEDSSystem, t::Int,
                                    t_prev::Union{Int,Nothing},
                                    cap_vin_prev::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}(),
                                    captran_prev_gw::Dict{Tuple{Symbol,Symbol,Symbol},Float64}=Dict{Tuple{Symbol,Symbol,Symbol},Float64}())
    add_capacity_tracking!(model, vars, sys, t, cap_vin_prev)
    add_supply_curve_limits!(model, vars, sys, t)
    add_growth_constraints!(model, vars, sys, t)
    add_transmission_capacity_tracking!(model, vars, sys, t, t_prev, captran_prev_gw)
end
