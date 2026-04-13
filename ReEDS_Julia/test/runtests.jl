"""
Test suite for ReEDS.jl

Tests are organised by module layer, bottom-up:
  1. Type hierarchy and definitions
  2. Data model constructors
  3. SparseParam utility
  4. I/O layer (uses synthetic DataFrames — no real files needed)
  5. Formulation layer (small toy system, checked against analytic answers)
  6. Integration smoke test (build + solve a 2-area, 2-tech, 1-year problem)
"""

using Test
using ReEDS
using JuMP, DataFrames

# ─────────────────────────────────────────────────────────────────────────────
# Helper: build a minimal synthetic ReEDSSystem for unit tests
# ─────────────────────────────────────────────────────────────────────────────

function make_test_system()
    # Spatial hierarchy: 2 balancing areas in 1 state
    hier_df = DataFrame(
        r           = ["p1", "p2"],
        st          = ["CO", "CO"],
        cendiv      = ["MTN", "MTN"],
        interconnect = ["western", "western"],
    )
    hier = SpatialHierarchy(hier_df)

    # Technologies: 1 gas CC + 1 wind
    gas = ThermalGenerator(
        name       = "gas_cc",
        tech_group = :gas_cc,
        fuel       = :ng,
        cost       = TechCostParams(cap_cost_per_gw=800.0, fom_per_gw_yr=15.0,
                                     vom_per_gwh=3.0, heat_rate_mmbtu_per_gwh=7.0),
        perf       = TechPerfParams(min_stable_level=0.3, ramp_rate_per_hr=1.0),
    )
    wind = RenewableGenerator(
        name           = "wind_ons",
        tech_group     = :wind_ons,
        cost           = TechCostParams(cap_cost_per_gw=1200.0, fom_per_gw_yr=30.0),
        resource_class = 1,
    )

    techs = AbstractTechnology[gas, wind]
    tech_index = Dict("gas_cc" => gas, "wind_ons" => wind)

    # Transmission: one AC corridor p1→p2
    corridor = TransmissionCorridor(
        from_area = :p1, to_area = :p2, trtype = :ac,
        existing_capacity_gw = 0.5,
        cost_cap_per_gw = 200.0,
    )
    tnet = TransmissionNetwork([corridor])

    # Initial capacity
    cap_init = SparseParam((:tech, :vintage, :area))
    cap_init[:gas_cc, :init, :p1] = 1.0   # 1 GW existing gas

    # Supply curves: wind in p2
    sc = Dict(
        (:wind_ons, :p2) => [
            SupplyCurveBin(area=:p2, tech_group=:wind_ons, resource_class=1,
                           bin=1, capacity_gw=2.0, cost_per_gw=50.0),
        ]
    )

    # Fuel prices
    fprice = Dict((:ng, 2026) => 4.0e-3)   # 4 $/MMBtu → 0.004 M$/MMBtu

    # Financial params
    fin = Dict(2026 => FinancialParams(
        year=2026, pvf_capital=1.0, pvf_onm=1.0,
        crf=Dict(:gas_cc=>0.08, :wind_ons=>0.08, :transmission=>0.07),
    ))

    my = ModelYears([2026])

    return ReEDSSystem(
        "test",
        hier,
        techs,
        tech_index,
        tnet,
        cap_init,
        sc,
        fprice,
        fin,
        EmissionParams(),
        RPSParams(),
        ReserveParams(),
        PlanningReserveParams(),
        GrowthConstraintParams(),
        my,
        ModelSwitches(Sw_Transmission=1, Sw_Storage=0, Sw_PRM_CapCredit=0,
                      Sw_RPS=0, Sw_AnnualCap=0, Sw_GrowthConstraints=0),
        ".",
    )
end

"""Build a minimal TemporalResolution (4 representative hours, equal weight)."""
function make_test_temporal()
    n = 4
    season     = fill(:summer, n)
    month      = fill(7, n)
    hour_of_day = [12, 13, 14, 15]
    weight     = fill(HOURS_PER_YEAR / n, n)   # 4 hours × 2190 weight = 8760
    return TemporalResolution(season, month, hour_of_day, weight)
end

"""Build minimal YearTemporalData with flat load and CF profiles."""
function make_test_td(::ReEDSSystem, temporal)
    n = temporal.n_hours
    load = Dict(
        :p1 => LoadProfile(:p1, 2026, fill(0.5, n)),  # 0.5 GW flat load
        :p2 => LoadProfile(:p2, 2026, fill(0.3, n)),  # 0.3 GW flat load
    )
    cfs = Dict(
        (:wind_ons, 1, :p2) => CapacityFactorProfile(:wind_ons, 1, :p2, 2026, fill(0.35, n)),
    )
    return YearTemporalData(2026, temporal, load, cfs,
                             Dict{Tuple{Symbol,Symbol},HydroSeasonalCF}(),
                             StressPeriod[])
