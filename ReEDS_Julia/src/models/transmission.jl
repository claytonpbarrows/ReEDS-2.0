"""
Transmission infrastructure data types for ReEDS.jl.

Mirrors GAMS sets/parameters for:
  - Existing AC/LCC/VSC transmission capacity
  - Investment options (INVTRAN)
  - Hurdle rates and line losses
  - Intra-zonal POI (point-of-interconnection) costs
"""

# ─────────────────────────────────────────────────────────────────────────────
# Transmission corridor (r → rr pair + type)
# ─────────────────────────────────────────────────────────────────────────────

"""
A directional transmission corridor between two balancing areas.

`trtype` ∈ {:ac, :lcc, :vsc, :intra}  (mirrors GAMS set `trtype`)

Capacity is in GW; costs in M\$/GW or M\$/GW-mile.
"""
Base.@kwdef struct TransmissionCorridor <: AbstractTransmission
    from_area::Symbol
    to_area::Symbol
    trtype::Symbol              # :ac | :lcc | :vsc

    existing_capacity_gw::Float64  = 0.0
    distance_miles::Float64        = 0.0

    # Investment cost components
    cost_cap_per_gw::Float64       = 0.0   # overnight capital [M\$/GW]
    cost_fom_per_gw_yr::Float64    = 0.0   # fixed O&M [M\$/GW/yr]
    hurdle_cost_per_gwh::Float64   = 0.0   # trading friction cost

    # AC/DC converter costs (for LCC/VSC endpoints)
    converter_cost_per_gw::Float64 = 0.0

    # Physical limits
    max_buildable_gw::Float64      = Inf   # policy or siting limit
    loss_fraction::Float64         = 0.0   # per-unit transmission losses

    invertible::Bool               = true  # can flow in both directions
end

get_name(t::TransmissionCorridor) = "$(t.from_area)→$(t.to_area)[$(t.trtype)]"
get_id(t::TransmissionCorridor)   = get_name(t)
get_tech_group(::TransmissionCorridor) = :transmission

"""Canonical key for a corridor (directed)."""
corridor_key(t::TransmissionCorridor) = (t.from_area, t.to_area, t.trtype)

# ─────────────────────────────────────────────────────────────────────────────
# VSC / LCC converter station
# ─────────────────────────────────────────────────────────────────────────────

"""A VSC or LCC converter station at a node (contributes to AC/DC interface)."""
Base.@kwdef struct ConverterStation <: AbstractTransmission
    area::Symbol
    trtype::Symbol               # :lcc | :vsc
    existing_capacity_gw::Float64 = 0.0
    cost_per_gw::Float64          = 0.0
end

get_name(c::ConverterStation)      = "$(c.area)_$(c.trtype)_converter"
get_id(c::ConverterStation)        = get_name(c)
get_tech_group(::ConverterStation) = :converter

# ─────────────────────────────────────────────────────────────────────────────
# Intra-zonal point-of-interconnection (for wind/solar)
# ─────────────────────────────────────────────────────────────────────────────

"""
Intra-zone network cost for connecting new VRE capacity to the grid.
Investment tracked separately from inter-zonal lines.
"""
Base.@kwdef struct IntrazonalPOI
    area::Symbol
    tech_group::Symbol
    cost_per_gw::Float64 = 0.0
end

# ─────────────────────────────────────────────────────────────────────────────
# Transmission network container
# ─────────────────────────────────────────────────────────────────────────────

"""
All transmission infrastructure for a ReEDS case.
Provides fast look-ups by corridor, by area, and by type.
"""
struct TransmissionNetwork
    corridors::Dict{NTuple{3,Symbol}, TransmissionCorridor}   # (from,to,type) → corridor
    converters::Dict{Tuple{Symbol,Symbol}, ConverterStation}  # (area,type) → station
    poi_costs::Dict{Tuple{Symbol,Symbol}, IntrazonalPOI}      # (area,tech) → POI

    # Adjacency index: area → Set of reachable (to_area, trtype) pairs
    adjacency::Dict{Symbol, Vector{Tuple{Symbol,Symbol}}}
end

function TransmissionNetwork(corridors::Vector{TransmissionCorridor},
                             converters::Vector{ConverterStation}=ConverterStation[],
                             pois::Vector{IntrazonalPOI}=IntrazonalPOI[])
    cord_dict = Dict(corridor_key(c) => c for c in corridors)
    conv_dict = Dict((c.area, c.trtype) => c for c in converters)
    poi_dict  = Dict((p.area, p.tech_group) => p for p in pois)

    adj = Dict{Symbol,Vector{Tuple{Symbol,Symbol}}}()
    for c in corridors
        push!(get!(adj, c.from_area, Tuple{Symbol,Symbol}[]),
              (c.to_area, c.trtype))
        # undirected: also add reverse if invertible
        if c.invertible
            push!(get!(adj, c.to_area, Tuple{Symbol,Symbol}[]),
                  (c.from_area, c.trtype))
        end
    end

    return TransmissionNetwork(cord_dict, conv_dict, poi_dict, adj)
end

"""Return all corridors that originate from `area`."""
outgoing(net::TransmissionNetwork, area::Symbol) =
    get(net.adjacency, area, Tuple{Symbol,Symbol}[])

"""Return existing capacity on a corridor (GW)."""
function existing_capacity(net::TransmissionNetwork,
                           from::Symbol, to::Symbol, trtype::Symbol)
    key = (from, to, trtype)
    haskey(net.corridors, key) && return net.corridors[key].existing_capacity_gw
    # Check reverse direction (undirected AC)
    rkey = (to, from, trtype)
    haskey(net.corridors, rkey) && return net.corridors[rkey].existing_capacity_gw
    return 0.0
end
