"""
Model-wide constants, unit conventions, and named index helpers.
"""

# ─────────────────────────────────────────────────────────────────────────────
# Unit conventions (all internal calculations use these)
# ─────────────────────────────────────────────────────────────────────────────
const CAPACITY_UNIT   = "GW"        # all capacity values
const ENERGY_UNIT     = "GWh"       # all energy values
const COST_UNIT       = "M\$"       # millions of 2004 USD (ReEDS convention)
const EMISSION_UNIT   = "Mt CO₂e"   # million metric tons CO₂-equivalent
const HOURS_PER_YEAR  = 8760

# ─────────────────────────────────────────────────────────────────────────────
# Technology group labels (mirrors ReEDS GAMS set `i`)
# Grouped by AbstractTechnology subtype for dispatch
# ─────────────────────────────────────────────────────────────────────────────

const THERMAL_TECHS = Set([
    :gas_cc, :gas_ct, :gas_cc_ccs, :gas_ct_ccs,
    :coal,   :coal_ccs,
    :nuclear, :nuclear_smr,
    :biopower, :beccs,
    :h2_cc, :h2_ct,       # hydrogen combustion
    :o_g_s,               # oil-gas-steam
    :re_ct,               # "reliability CT" peaker
    :ice,                 # internal combustion engines
])

const RENEWABLE_TECHS = Set([
    :wind_ons, :wind_ofs,
    :upv, :dupv,          # utility PV, distributed PV
    :pvb,                 # PV+battery hybrid
    :csp_ns, :csp_s,      # CSP without/with storage
    :geothermal,
    :egs, :geohydro,
])

const HYDRO_TECHS = Set([
    :hydro,               # conventional run-of-river / regulated
    :psh,                 # pumped-storage hydro
])

const STORAGE_TECHS = Set([
    :battery_2, :battery_4, :battery_6, :battery_8, :battery_10,
    :caes,
])

const DEMAND_SIDE_TECHS = Set([
    :dr_shed, :evmc_shape, :evmc_storage,
])

const HYDROGEN_TECHS = Set([
    :electrolysis, :smr, :smr_ccs,
])

# ─────────────────────────────────────────────────────────────────────────────
# Transmission types (mirrors GAMS set `trtype`)
# ─────────────────────────────────────────────────────────────────────────────
const TRTYPES = (:ac, :lcc, :vsc, :intra)

# ─────────────────────────────────────────────────────────────────────────────
# Reserve categories (mirrors GAMS set `ortype`)
# ─────────────────────────────────────────────────────────────────────────────
const RESERVE_TYPES = (:spin, :reg, :flex)

# ─────────────────────────────────────────────────────────────────────────────
# Storage duration bins (mirrors GAMS set `sdbin`)
# ─────────────────────────────────────────────────────────────────────────────
const STORAGE_DURATION_BINS = (2, 4, 6, 8, 10)   # hours

# ─────────────────────────────────────────────────────────────────────────────
# Solver-related defaults
# ─────────────────────────────────────────────────────────────────────────────
const DEFAULT_SOLVER           = :HiGHS
const DEFAULT_MIP_GAP          = 1e-4
const DEFAULT_FEASIBILITY_TOL  = 1e-6
const DEFAULT_OPTIMALITY_TOL   = 1e-6
const COST_SCALE               = 1e-3   # internal scaling (matches GAMS cost_scale)

# ─────────────────────────────────────────────────────────────────────────────
# Named index type for sparse, multi-dimensional parameter look-ups
# (replaces GAMS parameter tables)
# ─────────────────────────────────────────────────────────────────────────────

"""
Sparse multi-dimensional parameter backed by a Dict.
Keys are NTuples of Symbols/Strings; values are Float64.
Provides a `get(p, key, default)` interface identical to Base.Dict.
"""
struct SparseParam{N}
    data::Dict{NTuple{N,Symbol}, Float64}
    dims::NTuple{N,Symbol}   # dimension names for documentation

    function SparseParam(dims::NTuple{N,Symbol}) where N
        new{N}(Dict{NTuple{N,Symbol}, Float64}(), dims)
    end
end

Base.getindex(p::SparseParam, key...) = get(p.data, key, 0.0)
Base.setindex!(p::SparseParam, val::Real, key...) = (p.data[key] = Float64(val))
Base.get(p::SparseParam, key, default) = get(p.data, key, Float64(default))
Base.length(p::SparseParam) = length(p.data)
Base.keys(p::SparseParam) = keys(p.data)
Base.haskey(p::SparseParam, key) = haskey(p.data, key)
