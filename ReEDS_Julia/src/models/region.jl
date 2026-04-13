"""
Spatial hierarchy types for ReEDS.jl.

Mirrors the GAMS sets:
  r  – balancing area (134 US PCAs)
  st – state
  cendiv – census division
  interconnect – WECC / ERCOT / EI

The `Hierarchy` struct encodes mappings between all levels and is the
authoritative source used by the I/O layer and the formulation layer.
"""

# ─────────────────────────────────────────────────────────────────────────────
# Individual region types
# ─────────────────────────────────────────────────────────────────────────────

"""A single balancing area (PCA). Finest spatial unit in ReEDS."""
Base.@kwdef struct BalancingArea <: AbstractTopology
    name::Symbol          # e.g. :p1, :p2 … :p134
    state::Symbol         # e.g. :CO
    census_division::Symbol
    interconnect::Symbol  # :western, :ercot, :eastern, :canada
    latitude::Float64     = 0.0
    longitude::Float64    = 0.0
end

get_name(r::BalancingArea) = String(r.name)
get_id(r::BalancingArea)   = String(r.name)

"""State-level aggregate. Groups one or more BalancingAreas."""
Base.@kwdef struct StateRegion <: AbstractTopology
    name::Symbol          # two-letter abbreviation, e.g. :CO
    areas::Vector{Symbol} # constituent BalancingArea names
end

get_name(s::StateRegion) = String(s.name)
get_id(s::StateRegion)   = String(s.name)

"""Census division aggregate."""
Base.@kwdef struct CensusDivision <: AbstractTopology
    name::Symbol
    states::Vector{Symbol}
end

"""Interconnection-level aggregate (WECC, EI, ERCOT, Canada)."""
Base.@kwdef struct Interconnection <: AbstractTopology
    name::Symbol
    states::Vector{Symbol}
end

# ─────────────────────────────────────────────────────────────────────────────
# Spatial hierarchy container
# ─────────────────────────────────────────────────────────────────────────────

"""
Complete spatial hierarchy for a ReEDS case.
Provides O(1) look-ups in both directions at every level.
"""
struct SpatialHierarchy
    areas::Dict{Symbol, BalancingArea}
    states::Dict{Symbol, StateRegion}
    census_divisions::Dict{Symbol, CensusDivision}
    interconnects::Dict{Symbol, Interconnection}

    # reverse maps: area → state, area → interconnect, etc.
    area_to_state::Dict{Symbol, Symbol}
    area_to_cendiv::Dict{Symbol, Symbol}
    area_to_interconnect::Dict{Symbol, Symbol}
    state_to_interconnect::Dict{Symbol, Symbol}
end

"""Return the ordered list of balancing-area name Symbols."""
area_names(h::SpatialHierarchy) = collect(keys(h.areas))

"""Return all areas belonging to a given interconnection."""
areas_in_interconnect(h::SpatialHierarchy, ic::Symbol) =
    [n for (n, a) in h.areas if a.interconnect == ic]  # n=name, a=BalancingArea

# ─────────────────────────────────────────────────────────────────────────────
# Constructor from hierarchy CSV (mirrors inputs/hierarchy.csv)
# ─────────────────────────────────────────────────────────────────────────────

"""
Build a `SpatialHierarchy` from a DataFrame loaded from `hierarchy.csv`.

Expected columns: `r`, `st`, `cendiv`, `interconnect`
(plus optional lat/lon columns).
"""
function SpatialHierarchy(df::DataFrame)
    areas  = Dict{Symbol,BalancingArea}()
    states = Dict{Symbol,StateRegion}()
    cds    = Dict{Symbol,CensusDivision}()
    ics    = Dict{Symbol,Interconnection}()

    a2st   = Dict{Symbol,Symbol}()
    a2cd   = Dict{Symbol,Symbol}()
    a2ic   = Dict{Symbol,Symbol}()
    st2ic  = Dict{Symbol,Symbol}()

    for row in eachrow(df)
        r  = Symbol(row.r)
        st = Symbol(row.st)
        cd = Symbol(row.cendiv)
        ic = Symbol(row.interconnect)

        areas[r] = BalancingArea(
            name=r, state=st, census_division=cd, interconnect=ic,
            latitude  = hasproperty(row, :latitude)  ? Float64(row.latitude)  : 0.0,
            longitude = hasproperty(row, :longitude) ? Float64(row.longitude) : 0.0,
        )

        a2st[r] = st
        a2cd[r] = cd
        a2ic[r] = ic
        st2ic[st] = ic

        # accumulate into aggregate regions
        push!(get!(states, st, StateRegion(name=st, areas=Symbol[])).areas, r)
        push!(get!(cds,  cd, CensusDivision(name=cd, states=Symbol[])).states, st)
        push!(get!(ics,  ic, Interconnection(name=ic, states=Symbol[])).states, st)
    end

    # deduplicate state/cendiv lists
    for (_, s) in states;  unique!(s.areas)  end
    for (_, c) in cds;     unique!(c.states) end
    for (_, i) in ics;     unique!(i.states) end

    return SpatialHierarchy(areas, states, cds, ics, a2st, a2cd, a2ic, st2ic)
end

"""Return all balancing area symbols belonging to `state`."""
function areas_in_state(h::SpatialHierarchy, state::Symbol)::Vector{Symbol}
    haskey(h.states, state) || return Symbol[]
    return h.states[state].areas
end