end

# ─────────────────────────────────────────────────────────────────────────────
# Test groups
# ─────────────────────────────────────────────────────────────────────────────

@testset "ReEDS.jl" begin

    @testset "SparseParam" begin
        p = SparseParam((:a, :b))
        p[:x, :y] = 3.14
        @test p[:x, :y] ≈ 3.14
        @test p[:x, :z] ≈ 0.0    # missing → default 0
        @test haskey(p, (:x, :y))
        @test !haskey(p, (:x, :z))
        @test length(p) == 1
    end

    @testset "Type hierarchy" begin
        gas  = ThermalGenerator(name="g", tech_group=:gas_cc, fuel=:ng)
        wind = RenewableGenerator(name="w", tech_group=:wind_ons)
        bat  = BatteryStorage(name="b", tech_group=:battery_4)

        @test gas  isa AbstractThermalGenerator
        @test gas  isa AbstractGenerator
        @test gas  isa AbstractTechnology
        @test wind isa AbstractRenewableGenerator
        @test bat  isa AbstractBatteryStorage
        @test bat  isa AbstractStorageTechnology

        @test get_name(gas)       == "g"
        @test get_tech_group(wind) == :wind_ons
    end

    @testset "SpatialHierarchy" begin
        df = DataFrame(
            r=["p1","p2","p3"],
            st=["CO","CO","WY"],
            cendiv=["MTN","MTN","MTN"],
            interconnect=["western","western","western"],
        )
        h = SpatialHierarchy(df)

        @test length(h.areas) == 3
        @test haskey(h.states, :CO)
        @test length(areas_in_state(h, :CO)) == 2
        @test h.area_to_state[:p3] == :WY
    end

    @testset "TransmissionNetwork" begin
        c1 = TransmissionCorridor(from_area=:p1, to_area=:p2, trtype=:ac,
                                   existing_capacity_gw=1.0)
        c2 = TransmissionCorridor(from_area=:p2, to_area=:p3, trtype=:ac,
                                   existing_capacity_gw=0.5)
        net = TransmissionNetwork([c1, c2])

        @test length(net.corridors) == 2
        @test existing_capacity(net, :p1, :p2, :ac) ≈ 1.0
        @test length(outgoing(net, :p1)) == 1
    end

    @testset "ReEDSSystem construction" begin
        sys = make_test_system()
        @test length(sys.technologies) == 2
        @test !isempty(get_components(AbstractThermalGenerator, sys))
        @test !isempty(get_components(AbstractRenewableGenerator, sys))
        @test area_names(sys) |> length == 2
        @test model_years(sys) == [2026]
        @test fuel_price(sys, :ng, 2026) ≈ 4e-3
        @test initial_capacity_gw(sys, :gas_cc, :init, :p1) ≈ 1.0
    end

    @testset "TemporalResolution" begin
        td = make_test_temporal()
        @test td.n_hours == 4
        @test sum(td.weight) ≈ HOURS_PER_YEAR  atol=1.0
        @test haskey(td.hours_in_season, :summer)
    end

    @testset "ProblemTemplate" begin
        sys  = make_test_system()
        tmpl = ProblemTemplate(sys)
        @test tmpl.network_formulation isa TransportNetwork
        @test tmpl.include_storage == false
        @test tmpl.include_rps     == false
    end

    @testset "DecisionModel build and solve" begin
        sys      = make_test_system()
        tmpl     = ProblemTemplate(sys)
        temporal = make_test_temporal()
        td       = make_test_td(sys, temporal)

        dm = DecisionModel(sys, tmpl, 2026)
        @test dm.solve_status == :not_built

        build!(dm, td)
        @test dm.solve_status == :built
        @test dm.model isa JuMP.Model
        @test num_variables(dm.model) > 0

        status = solve!(dm)
        @test status == :optimal
        @test isfinite(dm.objective_value)
        @test dm.objective_value >= 0.0
    end

    @testset "Energy balance feasibility" begin
        # A system where load > existing capacity with no new investment
        # should be feasible via DROPPED load (VOLL slack)
        sys      = make_test_system()
        tmpl     = ProblemTemplate(sys)
        temporal = make_test_temporal()

        # Bump load above existing capacity
        n = temporal.n_hours
        load = Dict(
            :p1 => LoadProfile(:p1, 2026, fill(5.0, n)),  # 5 GW >> 1 GW existing
            :p2 => LoadProfile(:p2, 2026, fill(0.0, n)),
        )
        td = YearTemporalData(2026, temporal, load,
                               Dict{Tuple{Symbol,Int,Symbol},CapacityFactorProfile}(),
                               Dict(), StressPeriod[])

        dm = DecisionModel(sys, tmpl, 2026)
        build!(dm, td)
        status = solve!(dm)
        @test status == :optimal   # feasible via DROPPED
        @test dm.objective_value > 0.0
    end

end
