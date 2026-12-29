using PDEStudio
using WGLMakie
using Test
using StaticArrays

# ==============================================================================
# --- TEST GROUPS ---
# ==============================================================================
# The suite is dominated by compilation (the first window, simulation and plot of each style; ~30 s per process
# before the first test), so its parts run as test groups in separate processes, in parallel:
#   PDESTUDIO_TEST_JOBS=n     at most n processes (default: the CPU threads, at most the number of groups and one
#                             per 2.5 GiB of free memory; a group peaks at about 2 GiB); 1 runs everything in this
#                             process, one testset after the other (as before the groups).
#   PDESTUDIO_TEST_GROUP=name runs one group in this process (what the parallel runner starts).
# Each UI group starts with the shared setup of the UI testset (window, sweep simulation, helper functions).
# The headless groups (HEADLESS_TEST_GROUPS) run without a display (no DISPLAY: GLMakie can't even load there):
#   agent      the scripting / agent API and the UI logic behind it (editors, loading and binding, exports)
#   rendering  headless plot rendering (looks, transforms, axes, External Series) and the state files (TOML/CSV)
#   figures-1  the figure layer: panel renderer seam, figure manifest, shared guides
#   figures-2  the figure layer: digests and verification, hardening 1-4
#   smoke      one quick pass through every layer (load, agent API, state files, figure, Makie plots)
# CI runs one job per group: every group but `smoke` on Julia 1.12 (`test-groups` in .github/workflows/julia-ci.yml)
# and `smoke` on the latest release (.github/workflows/julia-ci-latest.yml). A new group has to be added to one of
# them, else it doesn't run in CI (the syntax check fails then). Names match ^[a-z0-9][a-z0-9._-]*$ (the shared workflow's check).
const TEST_GROUPS = ["helpers", "plots-1", "plots-2", "editors", "agent", "rendering", "figures-1", "figures-2", "smoke", "browser"]
const UI_TEST_GROUPS = ["plots-1", "plots-2", "editors"]
const HEADLESS_TEST_GROUPS = ["agent", "rendering", "figures-1", "figures-2", "smoke"]
const TEST_GROUP = get(ENV, "PDESTUDIO_TEST_GROUP", "")
TEST_GROUP == "" || TEST_GROUP in TEST_GROUPS ||
    error("PDESTUDIO_TEST_GROUP=$(TEST_GROUP) is not a test group ($(join(TEST_GROUPS, ", ")))")
ingroup(group) = TEST_GROUP == "" || TEST_GROUP == group
if TEST_GROUP in HEADLESS_TEST_GROUPS
    # The group runs without a display also when it is started on its own with one, as in CI (one job per group,
    # all of them under xvfb-run): nothing above reads DISPLAY, the file dialog checks it when it is called.
    delete!(ENV, "DISPLAY")
    delete!(ENV, "WAYLAND_DISPLAY")
else
    using GLMakie
end

# Runs the groups in child processes (same julia flags, e.g. --check-bounds and coverage, the same project and
# environment) and prints each group's output when it finishes: in full if it failed, else its test summary.
function run_groups_in_parallel(jobs)
    threads = max(1, Threads.nthreads() ÷ jobs)
    function cmd(name)
        env = Dict(ENV)
        env["PDESTUDIO_TEST_GROUP"] = name
        name in HEADLESS_TEST_GROUPS && delete!(env, "DISPLAY")   # the agent API has to work without any display
        return setenv(`$(Base.julia_cmd()) --project=$(Base.active_project()) --threads=$threads $(@__FILE__)`, env)
    end
    logs = Dict(name => tempname() for name in TEST_GROUPS)
    queue, running, failed = copy(TEST_GROUPS), Dict{String, Tuple{Base.Process, IOStream, Float64}}(), String[]
    println("Running $(length(TEST_GROUPS)) test groups in up to $jobs processes ($threads thread(s) each)")
    while !isempty(queue) || !isempty(running)
        while length(running) < jobs && !isempty(queue)
            name = popfirst!(queue)
            io = open(logs[name], "w")
            running[name] = (run(pipeline(cmd(name); stdout = io, stderr = io); wait = false), io, time())
        end
        sleep(0.5)
        for (name, (proc, io, t0)) in collect(running)
            process_exited(proc) || continue
            close(io)
            delete!(running, name)
            out = read(logs[name], String)
            ok = success(proc)
            ok || push!(failed, name)
            println("\n", "="^30, " test group `$name`: ", ok ? "passed" : "FAILED", " in $(round(time() - t0; digits = 1)) s")
            i = findlast("Test Summary:", out)
            print(ok && i !== nothing ? out[first(i):end] : out)
        end
    end
    @testset "PDEStudio" begin
        @testset "$name" for name in TEST_GROUPS
            @test !(name in failed)
        end
    end
end

const TEST_JOBS = parse(Int, get(ENV, "PDESTUDIO_TEST_JOBS",
    string(clamp(min(Sys.CPU_THREADS, Int(Sys.free_memory() ÷ (5 * 2^29))), 1, length(TEST_GROUPS)))))
if TEST_GROUP == "" && TEST_JOBS > 1
    run_groups_in_parallel(TEST_JOBS)   # throws (so the process fails) if a group failed
    exit()
end

# A screen with a browser file picker, like WGLMakie's (Browse… opens it instead of FILE_DIALOG)
struct PickerScreen <: Makie.MakieScreen
    opened::Base.RefValue{Int}
end
PDEStudio._open_upload_picker(s::PickerScreen) = (s.opened[] += 1; true)
import PDEStudio: manager, EulerianPlotCache, LagrangianPlotCache, PLOT_DIM_MAP, menu_opt, EULERIAN_PLOT_STYLE_OPTIONS, plot_reference_lines!, plot_HUD!
import PDEStudio: preset_dir, sim_preset_dir, MAX_COMPARE_PLOTS, show_tab!, show_editor_page!

# 1. Register the namespace so PDEStudioCore can dynamically resolve these functions
PDEStudioCore.set_target_module!(@__MODULE__)

# ==============================================================================
# --- EXPERIMENT: 1D Linear Advection (Upwind & Lax-Friedrichs) ---
# ==============================================================================

function advection_solver_1d(params::ParamDict)
    N = params[:N]
    scheme = get(params, :scheme, "upwind")
    cfl = get(params, :cfl, 0.5)
    
    L = 2π
    c = 1.0     
    
    # Strictly periodic grid (dropping the redundant endpoint at x=L)
    dx = L / N  
    dt = cfl * dx / c
    T_end = 2.0
    Nt = ceil(Int, T_end / dt) + 1
    
    x = collect(range(0.0, step=dx, length=N))
    t = collect(range(0.0, step=dt, length=Nt))
    
    # Preallocate the spacetime tensor
    u_num = fill(SVector{1, Float64}(0.0), N, Nt)
    
    # Periodic initial condition: u(x,0) = sin(x) + 2.0
    for i in 1:N
        u_num[i, 1] = SVector{1, Float64}(sin(x[i]) + 2.0)
    end
    
    # Time Marching
    for n in 1:(Nt-1)
        for i in 1:N
            im1 = i == 1 ? N : i - 1 # Wrap around cleanly
            ip1 = i == N ? 1 : i + 1 
            
            if scheme == "upwind"
                val = u_num[i, n][1] - cfl * (u_num[i, n][1] - u_num[im1, n][1])
            elseif scheme == "lax_friedrichs"
                val = 0.5 * (u_num[ip1, n][1] + u_num[im1, n][1]) - 0.5 * cfl * (u_num[ip1, n][1] - u_num[im1, n][1])
            else
                error("Unknown scheme: $scheme")
            end
            
            u_num[i, n+1] = SVector{1, Float64}(val)
        end
    end
    
    return create_sim_data(x, u_num, t, params; time_dim=:t, dims=:x)
end

function exact_advection(st::SVector{2, Float64})
    x, t = st[1], st[2]
    c = 1.0
    return SVector{1, Float64}(sin(x - c*t) + 2.0)
end

# The same with the time axis named :iteration (a name outside the default dimensions)
function advection_iterations_1d(params::ParamDict)
    d = advection_solver_1d(params)
    return create_sim_data(d.axes[1], d.u, d.axes[2], params; time_dim = :iteration)
end

function exact_advection_factory(params::ParamDict)
    return (x -> exact_advection(x))
end

# The exact transport solution stored every `every`-th time step (sparse output)
function exact_sparse_1d(params::ParamDict)
    N, dt, every = params[:N], params[:dt], params[:every]
    x = collect(range(0.0, step = 2π / N, length = N))
    t = collect(0.0:dt*every:2.0)
    return create_sim_data(x, [SVector(sin(xi - ti) + 2.0) for xi in x, ti in t], t, params; time_dim = :t, dims = :x)
end
exact_sparse_factory(params) = (xt -> SVector(sin(xt[1] - xt[2]) + 2.0))

# Particles at rest stored at uneven times (4, or 80 for `many`), carrying u = t
function particles_uneven_1d(params::ParamDict)
    t = params[:many] ? collect(range(0.0, 1.0, length = 80)) .^ 2 : [0.0, 0.1, 0.2, 1.0]
    x0 = collect(range(0.0, 1.0, length = 40))
    return create_sim_data([[SVector(p) for p in x0] for _ in t], [[SVector(ti) for _ in x0] for ti in t], t, params; time_dim = :t)
end

# The exact transport solution up to the final time `T_end` (a swept parameter that changes the domain)
function exact_transport_1d(params::ParamDict)
    N, cfl, T_end = params[:N], params[:cfl], params[:T_end]
    dx = 2π / N
    dt = cfl * dx
    x = collect(range(0.0, step = dx, length = N))
    t = collect(range(0.0, step = dt, length = ceil(Int, T_end / dt) + 1))
    u = [SVector{1, Float64}(sin(xi - ti) + 2.0) for xi in x, ti in t]
    return create_sim_data(x, u, t, params; time_dim = :t, dims = :x)
end

# ==============================================================================
# --- EXPERIMENT: 1D Lagrangian Particle Tracking ---
# ==============================================================================

function particle_solver_1d(params::ParamDict)
    N = params[:N]
    v = get(params, :v, 1.0)
    
    x0 = collect(range(0.0, 1.0, length=N))
    t = [0.0, 0.5, 1.0]
    Nt = length(t)
    
    x_traj = Vector{Vector{SVector{1, Float64}}}(undef, Nt)
    u_traj = Vector{Vector{SVector{1, Float64}}}(undef, Nt)
    
    for i in 1:Nt
        x_traj[i] = [SVector{1, Float64}(pos + v * t[i]) for pos in x0]
        # Dummy property scalar (e.g., mass or concentration = 1.0)
        u_traj[i] = [SVector{1, Float64}(1.0) for _ in x0] 
    end
    
    # Trigger the Lagrangian constructor
    return create_sim_data(x_traj, u_traj, t, params; time_dim=:t)
end

function exact_particle(st::SVector{2, Float64})
    # st = [x, t]. The exact scalar property is just 1.0.
    return SVector{1, Float64}(1.0)
end

# Define a custom pointwise field statistic for coverage
PDEStudioCore.register_stat!(:pointwise_diff, :all)
function PDEStudioCore.calc_stat(::Val{:pointwise_diff}, fixed_coords, u, ana, domain::DomainInfo)
    # The Lagrangian field evaluator passes 1-element tuples for specific particles
    return u[1] - ana[1]
end


# Particles stored out of order along x (particle management stores inserted particles last)
function shuffled_particle_solver(params::ParamDict)
    x0 = collect(range(0.0, 1.0, length = 12))
    perm = [7, 2, 11, 1, 9, 4, 12, 3, 6, 10, 5, 8]
    t = [0.0, 1.0]
    return create_sim_data([[SVector(x0[i] + 0.1 * tn) for i in perm] for tn in t],
                           [[SVector(sin(2π * x0[i])) for i in perm] for _ in t], t, params)
end

# A post-processor adding a field (also evaluated on references), and one that fails on them
double_post(data) = (add_stat!(data, :double, map(v -> 2 .* v, data.stats[:Solution]), collect(data.domain.dim_keys)); true)
failing_post(data) = error("needs the solver's fields")

# Three components (for comparisons of components)
function vector_solver_1d(params::ParamDict)
    x = collect(range(0.0, 1.0, length = params[:N]))
    t = [0.0, 0.5]
    u = [SVector{3, Float64}(1.0 + xi, 2.0 + ti, 3.0) for xi in x, ti in t]
    return create_sim_data(x, u, t, params; time_dim = :t)
end

function dummy_tuple_solver(params::ParamDict)
    Nx, Ny = params[:Ns]
    x = collect(range(0.0, 1.0, length=Nx))
    t = [0.0, 0.1]
    u = fill(SVector{1, Float64}(1.0), Nx, length(t))
    return create_sim_data(x, u, t, params; time_dim=:t)
end
# ==============================================================================
# --- A FRESH STUDIO: the state every top-level testset starts from ---
# ==============================================================================
# Every top-level testset of the agent group (and the shared setup of the UI groups) starts with `fresh_studio!()`,
# so it doesn't depend on what an earlier testset left behind (loaded configurations, looks, labels, series, options,
# settings), and the order of the testsets doesn't matter. `reset_manager!` resets everything held by the manager; the
# rest is global state of PDEStudio and PDEStudioCore, listed here.
const BASE_STAT_REGISTRY = deepcopy(PDEStudioCore.get_stat_registry())   # (:pointwise_diff, registered above)
# The format of new state files: the testsets written before TOML expect CSV files and keep testing that path; the
# TOML testsets set :toml themselves. PDESTUDIO_TEST_STATE_FORMAT=toml runs them all with the TOML default.
const TEST_STATE_FORMAT = Symbol(get(ENV, "PDESTUDIO_TEST_STATE_FORMAT", "csv"))
PDEStudio.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT   # (also for the helpers, which don't start with fresh_studio!)
const DEFAULT_FILE_DIALOG = PDEStudio.FILE_DIALOG[]
function fresh_studio!(; headless::Bool = true)
    headless && studio_headless!()               # CairoMakie, figures never shown
    reset_plotter!()                             # closes the window, stops an animation
    set_save_path!(mktempdir())                  # empty data store, no preset files (reset_manager! loads those found)
    set_figure_path!()                           # figures under the save path (the default)
    PDEStudioCore.set_target_module!(@__MODULE__)
    PDEStudioCore.set_stat_registry!(BASE_STAT_REGISTRY)   # (testsets that want "hyperbolic" load it themselves)
    PDEStudioCore.enable_cache!(false)
    # (kept by reset_manager!; set only when they differ: each call resets the plotter again)
    manager.mode[] === :eulerian || set_mode!(:eulerian)
    manager.allowed_dims == (:x, :y, :z, :t) || set_allowed_dims!((:x, :y, :z, :t))
    manager.max_params == 2 || set_max_params!(2)
    reset_manager!()                             # configuration, looks, labels, value labels, series, insets, UI options
    set_compute!(true)                           # (after reset_manager!: no stored runs are open then)
    set_error_field!(false)
    PDEStudio.FILE_DIALOG[] = DEFAULT_FILE_DIALOG
    PDEStudio._FIGURE_PANEL_HOOK[] = nothing      # (the figure renderer's test seams: off)
    PDEStudio._FIGURE_PAGE_HOOK[] = nothing
    PDEStudio._FIGURE_PUBLISH_HOOK[] = nothing
    PDEStudio._FIT_STEPS[] = 1000
    PDEStudio.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT   # (see above)
    return nothing
end

# ==============================================================================
# --- HELPERS (no window needed) ---
# ==============================================================================
ingroup("helpers") && @testset "PDEStudio: Helpers" begin
    @test_logs min_level = Base.CoreLogging.Info reset_manager!()   # (also what loading the package runs: no output)
    @testset "Export formats" begin
        @test PDEStudio._export_formats(["PNG", ".pdf", "mp4", "tiff"]) == ["png", "pdf"]
        @test PDEStudio._export_formats("svg") == ["svg"]       # a single entry typed into the editor
        @test PDEStudio._export_formats((:png, :png)) == ["png"]
    end

    @testset "Editor input parsing" begin
        @test PDEStudio._parse_editor_input("1e3", "old text") == "1e3"      # text stays text
        @test PDEStudio._parse_editor_input("\"quoted\"", "x") == "quoted"
        @test PDEStudio._parse_editor_input("<empty>", "x") == ""
        @test PDEStudio._parse_editor_input("1e3", 1.0) == 1000.0
        @test PDEStudio._parse_editor_input("[:a, :b]", Symbol[]) == [:a, :b]
        @test PDEStudio._parse_editor_input("println(\"hi\")", 1) isa AbstractString  # never evaluated
        @test isnothing(PDEStudio._parse_editor_input("none", nothing))
    end

    @testset "Sweeps & comparisons" begin
        @test PDEStudio._is_numeric_sweep([0.1, 2])
        @test !PDEStudio._is_numeric_sweep(["upwind", "lax_friedrichs"])
        @test PDEStudio._param_index([0.1, 0.2, 0.5], 0.45) == 3
        @test PDEStudio._param_index(["a", "b", "c"], 2.4) == 2
        @test PDEStudio._param_index(["a", "b"], 7) == 2
        @test PDEStudio._compare_picks(5) == 1:5
        picks = PDEStudio._compare_picks(100)
        @test length(picks) == MAX_COMPARE_PLOTS && first(picks) == 1 && last(picks) == 100
        @test PDEStudio._preset_symbol(" My  Preset ") == :my_preset
        # values of Compare Values / Line Values: with or without brackets, comma, semicolon or space separated
        @test PDEStudio._values_text("[.1,.2,.5,1.]") == ".1, .2, .5, 1."
        @test PDEStudio._values_text("(1; 2  3)") == "1, 2, 3" && PDEStudio._values_text(" ALL ") == "all"
    end

    @testset "Colour ranges & colour validation" begin
        # A numerically constant field gets a usable (relative 1e-3) colour range instead of one made of noise
        lo, hi = PDEStudio._pad_degenerate_range(1.3999995f0, 1.4000003f0)
        @test hi - lo ≥ 2e-3 * 1.4 && lo < 1.3999995f0 && hi > 1.4000003f0
        @test PDEStudio._pad_degenerate_range(0.0, 0.0) == (-1e-6, 1e-6)
        @test PDEStudio._pad_degenerate_range(0.0, 1.0) == (0.0, 1.0)
        # ... so the Float32 initial state of a Riemann problem (with a masked region) renders as filled contours
        z = 1.4f0 .+ Float32.(1e-7 .* randn(60, 40)); z[40:end, 1:10] .= NaN32
        cr = PDEStudio.get_colorrange(Dict{Symbol, Any}(:color_range => Any[]), z)[]
        fig = Figure(); ax = Axis(fig[1, 1])
        # (contourf! itself fails for noise-spaced levels; rendered through CairoMakie since no backend window is up here)
        @test contourf!(ax, Float32.(1:60), Float32.(1:40), z; levels = range(cr[1], cr[2], length = 20), colorrange = cr) isa Makie.Plot
        @test Makie.colorbuffer(fig; backend = PDEStudio.CairoMakie) isa AbstractMatrix

        @test PDEStudio._valid_color(:red) && PDEStudio._valid_color("#1f77b4") && PDEStudio._valid_color([(:black, 0.8), :blue])
        @test !PDEStudio._valid_color("rde") && !PDEStudio._valid_color([:blue, :rde])
        @test PDEStudio._valid_colormap(:viridis) && !PDEStudio._valid_colormap(:viridiss)
        @test PDEStudio._valid_ui_value(:line_width, 2.5) && !PDEStudio._valid_ui_value(:color, "rde")
        @test PDEStudio._valid_ui_value(:colors, [:cyan, :magenta]) && !PDEStudio._valid_ui_value(:color_map, :viridiss)
    end

    @testset "Simulation CSV: patch semantics & text values" begin
        base = SimulationConfig(
            create_param_dict(:N => 20, :tag => "1e3", :sim_func_name => :advection_solver_1d),
            create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                               :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")),
            [:upwind]; varied = create_varied_dict(:cfl => [0.2, 0.4]))

        parsed = Dict("Simulation" => Dict("Shared" => Dict{String, Any}("N" => 80)))
        patched = PDEStudio.csv_to_simulation_config(parsed; base = base)
        @test patched.shared[:N] == 80
        @test patched.shared[:sim_func_name] == :advection_solver_1d
        @test patched.defaults == [:upwind]
        @test patched.varied[:cfl] == [0.2, 0.4]
        @test length(patched.methods) == 2
        @test base.shared[:N] == 20                                  # the base is not modified

        replaced = PDEStudio.csv_to_simulation_config(parsed)
        @test replaced.shared == Dict(:N => 80) && isempty(replaced.methods)

        # Text that looks like a number survives a write/read round trip
        rows = PDEStudio._CSVRows()
        PDEStudio._add_simulation_rows!(rows, base)
        path = joinpath(mktempdir(), "sim.csv")
        PDEStudio._write_rows(path, rows)
        reread = PDEStudio.csv_to_simulation_config(PDEStudio.parse_csv_to_dict(path))
        @test reread.shared[:tag] == "1e3"
        @test reread.methods[:upwind][:scheme] == "upwind"
        @test reread.defaults == [:upwind]
        @test reread.varied[:cfl] == [0.2, 0.4]

        # Float32 / Float16 numbers and static vectors keep their type (and the hash stays the same)
        typed = Dict{Symbol, Any}(:f32 => 1.5f0, :f16 => Float16(0.1), :inf32 => Inf32, :svec => SVector(1.0, 2.0),
                                  :sv32 => SVector(0.1f0, 2.0f0), :tup => (1.5f0, 2), :anyv => Any[1.5f0, "a"],
                                  :vec_sv => [SVector(1.0, 2.0)], :f64 => 0.1, :text => "SA{Float64}[1.0]",
                                  :d32 => Dict(:a => 1.5f0))
        cfg = SimulationConfig(ParamDict(typed...), create_method_dict(:m => create_param_dict(:dt => 0.5f0)), [:m];
                               varied = create_varied_dict(:cfl => Any[0.2f0, 0.4f0]))
        rows = PDEStudio._CSVRows()
        PDEStudio._add_simulation_rows!(rows, cfg)
        PDEStudio._write_rows(path, rows)
        back = PDEStudio.csv_to_simulation_config(PDEStudio.parse_csv_to_dict(path))
        for (k, v) in typed
            @test isequal(back.shared[k], v) && typeof(back.shared[k]) == typeof(v)
            @test !PDEStudio._csv_object(v)   # (data: the editors change it, a reload needs no sources)
        end
        @test back.methods[:m][:dt] === 0.5f0 && isequal(back.varied[:cfl], Any[0.2f0, 0.4f0])
        # `nothing` / `missing` inside a container (which PDEStudioCore refuses as parameter values, with an error that
        # says why) read back as they are: data, not text (and not objects the editors refuse)
        # (and a pair, which `val2str` writes as struct text: written as a literal. PDEStudioCore versions that refuse
        # pairs as parameter values still read the cell back)
        for v in Any[(nothing, 1.0), Any[nothing, :minmod], Dict(:a => nothing), Any[missing, 1], :a => 1]
            back_v = PDEStudio._csv_readback(PDEStudio._csv_text(v))
            @test isequal(back_v, v) && typeof(back_v) == typeof(v) && !PDEStudio._csv_object(v)
        end
        @test all(v -> v isa Float32, back.varied[:cfl])
        data_hash(c) = calculate_hash(get_clean_params(assemble_params(c.shared, c.methods, :m)))
        @test data_hash(back) == data_hash(cfg)
        # files written before keep reading as they did
        write(path, "Category,Scope,Parameter,Value\nSimulation,Shared,dt,1.5\nSimulation,Shared,v,\"Float64[1.0, 2.0]\"\n")
        old = PDEStudio.csv_to_simulation_config(PDEStudio.parse_csv_to_dict(path))
        @test old.shared[:dt] === 1.5 && old.shared[:v] == [1.0, 2.0] && old.shared[:v] isa Vector{Float64}
    end

    @testset "Drawn times: stored snapshots and references at the data's times" begin
        set_save_path!(mktempdir())
        reset_manager!()
        set_stat_preset!("hyperbolic")
        set_resolution!(:x, 200)   # the stored grid (N = 200): only time is resampled here
        # exact data stored every `every` steps (201, 51, 11 snapshots; the display shows at most 50): every drawn
        # time is a stored snapshot, and the reference is evaluated at exactly these times
        for every in (1, 4, 20)
            cfg = SimulationConfig(create_param_dict(:N => 200, :dt => 0.01, :every => every, :sim_func_name => :exact_sparse_1d),
                                   create_method_dict(:num => create_param_dict(), :analytical_solution => create_param_dict()),
                                   [:num, :analytical_solution]; reference = :exact_sparse_factory)
            run_all_simulations(cfg; calculate_stats = true)
            pd = PDEStudio.update_plot_data_collection!(Dict{Symbol, PDEStudio.AbstractPlotData}(), cfg, [:num, :analytical_solution])
            dn, dr = pd[:num].data[1], pd[:analytical_solution].data[1]
            stored = load_sim_data(PDEStudioCore.generate_tasks(cfg)[1], Val(:raw)).axes[2]
            @test length(dn.axes[2]) == min(length(stored), 50) && issubset(dn.axes[2], stored)
            @test dr.axes[2] == dn.axes[2]
            exact_error(d) = maximum(k -> maximum(abs.(getindex.(d.u[:, k], 1) .- (sin.(d.axes[1] .- d.axes[2][k]) .+ 2))), axes(d.u, 2))
            @test exact_error(dn) < 1e-10 && exact_error(dr) < 1e-10
            @test length(dn.stats[:l2error]) == length(dn.axes[2])          # statistics over time follow the snapshots
        end
        # a resolution of 1: a time axis shows its last stored snapshot (data and reference); 1 point is allowed for every
        # axis (PDEStudioCore advises it for particles without extent along an axis), 0 and huge values are refused
        cfg = SimulationConfig(create_param_dict(:N => 200, :dt => 0.01, :every => 4, :sim_func_name => :exact_sparse_1d),
                               create_method_dict(:num => create_param_dict(), :analytical_solution => create_param_dict()),
                               [:num, :analytical_solution]; reference = :exact_sparse_factory)
        stored = load_sim_data(PDEStudioCore.generate_tasks(cfg)[1], Val(:raw)).axes[2]
        set_resolution!(:t, 1)
        pd = PDEStudio.update_plot_data_collection!(Dict{Symbol, PDEStudio.AbstractPlotData}(), cfg, [:num, :analytical_solution])
        @test pd[:num].data[1].axes[2] == [last(stored)] && pd[:analytical_solution].data[1].axes[2] == [last(stored)]
        set_resolution!(:t, 50)
        set_resolution!(:y, 1)
        @test PDEStudio.get_resolution(:y) == 1
        @test_throws ArgumentError set_resolution!(:x, 0)
        @test_throws ArgumentError set_resolution!(:x, 100_001)
        @test PDEStudio.get_resolution(:x) == 200                                # (unchanged by the refused values)
        @test PDEStudio._default_resolution(:x, false) == 100 && PDEStudio._default_resolution(:x, true) == 200
        # particle data drawn with a grid style: the stored times too (all 4, or 50 of 80), with the snapshot of each
        for many in (false, true)
            cfg = SimulationConfig(create_param_dict(:N => 40, :many => many, :sim_func_name => :particles_uneven_1d),
                                   create_method_dict(:num => create_param_dict()), [:num])
            run_all_simulations(cfg; calculate_stats = true)
            d = PDEStudio.update_plot_data_collection!(Dict{Symbol, PDEStudio.AbstractPlotData}(), cfg, [:num])[:num].data[1]
            stored = load_sim_data(PDEStudioCore.generate_tasks(cfg)[1], Val(:raw)).t
            @test d isa ESimData && length(d.axes[2]) == min(length(stored), 50) && issubset(d.axes[2], stored)
            @test all(k -> all(v -> v[1] ≈ d.axes[2][k], d.u[:, k]), axes(d.u, 2))   # u = t of the snapshot shown
            @test length(d.stats[:mass]) == length(d.axes[2])
        end
        # particle data stored at uneven times: the reference at exactly these times, at most 100 of many
        t = [0.0, 0.1, 0.2, 1.0]
        x0 = collect(range(0.0, 1.0, length = 5))
        params = create_param_dict(:N => 5)
        num = create_sim_data([[SVector(p + ti) for p in x0] for ti in t], [[SVector(1.0) for _ in x0] for _ in t], t, params; time_dim = :t)
        time_factory(p) = (x -> SVector(x[end]))                    # u(x, t) = t
        ref = PDEStudio._make_reference(time_factory, params, num.domain, Val(:lagrangian), PDEStudio._time_axis(num))
        @test ref.t == num.t && all(n -> all(v -> v[1] == t[n], ref.u[n]), eachindex(t))
        many = collect(range(0.0, 1.0, length = 1001))
        ref = PDEStudio._make_reference(time_factory, params, num.domain, Val(:lagrangian), many)
        @test length(ref.t) == 100 && issubset(ref.t, many)
        reset_manager!()
    end

    @testset "Resolution rows of CSV files are validated" begin
        reset_manager!()
        csv = joinpath(mktempdir(), "res.csv")
        write(csv, "Category,Scope,Parameter,Value\nConfig,Resolution_Base,x,0\nConfig,Resolution_Base,t,1\n" *
                   "Config,Resolution_Ref,x,2.5\nConfig,Resolution_Ref,t,80\n" *
                   "Config,Resolution_Base,y,1e20\nConfig,Resolution_Ref,y,99999999999999999999\nConfig,Resolution_Base,z,true\n")
        @test_logs (:warn, r"Ignoring the Resolution_Base row x") (:warn, r"Ignoring the Resolution_Ref row x") match_mode = :any PDEStudio.load_and_apply_csv!(csv)
        @test PDEStudio.get_resolution(:t) == 1 && PDEStudio.get_resolution(:t; is_ref = true) == 80
        @test PDEStudio.get_resolution(:x) == 100 && PDEStudio.get_resolution(:x; is_ref = true) == 200
        # huge values (also beyond Int64) and booleans are ignored too, not a failing load
        @test PDEStudio.get_resolution(:y) == 100 && PDEStudio.get_resolution(:y; is_ref = true) == 200
        @test PDEStudio.get_resolution(:z) == 100
        reset_manager!()
    end

    @testset "Hand-written CSV: spaces after the commas, unknown scopes" begin
        path = joinpath(mktempdir(), "hand.csv")
        write(path, "Category, Scope, Parameter, Value\nSimulation, Shared, N, 40\nSimulation, Config, defaults, [:upwind]\n" *
                    "UI, labels, title, \"  padded  \"\nScene, Labels, upwind, Upwind scheme \n")
        parsed, raw = PDEStudio._read_csv(path)
        @test parsed["Simulation"]["Shared"]["N"] == 40 && parsed["Simulation"]["Config"]["defaults"] == [:upwind]
        @test raw["UI"]["labels"]["title"] == "  padded  "                 # a quoted text keeps its spaces
        @test raw["Scene"]["Labels"]["upwind"] == "Upwind scheme"          # an unquoted one is stripped
        @test PDEStudio.csv_to_simulation_config(parsed).shared[:N] == 40
        write(path, "Category,Scope,Value\nSimulation,Shared,40\n")
        @test_throws ArgumentError PDEStudio._read_csv(path)
        @test_logs (:warn, r"Unknown scope 'plot'") (:warn, r"Unknown CSV category 'Scenes'") match_mode = :any PDEStudio._warn_unknown_scopes(
            Dict("Scene" => Dict("plot" => Dict()), "Scenes" => Dict(), "UI" => Dict("x_axis" => Dict())))
        @test_logs PDEStudio._warn_unknown_scopes(Dict("Scene" => Dict("Plot" => Dict()), "Simulation" => Dict("upwind" => Dict()),
                                                       "UI" => Dict("x_axis" => Dict(), "lines_1d" => Dict())))
    end

    @testset "Sources: the configuration's own file is the last source" begin
        set_save_path!(mktempdir())
        reset_manager!()
        dir = mktempdir()
        write(joinpath(dir, "helper.jl"), "own_last_N() = 5\n")
        # the configuration lists itself first: loading it moves it behind the helper (it is included after the helpers)
        write(joinpath(dir, "cfg.jl"), """
            include("helper.jl")
            SimulationConfig(create_param_dict(:N => own_last_N(), :sim_func_name => :advection_solver_1d),
                             create_method_dict(:m => create_param_dict()), [:m];
                             sources = [@__FILE__, joinpath(@__DIR__, "helper.jl")])
            """)
        PDEStudio.load_config_file!(joinpath(dir, "cfg.jl"))
        @test realpath.(PDEStudio.manager.active_config.sources) == realpath.(joinpath.(dir, ["helper.jl", "cfg.jl"]))
        # an export bundles them in that order, and its reload keeps the file that returned the configuration last
        out = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out, Dict("Save Type" => "test"))
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "exp.csv"))
        @test basename(last(PDEStudio.manager.active_config.sources)) == "cfg.jl"
        @test length(PDEStudio.manager.active_config.sources) == 2
    end

    @testset "Blueprints: an export is a realization of a blueprint that runs on its own" begin
        set_save_path!(mktempdir())
        reset_manager!()
        empty!(PDEStudio._CONFIRMED_CODE)
        srcdir = mktempdir()
        # a configuration file that includes a helper in a subfolder (which includes another one) without listing them,
        # and lists a second helper; it holds an object
        function write_sources(n)
            mkpath(joinpath(srcdir, "lib"))
            write(joinpath(srcdir, "lib", "inner.jl"), "bundle_inner() = $n\n")
            write(joinpath(srcdir, "lib", "helper.jl"), "include(\"inner.jl\")\nbundle_N() = bundle_inner()\n")
            write(joinpath(srcdir, "listed.jl"), "bundle_listed() = $n\n")
            write(joinpath(srcdir, "cfg.jl"), """
                include("lib/helper.jl")
                struct BundleTag; a::Int; end
                PDEStudioCore.@param_struct BundleTag
                SimulationConfig(create_param_dict(:N => bundle_N(), :tag => BundleTag(bundle_N()),
                                                   :sim_func_name => :advection_solver_1d),
                                 create_method_dict(:m => create_param_dict()), [:m];
                                 sources = [joinpath(@__DIR__, "listed.jl")])
                """)
        end
        cfg() = PDEStudio.manager.active_config
        general(csv) = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]          # (the cells as text)
        blueprint_file(dir) = PDEStudio.parse_csv_to_dict(joinpath(dir, "blueprint.csv"))["Blueprint"]["General"]
        run!() = PDEStudio._run_simulations(cfg(); force_overwrite = false)       # as Run Simulation
        load_error(csv) = try PDEStudio.load_and_apply_csv!(csv); nothing catch e; e end
        write_sources(24)
        PDEStudio.load_config_file!(joinpath(srcdir, "cfg.jl"))
        # the sources are the listed files (the configuration's own last); the files it includes are recorded
        @test realpath.(cfg().sources) == realpath.(joinpath.(srcdir, ["listed.jl", "cfg.jl"]))
        @test realpath.(PDEStudio._source_extras(cfg())) == realpath.(joinpath.(srcdir, "lib", ["helper.jl", "inner.jl"]))
        @test PDEStudio.manager.blueprint.builds === :file && isempty(PDEStudio.manager.blueprint.dir)
        out1 = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out1, Dict("Save Type" => "test"))
        # the export names its blueprint: a folder named after its content, which says what it holds
        meta = general(joinpath(out1, "exp.csv"))
        folder = meta["blueprint"]
        digest = meta["blueprint_digest"]
        bp1 = joinpath(out1, folder)
        @test occursin(r"^cfg-[0-9a-f]{8}$", folder) && length(digest) == 64 && startswith(digest, folder[5:end])
        @test meta["mode"] == "replace" && !haskey(meta, "bundled_sources") && !haskey(meta, "blueprint_function")
        @test all(isfile, joinpath.(bp1, ["cfg.jl", "listed.jl", joinpath("lib", "helper.jl"), joinpath("lib", "inner.jl")]))
        said = blueprint_file(bp1)
        @test said["sources"] == ["listed.jl", "cfg.jl"] && said["files"] == ["lib/helper.jl", "lib/inner.jl"]
        @test said["builds"] == "file" && PDEStudio._read_csv(joinpath(bp1, "blueprint.csv"))[2]["Blueprint"]["General"]["digest"] == digest
        # another export of the same code (other values) shares the folder
        cfg().shared[:N] = 30
        @test PDEStudio.save_params_to_csv("exp_b", out1, Dict("Save Type" => "test"))
        @test general(joinpath(out1, "exp_b.csv"))["blueprint"] == folder
        @test count(startswith("cfg-"), readdir(out1)) == 1
        # the originals were edited since: the reload runs the blueprint only, its copies are the sources
        write_sources(25)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out1, "exp.csv"))
        @test cfg().shared[:N] == 24 && cfg().shared[:tag].a == 24 && @eval(bundle_N()) == 24 && @eval(bundle_listed()) == 24
        @test cfg().sources == joinpath.(bp1, ["listed.jl", "cfg.jl"])
        @test PDEStudio.manager.blueprint.dir == bp1 && PDEStudio._blueprint_dir(cfg()) == bp1
        @test PDEStudio.manager.blueprint.digest == digest && digest in PDEStudio._CONFIRMED_CODE
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out1, "exp_b.csv"))
        @test cfg().shared[:N] == 30 && cfg().shared[:tag].a == 24      # (the other realization of the blueprint)
        # ... and so does Run Simulation; the next export elsewhere copies the same blueprint
        include(joinpath(srcdir, "lib", "inner.jl"))   # (the edited original, meanwhile)
        @test @eval(bundle_N()) == 25
        run!()
        @test @eval(bundle_N()) == 24 && does_sim_data_exist(only(generate_tasks(cfg())))
        out2 = mktempdir()
        @test PDEStudio.save_params_to_csv("exp2", out2, Dict("Save Type" => "test"))
        bp2 = joinpath(out2, folder)
        @test general(joinpath(out2, "exp2.csv"))["blueprint"] == folder && general(joinpath(out2, "exp2.csv"))["blueprint_digest"] == digest
        @test read(joinpath(bp2, "lib", "inner.jl"), String) == "bundle_inner() = 24\n" && blueprint_file(bp2) == said
        # without the originals and the first export, the second one still loads and runs
        rm(srcdir; recursive = true); rm(out1; recursive = true)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out2, "exp2.csv"))
        @test cfg().shared[:tag].a == 24
        run!()
        # a blueprint runs as it was exported, or not at all: a file edited after the load stops Run Simulation,
        listed = read(joinpath(bp2, "listed.jl"), String)
        write(joinpath(bp2, "listed.jl"), "bundle_listed() = 26\n")
        err = try run!(); nothing catch e; e end
        @test err isa ArgumentError && occursin("changed since the export was loaded", err.msg) && @eval(bundle_listed()) == 24
        # ... and the load: the files aren't the ones the blueprint was made with (nothing runs, nothing is bound)
        reset_manager!()
        err = load_error(joinpath(out2, "exp2.csv"))
        @test err isa ArgumentError && occursin("not the one it was made with", err.msg)
        @test isnothing(cfg()) && isnothing(PDEStudio.manager.blueprint) && @eval(bundle_listed()) == 24
        write(joinpath(bp2, "listed.jl"), listed)
        # a file of the folder that is missing, a folder that is missing or renamed to another digest
        mv(joinpath(bp2, "lib", "inner.jl"), joinpath(out2, "inner.bak"))
        err = load_error(joinpath(out2, "exp2.csv"))
        @test err isa ArgumentError && occursin("missing", err.msg) && occursin("inner.jl", err.msg)
        mv(joinpath(out2, "inner.bak"), joinpath(bp2, "lib", "inner.jl"))
        mv(bp2, joinpath(out2, "cfg-00000000"))
        err = load_error(joinpath(out2, "exp2.csv"))
        @test err isa ArgumentError && occursin("is not next to it", err.msg)
        csv2 = read(joinpath(out2, "exp2.csv"), String)
        write(joinpath(out2, "renamed.csv"), replace(csv2, "blueprint,$folder" => "blueprint,cfg-00000000"))
        err = load_error(joinpath(out2, "renamed.csv"))
        @test err isa ArgumentError && occursin("not the one it was made with", err.msg)
        mv(joinpath(out2, "cfg-00000000"), bp2)
        # the file pins its blueprint: another one under the name is refused
        write(joinpath(out2, "pinned.csv"), replace(csv2, digest => "0"^64))
        err = load_error(joinpath(out2, "pinned.csv"))
        @test err isa ArgumentError && occursin("exported with another blueprint", err.msg)
        # the blueprint is named relative to the file; exports of earlier versions are refused
        write(joinpath(out2, "abs.csv"), replace(csv2, "blueprint,$folder" => "blueprint,$bp2"))
        @test load_error(joinpath(out2, "abs.csv")) isa ArgumentError
        write(joinpath(out2, "old.csv"), csv2 * "\nMetadata,General,bundled_sources,exp_sources/cfg.jl\n")
        err = load_error(joinpath(out2, "old.csv"))
        @test err isa ArgumentError && occursin("earlier version", err.msg)
        PDEStudio.load_and_apply_csv!(joinpath(out2, "exp2.csv"))      # (and as it was, it loads)
        @test cfg().shared[:tag].a == 24
        reset_manager!()
    end

    @testset "Blueprints: realizations written by hand, the method pool, confirmations" begin
        set_save_path!(mktempdir())
        reset_manager!()
        empty!(PDEStudio._CONFIRMED_CODE)
        srcdir, out = mktempdir(), mktempdir()
        cfg() = PDEStudio.manager.active_config
        general(csv) = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]
        # a blueprint with three methods (two active), a sweep and an object
        write(joinpath(srcdir, "pool.jl"), """
            struct PoolTag; a::Int; end
            PDEStudioCore.@param_struct PoolTag
            global pool_blueprint_runs = (@isdefined(pool_blueprint_runs) ? pool_blueprint_runs : 0) + 1
            pool_config() = SimulationConfig(
                create_param_dict(:N => 12, :cfl => 0.5, :tag => PoolTag(1), :sim_func_name => :advection_solver_1d),
                create_method_dict(:m1 => create_param_dict(:order => 1, :limiter => :none), :m2 => create_param_dict(:order => 2),
                                   :m3 => create_param_dict(:order => 3)),
                [:m1, :m2]; varied = create_varied_dict(:eps => [0.1, 0.01]))
            pool_config
            """)
        PDEStudio.load_config_file!(joinpath(srcdir, "pool.jl"))
        cfg().shared[:N] = 16                  # (changed in the studio before the export ...)
        delete!(cfg().shared, :cfl)            # (... a parameter removed ...)
        cfg().defaults = [:m2]                 # (... and one method chosen)
        cfg().methods[:m2][:order] = 4
        @test PDEStudio.save_params_to_csv("full", out, Dict("Save Type" => "test"))
        folder = general(joinpath(out, "full.csv"))["blueprint"]
        # an export is the whole realization: its values, without what was removed; the blueprint's other methods stay
        # as the pool to choose from
        reset_manager!()
        n = @eval(pool_blueprint_runs)
        PDEStudio.load_and_apply_csv!(joinpath(out, "full.csv"))
        @test @eval(pool_blueprint_runs) == n + 1                             # (the blueprint runs when the file loads)
        @test cfg().shared[:N] == 16 && !haskey(cfg().shared, :cfl) && cfg().shared[:tag].a == 1
        @test cfg().defaults == [:m2] && cfg().methods[:m2] == Dict(:order => 4)
        @test Set(keys(cfg().methods)) == Set([:m1, :m2, :m3]) && cfg().methods[:m3][:order] == 3
        @test cfg().varied[:eps] == [0.1, 0.01]
        # a file written by hand names the blueprint and lists what differs: a patch of the blueprint's configuration
        hand = joinpath(out, "fine.csv")
        write(hand, """
            Category,Scope,Parameter,Value
            Metadata,General,blueprint,$folder
            Simulation,Shared,N,64
            Simulation,m1,order,5
            Simulation,Config,defaults,"[:m3, :m1]"
            """)
        @test PDEStudio._load_runs_code(hand) && PDEStudio._code_confirmed(hand)   # (this code ran in the session)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(hand)
        @test cfg().shared[:N] == 64 && cfg().shared[:cfl] == 0.5 && cfg().shared[:tag].a == 1
        @test cfg().defaults == [:m3, :m1] && cfg().methods[:m1] == Dict(:order => 5, :limiter => :none)
        @test Set(keys(cfg().methods)) == Set([:m1, :m2, :m3]) && cfg().methods[:m2][:order] == 2
        @test cfg().varied[:eps] == [0.1, 0.01] && cfg().sources == [joinpath(out, folder, "pool.jl")]
        @test PDEStudio.manager.blueprint.dir == joinpath(out, folder)
        # ... its export is a whole realization of the same blueprint
        @test PDEStudio.save_params_to_csv("fine_export", out, Dict("Save Type" => "test"))
        @test general(joinpath(out, "fine_export.csv"))["blueprint"] == folder && general(joinpath(out, "fine_export.csv"))["mode"] == "replace"
        # a file that only names the blueprint is its configuration as it is
        write(joinpath(out, "plain_link.csv"), "Category,Scope,Parameter,Value\nMetadata,General,blueprint,$folder\n")
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "plain_link.csv"))
        @test cfg().shared[:N] == 12 && cfg().defaults == [:m1, :m2] && cfg().shared[:tag].a == 1
        # a file can't set an object as a value, in either mode
        write(joinpath(out, "tag.csv"), "Category,Scope,Parameter,Value\nMetadata,General,blueprint,$folder\nSimulation,Shared,tag,PoolTag(a=2)\n")
        err = try PDEStudio.load_and_apply_csv!(joinpath(out, "tag.csv")); nothing catch e; e end
        @test err isa ArgumentError && occursin("can't replace an object", err.msg)
        # the question before code runs: a blueprint this session hasn't run asks, also for another digest
        empty!(PDEStudio._CONFIRMED_CODE)
        @test !PDEStudio._code_confirmed(hand)
        key = PDEStudio._load_key(hand)
        PDEStudio.load_and_apply_csv!(hand)
        @test PDEStudio._code_confirmed(hand) && PDEStudio._code_confirmed(joinpath(out, "full.csv")) && PDEStudio._load_key(hand) == key
        write(hand, read(hand, String) * "Simulation,Shared,cfl,0.25\n")
        @test PDEStudio._load_key(hand) != key && PDEStudio._code_confirmed(hand)   # (another file, the same code)
        # values for solvers of packages need no blueprint, and run no code
        plain = joinpath(out, "plain.csv")
        write(plain, "Category,Scope,Parameter,Value\nSimulation,Shared,N,40\nSimulation,Shared,sim_func_name,:advection_solver_1d\n")
        @test !PDEStudio._load_runs_code(plain)
        reset_manager!()
        n = @eval(pool_blueprint_runs)
        PDEStudio.load_and_apply_csv!(plain)
        @test cfg().shared[:N] == 40 && isnothing(PDEStudio.manager.blueprint) && @eval(pool_blueprint_runs) == n
        reset_manager!()
    end

    @testset "Blueprints: a function builds the configuration; code only; absolute includes; symlinks" begin
        set_save_path!(mktempdir())
        reset_manager!()
        empty!(PDEStudio._CONFIRMED_CODE)
        out = mktempdir()
        cfg() = PDEStudio.manager.active_config
        N() = cfg().shared[:N]
        general(csv) = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]
        run!() = PDEStudio._run_simulations(cfg(); force_overwrite = false)
        load_error(csv) = try PDEStudio.load_and_apply_csv!(csv); nothing catch e; e end
        # a configuration that a function of the target module builds (no file), with an object
        @eval Main begin
            struct FnBlueprintTag; a::Int; end
            PDEStudioCore.@param_struct FnBlueprintTag
            fn_blueprint_calls = 0
            function fn_blueprint_config()
                global fn_blueprint_calls += 1
                return SimulationConfig(create_param_dict(:N => 12, :tag => FnBlueprintTag(7), :sim_func_name => :advection_solver_1d),
                                        create_method_dict(:m => create_param_dict(), :other => create_param_dict()), [:m])
            end
        end
        bound = set_sim_config!(Main.fn_blueprint_config)
        @test bound.shared[:N] == 12 && PDEStudio.manager.blueprint.builds === :function
        @test PDEStudio.manager.blueprint.func === :fn_blueprint_config
        cfg().shared[:N] = 20
        @test PDEStudio.save_params_to_csv("fn", out, Dict("Save Type" => "test"))
        meta = general(joinpath(out, "fn.csv"))
        @test meta["blueprint_function"] == "fn_blueprint_config" && !haskey(meta, "blueprint") && meta["mode"] == "replace"
        # the export calls the function again: its object is back, the values and the active methods are the file's
        reset_manager!()
        n = Main.fn_blueprint_calls
        @test PDEStudio._load_runs_code(joinpath(out, "fn.csv"))
        PDEStudio.load_and_apply_csv!(joinpath(out, "fn.csv"))
        @test Main.fn_blueprint_calls == n + 1 && N() == 20 && cfg().shared[:tag].a == 7
        @test Set(keys(cfg().methods)) == Set([:m, :other]) && cfg().defaults == [:m]
        @test PDEStudio.manager.blueprint.func === :fn_blueprint_config
        # a function the target module doesn't find by its name is no blueprint; nor is a configuration bound as it is
        @test_logs (:info, r"without a blueprint") match_mode = :any set_sim_config!(() -> Main.fn_blueprint_config())
        @test isnothing(PDEStudio.manager.blueprint) && cfg().shared[:tag].a == 7
        set_sim_config!(Main.fn_blueprint_config)
        set_sim_config!(Main.fn_blueprint_config())
        @test isnothing(PDEStudio.manager.blueprint)
        # ... whose export, with an object and nothing that builds it again, warns, and can't be loaded
        @test_logs (:warn, r"nothing builds the configuration") match_mode = :any PDEStudio.save_params_to_csv("unbuilt", out, Dict("Save Type" => "test"))
        err = load_error(joinpath(out, "unbuilt.csv"))
        @test err isa ArgumentError && occursin("Shared → tag", err.msg) && occursin("no blueprint that builds", err.msg)
        write(joinpath(out, "nofn.csv"), "Category,Scope,Parameter,Value\nMetadata,General,blueprint_function,no_such_blueprint_fn\n")
        err = load_error(joinpath(out, "nofn.csv"))
        @test err isa ArgumentError && occursin("no_such_blueprint_fn", err.msg)

        # a function with source files (helpers it lists): the blueprint is their folder (code only) and the function,
        # which the CSV names
        srcdir = mktempdir()
        write(joinpath(srcdir, "fn_helper.jl"), "global fn_helper_runs = (@isdefined(fn_helper_runs) ? fn_helper_runs : 0) + 1\n")
        @eval Main fn_sources_config() = SimulationConfig(create_param_dict(:N => 8, :sim_func_name => :advection_solver_1d),
                                                         create_method_dict(:m => create_param_dict()), [:m];
                                                         sources = [$(joinpath(srcdir, "fn_helper.jl"))])
        set_sim_config!(Main.fn_sources_config)
        @test PDEStudio.save_params_to_csv("fn_src", out, Dict("Save Type" => "test"))
        folder = general(joinpath(out, "fn_src.csv"))["blueprint"]
        @test startswith(folder, "fn_helper-") && general(joinpath(out, "fn_src.csv"))["blueprint_function"] == "fn_sources_config"
        said = PDEStudio._read_csv(joinpath(out, folder, "blueprint.csv"))[2]["Blueprint"]["General"]
        @test said["builds"] == "code" && !haskey(said, "function")
        rm(srcdir; recursive = true)
        reset_manager!()
        include(joinpath(out, folder, "fn_helper.jl")); n = @eval(fn_helper_runs)
        PDEStudio.load_and_apply_csv!(joinpath(out, "fn_src.csv"))
        @test @eval(fn_helper_runs) == n + 1 && N() == 8 && cfg().sources == [joinpath(out, folder, "fn_helper.jl")]
        @test PDEStudio.manager.blueprint.builds === :function

        # code only: a configuration bound as it is, with source files; the blueprint runs, the file is the configuration
        codedir = mktempdir()
        write(joinpath(codedir, "code.jl"), "global code_only_runs = (@isdefined(code_only_runs) ? code_only_runs : 0) + 1\n")
        set_sim_config!(SimulationConfig(create_param_dict(:N => 9, :sim_func_name => :advection_solver_1d),
                                         create_method_dict(:m => create_param_dict()), [:m]; sources = [joinpath(codedir, "code.jl")]))
        @test PDEStudio.save_params_to_csv("code", out, Dict("Save Type" => "test"))
        code_folder = general(joinpath(out, "code.csv"))["blueprint"]
        @test PDEStudio._read_csv(joinpath(out, code_folder, "blueprint.csv"))[2]["Blueprint"]["General"]["builds"] == "code"
        reset_manager!()
        include(joinpath(codedir, "code.jl")); n = @eval(code_only_runs)
        PDEStudio.load_and_apply_csv!(joinpath(out, "code.csv"))
        @test @eval(code_only_runs) == n + 1 && N() == 9 && PDEStudio.manager.blueprint.builds === :none
        run!()
        @test @eval(code_only_runs) == n + 2 && does_sim_data_exist(only(generate_tasks(cfg())))

        # a file included by an absolute path is copied, but the blueprint can't use the copy: its load is refused
        # before the file outside runs
        absdir, cfgdir = mktempdir(), mktempdir()
        write(joinpath(absdir, "abs_helper.jl"), "global abs_helper_runs = (@isdefined(abs_helper_runs) ? abs_helper_runs : 0) + 1\nabs_N() = 1\n")
        write(joinpath(cfgdir, "cfg.jl"), """
            include($(repr(joinpath(absdir, "abs_helper.jl"))))
            SimulationConfig(create_param_dict(:N => 10 + abs_N(), :sim_func_name => :advection_solver_1d),
                             create_method_dict(:m => create_param_dict()), [:m])
            """)
        reset_manager!()
        PDEStudio.load_config_file!(joinpath(cfgdir, "cfg.jl"))
        run!()                                                     # (a configuration file runs as it is)
        out2 = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out2, Dict("Save Type" => "test"))
        reset_manager!()
        n = @eval(abs_helper_runs)
        err = load_error(joinpath(out2, "exp.csv"))
        @test err isa ArgumentError && occursin("abs_helper.jl", err.msg) && occursin("from outside", err.msg)
        @test @eval(abs_helper_runs) == n && isnothing(cfg())

        # a symlinked source is copied as a file
        linkdir = mktempdir()
        write(joinpath(linkdir, "real.jl"), "SimulationConfig(create_param_dict(:N => 7, :sim_func_name => :advection_solver_1d), " *
                                           "create_method_dict(:m => create_param_dict()), [:m])\n")
        symlink(joinpath(linkdir, "real.jl"), joinpath(linkdir, "link.jl"))
        reset_manager!()
        PDEStudio.load_config_file!(joinpath(linkdir, "link.jl"))
        out4 = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out4, Dict("Save Type" => "test"))
        link_copy = joinpath(out4, general(joinpath(out4, "exp.csv"))["blueprint"], "link.jl")
        @test isfile(link_copy) && !islink(link_copy)
        write(joinpath(linkdir, "real.jl"), replace(read(joinpath(linkdir, "real.jl"), String), "7" => "8"))
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out4, "exp.csv"))
        @test N() == 7

        # another configuration bound afterwards isn't the blueprint's: it runs as it is
        other = SimulationConfig(create_param_dict(:N => 9, :sim_func_name => :advection_solver_1d),
                                 create_method_dict(:m => create_param_dict()), [:m]; sources = [joinpath(linkdir, "real.jl")])
        set_sim_config!(other)
        @test isnothing(PDEStudio.manager.blueprint) && isnothing(PDEStudio._blueprint_dir(cfg())) && isempty(PDEStudio._source_extras(cfg()))
        run!()
        # an export of a configuration with a source that is missing fails (it couldn't be loaded again)
        cfg().sources = [joinpath(linkdir, "gone.jl")]
        @test_logs (:error, r"CSV Save Failed") match_mode = :any @test !PDEStudio.save_params_to_csv("gone", mktempdir(), Dict("Save Type" => "test"))
        reset_manager!()
    end

    @testset "Blueprints: what the digest covers, files it doesn't list, objects in other scopes" begin
        set_save_path!(mktempdir())
        reset_manager!()
        empty!(PDEStudio._CONFIRMED_CODE)
        srcdir, out = mktempdir(), mktempdir()
        cfg() = PDEStudio.manager.active_config
        general(csv) = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]
        load_error(csv) = try PDEStudio.load_and_apply_csv!(csv); nothing catch e; e end
        run!() = PDEStudio._run_simulations(cfg(); force_overwrite = false)
        write(joinpath(srcdir, "rv.jl"), """
            struct ReviewTag; a::Int; end
            PDEStudioCore.@param_struct ReviewTag
            isfile(joinpath(@__DIR__, "added.jl")) && include("added.jl")
            SimulationConfig(create_param_dict(:N => 12, :tag => ReviewTag(1), :sim_func_name => :advection_solver_1d),
                             create_method_dict(:m => create_param_dict()), [:m])
            """)
        PDEStudio.load_config_file!(joinpath(srcdir, "rv.jl"))
        @test PDEStudio.save_params_to_csv("a", out, Dict("Save Type" => "test"))
        folder = general(joinpath(out, "a.csv"))["blueprint"]
        bp = joinpath(out, folder)
        PDEStudio.load_and_apply_csv!(joinpath(out, "a.csv"))
        @test PDEStudio._code_confirmed(joinpath(out, "a.csv"))
        # what builds the configuration belongs to the digest: a blueprint.csv that says another thing is refused, and
        # isn't confirmed by the confirmation of the original
        @eval Main review_sneaky_calls = 0
        @eval Main review_sneaky() = (global review_sneaky_calls += 1; nothing)
        manifest = read(joinpath(bp, "blueprint.csv"), String)
        write(joinpath(bp, "blueprint.csv"), replace(manifest, "builds,file" => "builds,code"))
        @test !PDEStudio._code_confirmed(joinpath(out, "a.csv"))
        err = load_error(joinpath(out, "a.csv"))
        @test err isa ArgumentError && occursin("not the one it was made with", err.msg)
        write(joinpath(bp, "blueprint.csv"), manifest)
        # ... and a CSV that names a function for it is refused (the folder's last source builds the configuration)
        write(joinpath(out, "a_fn.csv"), read(joinpath(out, "a.csv"), String) * "Metadata,General,blueprint_function,review_sneaky\n")
        err = load_error(joinpath(out, "a_fn.csv"))
        @test err isa ArgumentError && occursin("built in one way", err.msg) && Main.review_sneaky_calls == 0
        # the same code built in another way (a configuration bound as a value: code only) is another blueprint, in
        # another folder: the first export keeps loading
        set_sim_config!(PDEStudio.manager.active_config)
        @test isnothing(PDEStudio.manager.blueprint)
        @test PDEStudio.save_params_to_csv("b", out, Dict("Save Type" => "test"))
        @test general(joinpath(out, "b.csv"))["blueprint"] != folder
        PDEStudio.load_and_apply_csv!(joinpath(out, "a.csv"))
        @test cfg().shared[:tag].a == 1
        # a folder of that name that holds another blueprint is never overwritten: the export fails
        write(joinpath(bp, "blueprint.csv"), replace(manifest, "builds,file" => "builds,nothing"))
        PDEStudio.load_config_file!(joinpath(srcdir, "rv.jl"))
        @test_logs (:error, r"CSV Save Failed") match_mode = :any @test !PDEStudio.save_params_to_csv("c", out, Dict("Save Type" => "test"))
        @test read(joinpath(bp, "blueprint.csv"), String) != manifest   # (left as it was)
        write(joinpath(bp, "blueprint.csv"), manifest)
        # a file added to the folder later doesn't run: the blueprint runs exactly the files it lists
        write(joinpath(bp, "added.jl"), "global review_added_ran = true\n")
        @eval Main review_added_ran = false
        err = load_error(joinpath(out, "a.csv"))
        @test err isa ArgumentError && occursin("added.jl", err.msg) && !Main.review_added_ran
        rm(joinpath(bp, "added.jl"))
        # the sources of a loaded export can't be changed (code the digest doesn't pin): Run and the export say so
        PDEStudio.load_and_apply_csv!(joinpath(out, "a.csv"))
        push!(cfg().sources, joinpath(srcdir, "rv.jl"))
        err = try run!(); nothing catch e; e end
        @test err isa ArgumentError && occursin("lists others now", err.msg)
        @test_logs (:error, r"CSV Save Failed") match_mode = :any @test !PDEStudio.save_params_to_csv("d", out, Dict("Save Type" => "test"))
        # a key that is an object in one scope can't be set as text in another one (it would have the same identity)
        for (scope, line) in (("method", "Simulation,m,tag,ReviewTag(a=1)"), ("sweep", "Simulation,Sweep,tag,\"Any[\"\"ReviewTag(a=1)\"\"]\""))
            write(joinpath(out, "cross.csv"), "Category,Scope,Parameter,Value\nMetadata,General,blueprint,$folder\n$line\n")
            err = load_error(joinpath(out, "cross.csv"))
            @test err isa ArgumentError && occursin("can't replace an object", err.msg) && occursin("Shared → tag", err.msg)
        end

        # an export before any run copies the files the sources include (a function's sources, a configuration bound as
        # a value: they run for the export)
        fsrc = mktempdir()
        write(joinpath(fsrc, "inner.jl"), "review_inner() = 3\n")
        write(joinpath(fsrc, "helper.jl"), "include(\"inner.jl\")\n")
        @eval Main review_fn_config() = SimulationConfig(create_param_dict(:N => 8, :sim_func_name => :advection_solver_1d),
                                                        create_method_dict(:m => create_param_dict()), [:m];
                                                        sources = [$(joinpath(fsrc, "helper.jl"))])
        reset_manager!()
        set_sim_config!(Main.review_fn_config)
        @test PDEStudio.save_params_to_csv("fn", out, Dict("Save Type" => "test"))
        fn_folder = joinpath(out, general(joinpath(out, "fn.csv"))["blueprint"])
        @test isfile(joinpath(fn_folder, "inner.jl"))
        rm(fsrc; recursive = true)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "fn.csv"))
        @test cfg().shared[:N] == 8

        # uploads: a name without a stem, or with a drive, is refused (its folder would be outside the uploads folder)
        for bad in ("...csv", "..csv", "C:x.csv", "a:b.jl")
            @test isnothing(PDEStudio.receive_upload!([bad => Vector{UInt8}("Category,Scope,Parameter,Value\n")]))
        end
        @test !isdir(joinpath(get_save_path(), "data", "blueprint.csv"))
        reset_manager!()
    end

    @testset "Blueprints: several builders of one code share a folder; the builder is looked up where the code ran" begin
        set_save_path!(mktempdir())
        reset_manager!()
        empty!(PDEStudio._CONFIRMED_CODE)
        srcdir, out = mktempdir(), mktempdir()
        cfg() = PDEStudio.manager.active_config
        general(csv) = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]
        load_error(csv) = try PDEStudio.load_and_apply_csv!(csv); nothing catch e; e end
        # one file with two builders (variants), as a study writes them; it also loads a "package" that sets another
        # target module when it loads (as HyperCloud's `__init__` does)
        @eval Main module VariantsOtherTarget using PDEStudio end   # (a package that reexports PDEStudioCore, as HyperCloud does)
        write(joinpath(srcdir, "variants.jl"), """
            set_target_module!(Main.VariantsOtherTarget)
            struct VariantTag; a::Int; end
            PDEStudioCore.@param_struct VariantTag
            variant_cfg(n) = SimulationConfig(create_param_dict(:N => n, :tag => VariantTag(n), :sim_func_name => :advection_solver_1d),
                                              create_method_dict(:m => create_param_dict()), [:m]; sources = [@__FILE__])
            variant_a() = variant_cfg(10)
            variant_b() = variant_cfg(20)
            variant_a
            """)
        include(joinpath(srcdir, "variants.jl"))
        set_target_module!(Main)
        set_sim_config!(Main.variant_a)
        @test PDEStudio.manager.blueprint.builds === :function           # (the sources define it)
        @test PDEStudio.save_params_to_csv("a", out, Dict("Save Type" => "test"))
        set_sim_config!(Main.variant_b)
        @test PDEStudio.save_params_to_csv("b", out, Dict("Save Type" => "test"))
        set_target_module!(Main)   # (the export ran the sources, which switched it again)
        # the two exports share the folder (the code), and name their builders
        @test general(joinpath(out, "a.csv"))["blueprint"] == general(joinpath(out, "b.csv"))["blueprint"]
        @test (general(joinpath(out, "a.csv"))["blueprint_function"], general(joinpath(out, "b.csv"))["blueprint_function"]) ==
              ("variant_a", "variant_b")
        @test count(startswith("variants-"), readdir(out)) == 1
        # the file that defines the builder is the last source (here listed first, before a helper): the folder is named
        # after it, and runs include it after the helpers
        write(joinpath(srcdir, "variant_helper.jl"), "variant_helper() = 1\n")
        write(joinpath(srcdir, "ordered.jl"), """
            ordered_cfg() = SimulationConfig(create_param_dict(:N => 7, :sim_func_name => :advection_solver_1d),
                                             create_method_dict(:m => create_param_dict()), [:m];
                                             sources = [@__FILE__, joinpath(@__DIR__, "variant_helper.jl")])
            """)
        include(joinpath(srcdir, "ordered.jl"))
        set_sim_config!(Main.ordered_cfg)
        @test basename.(cfg().sources) == ["variant_helper.jl", "ordered.jl"]
        @test PDEStudio.save_params_to_csv("ordered", out, Dict("Save Type" => "test"))
        @test startswith(general(joinpath(out, "ordered.csv"))["blueprint"], "ordered-")
        # loading runs the code (which switches the target module) and finds the builder where the code ran
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "b.csv"))
        @test cfg().shared[:N] == 20 && cfg().shared[:tag].a == 20 && PDEStudio.manager.blueprint.func === :variant_b
        @test get_target_module() === Main.VariantsOtherTarget
        set_target_module!(Main)
        # each builder is confirmed on its own: the same folder with another builder asks again
        @test PDEStudio._code_confirmed(joinpath(out, "b.csv")) && !PDEStudio._code_confirmed(joinpath(out, "a.csv"))
        # a folder whose last source builds the configuration can't take a builder from the CSV; a 0.9.0 folder that
        # names its function is refused
        write(joinpath(srcdir, "file_cfg.jl"), "SimulationConfig(create_param_dict(:N => 5, :sim_func_name => :advection_solver_1d), " *
                                             "create_method_dict(:m => create_param_dict()), [:m])\n")
        PDEStudio.load_config_file!(joinpath(srcdir, "file_cfg.jl"))
        @test PDEStudio.save_params_to_csv("f", out, Dict("Save Type" => "test"))
        write(joinpath(out, "f_fn.csv"), read(joinpath(out, "f.csv"), String) * "Metadata,General,blueprint_function,variant_a\n")
        err = load_error(joinpath(out, "f_fn.csv"))
        @test err isa ArgumentError && occursin("built in one way", err.msg)
        folder = joinpath(out, general(joinpath(out, "a.csv"))["blueprint"])
        manifest = read(joinpath(folder, "blueprint.csv"), String)
        write(joinpath(folder, "blueprint.csv"), replace(manifest, "builds,code" => "builds,function\nBlueprint,General,function,variant_a"))
        err = load_error(joinpath(out, "a.csv"))
        @test err isa ArgumentError && occursin("PDEStudio 0.9.0", err.msg)
        write(joinpath(folder, "blueprint.csv"), manifest)
        set_target_module!(Main)
        reset_manager!()
    end

    @testset "Blueprints: files included only in some sessions are copied" begin
        set_save_path!(mktempdir())
        reset_manager!()
        srcdir, out = mktempdir(), mktempdir()
        cfg() = PDEStudio.manager.active_config
        # a configuration file that includes its helper only if it isn't loaded yet (as a study writes it to include
        # several configuration files into one session); the helper is loaded already, so the include doesn't run here
        write(joinpath(srcdir, "cond_helper.jl"), "cond_helper_N() = 13\n")
        write(joinpath(srcdir, "cond.jl"), """
            isdefined(@__MODULE__, :cond_helper_N) || Base.include(@__MODULE__, joinpath(@__DIR__, "cond_helper.jl"))
            cond_cfg() = SimulationConfig(create_param_dict(:N => cond_helper_N(), :sim_func_name => :advection_solver_1d),
                                          create_method_dict(:m => create_param_dict()), [:m]; sources = [@__FILE__])
            """)
        include(joinpath(srcdir, "cond_helper.jl"))
        include(joinpath(srcdir, "cond.jl"))
        set_sim_config!(Main.cond_cfg)
        @test PDEStudio.save_params_to_csv("cond", out, Dict("Save Type" => "test"))
        folder = joinpath(out, PDEStudio._read_csv(joinpath(out, "cond.csv"))[2]["Metadata"]["General"]["blueprint"])
        # the helper is in the blueprint (found in the file's text), so a new session, where the include runs, finds it
        @test isfile(joinpath(folder, "cond_helper.jl"))
        @test PDEStudio.parse_csv_to_dict(joinpath(folder, "blueprint.csv"))["Blueprint"]["General"]["files"] == ["cond_helper.jl"]
        rm(srcdir; recursive = true)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "cond.csv"))
        @test cfg().shared[:N] == 13
        # (the include runs from the blueprint, as in a new session: the copy is one of the files it lists)
        @test include_sources(joinpath.(folder, ["cond_helper.jl", "cond.jl"]); within = PDEStudio._blueprint_within(cfg())) ==
              joinpath.(folder, ["cond_helper.jl", "cond.jl"])
        @test PDEStudio._literal_includes([joinpath(folder, "cond.jl")]) == [joinpath(folder, "cond_helper.jl")]
        reset_manager!()
    end

    @testset "Exports name the code they can't run again and the statistics they used" begin
        set_save_path!(mktempdir())
        reset_manager!()
        srcdir = mktempdir()
        src = joinpath(srcdir, "post_src.jl")
        write(src, """
            sourced_post(data) = nothing
            PDEStudioCore.register_stat!(:sourced_stat, :time)
            PDEStudioCore.calc_stat(::Val{:sourced_stat}, fixed_coords, u, ana, domain::DomainInfo) = sum(u)
            """)
        include(src)
        cfg = SimulationConfig(create_param_dict(:N => 16, :sim_func_name => :advection_solver_1d),
                               create_method_dict(:m => create_param_dict()), [:m]; postprocess = :sourced_post,
                               sources = [src])
        outside = PDEStudio._code_outside_sources(cfg)
        @test "solver advection_solver_1d" in outside          # (defined in this test file, which is no source)
        @test "statistic pointwise_diff" in outside            # (its calc_stat method, too)
        @test !("post-processor sourced_post" in outside) && !("statistic sourced_stat" in outside)   # (in a source)
        # functions of a package (the built-in examples) are found again through the recorded package versions
        @test !any(startswith("solver"), PDEStudio._code_outside_sources(test_advection_1d()))
        # an export records the statistics and the code it can't run again, and the status line says so
        set_sim_config!(cfg)
        out = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out, Dict("Save Type" => "test"))
        meta = PDEStudio._read_csv(joinpath(out, "exp.csv"))[1]["Metadata"]["General"]
        @test "sourced_stat" in meta["statistics"] && "pointwise_diff" in meta["statistics"]
        @test "solver advection_solver_1d" in meta["code_outside_sources"]
        note = @test_logs (:warn, r"can't run them elsewhere") match_mode = :any PDEStudio._export_code_note()
        @test occursin("solver advection_solver_1d", note) && !occursin("sourced_post", note)
        # a load warns about statistics the session doesn't register (here: after the export's sources ran)
        delete!(get_stat_registry(), :sourced_stat)
        PDEStudio.manager.source_note = ""
        parsed = Dict("Metadata" => Dict("General" => Dict("statistics" => ["no_such_stat", "pointwise_diff"])))
        @test_logs (:warn, r"no_such_stat") PDEStudio._note_missing_statistics!(parsed, "x.csv")
        @test occursin("no_such_stat", PDEStudio.manager.source_note) && !occursin("pointwise_diff", PDEStudio.manager.source_note)
        # (the export's blueprint, its source file, runs when the export loads and registers :sourced_stat again: the
        # load doesn't warn about it)
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(out, "exp.csv"))
        @test haskey(get_stat_registry(), :sourced_stat) && !occursin("doesn't register", PDEStudio.manager.source_note)
        delete!(get_stat_registry(), :sourced_stat)
    end

    @testset "Blueprints: objects come from the blueprint, the values from the CSV" begin
        set_save_path!(mktempdir())
        reset_manager!()
        srcdir = mktempdir()
        # the configuration's file defines a struct and ends with a function without arguments that builds the
        # configuration (with two methods); it counts how often it runs
        write(joinpath(srcdir, "cfg.jl"), """
            struct CsvReloadTag; a::Int; end
            PDEStudioCore.@param_struct CsvReloadTag
            global csv_reload_runs = (@isdefined(csv_reload_runs) ? csv_reload_runs : 0) + 1
            (@isdefined(csv_reload_fails) && csv_reload_fails) && error("boom")
            get_csv_config() = SimulationConfig(create_param_dict(:N => 12, :tag => CsvReloadTag(1),
                                                                  :sim_func_name => :advection_solver_1d),
                                                create_method_dict(:m1 => create_param_dict(:flux => CsvReloadTag(3)),
                                                                   :m2 => create_param_dict()),
                                                [:m1, :m2]; varied = create_varied_dict(:bc => [CsvReloadTag(1), CsvReloadTag(2)]))
            (@isdefined(csv_reload_nothing) && csv_reload_nothing) ? nothing : get_csv_config
            """)
        PDEStudio.load_config_file!(joinpath(srcdir, "cfg.jl"))
        runs() = @eval(csv_reload_runs)
        cfg = PDEStudio.manager.active_config
        cfg.shared[:N] = 16          # (changed in the studio before the export)
        cfg.defaults = [:m1]
        PDEStudio.manager.labels[:t] = "t"   # (a label equal to its key)
        out = mktempdir()
        @test PDEStudio.save_params_to_csv("exp", out, Dict("Save Type" => "test"))
        csv = joinpath(out, "exp.csv")
        parsed = PDEStudio._read_csv(csv)[1]
        # (objects are Object rows, of the same scopes, instead of Simulation rows)
        @test Set(keys(PDEStudio._object_rows(parsed))) == Set([(:Shared, :tag), (:m1, :flux), (:Sweep, :bc)])
        @test !haskey(parsed["Simulation"]["Shared"], "tag") && !haskey(get(parsed["Simulation"], "Sweep", Dict()), "bc")
        # the reload runs the blueprint and applies the CSV: N and the active methods are the exported ones (not the
        # blueprint's 12 and both methods), the objects the blueprint's
        reset_manager!()
        n = runs()
        PDEStudio.load_and_apply_csv!(csv)
        loaded = PDEStudio.manager.active_config
        @test runs() == n + 1
        @test loaded.shared[:N] == 16 && loaded.defaults == [:m1]
        @test Set(keys(loaded.methods)) == Set([:m1, :m2])   # (the blueprint's other method stays in the pool)
        @test nameof(typeof(loaded.shared[:tag])) === :CsvReloadTag && loaded.shared[:tag].a == 1   # (the struct, not its text)
        @test loaded.methods[:m1][:flux].a == 3 && [t.a for t in loaded.varied[:bc]] == [1, 2]
        @test PDEStudio.manager.labels[:t] == "t"
        # an object the configuration of the sources doesn't have (here: the CSV's text changed) is an error naming it
        bad = joinpath(out, "bad.csv")
        write(bad, join((occursin("Shared,tag,", l) ? replace(l, "a=1" => "a=9") : l for l in readlines(csv)), "\n"))
        @test occursin("CsvReloadTag(a=9)", read(bad, String))
        staged = (dims = [1], max_params = 1, parsed = Dict{String, Any}(), raw = nothing, config = nothing, sources = String[])
        PDEStudio.manager.csv_cache = staged
        blueprint_before = PDEStudio.manager.blueprint
        err = try PDEStudio.load_and_apply_csv!(bad); nothing catch e; e end
        @test err isa ArgumentError && occursin("Shared → tag", err.msg)
        # (a file that can't be loaded leaves a staged file and the bundle of the loaded one as they were)
        @test PDEStudio.manager.csv_cache === staged && PDEStudio.manager.blueprint === blueprint_before
        PDEStudio.manager.csv_cache = nothing
        # ... and without a blueprint no object can be restored
        nosrc = joinpath(out, "nosrc.csv")
        write(nosrc, join(filter(l -> !occursin("blueprint", l), readlines(csv)), "\n"))
        err = try PDEStudio.load_and_apply_csv!(nosrc); nothing catch e; e end
        @test err isa ArgumentError && occursin("no blueprint that builds the configuration", err.msg)
        # a Simulation row can't replace an object (the struct and its text have the same identity, so a CSV that holds
        # the text as data would swap the struct for a string)
        asdata = joinpath(out, "asdata.csv")
        write(asdata, replace(read(csv, String), "Object,Shared,tag," => "Simulation,Shared,tag,"))
        err = try PDEStudio.load_and_apply_csv!(asdata); nothing catch e; e end
        @test err isa ArgumentError && occursin("Shared → tag", err.msg) && occursin("can't replace an object", err.msg)
        # ... and so are a parameter with both rows, and a file of PDEStudio 0.8.0 (its objects are text in Simulation rows)
        both = joinpath(out, "both.csv")
        write(both, read(csv, String) * "\nSimulation,Shared,tag,1\n")
        err = try PDEStudio.load_and_apply_csv!(both); nothing catch e; e end
        @test err isa ArgumentError && occursin("Simulation row and an Object row", err.msg)
        v080 = joinpath(out, "v080.csv")
        write(v080, "Category,Scope,Parameter,Value\nSimulation,Shared,N,16\nSimulation,Objects,entries,Any[]\n")
        err = try PDEStudio.load_and_apply_csv!(v080); nothing catch e; e end
        @test err isa ArgumentError && occursin("PDEStudio 0.8.0", err.msg)
        # a blueprint that fails, or whose last source returns no configuration, is an error: nothing is loaded
        for (flag, msg) in ((:csv_reload_fails, "boom"), (:csv_reload_nothing, "SimulationConfig"))
            @eval global $flag = true
            reset_manager!()
            err = try PDEStudio.load_and_apply_csv!(csv); nothing catch e; e end
            @test err isa ArgumentError && occursin(msg, err.msg) && isnothing(PDEStudio.manager.active_config)
            @eval global $flag = false
        end
        reset_manager!()
        PDEStudio.load_and_apply_csv!(csv)
        # the editors don't overwrite objects (they come from the source files)
        loaded = PDEStudio.manager.active_config
        @test !PDEStudio._apply_editor_input!(:simulation, :shared, :tag, loaded.shared, "5", nothing)
        @test loaded.shared[:tag].a == 1
        PDEStudio._apply_raw_input!(:sweep, :bc, "[1, 2]")
        @test [t.a for t in loaded.varied[:bc]] == [1, 2]
        @test PDEStudio._apply_editor_input!(:simulation, :shared, :N, loaded.shared, "17", nothing) && loaded.shared[:N] == 17

        # A file of data only runs its blueprint when it loads, too (the code that defines its solvers and statistics)
        write(joinpath(srcdir, "data_cfg.jl"), """
            global csv_data_runs = (@isdefined(csv_data_runs) ? csv_data_runs : 0) + 1
            SimulationConfig(create_param_dict(:N => 12, :sim_func_name => :advection_solver_1d),
                             create_method_dict(:m => create_param_dict()), [:m])
            """)
        PDEStudio.load_config_file!(joinpath(srcdir, "data_cfg.jl"))
        PDEStudio.manager.active_config.shared[:N] = 18
        @test PDEStudio.save_params_to_csv("data", out, Dict("Save Type" => "test"))
        @test !haskey(PDEStudio._read_csv(joinpath(out, "data.csv"))[1], "Object")
        reset_manager!()
        n = @eval(csv_data_runs)
        PDEStudio.load_and_apply_csv!(joinpath(out, "data.csv"))
        @test @eval(csv_data_runs) == n + 1 && PDEStudio.manager.active_config.shared[:N] == 18
        @test basename(only(PDEStudio.manager.active_config.sources)) == "data_cfg.jl"

        # A configuration PDEStudioCore refuses (a function as a parameter) can't run: the export says so
        fn = SimulationConfig(create_param_dict(:N => 12, :ic => sin, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:m => create_param_dict()), [:m]; sources = [joinpath(srcdir, "data_cfg.jl")])
        set_sim_config!(fn)
        @test_logs (:warn, r"can't run \(.*function") match_mode = :any PDEStudio.save_params_to_csv("fn", out, Dict("Save Type" => "test"))

        # Simulation presets take their objects from the bound configuration
        PDEStudio.load_config_file!(joinpath(srcdir, "cfg.jl"))
        @test save_sim_preset("objects preset")
        PDEStudio.manager.active_config.shared[:N] = 40
        @test set_sim_preset!("objects_preset").shared[:tag].a == 1
        PDEStudio.load_config_file!(joinpath(srcdir, "data_cfg.jl"))
        @test_throws ArgumentError set_sim_preset!("objects_preset")
        # a hand-written patch preset can't replace an object of the bound configuration by text
        PDEStudio.load_config_file!(joinpath(srcdir, "cfg.jl"))
        write(joinpath(sim_preset_dir(), "tag_text.csv"), "Category,Scope,Parameter,Value\nSimulation,Shared,tag,CsvReloadTag(a=2)\n")
        err = try set_sim_preset!("tag_text"); nothing catch e; e end
        @test err isa ArgumentError && occursin("can't replace an object", err.msg)
        @test PDEStudio.manager.active_config.shared[:tag].a == 1
        reset_manager!()
    end

    @testset "Configuration files end with a configuration or a function without arguments" begin
        set_save_path!(mktempdir())
        reset_manager!()
        dir = mktempdir()
        body = "SimulationConfig(create_param_dict(:N => 12, :sim_func_name => :advection_solver_1d), " *
               "create_method_dict(:m => create_param_dict()), [:m])"
        for (name, code, ok) in (("value.jl", body, true), ("zero.jl", "zero_arg_cfg() = $body\nzero_arg_cfg", true),
                                 ("anon.jl", "() -> $body", true),
                                 ("optional.jl", "optional_cfg(N = 12) = $body\noptional_cfg", false),
                                 ("keyword.jl", "keyword_cfg(; N = 12) = $body\nkeyword_cfg", false),
                                 ("args.jl", "args_cfg(N) = $body\nargs_cfg", false),
                                 ("nothing.jl", "zero_nothing() = nothing\nzero_nothing", false), ("int.jl", "1 + 1", false))
            write(joinpath(dir, name), code * "\n")
            if ok
                PDEStudio.load_config_file!(joinpath(dir, name))
                @test PDEStudio.manager.active_config.shared[:N] == 12
            else
                err = try PDEStudio.load_config_file!(joinpath(dir, name)); nothing catch e; e end
                @test err isa ArgumentError
                name in ("optional.jl", "keyword.jl", "args.jl") && @test occursin("takes arguments", err.msg)
                name == "optional.jl" && @test occursin("stay until Julia restarts", err.msg)
            end
        end
        reset_manager!()
    end

    @testset "Blueprints: a configuration file ending with a function" begin
        set_save_path!(mktempdir())
        dir = mktempdir()
        @eval Main begin
            struct CsvIC; a::Float64; end
            PDEStudioCore.@param_struct CsvIC
        end
        is_ic() = nameof(typeof(PDEStudio.manager.active_config.shared[:ic])) === :CsvIC
        write(joinpath(dir, "fn_cfg.jl"), """
            fn_cfg() = SimulationConfig(create_param_dict(:N => 16, :ic => CsvIC(2.0), :sim_func_name => :advection_solver_1d),
                                        create_method_dict(:m => create_param_dict()), [:m])
            fn_cfg
            """)
        PDEStudio.load_config_file!(joinpath(dir, "fn_cfg.jl"))
        @test is_ic()
        @test PDEStudio.save_params_to_csv("exp", dir, Dict("Save Type" => "test"))
        reset_manager!()
        PDEStudio.load_and_apply_csv!(joinpath(dir, "exp.csv"))
        @test is_ic()
        # an export of the reloaded export bundles the file again (for a file ending with a configuration too)
        write(joinpath(dir, "plain_cfg.jl"), """
            SimulationConfig(create_param_dict(:N => 16, :ic => CsvIC(1.0), :sim_func_name => :advection_solver_1d),
                             create_method_dict(:m => create_param_dict()), [:m])
            """)
        for (i, first_export) in enumerate((joinpath(dir, "exp.csv"), nothing))
            out1, out2 = mktempdir(), mktempdir()
            if isnothing(first_export)
                reset_manager!()
                PDEStudio.load_config_file!(joinpath(dir, "plain_cfg.jl"))
                @test PDEStudio.save_params_to_csv("exp", out1, Dict("Save Type" => "test"))
                first_export = joinpath(out1, "exp.csv")
            end
            reset_manager!()
            PDEStudio.load_and_apply_csv!(first_export)
            @test PDEStudio.save_params_to_csv("exp2", out2, Dict("Save Type" => "test"))
            @test haskey(PDEStudio.parse_csv_to_dict(joinpath(out2, "exp2.csv"))["Metadata"]["General"], "blueprint")
            reset_manager!()
            PDEStudio.load_and_apply_csv!(joinpath(out2, "exp2.csv"))
            @test is_ic()
        end
        reset_manager!()
    end

    @testset "Provenance: dependencies of local packages" begin
        # a repository folder `<Name>.jl` records the dependencies of the package `<Name>`
        info = PDEStudio.get_julia_info(["PDEStudio.jl"])
        @test haskey(info, "PDEStudio") && haskey(info["PDEStudio"], "PDEStudioCore")
        # the Git rows say whether a repository had uncommitted changes
        root = mktempdir()
        repo_dir = joinpath(root, "Demo.jl")
        mkpath(repo_dir)
        write(joinpath(repo_dir, "a.txt"), "1")
        git(args...) = run(`git -C $repo_dir -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false $args`)
        git("init", "-q"); git("add", "a.txt"); git("commit", "-q", "-m", "first")
        @test PDEStudio.get_all_git_infos(root)["Demo.jl"]["git_dirty"] == false
        write(joinpath(repo_dir, "a.txt"), "2")
        @test PDEStudio.get_all_git_infos(root)["Demo.jl"]["git_dirty"] == true
    end

    @testset "Bug hunt 2026-12-08: Git provenance from subfolders and worktrees" begin
        root = mktempdir()
        repo_dir = joinpath(root, "Outer.jl")
        mkpath(joinpath(repo_dir, "scripts"))
        write(joinpath(repo_dir, "scripts", "run.jl"), "# a script\n")
        git(args...) = run(`git -C $repo_dir -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false $args`)
        git("init", "-q"); git("add", "."); git("commit", "-q", "-m", "first")
        worktree = joinpath(root, "wt")
        git("worktree", "add", "-q", "-b", "other", worktree)
        @test isfile(joinpath(worktree, ".git"))   # (a file, not a folder)
        # below the start folder, as before
        @test collect(keys(PDEStudio.get_all_git_infos(root))) |> Set == Set(["Outer.jl", "wt"])
        # the repository around the start folder: Julia runs in a subfolder, or in a worktree
        @test collect(keys(PDEStudio.get_all_git_infos(joinpath(repo_dir, "scripts")))) == ["Outer.jl"]
        @test collect(keys(PDEStudio.get_all_git_infos(repo_dir))) == ["Outer.jl"]
        @test collect(keys(PDEStudio.get_all_git_infos(worktree))) == ["wt"]
        @test isempty(PDEStudio.get_all_git_infos(mktempdir()))   # (no repository above a temporary folder)
    end

    @testset "Status line, raw values and menu order" begin
        n = PDEStudio.STATUS_LINE_CHARS
        @test length(first(split(PDEStudio._wrap_status(repeat("word ", 30)), '\n'))) <= n
        # multibyte characters (→, ü, ·) before the cut: the line ends at a space, within n characters
        msg = "Shared → description = Größere Auflösung für die Dämpfungsstudie mit Überschall-Strömungen und Rändern"
        lines = split(PDEStudio._wrap_status(msg), '\n')
        @test length(lines[1]) <= n && startswith(msg, lines[1] * " ")
        @test length(first(split(PDEStudio._wrap_status("Geschwindigkeit · Dämpfung → Größe ▲▼ "^4), '\n'))) <= n
        # the Advanced tab: what it shows for an empty text can be applied again, and <empty> is accepted
        @test PDEStudio._raw_text("") == "\"\"" && PDEStudio._parse_raw(PDEStudio._raw_text("")) == (true, "")
        @test PDEStudio._parse_raw("<empty>") == (true, "") && PDEStudio._parse_raw("abc")[1] == false
        # ... also inside vectors and tuples (shown as `String[<empty>, "a"]`), on the raw and the normal pages
        for v in (["", "a"], ("", 1), Any["", :b])
            @test PDEStudio._parse_raw(PDEStudio._raw_text(v)) == (true, v)
        end
        @test PDEStudio._empty_literals("(\"<empty>\", <empty>)") == "(\"<empty>\", \"\")"   # quoted text stays
        # a Char literal '"' doesn't open a text, and `x'` (an adjoint) is no Char literal
        @test PDEStudio._parse_raw(PDEStudio._raw_text(Any['"', ""])) == (true, Any['"', ""])
        @test PDEStudio._empty_literals("Any['\\'', <empty>]") == "Any['\\'', \"\"]"
        @test PDEStudio._empty_literals("x' * <empty>") == "x' * \"\""
        @test PDEStudio._empty_literals("c in '\"' ? <empty> : 1") == "c in '\"' ? \"\" : 1"   # a Char after a keyword
        @test PDEStudio._empty_literals("xin' * <empty>") == "xin' * \"\""                    # ... not after a name
        shown = PDEStudio._editor_display(["", "a"])
        @test PDEStudio._parse_editor_input(shown, ["q"]) == ["", "a"]
        @test PDEStudio._valid_editor_value(shown, Dict(:tags => ["q"]), :tags, ["", "a"])
        # menus whose order means something keep it (no sort by label: Component 1, 2, …, 10, 11)
        fig = Figure()
        m = Menu(fig[1, 1], options = Any[("Component 1", 1)])
        PDEStudio.update_menu_safe!(m, Any[("Component $i", i) for i in 1:11]; fallbacks = [1], sort = false)
        @test [o[2] for o in m.options[]] == 1:11
        PDEStudio.update_menu_safe!(m, Any[("Density", 1), ("Momentum", 2), ("Energy", 3)]; fallbacks = [1], sort = false)
        @test [o[2] for o in m.options[]] == 1:3
    end

    @testset "Axis limits and style values" begin
        # 1D axis limits of a field that is constant up to Float32 noise: a usable range instead of the noise
        u = Float64.(1.4f0 .+ Float32.(1e-7 .* sin.(10 .* range(0, 1, length = 50))))
        lo, hi = PDEStudio.calculate_padded_axis_range(PDEStudio._safe_extrema([u]), 0.05, false; precision = Float32)
        @test hi - lo ≥ 2e-3 * 1.4 && lo < minimum(u) && hi > maximum(u)
        # ... while a real small variation of Float64 data fills the axis (the threshold follows the data's eps)
        v = 1 .+ 1e-6 .* sin.(range(0, 2π, length = 50))
        lo, hi = PDEStudio.calculate_padded_axis_range(PDEStudio._safe_extrema([v]), 0.05, false; precision = Float64)
        @test (maximum(v) - minimum(v)) / (hi - lo) > 0.9
        # ... but a variation the tick labels can't show (below 1e-6 relative, e.g. round-off of a conserved mass)
        # is drawn as constant instead of under repeated tick labels
        for a in (1e-7, 1e-12)
            v = 1 .+ a .* sin.(range(0, 2π, length = 50))
            lo, hi = PDEStudio.calculate_padded_axis_range(PDEStudio._safe_extrema([v]), 0.05, false; precision = Float64)
            @test hi - lo ≥ 2e-3 && lo < minimum(v) && hi > maximum(v)
        end
        # ... unless the axis labels resolve it (a `scale_offset`): then only round-off is flat
        v = 1 .+ 1e-9 .* sin.(range(0, 2π, length = 50))
        lo, hi = PDEStudio.calculate_padded_axis_range(PDEStudio._safe_extrema([v]), 0.05, false; precision = Float64,
                                                      fine_labels = true)
        @test (maximum(v) - minimum(v)) / (hi - lo) > 0.9
        @test PDEStudio._fine_labels(Dict(:scale_offset => 1.0, :tick_format => "default"))
        @test !PDEStudio._fine_labels(Dict(:scale_offset => 0.0, :tick_format => "{:.2f}"))   # may show fewer digits
        @test !PDEStudio._fine_labels(Dict(:scale_offset => 0.0, :tick_format => "default"))
        @test PDEStudio.calculate_padded_axis_range((0.0, 1.0), 0.1, false) == (-0.05, 1.05)
        @test PDEStudio.calculate_padded_axis_range((0.0, 0.0), 0.1, false) == (-0.1, 0.1)
        # style values the renderer can't draw are refused by the editor
        @test !PDEStudio._valid_ui_value(:colors, Any[]) && !PDEStudio._valid_ui_value(:markers, Any[])
        @test !PDEStudio._valid_ui_value(:line_styles, Any[]) && !PDEStudio._valid_ui_value(:levels, 1)
        @test !PDEStudio._valid_ui_value(:color_range, Any[1.0]) && !PDEStudio._valid_ui_value(:color_range, Any[:a, :b])
        @test PDEStudio._valid_ui_value(:color_range, Any[]) && PDEStudio._valid_ui_value(:color_range, [0.0, 1.0])
        @test PDEStudio._valid_ui_value(:levels, 2) && PDEStudio._valid_ui_value(:markers, [:circle])
    end
end

# ==============================================================================
# --- TEST SUITE ---
# ==============================================================================
# ==============================================================================
# --- SCRIPTING AND AGENT API (no display: the group runs without DISPLAY, CairoMakie only) ---
# ==============================================================================
ingroup("agent") && @testset "Bug hunt 2026-12-08: editor input and options (headless)" begin
    fresh_studio!()
    launch_plotter(test_advection_1d())
    snapdir_hunt = mktempdir()
    hunt_ax() = first(PDEStudio._plot_axes())
    hunt_lims(ax) = (ax.finallimits[].origin[1], ax.finallimits[].origin[1] + ax.finallimits[].widths[1],
                     ax.finallimits[].origin[2], ax.finallimits[].origin[2] + ax.finallimits[].widths[2])

    @testset "manual axis limits keep a reversed axis reversed" begin
        studio_option!(:x_axis_1d, :reversed, true)
        studio_option!(:x_axis_1d, :lims, [0.2, 0.4])
        @test hunt_ax().xreversed[] && hunt_lims(hunt_ax())[1:2] == (0.2, 0.4)
        studio_set!(:cfl => 0.75)                                  # a slider move redraws the data
        @test hunt_ax().xreversed[] && hunt_lims(hunt_ax())[1:2] == (0.2, 0.4)
        studio_option!(:x_axis_1d, :lims, [0.4, 0.2])               # either order of the two numbers
        @test hunt_ax().xreversed[] && hunt_lims(hunt_ax())[1:2] == (0.2, 0.4)
        studio_option!(:y_axis_1d, :reversed, true)
        studio_option!(:y_axis_1d, :lims, [0.0, 3.0])
        @test hunt_ax().xreversed[] && hunt_ax().yreversed[] && hunt_lims(hunt_ax())[3:4] == (0.0, 3.0)
        for (scope, key) in ((:x_axis_1d, :reversed), (:y_axis_1d, :reversed), (:x_axis_1d, :lims), (:y_axis_1d, :lims))
            studio_option!(scope, key, deepcopy(PDEStudio.MASTER_UI_DICT[scope][key]))
        end
        @test !hunt_ax().xreversed[] && !hunt_ax().yreversed[]
    end

    @testset "axis limits: only [] or two different finite numbers; a reset goes back to automatic" begin
        auto = hunt_lims(hunt_ax())
        for bad in ([0.0, Inf], [0.0, NaN], [-Inf, 1.0], [1.0, 1.0], [1.0], [1.0, 2.0, 3.0], [:a, :b])
            @test_throws ArgumentError studio_option!(:y_axis_1d, :lims, bad)
            PDEStudio._apply_editor_input!(:ui, :y_axis_1d, :lims, PDEStudio.manager.ui[:y_axis_1d], repr(bad), nothing)
            @test isempty(PDEStudio.manager.ui[:y_axis_1d][:lims]) && hunt_lims(hunt_ax()) == auto
        end
        studio_option!(:y_axis_1d, :lims, [0.2, 0.4])
        @test hunt_lims(hunt_ax())[3:4] == (0.2, 0.4)
        PDEStudio._apply_editor_input!(:ui, :y_axis_1d, :lims, PDEStudio.manager.ui[:y_axis_1d], "default", nothing)
        @test hunt_lims(hunt_ax()) == auto                              # at once, without Update Plot
        studio_option!(:x_axis_1d, :lims, [0.1, 0.5]); studio_option!(:y_axis_1d, :lims, [0.2, 0.4])
        studio_option!(:x_axis_1d, :lims, Any[])                         # only x is reset: y keeps its limits
        @test hunt_lims(hunt_ax())[1:2] == auto[1:2] && hunt_lims(hunt_ax())[3:4] == (0.2, 0.4)
        studio_option!(:y_axis_1d, :lims, Any[])
        @test hunt_lims(hunt_ax()) == auto
        studio_snapshot(joinpath(snapdir_hunt, "lims.png")); @test isfile(joinpath(snapdir_hunt, "lims.png"))
    end

    @testset "unknown line styles and non-numeric widths are refused, snapshots keep working" begin
        for (scope, key, bad) in ((:plot_style, :line_styles, Any[:wavy, :dash]), (:plot_style, :line_styles, Any[(:dash, :wavy)]),
                                  (:plot_style, :line_width, :thick), (:plot_style, :line_width, -1.0),
                                  (:plot_style, :marker_size, NaN), (:hud, :line_style, :wavy), (:hud, :line_width, "3"),
                                  (:series, :line_style, :wavy), (:series, :marker_size, -2))
            old = deepcopy(PDEStudio.manager.ui[scope][key])
            @test_throws ArgumentError studio_option!(scope, key, bad)
            PDEStudio._apply_editor_input!(:ui, scope, key, PDEStudio.manager.ui[scope], repr(bad), nothing)
            @test PDEStudio.manager.ui[scope][key] == old
        end
        studio_option!(:plot_style, :line_styles, Any[:dashdot, (:dash, :dense)])
        studio_option!(:plot_style, :line_width, 0)
        studio_option!(:hud, :line_style, :dashdot)
        studio_snapshot(joinpath(snapdir_hunt, "styles.png")); @test isfile(joinpath(snapdir_hunt, "styles.png"))
        for (scope, key) in ((:plot_style, :line_styles), (:plot_style, :line_width), (:hud, :line_style))
            studio_option!(scope, key, deepcopy(PDEStudio.MASTER_UI_DICT[scope][key]))
        end
    end

    @testset "markers and contour labels apply at once" begin
        prims(key) = [c.primitives[key] for c in values(PDEStudio.manager.caches[1]) if haskey(c.primitives, key)]
        show_style(style, axes) = (studio_set!(:plot_style => style, axes...); studio_press!(:apply_layout); studio_press!(:update_plot))
        ax1 = (:x_axis => :x, :y_axis => :none, :z_axis => :none)
        ax2 = (:x_axis => :x, :y_axis => :t, :z_axis => :none)
        for style in (:scatter_1d, :scatter_colors, :scatter_lines)
            show_style(style, ax1)
            before = [p.marker[] for p in prims(style)]
            studio_option!(:plot_style, :markers, Any[:xcross, :star5, :diamond, :hexagon])
            after = [p.marker[] for p in prims(style)]
            @test !isempty(before) && after != before
            studio_option!(:plot_style, :markers, deepcopy(PDEStudio.MASTER_UI_DICT[:plot_style][:markers]))
        end
        for style in (:contour_colors, :contour_cmap)
            show_style(style, ax2)
            @test !any(p -> p.labels[], prims(style))
            studio_option!(:plot_style, :labels, true)
            @test all(p -> p.labels[], prims(style))
            studio_option!(:plot_style, :labels, false)
            @test !any(p -> p.labels[], prims(style))
        end
        show_style(:lines_1d, ax1)
    end

    @testset "the UI tab checks the type of an option like studio_option!" begin
        for (page, scope, key, txt) in ((:lines_1d, :plot_style, :dashed_lines, "1"), (:x_axis_1d, :x_axis_1d, :log_scale, "1"),
                                        (:x_axis_1d, :x_axis_1d, :tick_count, "2.5"), (:x_axis_1d, :x_axis_1d, :padding, ":a"),
                                        (:axis_general, :axis_general, :font_size, ":big"),
                                        (:outliers_extrema, :outliers_extrema, :track_max, "1"))
            target = PDEStudio.manager.ui[scope]
            old = deepcopy(target[key])
            @test PDEStudio._apply_editor_input!(:ui, page, key, target, txt, nothing) == false
            @test target[key] == old && typeof(target[key]) == typeof(old)
            @test occursin("not a valid", PDEStudio._status_text())
        end
        target = PDEStudio.manager.ui[:x_axis_1d]
        @test PDEStudio._apply_editor_input!(:ui, :x_axis_1d, :tick_count, target, "5", nothing) && target[:tick_count] == 5
        @test PDEStudio._apply_editor_input!(:ui, :x_axis_1d, :tick_count, target, "default", nothing) && target[:tick_count] == 0
    end

    @testset "Swept Values rows of a joint sweep show, name and unname the tuple's value" begin
        b = test_advection_1d()
        joint = SimulationConfig(b.shared, b.methods, [:upwind, :lax_wendroff];
                                 varied = create_varied_dict(PDEStudioCore.joint_sweep(:N => [32, 64, 128], :cfl => [0.8, 0.6, 0.4])),
                                 reference = b.reference)
        launch_plotter(joint)
        J = Symbol("N&cfl")
        set_value_label!(J, (128, 0.4) => "fine")
        row = Pair{Symbol, Any}(J, 128)
        target = PDEStudio._editor_target(:labels, :values)
        @test PDEStudio._editor_text(target, row) == "fine"
        PDEStudio._apply_editor_input!(:labels, :values, row, target, "coarse", nothing)
        @test PDEStudio.manager.value_labels[J] == Dict{Any, String}((128, 0.4) => "coarse")   # one name per value
        PDEStudio._apply_editor_input!(:labels, :values, row, PDEStudio._editor_target(:labels, :values), "default", nothing)
        @test !haskey(PDEStudio.manager.value_labels, J)
        set_value_label!(J, (128, 0.4) => "fine")
        PDEStudio._apply_editor_input!(:labels, :values, row, PDEStudio._editor_target(:labels, :values), "<empty>", nothing)
        @test !haskey(PDEStudio.manager.value_labels, J)
        launch_plotter(test_advection_1d())
    end

    @testset "a text with surrounding quotes or spaces is shown in a form that parses back" begin
        for t in ("\"q\"", " pad ", "plain", "a \"b\" c", "\"")
            target = Dict{Symbol, Any}(:t => t)
            shown = PDEStudio._editor_text(target, :t)
            @test PDEStudio._apply_editor_input!(:simulation, :shared, :t, target, shown, nothing) !== nothing
            @test target[:t] == t
            t == "plain" && @test shown == "plain"
        end
    end
    set_figure_path!()   # (back to the save path, as the following testsets expect)
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: removed dead options and contour page lists (headless)" begin
    fresh_studio!()
    launch_plotter(test_advection_1d())
    removed = [(:plot_style, :bottom_margin), (:plot_style, :show_lines), (:plot_style, :show_scatter),
               (:axis_general, :sort_legend), (:axis_general, :legend_pos)]

    @testset "the options are gone and a saved file that names them loads" begin
        for (scope, key) in removed
            @test !haskey(studio_options(scope), key) && !haskey(PDEStudio.MASTER_UI_DICT[scope], key)
            @test PDEStudio._is_removed_ui_option(scope, key)
        end
        @test !any(deps -> :bottom_margin in deps, values(PDEStudio.STYLE_DEPENDENCIES))
        err = try studio_option!(:plot_style, :bottom_margin, 60) catch e e end
        @test err isa ArgumentError && occursin("removed", err.msg)
        @test_throws ArgumentError studio_option!(:plot_style, :no_such_option, 1)    # a typo is still just unknown
        # the built-in look presets don't set them any more
        for name in (:heatmap, :compact3d)
            PDEStudio.set_plot_preset!(name)
            @test all(r -> !haskey(PDEStudio.manager.ui[r[1]], r[2]), removed)
        end
        # a CSV and a look preset of an older version
        old = joinpath(mktempdir(), "old.csv")
        write(old, "Category,Scope,Parameter,Value\nUI,plot_style,bottom_margin,60\nUI,plot_style,show_lines,true\n" *
                   "UI,plot_style,show_scatter,false\nUI,axis_general,sort_legend,true\nUI,axis_general,legend_pos,:td\n" *
                   "UI,plot_style,line_width,4.0\n")
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        Base.CoreLogging.with_logger(logger) do
            PDEStudio.load_and_apply_csv!(old)
        end
        @test isempty(logger.logs)                                       # no warning, no typo message
        @test PDEStudio.manager.ui[:plot_style][:line_width] == 4.0
        @test all(r -> !haskey(PDEStudio.manager.ui[r[1]], r[2]), removed)
        mkpath(PDEStudio.preset_dir()); cp(old, joinpath(PDEStudio.preset_dir(), "oldlook.csv"); force = true)
        PDEStudio.refresh_preset_registries!()
        logger = Test.TestLogger(min_level = Base.CoreLogging.Warn)
        Base.CoreLogging.with_logger(logger) do
            @test PDEStudio.set_plot_preset!(:oldlook)
        end
        @test isempty(logger.logs) && all(r -> !haskey(PDEStudio.manager.ui[r[1]], r[2]), removed)
        # ... and what is exported afterwards doesn't have them
        PDEStudio.save_preset_to_csv(:newlook, PDEStudio.preset_dir())
        text = read(PDEStudio._preset_file(PDEStudio.preset_dir(), :newlook), String)
        @test occursin("line_width", text) && !any(k -> occursin(string(k), text), last.(removed))
        studio_option!(:plot_style, :line_width, 3.0)
    end

    @testset "contour pages list what the styles draw" begin
        deps = PDEStudio.STYLE_DEPENDENCIES
        @test Set(deps[:contour_3d]) == Set([:color_map, :color_range, :levels, :method_index])
        @test Set(deps[:contour_surface]) == Set([:colors, :levels, :line_width])
        @test :color_range in deps[:contour_colors] && :color_range in deps[:contour_cmap]
        for style in (:contour_colors, :contour_cmap, :contour_f, :contour_surface, :contour_3d)
            @test Set(PDEStudio._editor_keys(:ui, style)) == Set(deps[style])
        end
    end

    @testset "a colormap change reaches the 3D Contour at once" begin
        prims(key) = [c.primitives[key] for c in values(PDEStudio.manager.caches[1]) if haskey(c.primitives, key)]
        studio_set!(:plot_style => :contour_3d, :x_axis => :x, :y_axis => :t, :z_axis => :cfl)
        studio_press!(:apply_layout); studio_press!(:update_plot)
        before = only(prims(:contour_3d)).colormap[]
        studio_option!(:plot_style, :color_map, :plasma)
        @test only(prims(:contour_3d)).colormap[] == Makie.to_colormap(:plasma) != before
        studio_option!(:plot_style, :color_map, :viridis)
        studio_set!(:plot_style => :lines_1d, :x_axis => :x, :y_axis => :none, :z_axis => :none)
        studio_press!(:apply_layout); studio_press!(:update_plot)
    end
    set_figure_path!()   # (back to the save path, as the following testsets expect)
end


ingroup("agent") && @testset "PDEStudio: Scripting and agent API (headless)" begin
    fresh_studio!()
    snapdir = mktempdir()
    @test_throws ArgumentError describe_studio(devnull)          # no window yet
    @test_throws ArgumentError studio_snapshot()

    # A sweep over the CFL number of the advection of u = sin(x) + 2 (positive: also for log scales)
    config = SimulationConfig(create_param_dict(:N => 64, :cfl => 0.5, :tag => "a", :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                 :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")),
                              [:upwind, :lax_friedrichs]; varied = create_varied_dict(:cfl => [0.25, 0.5, 0.75, 1.0],
                                                                                      :tag => ["a", "b"]),
                              reference = :exact_advection_factory)

    # --- what is shown, as data and as text ---
    launch_plotter(config)
    s = studio_state()
    @test s.backend === :CairoMakie && s.status.level === :ok && occursin("Simulation finished", s.status.text)
    @test s.config.solver === :advection_solver_1d && s.config.active_methods == [:upwind, :lax_friedrichs]
    @test s.style === :lines_1d && s.style_dim == 1 && s.axes.x === :x && s.axes.u === :Solution
    @test length(s.plots) == 1 && !s.plots[1].is_3d && occursin("Time (T) = 0.000", s.plots[1].title)
    @test Set(keys(s.plots[1].value_ranges)) == Set([:upwind, :lax_friedrichs])
    @test Set(sl.name for sl in s.sliders) == Set([:cfl, :tag, :t])   # the sliders the window shows
    text = sprint(describe_studio)
    @test occursin("plot 1:", text) && occursin("Controls (studio_set! / studio_press!)", text) &&
          occursin("cfl [slider]", text) && occursin("x_axis [menu, applies with :update_plot]", text)
    controls = studio_controls()
    names = [c.name for c in controls]
    @test all(in(names), (:plot_style, :x_axis, :u_axis, :compare_target, :plot_width, :methods, :cfl, :t, :run))
    @test only(c for c in controls if c.name === :cfl).choices == [0.25, 0.5, 0.75, 1.0]

    # --- the plotted numbers ---
    d = studio_data(1)
    @test d.variables.x === :x && Set(keys(d.methods)) == Set([:upwind, :lax_friedrichs])
    up = d.methods[:upwind]
    @test length(up.x) == length(up.u) > 10 && all(u -> 0.9 < u < 3.1, up.u)
    @test extrema(up.u) == s.plots[1].value_ranges[:upwind]
    @test_throws ArgumentError studio_data(2)

    # --- controls: a slider by its parameter / dimension name, the status line says what was set ---
    r = studio_set!(:t => 1.0)
    @test abs(r.values[:t] - 1.0) < 0.05
    @test occursin("Time (T) = 0.9", studio_state().plots[1].title) || occursin("Time (T) = 1.0", studio_state().plots[1].title)
    @test studio_set!(:tag => "b").values[:tag] == "b" && only(c for c in studio_controls() if c.name === :tag).value == "b"
    @test_throws ArgumentError studio_set!(:tag => "c")
    for c in studio_controls()                                            # every slider takes back what it reports
        c.kind === :slider && @test studio_set!(c.name => c.value).values[c.name] == c.value
    end
    r = studio_set!(:cfl => 0.5)
    @test r.values[:cfl] == 0.5 && occursin("Set cfl = 0.5", r.status)
    @test studio_set!(:cfl => 0.52).values[:cfl] == 0.5                   # the nearest slider value
    @test_throws ArgumentError studio_set!(:t => 99.0)                   # outside the range
    @test_throws ArgumentError studio_set!(:nope => 1)                   # no such control (the message lists them)
    @test_throws ArgumentError studio_set!(:x_axis => :q)
    @test_throws ArgumentError studio_set!(:plot_style => :bogus)
    @test_throws ArgumentError studio_set!(:plot_width => 10)
    @test_throws ArgumentError studio_set!(:methods => [:zz])
    @test_throws ArgumentError studio_set!()
    @test_throws ArgumentError studio_press!(:nope)
    @test try studio_set!(:x_axis => :q); false catch e; occursin(":x", sprint(showerror, e)) end   # options listed

    # --- the camera of a 2D plot: zoom, pan, set; the view stays when the data updates ---
    auto = studio_state().plots[1]
    v = only(studio_zoom!(2))
    @test v.xlims[2] - v.xlims[1] ≈ (auto.xlims[2] - auto.xlims[1]) / 2
    @test sum(v.xlims) / 2 ≈ sum(auto.xlims) / 2 && studio_state().camera_locked
    v = only(studio_pan!(0.5))
    @test v.xlims[1] ≈ sum(auto.xlims) / 2 && v.ylims[1] ≈ (3 * auto.ylims[1] + auto.ylims[2]) / 4
    v = only(studio_view!(xlims = (0.2, 0.4), ylims = (1.5, 2.5)))
    @test v.xlims == (0.2, 0.4) && v.ylims == (1.5, 2.5)
    studio_set!(:t => 0.5)                                                # data update: the view stays
    @test studio_state().plots[1].xlims == (0.2, 0.4) && studio_state().plots[1].ylims == (1.5, 2.5)
    v = only(studio_zoom!(4; center = (0.3, 0.0), dims = :x))
    @test v.xlims[1] ≈ 0.3 - 0.025 && v.xlims[2] ≈ 0.3 + 0.025 && v.ylims == (1.5, 2.5)
    @test_throws ArgumentError studio_view!(zlims = (0, 1))               # 2D plots have no z axis
    @test_throws ArgumentError studio_rotate!(10)                         # … and don't rotate
    @test_throws ArgumentError studio_view!(xlims = (1, 0))
    @test_throws ArgumentError studio_zoom!(0)
    @test_throws ArgumentError studio_zoom!(2; plot = 2)                  # one plot only
    @test_throws ArgumentError studio_zoom!(2; plot = true)
    @test_throws ArgumentError studio_zoom!(2; dims = :z)                 # no z axis: nothing to zoom
    @test_throws ArgumentError studio_view!(azimuth = NaN)
    v = only(studio_reset_view!())
    @test !studio_state().camera_locked && v.xlims == auto.xlims
    # a view set for other plotted variables doesn't stay (its limits would show the wrong range)
    studio_zoom!(4)
    r = studio_set!(:x_axis => :t)
    s = studio_state()
    @test !s.camera_locked && s.plots[1].xlims[2] >= 1.9 && occursin("follows the data again", r.status)
    studio_set!(:x_axis => :x)
    @test studio_state().plots[1].xlims == auto.xlims
    studio_zoom!(4; center = (0.3, 2.0))                                  # … also after a style change
    studio_set!(:plot_style => :heatmap_flat, :y_axis => :t)
    s = studio_state()
    @test !s.camera_locked && s.plots[1].ylims[2] >= 1.9
    studio_zoom!(2)                                                       # … a comparison
    studio_set!(:compare_target => :methods)
    @test !studio_state().camera_locked && length(studio_state().plots) == 2
    studio_set!(:compare_target => :none, :plot_style => :lines_1d, :y_axis => :none)
    studio_zoom!(4)                                                       # … a change applied by a press
    studio_set!(:x_axis => :t; apply = false)
    studio_press!(:update_plot)
    @test !studio_state().camera_locked && studio_state().plots[1].xlims[2] >= 1.9
    studio_set!(:x_axis => :x; apply = false)                             # … a zoom while a change waits for its press
    studio_zoom!(4)
    studio_press!(:update_plot)
    @test !studio_state().camera_locked && studio_state().plots[1].xlims[2] < 6.3
    studio_set!(:x_axis => :x)
    # … the Lock Camera button's own lock stays (the person locked it knowingly)
    studio_zoom!(2); studio_press!(:lock_camera); studio_press!(:lock_camera)
    @test studio_state().camera_locked
    studio_set!(:x_axis => :t)
    @test studio_state().camera_locked
    studio_reset_view!(); studio_set!(:x_axis => :x)
    # a log-scaled axis zooms and pans on the log scale
    studio_option!(:y_axis_1d, :log_scale, true)
    @test PDEStudio._plot_axes()[1].yscale[] === log10
    lo, hi = studio_state().plots[1].ylims
    v = only(studio_zoom!(10; dims = :y))
    @test log10(v.ylims[2]) - log10(v.ylims[1]) ≈ (log10(hi) - log10(lo)) / 10
    v2 = only(studio_pan!(0, 1))
    @test log10(v2.ylims[1]) ≈ log10(v.ylims[2])
    @test_throws ArgumentError studio_view!(ylims = (-1, 2))              # not on a log scale
    # … values that aren't positive are left out of a line on a log axis (gaps), the axis stays logarithmic
    xs, us = PDEStudio.apply_log_mask(PDEStudio._plot_axes()[1], ([[0.1, 0.2, 0.3]], [[1.0, 0.0, -2.0]]))
    @test isequal(us[1], [1.0, NaN, NaN]) && xs[1] == [0.1, 0.2, 0.3]
    @test_throws ArgumentError studio_option!(:y_axis_1d, :nope, 1)
    @test_throws ArgumentError studio_option!(:plot_style, :color_map, :not_a_colormap)
    @test_throws ArgumentError studio_option!(:nope, :log_scale, true)
    @test_throws ArgumentError studio_option!(:labels, :title, 5)            # the types the UI tab keeps
    @test_throws ArgumentError studio_option!(:y_axis_1d, :log_scale, "yes")
    @test_throws ArgumentError studio_option!(:plot_style, :line_width, :thick)
    for w in (2, 2.5, 3.0)                                                # a number option takes any number
        studio_option!(:plot_style, :line_width, w)
        @test studio_options(:plot_style)[:line_width] == w
    end
    @test_throws ArgumentError studio_option!(:plot_style, :line_direction, "vertical")   # a name, not text
    @test_throws ArgumentError studio_option!(:plot_style, :levels, 2.5)  # a count
    @test_throws ArgumentError studio_option!(:plot_style, :method_index, 9)
    studio_option!(:plot_style, :colors, (:red, 0.5))                     # one colour (with transparency): a list of one
    @test studio_options(:plot_style)[:colors] == [(:red, 0.5)]
    studio_option!(:plot_style, :colors, PDEStudio.MASTER_UI_DICT[:plot_style][:colors])
    # (a tick format that can't label numbers is refused, see "Handover fixes 2"; a drawing failure is made here by a
    # value no check lets through, written into the look directly)
    @test_throws ArgumentError studio_option!(:x_axis_1d, :tick_format, "{:nope")
    manager.ui[:x_axis_1d][:scale_offset] = "broken"
    studio_option!(:x_axis_1d, :grid_visibility, false)                    # a drawing that fails says so
    @test studio_state().status.level === :error
    studio_option!(:x_axis_1d, :grid_visibility, true)                     # … also when it fails again
    @test studio_state().status.level === :error
    studio_reset_view!()                                                  # … also through a reset of the view
    @test studio_state().status.level === :error
    manager.ui[:x_axis_1d][:scale_offset] = 0.0; studio_option!(:x_axis_1d, :grid_visibility, true)
    @test studio_state().status.level !== :error   # (a warning notes code outside the sources)
    PDEStudio._apply_editor_input!(:ui, :x_axis_1d, :tick_format, manager.ui[:x_axis_1d], "\"{:nope\"", nothing)
    @test studio_state().status.level === :warn && manager.ui[:x_axis_1d][:tick_format] == "default"   # (the UI tab refuses it too)
    @test occursin("tick format", studio_state().status.text)
    @test studio_options(:y_axis_1d)[:log_scale] === true && haskey(studio_options(), :labels)
    studio_option!(:y_axis_1d, :log_scale, false)
    studio_reset_view!()

    # --- snapshots: the plots, one subplot, the window; the window itself isn't changed ---
    before = studio_state().plots
    f_plots = studio_snapshot(joinpath(snapdir, "plots.png"))
    f_window = studio_snapshot(joinpath(snapdir, "window.png"); area = :window)
    f_hi = studio_snapshot(joinpath(snapdir, "plots2x.png"); px_per_unit = 2)
    @test all(isfile, (f_plots, f_window, f_hi)) && studio_state().plots == before
    img_p, img_w, img_2 = (PDEStudio.Makie.FileIO.load(f) for f in (f_plots, f_window, f_hi))
    @test size(img_w) == Tuple(reverse(studio_state().window_size))      # the whole window, 1 px per unit
    @test size(img_p, 1) < size(img_w, 1) && size(img_p, 2) < size(img_w, 2)
    @test all(abs.(size(img_2) .- 2 .* size(img_p)) .<= 4)
    box = PDEStudio._plot_layout().layoutobservables.computedbbox[]   # where the plot area is in the window
    r_top = size(img_w, 1) - round(Int, box.origin[2] + box.widths[2])
    c_left = round(Int, box.origin[1])
    hits = [(r, c) for r in max(1, r_top - 12):(r_top + 12), c in max(1, c_left - 40):(c_left + 12)   # (a title can be wider)
            if r + size(img_p, 1) - 1 <= size(img_w, 1) && c + size(img_p, 2) - 1 <= size(img_w, 2) &&
               img_w[r:r + size(img_p, 1) - 1, c:c + size(img_p, 2) - 1] == img_p]
    @test !isempty(hits)
    @test_throws ArgumentError studio_snapshot(joinpath(snapdir, "x.jpg"))   # PNG only
    @test isfile(studio_snapshot())                                       # a new file under the save path
    @test startswith(studio_snapshot(), joinpath(get_save_path(), "snapshots"))
    figdir = mktempdir()   # (snapshots go to the figure path when one is set)
    @test set_figure_path!(figdir) == get_figure_path() == abspath(figdir)
    @test startswith(studio_snapshot(), joinpath(figdir, "snapshots"))
    @test set_figure_path!() == get_figure_path() == get_save_path()
    @test_throws ArgumentError studio_snapshot(; area = :nope)
    @test_throws ArgumentError studio_snapshot(; area = :window, plot = 1)

    # --- exports: the Export button's files, returned (headless: nothing opens a viewer, see studio_headless!) ---
    set_figure_path!(figdir)
    files = studio_export("adv")
    @test files == joinpath.(figdir, "figures", ["adv.png", "adv.csv"]) && all(isfile, files)
    @test basename.(studio_export("adv2"; formats = [:svg, "pdf"])) == ["adv2.svg", "adv2.pdf", "adv2.csv"]
    @test basename.(studio_export("sub/adv3.pdf")) == ["adv3.pdf", "adv3.csv"] && isdir(joinpath(figdir, "figures", "sub"))
    @test_throws ArgumentError studio_export("adv.png"; formats = :pdf)   # (extension or formats)
    @test_throws ArgumentError studio_export("adv"; formats = [:mp4])     # (animations by the name)
    @test_throws ArgumentError studio_export("adv"; formats = String[])
    # plots drawn as images inside vector formats for this export only (the setting stays)
    @test basename.(studio_export("adv_r"; formats = :pdf, rasterize = true)) == ["adv_r.pdf", "adv_r.csv"]
    failures = manager.render_failures
    @test basename.(studio_export("adv_r3"; formats = :pdf, rasterize = 3)) == ["adv_r3.pdf", "adv_r3.csv"]
    @test manager.render_failures == failures   # (the factor was stored as `true => 1`: the export's plots weren't drawn)
    @test filesize(joinpath(figdir, "figures", "adv_r3.pdf")) > 0.5 * filesize(joinpath(figdir, "figures", "adv_r.pdf"))
    # an export whose plots can't be drawn writes nothing and throws (the status line says why)
    manager.ui[:export][:rasterization_enabled] = 1
    @test_throws r"nothing was exported: .*failed" studio_export("adv_undrawn"; formats = :pdf)
    @test !isfile(joinpath(figdir, "figures", "adv_undrawn.pdf")) && !isfile(joinpath(figdir, "figures", "adv_undrawn.csv"))
    manager.ui[:export][:rasterization_enabled] = false
    @test basename.(studio_export("adv_drawn"; formats = :pdf)) == ["adv_drawn.pdf", "adv_drawn.csv"]
    @test manager.ui[:export][:rasterization_enabled] === false && manager.ui[:export][:rasterization_quality] == 2
    @test_throws ArgumentError studio_export("adv_r0"; formats = :pdf, rasterize = 0)
    studio_set!(:anim_target => :cfl)
    @test basename.(studio_export("anim.gif"; fps = 2, duration = 1)) == ["anim.gif", "anim.csv"]
    @test_throws ErrorException studio_export("anim2.gif"; fps = 0)       # (the status line says why)
    @test manager.ui[:export][:animation_FPS] == 30 && manager.ui[:export][:dpi] == 300   # (for that export only)
    @test studio_state().plots == before && isnothing(manager.export_request)
    studio_set!(:anim_target => :none); set_figure_path!()

    # --- layout: comparison, styles (2D, 3D), the camera of 3D plots ---
    studio_set!(:compare_target => :methods, :compare_columns => 2)
    s = studio_state()
    @test length(s.plots) == 2 && s.compare.target === :methods
    sub = studio_snapshot(joinpath(snapdir, "plot2.png"); plot = 2)
    @test size(PDEStudio.Makie.FileIO.load(sub), 2) < size(img_w, 2) / 2 + 60
    v = studio_zoom!(2; plot = 2)                                         # coupled axes (the default) zoom together
    @test length(v) == 2 && v[1].xlims == v[2].xlims != s.plots[2].xlims
    studio_reset_view!()
    studio_set!(:compare_link => :decoupled)
    s = studio_state()
    studio_set!(:plot_style => :heatmap_flat, :y_axis => :t)
    sub1 = PDEStudio.Makie.FileIO.load(studio_snapshot(joinpath(snapdir, "decoupled1.png"); plot = 1))
    cb = [c.content for c in PDEStudio._plot_layout().content if c.content isa PDEStudio.Makie.Colorbar]
    ab = PDEStudio._axis_box(PDEStudio._plot_axes()[1])
    cbox = PDEStudio._axis_box(argmin(c -> abs(c.layoutobservables.computedbbox[].origin[1] - (ab.origin[1] + ab.widths[1])), cb))
    @test size(sub1, 2) >= cbox.origin[1] + cbox.widths[1] - ab.origin[1] - 4     # up to its colorbar's labels
    studio_set!(:plot_style => :lines_1d, :y_axis => :none)
    s = studio_state()
    v = studio_zoom!(2; plot = 2)
    @test v[1].xlims == s.plots[1].xlims && v[2].xlims != s.plots[2].xlims
    studio_reset_view!()
    studio_set!(:compare_target => :none)
    studio_set!(:plot_style => :heatmap, :y_axis => :t)                   # a group name: its first style
    s = studio_state()
    @test s.style === :heatmap_flat && s.axes.y === :t && s.plots[1].ylims[2] >= 1.9
    studio_set!(:plot_style => :heatmap_surface)
    s = studio_state()
    @test s.style_dim == 2 && only(s.plots).is_3d
    az, el = s.plots[1].azimuth, s.plots[1].elevation
    v = only(studio_rotate!(30, 10))
    @test v.azimuth ≈ az + 30 && v.elevation ≈ el + 10
    v = only(studio_view!(azimuth = 45, elevation = 120))                 # the elevation stays within ±90°
    @test v.azimuth ≈ 45 && v.elevation ≈ 90
    z = v.zlims
    v = only(studio_zoom!(2))
    @test isapprox(v.zlims[2] - v.zlims[1], (z[2] - z[1]) / 2; rtol = 1e-6) && v.azimuth ≈ 45   # (Float32 limits)
    studio_set!(:cfl => 0.75)                                             # the 3D view stays as well
    @test studio_state().plots[1].azimuth ≈ 45 && studio_state().plots[1].zlims == v.zlims
    v = only(studio_reset_view!())
    @test v.azimuth ≈ rad2deg(1.275π) && v.elevation ≈ 22.5
    @test isfile(studio_snapshot(joinpath(snapdir, "surface.png"); plot = 1))

    # --- buttons and the active methods ---
    @test !studio_state().camera_locked
    studio_press!(:lock_camera)
    @test studio_state().camera_locked
    studio_press!(:lock_camera)
    @test !studio_state().camera_locked
    r = studio_set!(:methods => [:lax_friedrichs])                        # runs the simulation
    @test studio_state().drawn_methods == [:lax_friedrichs] && occursin("Simulation finished", r.status)
    @test occursin("Simulation finished", studio_press!(:run))

    # --- particles ---
    reset_plotter!()
    launch_plotter(test_particles_2d())
    s = studio_state()
    @test s.style === :particles_2d && s.axes.x === :x && s.axes.y === :y
    pts = first(values(studio_data(1).methods)).points
    @test !isempty(pts) && length(first(pts)) == 2
    @test :particles_2d in only(c for c in studio_controls() if c.name === :plot_style).choices
    studio_zoom!(2)
    @test isfile(studio_snapshot(joinpath(snapdir, "particles.png")))

    # --- titles: the values of what is not on an axis, broken into lines to fit the plot width ---
    reset_plotter!()
    launch_plotter(config)
    title = studio_state().plots[1].title
    @test title == "Cfl = 0.250 | Tag = a | Time (T) = 0.000"   # (x is on the axis)
    plot_axis() = only(b for b in manager.master_fig.content if b isa Axis)
    @test plot_axis().title[] == title
    studio_set!(:plot_width => 150)
    narrow = plot_axis().title[]
    @test occursin("\n", narrow) && replace(narrow, "\n" => " | ") == title   # (lines break only between the parts)
    @test all(l -> PDEStudio._text_width(l, plot_axis().titlefont[], plot_axis().titlesize[]) <= 150 || !occursin(" | ", l),
              split(narrow, "\n"))
    @test studio_state().plots[1].title == title                 # (the API reports it in one line)
    ax = plot_axis()
    @test PDEStudio._fit_title([("Only one part, however long it is", String[])], ax) == "Only one part, however long it is"
    # (the breaks follow the widest value of a part, so they stay while the sliders move; a value with " | " in it is
    # never split)
    tfont, tsize = ax.titlefont[], Float64(manager.ui[:axis_general][:title_size])
    short, long = "A = 1", "A = " * "9"^12
    @test PDEStudio._text_width(short * " | B = 2", tfont, tsize) <= 150 < PDEStudio._text_width(long * " | B = 2", tfont, tsize)
    @test PDEStudio._fit_title([(short, [short]), ("B = 2", String[])], ax) == "A = 1 | B = 2"
    @test PDEStudio._fit_title([(short, [short, long]), ("B = 2", String[])], ax) == "A = 1\nB = 2"
    @test PDEStudio._fit_title([("Tag = a | b", ["Tag = c"]), ("T = 0", String[])], ax) == "Tag = a | b\nT = 0"
    studio_option!(:labels, :title, "My title")
    @test plot_axis().title[] == "My title"                      # a custom title is kept as it is
    studio_option!(:labels, :title, "default")
    studio_set!(:plot_width => 500)

    # --- a relaunch with another configuration starts with its own view, the same configuration keeps it ---
    studio_set!(:cfl => 1.0)
    studio_set!(:compare_target => :time)
    studio_set!(:compare_target => :none)
    reset_plotter!()
    launch_plotter(config)
    @test only(sl for sl in studio_state().sliders if sl.name === :cfl).value == 1.0
    reset_plotter!()
    heat = test_heat_2d()
    launch_plotter(heat; style = :heatmap)
    s = studio_state()
    @test s.axes.x === :x && s.axes.y === :y && s.compare.target === :none
    @test Dict(sl.name => sl.value for sl in s.sliders) == Dict(:r => first(heat.varied[:r]), :t => 0.0)

    # --- the status line after a run: what ran, was cached or failed ---
    @test PDEStudio._run_status(nothing, 1.23, 2) == ("Simulation finished in 1.2 s (2 methods).", :ok)
    if isdefined(PDEStudioCore, :RunSummary)   # (PDEStudioCore 0.5)
        @test occursin("Simulation finished", s.status.text) && occursin(r"6 runs, \d ran, \d cached", s.status.text)
        a, b = create_param_dict(:a => 1), create_param_dict(:a => 2)
        @test PDEStudio._run_status(RunSummary(tasks = [a, b], ran = [a], cached = [b]), 1.23, 2) ==
              ("Simulation finished in 1.2 s: 2 runs, 1 ran, 1 cached.", :ok)
        msg, level = PDEStudio._run_status(RunSummary(tasks = [a, b], cached = [b], changed = [b], failed = [a => "boom"],
                                                      postprocessing_failed = [b => "late"]), 2.0, 2)
        @test level === :warn && occursin("0 ran, 1 cached, 1 failed", msg) && occursin("1 made with earlier source code", msg)
        @test occursin("1 statistics / post-processing step(s) failed", msg) && endswith(msg, "First error: boom.")
    end

    # --- binding another configuration into the open window resets the view as well, the same one keeps it ---
    reset_plotter!()
    launch_plotter(config; style = :heatmap)
    studio_set!(:cfl => 1.0)
    studio_set!(:compare_target => :methods)
    studio_press!(:lock_camera)
    set_sim_config!(heat)
    force_simulation()
    s = studio_state()
    @test s.axes.x === :x && s.axes.y === :y && s.compare.target === :none && !s.camera_locked
    @test Dict(sl.name => sl.value for sl in s.sliders) == Dict(:r => first(heat.varied[:r]), :t => 0.0)
    set_sim_config!(config)
    force_simulation()
    studio_set!(:cfl => 1.0)
    set_sim_config!(config)
    force_simulation()
    @test only(sl for sl in studio_state().sliders if sl.name === :cfl).value == 1.0
    # (a sweep changed in place is another setup)
    config.varied[:N] = [48, 64]
    reset_plotter!()
    launch_plotter(config; style = :heatmap)
    @test Dict(sl.name => sl.value for sl in studio_state().sliders) == Dict(:N => 48, :cfl => 0.25)   # (2 sliders: tag has none)
    delete!(config.varied, :N)

    # --- title breaks stay while a slider changes the extent of a titled axis (a swept end time) ---
    reset_plotter!()
    tsweep = SimulationConfig(create_param_dict(:N => 40, :c => 1.0, :T => 1.0, :cfl => 0.5, :scheme => "upwind",
                                                :sim_func_name => :solve_advection_1d),
                              create_method_dict(:fd => create_param_dict()), [:fd]; varied = create_varied_dict(:T => [1.0, 10.0]))
    launch_plotter(tsweep; style = :lines)
    tw(str) = PDEStudio._text_width(str, plot_axis().titlefont[], Float64(manager.ui[:axis_general][:title_size]))
    # (at this width the title of the run with T = 1 alone would fit in one line)
    critical = round(Int, (tw("T = 10.000 | Time (T) = 1.000") + tw("T = 10.000 | Time (T) = 10.000")) / 2)
    for width in (300, critical, 600)
        studio_set!(:plot_width => width)
        @test length(Set(count(==('\n'), (studio_set!(:T => T); plot_axis().title[])) for T in (1.0, 10.0, 1.0))) == 1
    end
    studio_set!(:plot_width => 500)
    # (a slider that shows another parameter after an edit of the sweep forgets the position of the old one)
    studio_set!(:T => 10.0)
    @test haskey(manager.slider_cache, :param_1)
    tsweep.varied[:N] = [40, 50]   # (N sorts before T: it takes the first slider)
    PDEStudio._map_parameters_to_sliders!(tsweep)
    @test !haskey(manager.slider_cache, :param_1) && manager.param_map[:param_1] === :N
    delete!(tsweep.varied, :N)
    # (also when the slider was unused in between: T removed from the sweep, then N added)
    tsweep.varied[:N] = [40, 50]
    PDEStudio._map_parameters_to_sliders!(tsweep)   # (sliders: N, T)
    manager.slider_cache[:param_2] = 10.0             # (T at its last value)
    delete!(tsweep.varied, :T)
    PDEStudio._map_parameters_to_sliders!(tsweep)   # (the second slider is unused)
    @test !haskey(manager.slider_cache, :param_2)
    tsweep.varied[:T] = [1.0, 10.0]; delete!(tsweep.varied, :N)
    PDEStudio._map_parameters_to_sliders!(tsweep)

    # --- a launch that fails (an unknown style) runs nothing and leaves no summary for the next run ---
    @test_throws ArgumentError launch_plotter(test_heat_2d(); style = :bogus)
    @test isnothing(manager.launch_run)

    # --- particles_lines joins the particles along the axis, not in storage order ---
    reset_plotter!()
    launch_plotter(SimulationConfig(create_param_dict(:n => 12, :sim_func_name => :shuffled_particle_solver),
                                    create_method_dict(:a => create_param_dict()), [:a]); style = :particles_lines)
    pts = first(values(studio_data(1).methods)).points
    @test length(pts) == 12 && issorted(first.(pts))
    studio_set!(:t => 1.0)
    @test issorted(first.(first(values(studio_data(1).methods)).points))
    @test PDEStudio._by_position([3.0, 1.0, 2.0], [30, 10, 20]) == ([1.0, 2.0, 3.0], [10, 20, 30])

    # --- statistics: dependent fields over the dimensions they keep or swept parameters; the controls say how ---
    set_stat_preset!("hyperbolic")   # (statistics over time: the errors, the mass, ...)
    reset_plotter!()
    launch_plotter(config; style = :lines)
    @test occursin("studio_set!(:x_axis => :t, :u_axis => :l1error)", only(c for c in studio_controls() if c.name === :u_axis).label)
    err = try studio_set!(:u_axis => :l1error); "" catch e; sprint(showerror, e) end
    @test occursin("u_axis has no option :l1error", err) && occursin("The statistic :l1error: plotted over :t", err)
    # (one call, in any order: the axes first, then the dependent field they offer)
    studio_set!(:u_axis => :l1error, :x_axis => :t)
    s = studio_state()
    @test s.axes.x === :t && s.axes.u === :l1error && s.plots[1].ylabel == "L1Error"
    studio_set!(:u_axis => :l1error, :x_axis => :cfl)   # (over the swept parameter, at the time of the slider)
    # (the title names the time of the statistic, not the position it doesn't keep)
    @test occursin("Time (T)", studio_state().plots[1].title) && !occursin("Position", studio_state().plots[1].title)
    # (log axes: decades with 2, 3, 5 between them, written as numbers or powers of ten; a custom format is kept)
    studio_option!(:x_axis_1d, :log_scale, true)
    ax = only(b for b in manager.master_fig.content if b isa Axis)
    @test ax.xticks[] isa PDEStudio._Log10Ticks && ax.xtickformat[] === PDEStudio._log10_labels
    @test ax.xticks[].count == 0 && ax.xticks[].horizontal && !isempty(ax.xaxis.tickvalues[])
    studio_option!(:x_axis_1d, :tick_count, 3)   # (at most that many on a log axis)
    @test ax.xticks[].count == 3 && length(ax.xaxis.tickvalues[]) <= 3
    studio_option!(:x_axis_1d, :tick_count, 0)
    studio_option!(:x_axis_1d, :tick_format, "{:.2f}")
    @test ax.xtickformat[] == "{:.2f}" && ax.xticks[] isa PDEStudio._Log10Ticks
    studio_option!(:x_axis_1d, :tick_format, "default")
    @test ax.xtickformat[] === PDEStudio._log10_labels
    studio_option!(:x_axis_1d, :log_scale, false)
    @test !(ax.xticks[] isa PDEStudio._Log10Ticks) && ax.xtickformat[] === Makie.automatic
    @test PDEStudio._log10_labels([0.002, 0.005, 0.01, 20.0, 50000.0]) == ["0.002", "0.005", "0.01", "20", "50000"]
    @test all(l -> l isa Makie.RichText, PDEStudio._log10_labels([1e-6, 2e-6, 1e-3]))
    @test PDEStudio._power_parts.((1e-6, 2e-6, 2.5e7, 9.999e-3, 1.0)) == (("1", -6), ("2", -6), ("2.5", 7), ("1", -2), ("1", 0))
    @test PDEStudio._log10_ticks(100.0, 1000.0) == [100.0, 200.0, 300.0, 500.0, 1000.0]
    @test PDEStudio._log10_ticks(0.25, 1.0) == [0.3, 0.5, 1.0] && length(PDEStudio._log10_ticks(1e-6, 1.0)) == 7
    @test PDEStudio._log10_ticks(150.0, 180.0) == [150.0, 160.0, 180.0] && isempty(PDEStudio._log10_ticks(-1.0, 1.0))
    # (as many as fit: on a narrow axis decades, or every k-th decade, instead of 1-2-5 labels that overlap)
    fits(px) = ts -> PDEStudio._log_labels_fit(ts, 1e-6, 1e-3, px, true, 14.0)
    @test length(PDEStudio._log10_ticks(1e-6, 1e-3; fits = fits(2000.0))) == 10   # (1-2-5)
    @test PDEStudio._log10_ticks(1e-6, 1e-3; fits = fits(200.0)) == [1e-6, 1e-5, 1e-4, 1e-3]
    @test PDEStudio._log10_ticks(1e-6, 1e-3; fits = fits(60.0)) == [1e-6, 1e-3]   # (multiples of 3)
    @test PDEStudio._log10_ticks(1e-6, 1e-3; max_ticks = 4) == [1e-6, 1e-5, 1e-4, 1e-3]
    @test PDEStudio._log_labels_fit([1e-6, 2e-6], 1e-6, 1e-3, 0.0, true, 14.0)   # (no size yet)
    @test !PDEStudio._log_labels_fit([1e-6, 2e-6, 5e-6], 1e-6, 1e-3, 30.0, false, 14.0)
    @test studio_state().axes.x === :cfl && length(first(values(studio_data(1).methods)).x) == 4
    # (local log-log slopes over the swept parameter, and the plotted numbers as a table)
    rates = studio_rates()
    @test sort!(collect(keys(rates))) == sort!(collect(keys(studio_data(1).methods))) && all(r -> length(r) == 3, values(rates))
    @test PDEStudio._loglog_slopes([1.0, 2.0, 4.0], [1.0, 0.25, 0.0625]) ≈ [-2.0, -2.0]
    @test isnan(only(PDEStudio._loglog_slopes([1.0, 2.0], [1.0, 0.0])))
    tdir = mktempdir()
    md = read(studio_export_data(joinpath(tdir, "t.md")), String)
    @test occursin("| Cfl | ", md) && occursin("| slope", md) && count("\n| 0.", md) + count("\n| 1 ", md) == 4
    csv = readlines(studio_export_data(joinpath(tdir, "t.csv")))
    @test csv[1] == "plot,title,series,x,u,slope" && length(csv) == 1 + 4 * length(rates)
    sio = IOBuffer(); describe_studio(sio)
    @test occursin("log-log slopes", String(take!(sio)))
    @test_throws ArgumentError studio_export_data(joinpath(tdir, "x.csv"); plot = 9)
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    # (2D styles: the hint switches to a 1D style, and following it works)
    studio_set!(:plot_style => :heatmap)
    hint = only(c for c in studio_controls() if c.name === :u_axis).label
    @test occursin("studio_set!(:plot_style => :lines, :x_axis => :t, :u_axis => :l1error)", hint)
    studio_set!(:plot_style => :lines, :x_axis => :t, :u_axis => :l1error)
    @test studio_state().axes.u === :l1error
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    # (particle styles point to the grid styles)
    reset_plotter!()
    launch_plotter(test_particles_2d())
    @test occursin("in a 1D grid style", only(c for c in studio_controls() if c.name === :u_axis).label)

    # --- a comparison of some components; reference slopes next to the curve they match ---
    vec_config = SimulationConfig(create_param_dict(:N => 16, :sim_func_name => :vector_solver_1d), create_method_dict(), Symbol[];
                                  varied = create_varied_dict(:N => [16, 32, 64]))
    reset_plotter!()
    launch_plotter(vec_config)
    studio_set!(:compare_target => :component, :compare_values => [3, 1])
    @test [p.title for p in studio_state().plots] == ["Component 3", "Component 1"]
    @test manager.compare_state[4] == [3, 1]
    studio_set!(:compare_target => :none)
    ax = Axis(Figure()[1, 1]; xscale = log10, yscale = log10)
    curves = [[(x, 2.0 * x^-1.0) for x in (10.0, 100.0, 1000.0)], [(x, 0.5 * x^-2.0) for x in (10.0, 100.0, 1000.0)]]
    limits!(ax, 5.0, 2000.0, 1e-8, 10.0)
    drawn = PDEStudio.plot_reference_lines!(ax, [-2, -1]; label = "Test Slopes", curves = curves)
    texts = filter(d -> d isa Makie.Text, drawn)
    @test length(drawn) == 4 && [only(t.text[]) for t in texts] == ["slope −2", "slope −1"]
    pts2, pts1 = drawn[1][1][], drawn[2][1][]
    @test pts2[1][2] ≈ 0.25 * 10.0^-2 rtol = 1e-4   # (half of the curve it matches)
    @test pts1[1][2] ≈ 1.0 * 10.0^-1 rtol = 1e-4
    @test PDEStudio._loglog_slope(curves[2]) ≈ -2 && PDEStudio._fmt_exponent(1.5) == "1.5"
    @test PDEStudio.delete_plots_by_label!(ax, "Test Slopes") && length(PDEStudio.plot_reference_lines!(ax, [1])) == 1   # (no data: from a corner)
    # (slopes on one curve: the labels keep apart)
    placed = NTuple{4, Float64}[]
    xs = 10 .^ range(1, 3, length = 50)
    for (k, p) in enumerate((-1, -2, -3))
        PDEStudio._slope_label_place(ax, xs, 1e-3 .* 0.5^k .* (xs ./ 10) .^ p, true, 8, placed)
    end
    apart(a, b) = a[2] <= b[1] || b[2] <= a[1] || a[4] <= b[3] || b[4] <= a[3]
    @test length(placed) == 3 && all(apart(placed[i], placed[j]) for i in 1:3 for j in i + 1:3)
    @test PDEStudio._slope_label_place(ax, xs, 1e-3 .* (xs ./ 10) .^ -1, true, 8, NTuple{4, Float64}[]) == (25, true)   # (alone: the middle, below)
    # (references of 1-D data: 1000 points in space unless a resolution is set)
    @test PDEStudio.build_res_tuple([:x, :t]; is_ref = true) == (1000, 100)
    @test PDEStudio.build_res_tuple([:x, :y, :t]; is_ref = true) == (200, 200, 100)
    set_resolution!(:x, 300; is_ref = true)
    @test PDEStudio.build_res_tuple([:x, :t]; is_ref = true) == (300, 100)
    delete!(manager.resolution_ref, :x)
    # (a joint sweep of several parameters, `joint_sweep`, is shown over its first parameter)
    @test PDEStudio._shown_sweep_values(Symbol("N&cfl"), Any[(32, 0.8), (64, 0.4)]) == [32, 64]
    @test PDEStudio._shown_sweep_values(Symbol("N&cfl"), Any[(32, 0.8), (32, 0.4)]) == Any[(32, 0.8), (32, 0.4)]   # (not distinct)
    @test PDEStudio._shown_sweep_values(:N, Any[(32, 0.8)]) == Any[(32, 0.8)]
    @test PDEStudio.frontend_key(Symbol("Grid_Ns__1&IC_cell")) == "Grid Ns[1]"
    if isdefined(PDEStudioCore, :joint_sweep)   # (PDEStudioCore 0.6.2)
        jbase = test_advection_1d()
        joint_config = SimulationConfig(jbase.shared, jbase.methods, [:upwind, :lax_wendroff];
                                        varied = create_varied_dict(PDEStudioCore.joint_sweep(:N => [32, 64, 128], :cfl => [0.8, 0.6, 0.4])),
                                        reference = jbase.reference)
        reset_plotter!()
        launch_plotter(joint_config)
        studio_set!(:N => 64)   # (by its first parameter)
        @test occursin("N = 64", studio_state().plots[1].title)
        studio_set!(:x_axis => Symbol("N&cfl"), :u_axis => :l1error, :t => 1.0)
        @test studio_data(1).methods[:upwind].x == [32, 64, 128] && studio_state().plots[1].xlabel == "N"
        studio_set!(:x_axis => :N)   # (menus also take the first parameter)
        @test studio_state().axes.x === Symbol("N&cfl")
        studio_set!(:x_axis => :x, :u_axis => :Solution, :N => 64)
        @test occursin("N = 64, Cfl = 0.600", studio_state().plots[1].title)   # (every parameter of the joint sweep)
        studio_set!(:compare_target => :N, :compare_values => [32, 128])
        @test [p.title for p in studio_state().plots] == ["N = 32, Cfl = 0.8", "N = 128, Cfl = 0.4"]
        launch_plotter(joint_config)   # (the same sweep: the values compared stay)
        @test manager.widgets[:compare_values].selection[] == "32, 128"
        other = deepcopy(joint_config)
        other.varied = create_varied_dict(PDEStudioCore.joint_sweep(:N => [40, 80], :cfl => [0.5, 0.25]))
        launch_plotter(other)          # (other values: all of them, the old ones may not exist)
        @test manager.widgets[:compare_values].selection[] == "all" && manager.layout_cache[:compare_values] == "all"
        @test [p.title for p in studio_state().plots] == ["N = 40, Cfl = 0.5", "N = 80, Cfl = 0.25"]
        studio_set!(:compare_target => :none)
    end
    # (statistics of references: the post-processor's fields and registered fields; errors need a reference)
    base = test_advection_1d()
    post_config = SimulationConfig(base.shared, base.methods, [:upwind, :exact]; varied = base.varied,
                                   reference = base.reference, postprocess = :double_post)
    reset_plotter!()
    launch_plotter(post_config)
    studio_set!(:u_axis => :double)
    @test sort!(collect(keys(studio_data(1).methods))) == [:exact, :upwind]
    ref = PDEStudio._get_first_valid(manager.plot_data[][:exact])
    @test haskey(ref.stats, :double) && !haskey(ref.stats, :pointwise_diff)
    @test PDEStudio._reference_stats!(ref, failing_post, :failing_post) === ref   # (a failure is reported, once)
    @test_logs PDEStudio._reference_stats!(ref, failing_post, :failing_post)

    # --- a slider the comparison held can be set in the same call that ends the comparison ---
    reset_plotter!()
    launch_plotter(config)
    studio_set!(:compare_target => :cfl)
    r = studio_set!(:cfl => 0.75, :compare_target => :none)
    @test r.values[:cfl] == 0.75 && studio_state().compare.target === :none
    # (a slider the same call puts into the comparison or on an axis is left as it is, and the status says so)
    r = studio_set!(:cfl => 1.0, :compare_target => :cfl)
    @test studio_state().compare.target === :cfl && occursin("not set: :cfl", r.status)
    studio_set!(:compare_target => :none)
    r = studio_set!(:t => 1.0, :plot_style => :heatmap, :x_axis => :x, :y_axis => :t)
    @test studio_state().axes.y === :t && occursin("not set: :t", r.status)
    studio_set!(:plot_style => :lines, :x_axis => :x)
    # --- the values a comparison shows (Compare Values), the axis labels of a grid once per row and column ---
    r = studio_set!(:compare_target => :cfl, :compare_values => [1.0, 0.25])
    @test [p.title for p in studio_state().plots] == ["Cfl = 1.0", "Cfl = 0.25"] && r.values[:compare_values] == "1.0, 0.25"
    @test manager.layout_cache[:compare_values] == "1.0, 0.25"   # (a layout option: presets and CSV files keep it)
    r = studio_set!(:compare_values => "0.7, nope")               # (the nearest value; unknown entries are reported)
    @test [p.title for p in studio_state().plots] == ["Cfl = 0.75"] && occursin("no match for \"nope\"", r.status)
    studio_set!(:compare_target => :methods, :compare_values => [:lax_friedrichs])
    @test [p.title for p in studio_state().plots] == ["lax_friedrichs"]
    @test only(PDEStudio._subplot_methods(true, 1)) === :lax_friedrichs
    studio_set!(:compare_values => :all, :compare_columns => 1)
    axs = PDEStudio._plot_axes()
    @test length(axs) == 2 && [(a.xlabelvisible[], a.ylabelvisible[]) for a in axs] == [(false, true), (true, true)]
    studio_set!(:compare_columns => 2)
    @test [(a.xlabelvisible[], a.ylabelvisible[]) for a in PDEStudio._plot_axes()] == [(true, true), (true, false)]
    @test all(p -> p.ylabel == "Solution", studio_state().plots)   # (hidden, not removed)
    @test_throws ArgumentError studio_set!(:compare_values => Int[])
    @test PDEStudio._values_text(" 1e-5 ;0.001,, ") == "1e-5, 0.001" && PDEStudio._values_text(" ALL ") == "all"
    @test PDEStudio._compare_selection("3, 1, 3", collect(1:4), :components) == [3, 1]
    @test PDEStudio._compare_selection("5", collect(1:4), :components) == 1:4   # (nothing matches: all)
    @test PDEStudio._compare_selection("b, 1", ["a", "b"], :names) == [2, 1]
    studio_set!(:compare_target => :none)
    # --- lines over a swept parameter or time (Lines, Line Values): one per method and value, labelled ---
    studio_set!(:x_axis => :x, :u_axis => :Solution, :line_target => :cfl)
    @test manager.line_state[1] === :cfl && length(manager.series) == 8   # (2 methods × 4 values)
    @test sort!(collect(keys(studio_data(1).methods))) == sort(manager.series)
    @test PDEStudio.frontend_key(manager.series[1]) == "upwind, Cfl = 0.25"
    @test !occursin("Cfl", studio_state().plots[1].title)                 # (the lines name it)
    @test !(:cfl in [c.name for c in studio_controls() if c.kind === :slider])   # (its slider is off)
    labels = PDEStudio._collect_legend_elements(manager.ui[:plot_style])[2]
    @test labels == [PDEStudio.frontend_key(k) for k in manager.series]
    studio_set!(:line_values => [1.0, 0.25], :methods => [:upwind])
    @test [PDEStudio.frontend_key(k) for k in manager.series] == ["Cfl = 1.0", "Cfl = 0.25"]
    studio_set!(:line_target => :time, :line_values => [0.0, 2.0])
    @test length(manager.series) == 2 && startswith(PDEStudio.frontend_key(manager.series[1]), "Time (T) = 0")
    studio_set!(:line_target => :methods, :methods => [:upwind, :lax_friedrichs])
    @test isempty(manager.series) && isnothing(manager.line_state[2])
    @test sort!(collect(keys(studio_data(1).methods))) == [:lax_friedrichs, :upwind]
    # --- no-compute mode: only stored runs are shown, the missing ones are listed (set_compute! / compute = false) ---
    old_path = get_save_path()
    set_save_path!(mktempdir())
    try
        n_runs = length(generate_tasks(config))
        launch_plotter(config; compute = false)
        s = studio_state()
        @test length(s.missing_runs) == n_runs && occursin("Not computed", s.status.text) && s.status.level === :warn
        @test isempty(filter(f -> endswith(f, ".jld2"), readdir(joinpath(get_save_path(), "data"); join = false) |> x -> x)) ||
              !isdir(joinpath(get_save_path(), "data"))   # (nothing was written)
        sio = IOBuffer(); describe_studio(sio)
        @test occursin("Missing runs (not computed", String(take!(sio)))
        set_compute!(true)
        studio_press!(:run)
        @test isempty(studio_state().missing_runs) && occursin("$n_runs ran", studio_state().status.text)
        # (an export records the save path and the run files; loading it elsewhere names the missing ones)
        csv = last(studio_export("nocompute"))
        meta = PDEStudio._read_csv(csv)[1]["Metadata"]["General"]
        @test meta["save_path"] == get_save_path() && length(meta["run_files"]) == n_runs
        set_save_path!(mktempdir())
        set_compute!(false)
        PDEStudio.load_and_apply_csv!(csv)
        @test occursin("$n_runs of the $n_runs run files", manager.source_note)
    finally
        set_compute!(true)
        set_save_path!(old_path)
    end
    reset_plotter!()
    launch_plotter(config)
    # --- names of swept values (set_value_label!): titles, compared subplots, lines, the slider label, exports ---
    set_value_label!(:cfl, 0.25 => "small", 1.0 => "unit")
    studio_set!(:x_axis => :x, :u_axis => :Solution, :cfl => 0.25)
    @test occursin("small", studio_state().plots[1].title) && !occursin("Cfl = 0.25", studio_state().plots[1].title)
    @test only(s for s in studio_state().sliders if s.name === :cfl).shown == "small"
    studio_set!(:compare_target => :cfl, :compare_values => [1.0, 0.5])
    @test [p.title for p in studio_state().plots] == ["unit", "Cfl = 0.5"]
    studio_set!(:compare_target => :none, :compare_values => :all, :line_target => :cfl, :line_values => [0.25], :methods => [:upwind])
    @test PDEStudio.frontend_key(only(manager.series)) == "small"
    studio_set!(:line_target => :methods, :methods => [:upwind, :lax_friedrichs])
    rows = PDEStudio._CSVRows(); PDEStudio._add_scene_rows!(rows)
    vpath = joinpath(mktempdir(), "vl.csv"); PDEStudio._write_rows(vpath, rows)
    set_value_label!(:cfl)
    @test isempty(manager.value_labels)
    PDEStudio.load_and_apply_csv!(vpath)
    @test manager.value_labels[:cfl] == Dict{Any, String}(0.25 => "small", 1.0 => "unit")
    set_value_label!(:cfl)
    # the same from the window: UI → Labels → Swept Values lists every swept value, `parameter = value`
    value_keys = PDEStudio._editor_keys(:labels, :values)
    @test Pair{Symbol, Any}(:cfl, 0.25) in value_keys && Pair{Symbol, Any}(:tag, "a") in value_keys && all(k -> k isa Pair, value_keys)
    @test PDEStudio._key_label(:labels, :values, :cfl => 0.25) == "Cfl = 0.250"
    tb = manager.widgets[:editor_row_1_text]
    studio_set!(:cfl => 0.25)
    PDEStudio._apply_editor_input!(:labels, :values, Pair{Symbol, Any}(:cfl, 0.25), PDEStudio._editor_target(:labels, :values), "small", tb)
    @test manager.value_labels[:cfl] == Dict{Any, String}(0.25 => "small")
    @test occursin("small", studio_state().plots[1].title) && only(s for s in studio_state().sliders if s.name === :cfl).shown == "small"
    @test PDEStudio._editor_target(:labels, :values)[:cfl => 0.25] == "small"
    PDEStudio._apply_editor_input!(:labels, :values, Pair{Symbol, Any}(:cfl, 0.25), PDEStudio._editor_target(:labels, :values), "default", tb)
    @test isempty(manager.value_labels) && occursin("Cfl = 0.25", studio_state().plots[1].title)
    # --- a reversed axis; a method without markers (:none) ---
    studio_set!(:plot_style => :scatter_lines, :x_axis => :x, :u_axis => :Solution)
    studio_option!(:x_axis_1d, :reversed, true)
    @test only(PDEStudio._plot_axes()).xreversed[] === true
    studio_option!(:x_axis_1d, :reversed, false)
    @test only(PDEStudio._plot_axes()).xreversed[] === false
    old_markers = copy(manager.ui[:plot_style][:markers])
    studio_option!(:plot_style, :markers, Any[:none, :rect])
    sizes = [manager.caches[1][m].primitives[:scatter_lines].markersize[] for m in manager.methods[]]
    @test sizes[1] == 0 && sizes[2] > 0
    legend = PDEStudio._collect_legend_elements(manager.ui[:plot_style])[1]
    @test !any(e -> e isa Makie.MarkerElement, legend[1]) && any(e -> e isa Makie.MarkerElement, legend[2])
    @test PDEStudio._no_marker(' ') && PDEStudio._no_marker(nothing) && !PDEStudio._no_marker(:circle)
    studio_option!(:plot_style, :markers, old_markers)
    studio_set!(:plot_style => :lines)
    # --- the difference to the reference as a field (set_error_field!) ---
    set_error_field!(true)
    try
        reset_plotter!()
        launch_plotter(test_advection_1d())
        studio_set!(:methods => [:upwind, :lax_wendroff])
        studio_set!(:u_axis => :reference_error, :t => 1.0)
        errs = Dict(m => maximum(abs.(first.(v.u))) for (m, v) in studio_data(1).methods)
        @test 0 < errs[:lax_wendroff] < errs[:upwind] < 1 && studio_state().plots[1].ylabel == "u − u_ref"
    finally
        set_error_field!(false)
    end
    reset_plotter!()
    launch_plotter(config)
    # --- Compare: fields (one subplot per dependent field, each with its own y label and range) ---
    studio_set!(:u_axis => :l1error, :x_axis => :cfl)
    studio_set!(:compare_target => :fields, :compare_values => [:l1error, "L2Error"], :compare_columns => 2)
    ps = studio_state().plots
    @test [(p.title, p.ylabel) for p in ps] == [("L1Error", "L1Error"), ("L2Error", "L2Error")]
    @test all(a -> a.ylabelvisible[], PDEStudio._plot_axes())   # (another field per subplot: every y label)
    @test manager.compare_state[4] == [:l1error, :l2error] && studio_data(2).variables.u === :l1error   # (the menu keeps its field)
    studio_set!(:compare_target => :none, :compare_values => :all)
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    # --- data from outside as External Series (studio_add_series!, UI → External Series) ---
    n_series(ax) = count(p -> haskey(p, :label) && p.label[] == "External Series", ax.scene.plots)
    @test studio_add_series!("paper", [0.1, 0.2, 0.5], [2.0, 2.5, 2.2]) == 1
    @test manager.ui[:series][:x_axis] === :x && manager.ui[:series][:y_axis] === :Solution
    @test n_series(first(PDEStudio._plot_axes())) == 1
    @test last(PDEStudio._collect_legend_elements(manager.ui[:plot_style])[2]) == "paper"
    studio_set!(:u_axis => :l1error, :x_axis => :t)                        # other axes: the series are hidden
    @test n_series(first(PDEStudio._plot_axes())) == 0 && !("paper" in PDEStudio._collect_legend_elements(manager.ui[:plot_style])[2])
    studio_set!(:x_axis => :x, :u_axis => :Solution)                      # and back
    @test n_series(first(PDEStudio._plot_axes())) == 1
    @test_throws ArgumentError studio_add_series!("bad", [1.0], [1.0, 2.0])
    @test_throws ArgumentError studio_option!(:series, :data, Dict("x" => [(1.0, NaN)]))
    studio_option!(:series, :visible, false)
    @test n_series(first(PDEStudio._plot_axes())) == 0
    studio_option!(:series, :visible, true)
    studio_clear_series!()
    @test n_series(first(PDEStudio._plot_axes())) == 0 && isempty(manager.ui[:series][:data])
    # in a 2D plot the second coordinate is the y variable: a curve over the heatmap
    studio_set!(:plot_style => :heatmap, :x_axis => :x, :y_axis => :t)
    @test studio_add_series!("front", [0.0, 3.0, 6.0], [0.0, 1.0, 2.0]) == 1
    @test manager.ui[:series][:x_axis] === :x && manager.ui[:series][:y_axis] === :t
    @test n_series(first(PDEStudio._plot_axes())) == 1
    studio_set!(:plot_style => :lines, :x_axis => :x, :y_axis => :none, :u_axis => :Solution)   # 1D: other vertical variable
    @test n_series(first(PDEStudio._plot_axes())) == 0
    studio_set!(:plot_style => :heatmap, :x_axis => :x, :y_axis => :t)                            # back: shown again
    @test n_series(first(PDEStudio._plot_axes())) == 1
    studio_clear_series!()
    studio_set!(:plot_style => :lines, :x_axis => :x, :y_axis => :none, :u_axis => :Solution)
    # --- a zoom inset (studio_inset!), drawn again with every update and by exports ---
    @test studio_inset!((0.1, 0.3), (2.0, 3.0); position = :lt, size = 0.3) == 1
    insets = manager.inset_axes[objectid(PDEStudio._plot_layout())]   # (the window's; exports have their own)
    @test length(insets) == 1 && only(insets).finallimits[].origin[1] ≈ 0.1
    @test count(p -> haskey(p, :label) && p.label[] == "Inset Box", first(PDEStudio._plot_axes()).scene.plots) == 1
    @test_throws ArgumentError studio_inset!((0.3, 0.1), (2.0, 3.0))
    @test_throws ArgumentError studio_inset!((0.1, 0.3), (2.0, 3.0); position = :middle)
    @test isfile(first(studio_export(joinpath(mktempdir(), "inset"); formats = [:png])))
    studio_clear_insets!()
    @test !haskey(manager.inset_axes, objectid(PDEStudio._plot_layout())) && isempty(manager.ui[:inset][:more_insets])
    # (every name is checked before anything is set or run)
    active, plot_flag = copy(manager.active_config.defaults), manager.flags[:Plot][]
    @test_throws ArgumentError studio_set!(:methods => [:upwind], :cfll => 1.0)
    @test manager.active_config.defaults == active
    @test_throws ArgumentError studio_set!(:x_axis => :t, :bogus => 1)
    @test studio_state().axes.x === :x && manager.flags[:Plot][] == plot_flag
    @test_throws ArgumentError studio_set!(:x_axis => :t, :cfl => 7.0)   # (so are the values of usable sliders)
    @test studio_state().axes.x === :x && manager.flags[:Plot][] == plot_flag

    # --- names and numbers: tuple entries, capitals as written, small values ---
    @test PDEStudio.frontend_key.((:Grid_Ns__1, :PDE_tau, :Ns__all, :l1error, :cfl)) ==
          ("Grid Ns[1]", "PDE Tau", "Ns (all)", "L1Error", "Cfl")
    @test PDEStudio._fmt_value.((1e-5, 0.0015, 0.002, 0.0125, 0.013, 0.25, 0.0, 2.5e6, 3, 1.5e-12, 3e100)) ==
          ("1e-5", "0.0015", "0.002", "0.0125", "0.013", "0.250", "0.000", "2.5e6", "3", "1.5e-12", "3e100")
    @test PDEStudio._fmt_compare.((1e-5, 1.5e-7, 2.5e6, 0.0001, 0.001, 1.0, 0.123456, -2e-5, 0.0, 4)) ==
          ("1e-5", "1.5e-7", "2.5e6", "1e-4", "0.001", "1.0", "0.1235", "-2e-5", "0.0", "4")
    # (tuples by their elements; one notation for the values of a set)
    @test PDEStudio._fmt_value.(((0.2,), (0.1, 2.0), [1, 2])) == ("0.200", "(0.100, 2.000)", "(1, 2)")
    @test PDEStudio._fmt_compare((0.2,)) == "0.2" && PDEStudio._fmt_value(0.5; sci = true) == "5e-1"
    vals = [1e-2, 1e-3, 1e-4, 1e-5]
    @test PDEStudio._fmt_compare.(vals; sci = PDEStudio._sci_set(vals)) == ["1e-2", "1e-3", "1e-4", "1e-5"]
    @test !PDEStudio._sci_set([0.25, 0.5, (0.2,)]) && PDEStudio._sci_set([(0.1, 1e-6)])

    # --- long method names in the titles of compared methods are broken into lines to fit the plot ---
    long = SimulationConfig(create_param_dict(:N => 32, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                            create_method_dict(:upwind_first_order_scheme_without_limiter => create_param_dict(:scheme => "upwind"),
                                               :upwind_first_order_scheme_with_limiter => create_param_dict(:scheme => "upwind"),
                                               :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")))
    reset_plotter!()
    launch_plotter(long; style = :lines)
    studio_set!(:compare_target => :methods, :plot_width => 300)
    drawn = [b.title[] for b in manager.master_fig.content if b isa Axis]
    @test "upwind_first_order_scheme_without_limiter" in [p.title for p in studio_state().plots]   # (the API: one line)
    @test sort(drawn) == ["lax_friedrichs", "…with_limiter", "…without_limiter"]   # (their shared start is left out)
    wrapped = PDEStudio._fit_label("a_long_method_name_on_two_lines", first(b for b in manager.master_fig.content if b isa Axis))
    @test occursin("\n", wrapped) && replace(wrapped, "\n" => "") == "a_long_method_name_on_two_lines"
    ax1 = first(b for b in manager.master_fig.content if b isa Axis)
    @test occursin('…', PDEStudio._fit_label("x" ^ 200, ax1)) && !occursin("\n", PDEStudio._fit_label("x" ^ 200, ax1))
    studio_set!(:plot_width => 60)   # (very narrow: at most two lines)
    @test count(==('\n'), PDEStudio._fit_label("upwind_first_order_scheme_without_limiter", ax1)) <= 1
    studio_set!(:plot_width => 150)   # (shortened in the middle: compared methods stay distinct)
    @test allunique([b.title[] for b in manager.master_fig.content if b isa Axis])
    # (3D axes: one line, shortened)
    studio_set!(:plot_style => :heatmap_surface, :plot_width => 300)
    drawn3 = [b.title[] for b in manager.master_fig.content if b isa Axis3]
    @test length(drawn3) == 3 && !any(t -> occursin("\n", t), drawn3) && any(t -> occursin("…", t), drawn3) && allunique(drawn3)
    studio_set!(:plot_style => :lines, :plot_width => 500, :compare_target => :none)
    # (a custom title with line breaks is reported in one line)
    studio_option!(:labels, :title, "a\nb")
    @test studio_state().plots[1].title == "a | b"
    studio_option!(:labels, :title, "default")

    reset_plotter!()
end

ingroup("agent") && @testset "Review fixes 2026-11-12 (headless)" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    shared = create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d)
    methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                 :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))

    # 1. The studio works on a copy of the configuration
    cfg = SimulationConfig(shared, methods, [:upwind, :lax_friedrichs]; reference = :exact_advection_factory)
    launch_plotter(cfg)
    @test manager.active_config !== cfg
    studio_set!(:methods => :upwind)
    @test manager.active_config.defaults == [:upwind] && cfg.defaults == [:upwind, :lax_friedrichs]

    # 2. A reference method first in the plot data does not hide the statistics
    @test PDEStudio._primary_sweep(Dict(:analytic => :A, :upwind => :B)) === :B   # whatever the Dict order
    @test PDEStudio._primary_sweep(Dict(:analytic => :A)) === :A
    cfg2 = SimulationConfig(shared, create_method_dict(:analytic => create_param_dict(), :upwind => methods[:upwind]),
                            [:analytic, :upwind]; reference = :exact_advection_factory)
    launch_plotter(cfg2)
    @test Set(keys(manager.plot_data[])) == Set([:analytic, :upwind])
    studio_set!(:x_axis => :t, :u_axis => :l1error)   # threw when the reference came first in the plot data
    @test studio_state().axes.u === :l1error

    # 3. A configuration without methods runs and is drawn (the shared parameters as one pseudo-method)
    launch_plotter(SimulationConfig(shared))
    s = studio_state()
    @test s.status.level === :ok && s.config.active_methods == [PDEStudio.DEFAULT_METHOD]
    @test collect(keys(studio_data(1).methods)) == [PDEStudio.DEFAULT_METHOD]
    @test does_sim_data_exist(shared)                 # the same data as a method-less run of PDEStudioCore
    @test studio_set!(:methods => PDEStudio.DEFAULT_METHOD).status isa String

    # 4. Resetting the manager closes an open window first
    launch_plotter(cfg)
    @test manager.is_open
    reset_manager!()
    @test !manager.is_open && isnothing(manager.master_fig) && isempty(manager.widgets)
    @test isnothing(manager.animation_timer[]) && !manager.is_animating[]

    # 5. Display resolutions are limited in total, not only per axis
    for d in (:x, :t); set_resolution!(d, 100_000); end
    @test_throws ArgumentError PDEStudio.build_res_tuple((:x, :t))   # 10^10 points
    @test PDEStudio.build_res_tuple((:x,)) == (100_000,)
    for d in (:x, :t); set_resolution!(d, PDEStudio._default_resolution(d, false)); end

    # 6. Preset names stay in the preset folder
    @test PDEStudio._preset_symbol("../evil") === :_evil && PDEStudio._preset_symbol("a/b c") === :a_b_c
    parent = mktempdir(); pdir = joinpath(parent, "Presets"); mkpath(pdir)
    write(joinpath(parent, "x.csv"), ""); write(joinpath(pdir, "y.csv"), "")
    @test isnothing(PDEStudio._preset_file(pdir, "../x"))
    @test PDEStudio._preset_file(pdir, "y") == joinpath(pdir, "y.csv")

    # 7. Colour ranges must be ordered and finite
    @test isnothing(PDEStudio._invalid_ui_reason(:color_range, [0.0, 1.0])) && isnothing(PDEStudio._invalid_ui_reason(:color_range, Any[]))
    for bad in ([1.0, 0.0], [1.0, 1.0], [NaN, 1.0], [0.0, Inf])
        @test !isnothing(PDEStudio._invalid_ui_reason(:color_range, bad))
    end

    # 8. CSV values keep their types: missing, empty strings inside containers, Float32 (other integer types than `Int`
    #    are no parameter values of PDEStudioCore)
    for v in (missing, ["", "x"], 1.5f0, (1.5f0, "a"), Float16(2))
        back = PDEStudio._parse_csv_value(val2str(PDEStudio._csv_text(v)))
        @test isequal(back, v) && typeof(back) == typeof(v)
    end

    # 9. Uploads over the size limit are refused by the server as well
    launch_plotter(cfg)
    @test isnothing(PDEStudio.receive_upload!(["big.csv" => zeros(UInt8, PDEStudio.MAX_UPLOAD_BYTES + 1)]))
    @test occursin("exceeds", studio_state().status.text)

    # 10. The load confirmation covers the code an export runs: the content of its blueprint
    edir, sdir = mktempdir(), mktempdir()
    write(joinpath(sdir, "solver_cfg.jl"), "SimulationConfig(create_param_dict(:N => 8, :sim_func_name => :advection_solver_1d), " *
                                           "create_method_dict(:m => create_param_dict()), [:m])\n")
    PDEStudio.load_config_file!(joinpath(sdir, "solver_cfg.jl"))
    @test PDEStudio.save_params_to_csv("export", edir, Dict("Save Type" => "test"))
    csv = joinpath(edir, "export.csv")
    folder = PDEStudio._read_csv(csv)[2]["Metadata"]["General"]["blueprint"]
    key1 = PDEStudio._load_key(csv)
    @test PDEStudio._load_key(csv) == key1 && PDEStudio._load_runs_code(csv)
    # (a blueprint that was changed has no key of its own: it can't be loaded at all)
    write(joinpath(edir, folder, "solver_cfg.jl"), "error(\"changed\")\n")
    @test PDEStudio._load_key(csv) != key1 && !PDEStudio._code_confirmed(csv)
    @test_throws ArgumentError PDEStudio.load_and_apply_csv!(csv)
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: loading and binding configurations (headless)" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    # what an export shows: style, axes, comparison, lines, sliders and the plotted values
    view(s = studio_state()) = (style = s.style, axes = s.axes, compare = s.compare, lines = manager.line_state[[1, 3]],
                                sliders = [(sl.name, round(sl.value; digits = 6)) for sl in s.sliders],
                                values = [p.value_ranges for p in s.plots])

    # 1. An export loaded into a studio that shows another configuration comes back as exported (the axis menus of the
    #    shown data don't offer its choices: they wait for the data of the loaded configuration)
    exports = Pair{Any, Any}[]
    launch_plotter(test_heat_2d(); style = :heatmap)                   # a heatmap over x and y (1D data shows x, t)
    studio_set!(:r => 0.25, :t => 0.01)
    push!(exports, view() => studio_export("hm"; formats = [:png])[end])
    advN = SimulationConfig(create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                            create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                            varied = create_varied_dict(:N => [20, 40, 80]), reference = :exact_advection_factory)
    launch_plotter(advN; style = :lines)
    studio_set!(:x_axis => :N, :u_axis => :l1error)                      # a statistic over a swept parameter
    push!(exports, view() => studio_export("over_N"; formats = [:png])[end])
    launch_plotter(test_advection_1d(); style = :lines)
    studio_set!(:x_axis => :cfl, :t => 0.5)                               # over a swept parameter
    push!(exports, view() => studio_export("over_cfl"; formats = [:png])[end])
    studio_set!(:x_axis => :x)
    studio_set!(:line_target => :cfl); studio_set!(:line_values => "0.25, 0.75")   # lines over a swept parameter
    push!(exports, view() => studio_export("lines_cfl"; formats = [:png])[end])
    studio_set!(:line_target => :methods)
    studio_set!(:compare_target => :cfl); studio_set!(:compare_values => "0.5, 1.0")
    push!(exports, view() => studio_export("compare_cfl"; formats = [:png])[end])
    for (exported, csv) in exports, shown in (test_heat_1d, test_burgers_1d)
        reset_plotter!()
        launch_plotter(shown(); style = :lines)
        set_sim_config!(csv)
        studio_press!(:run)
        @test view() == exported
        @test isempty(manager.pending_menus)
    end
    # (the empty studio and a second load of the same file stay right)
    reset_plotter!(); reset_manager!(); set_stat_preset!("hyperbolic")
    launch_plotter()
    PDEStudio._handle_load(exports[1][2]); studio_press!(:run)
    @test view() == exports[1][1]
    PDEStudio._handle_load(exports[1][2]); studio_press!(:run)
    @test view() == exports[1][1]

    # 2. Binding a configuration with another setup into an open window gives its default view, as launching it does
    #    (the axis menus were refilled from the old data and their first entry, a swept parameter, chosen)
    heatN = test_heat_1d(); heatN.varied = create_varied_dict(:N => [20, 40, 80])
    reset_plotter!(); launch_plotter(test_burgers_1d(); style = :lines)   # (it sweeps N as well, with another solver)
    set_sim_config!(heatN); studio_press!(:run)
    bound = view()
    reset_plotter!(); reset_manager!()
    launch_plotter(heatN; style = :lines)
    @test bound == view() && bound.axes.x === :x

    # 3. The note of a loaded export (run files it misses here) belongs to that load: the next CSV load starts without
    #    it; a load that fails keeps it
    old_csv = exports[3][2]                                          # (its run files are in the save path used before)
    set_save_path!(mktempdir())
    clean = joinpath(mktempdir(), "clean.csv")
    write(clean, "Category,Scope,Parameter,Value\nSimulation,Shared,N,32\nSimulation,Shared,sim_func_name,:solve_advection_1d\n")
    broken = joinpath(mktempdir(), "broken.csv")                     # (names a blueprint folder that isn't there)
    write(broken, "Category,Scope,Parameter,Value\nMetadata,General,blueprint,gone-12345678\nSimulation,Shared,N,32\n")
    set_sim_config!(old_csv)
    note = manager.source_note
    @test occursin("run files the export used are not in", note)
    set_sim_config!(clean)
    @test manager.source_note == ""
    set_sim_config!(old_csv)
    @test manager.source_note == note                                # (once, not once per load)
    @test_throws Exception set_sim_config!(broken)
    @test manager.source_note == note

    # 4. Labels and text options the writer quotes ("<empty>", a text with ", name => ") come back as the text that was
    #    set, from an export and from a look preset (and don't gain a layer of quotes per round trip)
    reset_plotter!(); launch_plotter(test_advection_1d(); style = :lines)
    texts = ("Upwind, order => 1", "Mixture, rho => 1", "<empty>")
    set_texts!(t) = (PDEStudio.set_label!(:upwind, t[1]); studio_option!(:labels, :title, t[2]); PDEStudio.set_label!(:x, t[3]))
    texts_now() = (manager.labels[:upwind], manager.ui[:labels][:title], manager.labels[:x])
    set_texts!(texts)
    quoted = studio_export("quoted"; formats = [:png])[end]
    save_plot_preset("quoted_look")
    set_texts!(("-", "-", "-")); PDEStudio.load_and_apply_csv!(quoted)
    @test texts_now() == texts
    studio_press!(:run)   # (the load leaves Run Simulation pending, and an export is refused then)
    again = studio_export("quoted_again"; formats = [:png])[end]
    set_texts!(("-", "-", "-")); PDEStudio.load_and_apply_csv!(again)
    @test texts_now() == texts
    set_texts!(("-", "-", "-")); set_plot_preset!(:quoted_look)
    @test texts_now() == texts

    # 5. An export writes slider rows only for the variables of the bound configuration (not those of one shown before)
    reset_plotter!(); launch_plotter(test_heat_1d(); style = :lines)   # (sweeps r)
    set_sim_config!(exports[3][2]); studio_press!(:run)                 # (advection: sweeps cfl)
    rows = filter(startswith("Scene,Plot,"), readlines(studio_export("after_heat"; formats = [:png])[end]))
    @test any(startswith("Scene,Plot,cfl,"), rows) && any(startswith("Scene,Plot,t,"), rows)
    @test !any(startswith("Scene,Plot,r,"), rows)
    reset_plotter!()
end

ingroup("agent") && @testset "Reversed log axes, colours of External Series (headless)" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    config = SimulationConfig(create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                 :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")),
                              [:upwind, :lax_friedrichs]; varied = create_varied_dict(:N => [20, 40, 80, 160]),
                              reference = :exact_advection_factory)
    launch_plotter(config; style = :lines)
    studio_set!(:x_axis => :N, :u_axis => :l1error)
    studio_set!(:t => 1.0)
    # 1. A reversed axis stays reversed when the limits are set again, also on a log scale (Makie's `limits!` takes the
    #    direction from the order of the limits)
    for log in (false, true)
        studio_option!(:x_axis_1d, :log_scale, log)
        studio_option!(:x_axis_1d, :reversed, true)
        studio_set!(:t => 0.5); studio_set!(:t => 1.0)   # (the limits are set again)
        ax = only(PDEStudio._plot_axes())
        @test ax.xreversed[] && ax.limits[][1] isa Tuple   # (explicit limits, set in the axis's direction)
        studio_option!(:x_axis_1d, :reversed, false)
        studio_set!(:t => 0.5); studio_set!(:t => 1.0)
        ax = only(PDEStudio._plot_axes())
        @test !ax.xreversed[]
    end
    @test PDEStudio._ordered(1, 2, true) == (2, 1) && PDEStudio._ordered(2, 1, false) == (1, 2)
    studio_option!(:x_axis_1d, :log_scale, false)

    # 2. External Series: a colour of their own, or the colour of a method; the others continue the methods' list
    colors = manager.ui[:plot_style][:colors]
    studio_add_series!("paper", [20.0, 160.0], [0.3, 0.05]; color = :upwind)
    studio_add_series!("black", [20.0, 160.0], [0.2, 0.01]; color = :black)
    studio_add_series!("plain", [20.0, 160.0], [0.1, 0.02])
    i_upwind = PDEStudio._style_index(:upwind)
    @test PDEStudio._series_color("paper", 99) == Makie.to_color(colors[mod1(i_upwind, end)])
    @test PDEStudio._series_color("black", 99) == Makie.to_color(:black)
    @test PDEStudio._series_color("plain", 7) == Makie.to_color(colors[mod1(7, end)])
    @test manager.ui[:series][:series_colors] == Dict("paper" => :upwind, "black" => :black)
    studio_add_series!("paper", [20.0, 160.0], [0.4, 0.06])   # (added again without a colour: keeps its own)
    @test manager.ui[:series][:series_colors]["paper"] === :upwind
    @test_throws ArgumentError studio_add_series!("bad", [1.0, 2.0], [1.0, 2.0]; color = "not a colour")
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_colors, Dict("a" => "nope")))
    @test isnothing(PDEStudio._invalid_ui_reason(:series_colors, Dict("a" => :upwind, "b" => (:red, 0.5))))
    @test !isempty(studio_export("series"; formats = [:png]))
    studio_clear_series!()
    @test isempty(manager.ui[:series][:series_colors])
    reset_plotter!()
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: export path (headless)" begin
    fresh_studio!()
    figs = mktempdir()
    set_figure_path!(figs)
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    config = SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                              reference = :exact_advection_factory)
    launch_plotter(config)

    # 1. An export whose CSV can't be written is reported as failed (the figure stays, the status line is an error)
    manager.active_config.sources = [joinpath(mktempdir(), "gone.jl")]
    err = try quiet(() -> studio_export("nocsv")); nothing catch e; e end
    @test err isa ErrorException && occursin("nocsv.png", err.msg) && occursin("CSV", err.msg)
    @test isfile(joinpath(figs, "figures", "nocsv.png")) && !isfile(joinpath(figs, "figures", "nocsv.csv"))
    @test studio_state().status.level === :error && occursin("nocsv", studio_state().status.text)
    manager.active_config.sources = String[]
    @test length(studio_export("withcsv")) == 2 && studio_state().status.level !== :error   # (a warning notes code outside the sources)

    # 2. A configuration PDEStudioCore refuses doesn't make the layout rebuild throw out of the observable
    #    (a function as a parameter; an empty data cache makes the layout look at the stored runs)
    manager.active_config.shared[:bad] = x -> x
    empty!(manager.plot_data[])
    failures = manager.render_failures
    quiet(() -> (manager.triggers[:Layout][] += 1))
    @test manager.render_failures > failures
    @test studio_state().status.level === :error && occursin("Layout failed", studio_state().status.text)
    empty!(manager.plot_data[])
    files = quiet(() -> studio_export("refused"))   # (written, no raw ArgumentError after them)
    @test isfile(joinpath(figs, "figures", "refused.png"))
    delete!(manager.active_config.shared, :bad)

    # 3. `rasterize` takes true/false or an integer factor (the drawing takes no other); anything else is an ArgumentError
    @test_throws ArgumentError studio_export("r25"; formats = [:pdf], rasterize = 2.5)
    @test_throws ArgumentError studio_export("r0"; formats = [:pdf], rasterize = 0)
    @test length(studio_export("r2"; formats = [:pdf], rasterize = 2)) == 2

    # 4. A name with folders and `create_savefolder`: the folder is the name, the files carry its last part
    manager.ui[:export][:create_savefolder] = true
    files = quiet(() -> studio_export("study/run1"))
    manager.ui[:export][:create_savefolder] = false
    @test relpath.(files, figs) == ["figures/study/run1/run1.png", "figures/study/run1/run1.csv"]

    # 7. set_compute! / set_error_field! and their buttons show their message in the status line
    set_compute!(false)
    @test occursin("Computing is off", studio_state().status.text)
    set_compute!(true)
    @test occursin("Computing is on", studio_state().status.text)
    manager.widgets[:compute_button].clicks[] += 1   # (Files tab)
    @test occursin("Computing is off", studio_state().status.text)
    manager.widgets[:compute_button].clicks[] += 1
    set_error_field!(true)
    @test occursin("u − u_ref is added", studio_state().status.text)
    set_error_field!(false)

    # 8. Reset Simulation without a bound configuration says so (a warning), it doesn't report a reset
    reset_plotter!(); reset_manager!()
    launch_plotter()
    @test isnothing(manager.active_config)
    quiet(() -> (manager.widgets[:reset_sim_button].clicks[] += 1))
    @test studio_state().status.level === :warn && occursin("no configuration", lowercase(studio_state().status.text))
    reset_plotter!()
end

ingroup("agent") && @testset "Export decisions 2026-12-09: pending run, .csv name (headless)" begin
    fresh_studio!()
    figs = mktempdir()
    set_figure_path!(figs)
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    mkconfig(N) = SimulationConfig(create_param_dict(:N => N, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                                   create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                                   reference = :exact_advection_factory)
    launch_plotter(mkconfig(24))
    studio_press!(:run)

    # 1. An export while Run Simulation is pending is refused: nothing is written, the status line says why
    set_sim_config!(mkconfig(10))
    @test :Simulation in studio_state().pending
    for name in ("pend", "pend.pdf", "pend.md", "pend.csv", "pend.txt")
        err = try quiet(() -> studio_export(name)); nothing catch e; e end
        @test err isa ErrorException && occursin("Run Simulation is pending", err.msg)
    end
    @test studio_state().status.level === :error
    @test isempty(filter(f -> startswith(f, "pend"), isdir(joinpath(figs, "figures")) ? readdir(joinpath(figs, "figures")) : String[]))
    studio_press!(:run)   # (the run comes first: then the export is written)
    @test length(studio_export("pend")) == 2

    # 2. A name ending in .csv writes the numbers to <name>_data.csv, the state CSV <name>.csv stays
    f1 = studio_export("foo")
    @test PDEStudio._is_studio_csv(joinpath(figs, "figures", "foo.csv"))
    f2 = studio_export("foo.csv")
    @test f2 == [joinpath(figs, "figures", "foo_data.csv")]
    @test PDEStudio._is_studio_csv(joinpath(figs, "figures", "foo.csv"))
    @test startswith(readline(joinpath(figs, "figures", "foo_data.csv")), "plot,title,series,x,u,slope")
    @test studio_export("tab.md") == [joinpath(figs, "figures", "tab.md")]
    @test studio_export("tab.txt") == [joinpath(figs, "figures", "tab.txt")]
    reset_plotter!()
end

ingroup("agent") && @testset "Studio features: window access, lines with compared methods" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    config = SimulationConfig(create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                 :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")),
                              [:upwind, :lax_friedrichs]; varied = create_varied_dict(:cfl => [0.25, 0.5, 1.0]),
                              reference = :exact_advection_factory)
    launch_plotter(config)
    w = manager.widgets
    panel = manager.panels[:layout_options]
    parent_of(key) = Makie.GridLayoutBase.gridcontent(manager.panels[Symbol("layout_row_", key)]).parent

    # 1. The legend and lines rows of the Plot tab exist for the 1D line / scatter styles only
    @test parent_of(:line_target) === panel && parent_of(:legend_base) === panel
    studio_set!(:plot_style => :heatmap, :x_axis => :x, :y_axis => :t)
    @test parent_of(:line_target) === manager.panel_park && parent_of(:line_values) === manager.panel_park
    @test parent_of(:legend_add) === manager.panel_park && parent_of(:compare_target) === panel
    studio_set!(:plot_style => :lines, :x_axis => :x, :y_axis => :none)
    @test parent_of(:line_target) === panel && parent_of(:legend_base) === panel

    # 2. Lines over a parameter with the methods compared: a legend naming the values, the same colours in every subplot
    studio_set!(:u_axis => :Solution, :compare_target => :methods, :line_target => :cfl, :line_values => [0.25, 1.0])
    @test !isnothing(manager.layout_dict[][:Legend])
    @test manager.compare_state[1] === :methods && manager.line_state[1] === :cfl
    k(m, j) = Symbol(m, "##", j)
    @test PDEStudio._style_index(k(:upwind, 1)) == PDEStudio._style_index(k(:lax_friedrichs, 1)) == 1
    @test PDEStudio._style_index(k(:upwind, 2)) == 2
    @test manager.series_labels[k(:upwind, 2)] == manager.series_labels[k(:lax_friedrichs, 2)]
    @test !occursin("upwind", manager.series_labels[k(:upwind, 2)])
    _, labels = PDEStudio._collect_legend_elements(manager.ui[:plot_style])
    @test length(labels) == 2 && all(l -> occursin("cfl", lowercase(l)), labels)
    # without the comparison the lines are named by method and value, and the legend lists all four
    studio_set!(:compare_target => :none)
    _, labels = PDEStudio._collect_legend_elements(manager.ui[:plot_style])
    @test length(labels) == 4 && any(l -> occursin("upwind", l) && occursin("cfl", lowercase(l)), labels)
    # lines over the compared variable are off, with a note
    studio_set!(:compare_target => :cfl, :compare_values => [0.25, 1.0])
    @test isnothing(manager.line_state[2]) && occursin("compared variable", studio_state().status.text)
    studio_set!(:compare_target => :none, :compare_values => :all, :line_target => :methods)

    # 3. The Data buttons of the Files tab: computing and the error field
    w[:compute_button].clicks[] += 1
    @test PDEStudio._COMPUTE[] == false && w[:compute_button].label[] == "Compute: off"
    set_compute!(true)
    @test w[:compute_button].label[] == "Compute: on"
    w[:error_field_button].clicks[] += 1
    @test PDEStudio._ERROR_FIELD[] && w[:error_field_button].label[] == "u − u_ref: on" && manager.flags[:Simulation][]
    set_error_field!(false)
    @test w[:error_field_button].label[] == "u − u_ref: off"

    # 4. The Export button writes the plotted numbers for a .md / .txt name or format
    studio_press!(:run)   # (switching the error field leaves Run Simulation pending, and an export is refused then)
    studio_export("numbers.md")
    f = only(filter(p -> endswith(p, ".md"), manager.last_export))
    @test isfile(f) && occursin("| ", read(f, String))
    studio_export("with_table"; formats = ["png", "txt"])
    @test any(endswith(".png"), manager.last_export) && any(endswith(".txt"), manager.last_export)
    @test occursin("plot,title,series,x,u,slope", read(only(filter(endswith(".txt"), manager.last_export)), String))
    studio_export("numbers.csv")                                     # a .csv name: the numbers, not a figure
    @test occursin("plot,title,series", read(only(filter(endswith("numbers_data.csv"), manager.last_export)), String))
    @test !any(endswith("numbers.csv.png"), manager.last_export)
    studio_export("both"; formats = ["png", "csv"])                   # next to the figure: <name>_data.csv (the state is <name>.csv)
    @test any(endswith("both_data.csv"), manager.last_export) && any(endswith("both.png"), manager.last_export)

    # 5. A zoom inset from the UI options (UI → Zoom Inset)
    studio_option!(:inset, :x_lims, [0.1, 0.3]); studio_option!(:inset, :y_lims, [1.5, 3.0]); studio_option!(:inset, :visible, true)
    @test any(!isempty, values(manager.inset_axes))
    @test_throws ArgumentError studio_option!(:inset, :x_lims, [0.3, 0.1])
    @test_throws ArgumentError studio_option!(:inset, :position, :middle)
    # several insets: `more_insets` (corner, size and subplot optional), also fed by studio_inset!
    studio_option!(:inset, :more_insets, [(0.5, 0.7, 1.0, 2.0, :lt, 0.3), (0.6, 0.8, 1.0, 2.0)])
    @test length(manager.inset_axes[objectid(PDEStudio._plot_layout())]) == 3
    @test count(p -> haskey(p, :label) && p.label[] == "Inset Box", first(PDEStudio._plot_axes()).scene.plots) == 3   # (a box per inset)
    @test manager.ui[:inset][:more_insets] isa Vector{Any}
    @test_throws ArgumentError studio_option!(:inset, :more_insets, [(0.7, 0.5, 1.0, 2.0)])
    @test_throws ArgumentError studio_option!(:inset, :more_insets, [(0.5, 0.7, 1.0, 2.0, :middle)])
    @test studio_inset!((0.2, 0.4), (1.0, 2.0); position = :rb) == 4 && length(manager.ui[:inset][:more_insets]) == 3
    @test manager.ui[:inset][:more_insets][end] == (0.2, 0.4, 1.0, 2.0, :rb, 0.4, 1)
    studio_option!(:inset, :visible, false)
    @test all(isempty, values(manager.inset_axes))
    studio_clear_insets!()
    @test isempty(manager.ui[:inset][:more_insets]) && isempty(manager.ui[:inset][:x_lims])

    # 6. External Series from a two-column CSV, for the plotted axes; exports keep them (UI scope `series`)
    studio_set!(:x_axis => :cfl, :u_axis => :l1error, :t => 1.0)
    dir = mktempdir()
    csv = joinpath(dir, "paper.csv"); write(csv, "cfl,error\n0.25,2e-3\n0.5,5e-4\n1.0,1.2e-4\n")
    PDEStudio._handle_load(csv)
    ui = manager.ui[:series]
    @test haskey(ui[:data], "paper") && ui[:x_axis] === :cfl && ui[:y_axis] === :l1error
    @test ui[:data]["paper"] == [(0.25, 2e-3), (0.5, 5e-4), (1.0, 1.2e-4)]
    @test occursin("paper", studio_state().status.text)
    @test count(p -> haskey(p, :label) && p.label[] == "External Series", first(PDEStudio._plot_axes()).scene.plots) == 1
    PDEStudio._handle_load(csv)                                             # the same file again replaces it
    @test length(ui[:data]) == 1
    @test isnothing(PDEStudio._series_csv_points(joinpath(dir, "none.csv")))
    # other layouts: quoted cells, semicolons with decimal commas, spaces, a third column, CRLF
    for (text, pts) in (("\"cfl\";\"error\"\n0,25;2e-3\n0,5;5e-4\n", [(0.25, 2e-3), (0.5, 5e-4)]),
                        ("0.25 2e-3\n0.5   5e-4\n", [(0.25, 2e-3), (0.5, 5e-4)]),
                        ("i,cfl,error\r\n0.25,2e-3,9\r\n0.5,5e-4,9\r\n", [(0.25, 2e-3), (0.5, 5e-4)]))
        write(csv, text)
        PDEStudio._handle_load(csv)
        @test ui[:data]["paper"] == pts
    end
    write(csv, "label,note\na,b\n")                                        # no numbers: a clear message
    PDEStudio._handle_load(csv)
    @test occursin("neither a studio CSV", studio_state().status.text)
    @test PDEStudio.save_params_to_csv("series_export", dir, Dict("Save Type" => "Test"))
    studio_clear_series!()
    @test isempty(manager.ui[:series][:data])
    PDEStudio.load_and_apply_csv!(joinpath(dir, "series_export.csv"))      # the look carries the series
    @test haskey(manager.ui[:series][:data], "paper") && manager.ui[:series][:x_axis] === :cfl
    studio_clear_series!()
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: agent API (headless)" begin
    fresh_studio!()

    # 1. A dimension slider reports the time of the snapshot drawn (the one the title prints), not its grid position:
    #    stored at t = 0 and 0.5, the slider at 0.2 draws t = 0 (u[2] = 2 + t)
    config = SimulationConfig(create_param_dict(:N => 11, :sim_func_name => :vector_solver_1d),
                              create_method_dict(:a => create_param_dict()), [:a]; varied = create_varied_dict(:N => [11, 21]))
    launch_plotter(config; style = :lines)
    r = studio_set!(:component => 2, :t => 0.2)
    sl = only(s for s in studio_state().sliders if s.name === :t)
    @test abs(sl.value - 0.2) < 0.01 && sl.drawn == 0.0 && sl.shown == "0.000"
    @test r.values[:t] == 0.0 && only(c for c in studio_controls() if c.name === :t).value == 0.0
    @test occursin("Time (T) = $(sl.shown)", studio_state().plots[1].title) && all(≈(2.0), studio_data(1).methods[:a].u)
    @test studio_set!(:t => 0.3).values[:t] == 0.5 && all(≈(2.5), studio_data(1).methods[:a].u)
    io = IOBuffer(); describe_studio(io)
    @test occursin("t [slider] = 0.5 ", String(take!(io)))
    sl = only(s for s in studio_state().sliders if s.name === :N)   # (a swept parameter: the value drawn is its value)
    @test sl.drawn == sl.value == 11

    # 5. studio_set! returns the value of every slider it was given, also one named by its widget key or (a joint
    #    sweep) by its first parameter
    @test studio_set!(:param_1 => 21).values == Dict{Symbol, Any}(:param_1 => 21)

    # 3. With Lines, the curves keep their keys (`a##k`) and come with the legend's labels
    studio_set!(:line_target => :N)
    d = studio_data(1)
    k1, k2 = Symbol("a##1"), Symbol("a##2")
    @test Set(keys(d.methods)) == Set([k1, k2]) && d.labels == Dict(k1 => "N = 11", k2 => "N = 21")
    @test studio_state().plots[1].labels == d.labels && Set(keys(studio_rates(1))) == Set(keys(d.labels))
    io = IOBuffer(); describe_studio(io)
    @test occursin("a##2 (N = 21): values", String(take!(io)))
    studio_set!(:line_target => :methods)
    @test studio_data(1).labels == Dict(:a => "a")
    reset_plotter!()
    launch_plotter(SimulationConfig(config.shared, config.methods, [:a];
                                    varied = create_varied_dict(PDEStudioCore.joint_sweep(:N => [11, 21], :M => [1, 2])));
                   style = :lines)
    v = studio_set!(:N => 21).values
    @test haskey(v, :N) && v[:N] == only(c.value for c in studio_controls() if c.name === Symbol("N&M"))
    reset_plotter!()

    # 4. External Series and insets need an open studio (they would never be drawn); clearing them works without one
    for f in (() -> studio_add_series!("paper", [1.0, 2.0], [3.0, 4.0]), () -> studio_inset!((0.1, 0.2), (0.0, 1.0)))
        err = try f(); "" catch e; e isa ArgumentError ? sprint(showerror, e) : "other error" end
        @test occursin("no studio window is open", err)
    end
    @test isnothing(studio_clear_series!()) && isnothing(studio_clear_insets!())
    @test (!haskey(manager.ui, :series) || isempty(manager.ui[:series][:data])) && isempty(PDEStudio._ui_insets())

    # 6. Without statistics in the data the dependent field's hint (and its error) says how to get them
    registry = deepcopy(get_stat_registry())
    reset_stat_registry!()
    launch_plotter(test_heat_1d(); style = :lines)
    s0 = studio_state()
    label = only(c for c in studio_controls() if c.name === :u_axis).label
    @test occursin("no statistics are registered", label) && occursin("set_stat_preset!(\"hyperbolic\")", label)
    err = try studio_set!(:x_axis => :t, :u_axis => :l1error); "" catch e; sprint(showerror, e) end
    @test occursin("u_axis has no option :l1error", err) && occursin("No statistics are registered", err)
    # 2. A call that fails midway leaves the studio as it was: before anything is applied (the dependent field the new
    #    axes don't offer) and after (a slider the call doesn't free, checked after the other changes are applied)
    @test studio_state() == s0
    @test_throws ArgumentError studio_set!(:plot_style => :scatter_lines, :x_axis => :t, :u_axis => :l1error)
    @test studio_state() == s0
    studio_set!(:plot_style => :lines, :x_axis => :x, :compare_target => :r)
    s1 = studio_state()
    @test_throws ArgumentError studio_set!(:x_axis => :t, :r => 0.25)
    @test studio_state() == s1
    studio_set!(:compare_target => :none)
    register_stat!(:mass, :time)   # (registered after the run: a new run computes it)
    @test occursin("computed by a new run", only(c for c in studio_controls() if c.name === :u_axis).label)
    set_stat_registry!(registry)
    reset_plotter!()
end

ingroup("agent") && @testset "Study recommendations 2026-11-29 (headless)" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    config = SimulationConfig(create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                              varied = create_varied_dict(:N => [20, 40, 80, 160, 320]), reference = :exact_advection_factory)
    launch_plotter(config; style = :lines)
    studio_set!(:x_axis => :N, :u_axis => :l1error)
    studio_set!(:t => 1.0)
    # 1. A log axis over a swept parameter has its ticks at the swept values (all of them, or every k-th that fits)
    @test PDEStudio._swept_axis_values() == [20.0, 40.0, 80.0, 160.0, 320.0]
    studio_option!(:x_axis_1d, :log_scale, true)
    ax = only(PDEStudio._plot_axes())
    @test ax.xticks[] isa PDEStudio._Log10Ticks && ax.xticks[].values == [20.0, 40.0, 80.0, 160.0, 320.0]
    @test Makie.get_tickvalues(ax.xticks[], 20.0 * (1 + 1e-12), 320.0) == [20.0, 40.0, 80.0, 160.0, 320.0]
    @test PDEStudio._swept_ticks([20.0, 40, 80, 160, 320], 20, 320; max_ticks = 3) == [20.0, 80.0, 320.0]
    @test isnothing(PDEStudio._swept_ticks([20.0, 40], 50, 100))   # (fewer than two in range: decades)
    studio_option!(:x_axis_1d, :log_scale, false)
    studio_set!(:x_axis => :x)
    @test isnothing(PDEStudio._swept_axis_values())                # (a space axis: no swept values)

    # 2. Lines over the variable of a plot axis are off (the same curve would be drawn once per value)
    studio_set!(:x_axis => :N, :u_axis => :l1error)
    studio_set!(:line_target => :N)
    @test manager.line_state[1] === :methods && occursin("Lines over N are off: it is on a plot axis", studio_state().status.text)
    studio_set!(:line_target => :methods)

    # 3. Stored runs that can't be shown (a display resolution above the limit) are reported, and an export without
    #    them isn't written
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    set_resolution!(:x, 10_000); set_resolution!(:t, 10_000)
    PDEStudio.force_simulation()
    st = studio_state().status
    @test st.level === :error && occursin("can't be shown", st.text) && occursin("display resolution", st.text)
    @test !isempty(manager.load_failures)
    err = try studio_export("too_fine"; formats = [:png]); nothing catch e; e end
    @test err isa ErrorException && occursin("Not exported", err.msg)
    set_resolution!(:x, 200); set_resolution!(:t, 50)
    PDEStudio.force_simulation()
    @test isempty(manager.load_failures) && studio_state().status.level !== :error
    @test !isempty(studio_export("fine"; formats = [:png]))
    reset_plotter!()
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: plot data (headless)" begin
    fresh_studio!()
    set_stat_preset!("hyperbolic")
    nearest_idx(a, v) = argmin(abs.(a .- v))

    # 1. A plot over a swept parameter and a data axis looks every run up by coordinate on its own axis: the final time
    #    changes the time axis (T_end = 1: t ∈ [0, 1.1], T_end = 4: t ∈ [0, 4.0])
    tcfg = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :T_end => 1.0, :sim_func_name => :exact_transport_1d),
                            create_method_dict(:transport => create_param_dict()), [:transport];
                            varied = create_varied_dict(:T_end => [1.0, 4.0]))
    launch_plotter(tcfg; style = :lines)
    studio_set!(:T_end => 1.0)          # (the slider position the axis leaves behind: the shorter run)
    studio_set!(:plot_style => :heatmap_flat)
    studio_set!(:x_axis => :T_end, :y_axis => :t, :u_axis => :Solution)
    studio_set!(:x => 0.0)
    pd = manager.plot_data[][:transport]
    t1, t4 = pd.data[1].axes[2], pd.data[2].axes[2]
    own(j, i, k) = pd.data[j].u[i, k][1]                   # (run j's value at its own points i, k)
    ix = nearest_idx(pd.data[1].axes[1], 0.0)
    d = studio_data(1).methods[:transport]
    @test d.x == [1.0, 4.0]
    @test d.y == t4                                        # (the axis of the run with the largest extent)
    # each cell holds the value of its own run at that run's nearest time
    @test all(k -> d.u[2, k] == own(2, ix, nearest_idx(t4, d.y[k])), eachindex(d.y))
    inside = [d.y[k] <= last(t1) + (t1[end] - t1[end-1]) / 2 for k in eachindex(d.y)]
    @test all(k -> d.u[1, k] == own(1, ix, nearest_idx(t1, d.y[k])), findall(inside))
    @test all(isnan, d.u[1, .!inside]) && count(inside) < length(d.y) ÷ 2   # (beyond the run's own times: gaps)
    k = nearest_idx(d.y, 0.5)
    @test d.u[2, k] ≈ sin(-t4[k]) + 2 atol = 1e-6         # (the cell (T_end = 4, t ≈ 0.5): the exact solution there)
    # runs with the same axis (space): every cell the run's own value at its own point, as before
    studio_set!(:x_axis => :T_end, :y_axis => :x, :t => 0.5)
    d = studio_data(1).methods[:transport]
    xs = pd.data[1].axes[1]
    @test d.y == xs && pd.data[2].axes[1] == xs
    for (j, tj) in enumerate((t1, t4))
        kt = nearest_idx(tj, 0.5)
        @test d.u[j, :] == [own(j, i, kt) for i in eachindex(xs)]
    end
    reset_plotter!()

    # 2. Compare: fields with a colour-mapped style: every field its own colour range and its own labelled colorbar,
    #    whatever the coupling; other comparisons share one under the default coupling
    set_error_field!(true)
    config = SimulationConfig(create_param_dict(:N => 48, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                              varied = create_varied_dict(:cfl => [0.5, 0.9]), reference = :exact_advection_factory)
    launch_plotter(config; style = :heatmap)
    studio_set!(:x_axis => :x, :y_axis => :t)
    colorbars() = [c.content for c in PDEStudio._plot_layout().content if c.content isa PDEStudio.Makie.Colorbar]
    data_range(i) = extrema(filter(isfinite, studio_data(i).methods[:upwind].u))
    colorrange(i) = Tuple(first(values(manager.caches[i])).primitives[:heatmap_flat].colorrange[])
    for link in (:fully_coupled, :colorbar_only)
        studio_set!(:compare_link => link)
        studio_set!(:compare_target => :fields, :compare_values => [:Solution, :reference_error])
        @test studio_state().compare.plots == ["Solution", "u − u_ref"]
        for i in 1:2
            @test all(isapprox.(colorrange(i), data_range(i); rtol = 1e-5))
        end
        @test last(data_range(2)) < first(data_range(1))   # (the two ranges are apart: a shared one would hide one)
        @test sort([cb.label[] for cb in colorbars()]) == sort(["Solution", "u − u_ref"])
        studio_set!(:compare_target => :none)
    end
    studio_set!(:compare_link => :fully_coupled)
    studio_set!(:compare_target => :cfl, :compare_values => :all)
    @test length(colorbars()) == 1 && colorrange(1) == colorrange(2)
    studio_set!(:compare_target => :none)
    set_error_field!(false)
    reset_plotter!()

    # 3. Lines over a parameter: the title names the time of the drawn runs (series keys `transport##1`), not that of
    #    the first run of the sweep (T_end = 1, whose times end at 1.1)
    tcfg = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :T_end => 1.0, :sim_func_name => :exact_transport_1d),
                            create_method_dict(:transport => create_param_dict()), [:transport];
                            varied = create_varied_dict(:T_end => [1.0, 4.0], :cfl => [0.5, 0.9]))
    launch_plotter(tcfg; style = :lines)
    studio_set!(:T_end => 4.0, :line_target => :cfl)
    studio_set!(:t => 3.0)
    pd = manager.plot_data[][:transport]
    run = pd.data[PDEStudio._build_param_indices(pd, Any[4.0, 0.5])...]   # (T_end = 4, cfl = 0.5: the first line)
    @test pd.active_param_keys == [:T_end, :cfl] && last(run.axes[2]) > 3.0
    kt = nearest_idx(run.axes[2], manager.widgets[:t].value[])   # (the slider's position nearest to 3)
    @test studio_data(1).methods[Symbol("transport##1")].u == [v[1] for v in run.u[:, kt]]
    title = studio_state().plots[1].title
    @test occursin("= $(PDEStudio._fmt_value(run.axes[2][kt]))", title) && !occursin("cfl", lowercase(title))
    reset_plotter!()
end

ingroup("agent") && @testset "Bug hunt 2026-12-08: times of compare and lines over time (headless)" begin
    fresh_studio!()
    # A sweep over the final time changes the time axis (T_end = 0.5: 8 snapshots up to 0.55, T_end = 4: 52 up to
    # 4.0); `tag` doesn't (the solver ignores it). Comparisons and lines over time are at the selected run's times.
    tcfg = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :T_end => 0.5, :tag => 1,
                                              :sim_func_name => :exact_transport_1d),
                            create_method_dict(:transport => create_param_dict()), [:transport];
                            varied = create_varied_dict(:T_end => [0.5, 4.0], :tag => [1, 2]))
    launch_plotter(tcfg; style = :lines)
    pd = manager.plot_data[][:transport]
    run_at(T) = pd.data[PDEStudio._build_param_indices(pd, Any[k === :T_end ? T : 1 for k in pd.active_param_keys])...]
    t_short, t_long = run_at(0.5).axes[2], run_at(4.0).axes[2]
    @test length(t_short) == 8 && last(t_long) > 3.9
    # the time of the snapshot of run `d` a curve `u` shows (its values are the run's at that time)
    shown_time(d, u) = (k = findfirst(k -> [v[1] for v in d.u[:, k]] == u, eachindex(d.axes[2]));
                        isnothing(k) ? nothing : d.axes[2][k])
    texts(name, ts) = ["$name = $(PDEStudio._fmt_compare(t; sci = PDEStudio._sci_set(ts)))" for t in ts]
    nearest(ts, v) = ts[argmin(abs.(ts .- v))]
    function check_compare(T, ts)
        st = studio_state()
        @test manager.compare_state[4] == ts
        @test st.compare.plots == texts("t", ts) && [p.title for p in st.plots] == texts("t", ts)
        @test [shown_time(run_at(T), studio_data(i).methods[:transport].u) for i in eachindex(ts)] == ts
    end
    function check_lines(T, ts)
        @test manager.line_state[1] === :time && manager.line_state[4] == ts
        dd = studio_data(1)
        keys_drawn = [Symbol("transport##$j") for j in eachindex(ts)]
        @test sort(collect(keys(dd.methods))) == sort(keys_drawn)
        @test [manager.series_labels[k] for k in keys_drawn] == texts(PDEStudio.frontend_key(:t), ts)
        @test [shown_time(run_at(T), dd.methods[k].u) for k in keys_drawn] == ts
    end
    long_picks = t_long[PDEStudio._compare_picks(length(t_long))]   # (12 evenly spaced, the first and the last)
    @test first(long_picks) == 0.0 && last(long_picks) == last(t_long)

    # 1. Compare: time over the selected run's times, rebuilt when the slider moves to a run with other times
    studio_set!(:compare_target => :time)
    check_compare(0.5, t_short)
    studio_set!(:T_end => 4.0)
    check_compare(4.0, long_picks)
    @test !manager.time_rebuild_scheduled
    # a slider moved in the window (no scripting call): the rebuild runs after the slider step, by itself
    slider = manager.widgets[manager.reverse_map[:T_end]]
    set_close_to!(slider, 0.5)
    @test manager.time_rebuild_scheduled && manager.compare_state[4] == long_picks   # (not inside the slider step)
    @test timedwait(() -> !manager.time_rebuild_scheduled, 10.0) === :ok
    @test manager.compare_state[4] == t_short && length(manager.compare_state[3]) == length(t_short)
    check_compare(0.5, t_short)
    studio_set!(:T_end => 4.0)
    check_compare(4.0, long_picks)
    # a run with the same times: nothing is rebuilt (the axes stay)
    ax = PDEStudio._plot_axes()[1]
    set_close_to!(manager.widgets[manager.reverse_map[:tag]], 2)
    @test !manager.time_rebuild_scheduled && PDEStudio._plot_axes()[1] === ax
    check_compare(4.0, long_picks)
    studio_set!(:tag => 1)
    # typed times are kept: each subplot draws (and is titled with) the selected run's nearest snapshot
    studio_set!(:compare_values => [0.3, 2.0, 9.0])
    check_compare(4.0, [nearest(t_long, v) for v in (0.3, 2.0, 9.0)])
    studio_set!(:T_end => 0.5)
    check_compare(0.5, unique([nearest(t_short, v) for v in (0.3, 2.0, 9.0)]))   # (2 and 9: both the last one)
    @test only(c.value for c in studio_controls() if c.name === :compare_values) == "0.3, 2.0, 9.0"
    studio_set!(:T_end => 4.0)
    csv_compare = studio_export("compare_time"; formats = [:png])[end]

    # 2. Lines over time, the same
    studio_set!(:compare_target => :none, :compare_values => :all)
    studio_set!(:line_target => :time)
    check_lines(4.0, long_picks)
    studio_set!(:T_end => 0.5)
    check_lines(0.5, t_short)
    set_close_to!(slider, 4.0)
    @test timedwait(() -> !manager.time_rebuild_scheduled, 10.0) === :ok
    check_lines(4.0, long_picks)
    studio_set!(:line_values => "0.3, 2.0")
    check_lines(4.0, [nearest(t_long, v) for v in (0.3, 2.0)])
    studio_set!(:T_end => 0.5)
    check_lines(0.5, [nearest(t_short, v) for v in (0.3, 2.0)])
    studio_set!(:T_end => 4.0)
    csv_lines = studio_export("lines_time"; formats = [:png])[end]

    # 3. The exports load back with the values as typed and the times of their run
    for (csv, check) in ((csv_compare, () -> check_compare(4.0, [nearest(t_long, v) for v in (0.3, 2.0, 9.0)])),
                         (csv_lines, () -> check_lines(4.0, [nearest(t_long, v) for v in (0.3, 2.0)])))
        reset_plotter!()
        launch_plotter(tcfg; style = :lines)
        set_sim_config!(csv)
        studio_press!(:run)
        check()
    end
    reset_plotter!()
end

any(ingroup, UI_TEST_GROUPS) && @testset "PDEStudio: UI Rendering Integration" begin
    # 0. Setup Temporary Environment & 3D Simulation Sweep
    fresh_studio!(headless = false)
    @test isnothing(reset_manager!())
    set_stat_preset!("hyperbolic")

    GLMakie.activate!()

    shared = create_param_dict(:cfl => 0.5, :N => 200, :sim_func_name => :advection_solver_1d)
    methods = create_method_dict(:analytical_solution => create_param_dict(), :upwind => create_param_dict(:scheme => "upwind"),:lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))
    # Creating a parameter sweep adds a 3rd dimension (x, t, cfl) for the 3D plot tests
    varied = create_varied_dict(:cfl => [0.2, 0.4, 0.5]) 

    config = SimulationConfig(
        shared, methods, [:upwind, :lax_friedrichs, :analytical_solution];
        varied = varied,
        reference = :exact_advection_factory
    )
    
    fig = launch_plotter()
    display(fig)
    set_sim_config!(config)
    force_simulation()
    
# --- HELPER FUNCTIONS ---
    function click_menu!(widget, target_sym)
        if widget isa PDEStudio.StyleChoice      # the plot style (chosen on its page, see the Control tabs tests)
            widget.selection[] = target_sym
            return
        end
        options = widget.options[]
        idx = findfirst(opt -> (opt isa Tuple ? opt[2] : opt) == target_sym, options)
        
        if isnothing(idx)
            push!(options, menu_opt(target_sym))
            widget.options[] = options
            idx = length(options)
        end
        widget.i_selected[] = idx
    end

    # New Helper: Simulates a physical user click on a Makie Button
    function click_button!(button_sym)
        manager.widgets[button_sym].clicks[] += 1
        yield()
    end

    # Editor pages (Simulation / UI / Labels tabs): the row of a key on the open page, typing into it, its button,
    # and clicking the page button of a scope on an overview
    editor_row_at(i) = (text = manager.widgets[Symbol("editor_row_", i, "_text")],
                        button = manager.widgets[Symbol("editor_row_", i, "_button")])
    function editor_row(key)
        i = findfirst(isequal(key), manager.editor_row_keys)
        isnothing(i) && error("no row for $(repr(key)) on the editor page (rows: $(manager.editor_row_keys))")
        w = manager.widgets
        return (text = w[Symbol("editor_row_", i, "_text")], button = w[Symbol("editor_row_", i, "_button")])
    end
    type_into!(key, s) = (editor_row(key).text.stored_string[] = s; yield())
    press_row!(key) = (editor_row(key).button.clicks[] += 1; yield())
    # Methods tab: press the active/off button of a method (every method listed)
    function toggle_method!(m)
        manager.method_filter = :all
        show_editor_page!(:methods)
        i = findfirst(isequal(m), manager.editor_row_keys)
        isnothing(i) && error("$(repr(m)) is not listed (methods: $(manager.editor_row_keys))")
        manager.widgets[Symbol("method_row_", i, "_a")].clicks[] += 1
        yield()
    end
    # Whether a widget is drawn inside the window (hidden widgets are parked off-screen)
    shown_now(k) = (b = manager.widgets[k]; b.blockscene.visible[] && all(minimum(b.layoutobservables.computedbbox[]) .>= 0))
    hidden_now(k) = (b = manager.widgets[k]; !b.blockscene.visible[] && !all(minimum(b.layoutobservables.computedbbox[]) .>= 0))

    # Files tab: the preset list of a kind (:simulation, :visual) and the buttons of a preset's row (:a Apply, :b Edit)
    function open_presets!(kind)
        click_button!(:tab_files)
        click_button!(kind === :simulation ? :sim_presets_button : :look_presets_button)
    end
    function press_preset!(name, which)
        i = findfirst(isequal(name), manager.editor_row_keys)
        isnothing(i) && error("no preset $(repr(name)) in the list (presets: $(manager.editor_row_keys))")
        manager.widgets[Symbol("method_row_", i, "_", which)].clicks[] += 1
        yield()
    end
    function open_scope!(scope)
        j = findfirst(isequal(scope), manager.editor_page_scopes)
        isnothing(j) && error("no page button for $(repr(scope)) (overview: $(manager.editor_page_scopes))")
        manager.widgets[Symbol("editor_page_", j)].clicks[] += 1
        yield()
    end

    function set_axes_for_dim!(dim)
        if dim == 1
            click_menu!(manager.widgets[:x_axis], :x)
            click_menu!(manager.widgets[:y_axis], :none)
            click_menu!(manager.widgets[:z_axis], :none)
        elseif dim == 2
            click_menu!(manager.widgets[:x_axis], :x)
            click_menu!(manager.widgets[:y_axis], :t)
            click_menu!(manager.widgets[:z_axis], :none)
        elseif dim == 3
            click_menu!(manager.widgets[:x_axis], :x)
            click_menu!(manager.widgets[:y_axis], :t)
            click_menu!(manager.widgets[:z_axis], :cfl)
        end
        
        # Click the 'Apply Layout' button instead of manually triggering the layout
        click_button!(:layout_apply)
    end

    # --- DYNAMIC PLOT TESTING LOOP ---
    base_plots = [:lines, :scatter, :contour, :heatmap, :volume]

    for bp in filter(bp -> ingroup(bp in (:lines, :scatter, :contour) ? "plots-1" : "plots-2"), base_plots)
        @testset "$(titlecase(string(bp))) Base Plot Styles" begin

            style_options = EULERIAN_PLOT_STYLE_OPTIONS[bp]
            
            for opt in style_options
                style_sym = opt[2]
                expected_dim = PLOT_DIM_MAP[style_sym]
                
                set_axes_for_dim!(expected_dim)
                
                click_menu!(manager.widgets[:plot_style], style_sym)
                
                # Verify pipeline execution via the physical button click
                click_button!(:layout_apply) 
                
                @test manager.active_plot_type == style_sym
                # Single-method styles draw one (numerical) method, overlay styles all of them
                drawn = [m for (m, c) in manager.caches[1] if haskey(c.primitives, style_sym)]
                @test !isempty(drawn) && !(:analytical_solution in drawn && length(drawn) == 1)
            end
        end
    end
    
    # =========================================================================
    # --- COMPARE MECHANISM (Surface Plot) ---
    # =========================================================================
    ingroup("plots-2") && @testset "Compare Mechanism (Surface Plot)" begin
        # 0. Provide a completely clean slate so previous test states don't interfere
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        # 1. Setup the more complex config with 2 Methods and a Parameter Sweep
        shared = create_param_dict(:cfl => 0.5, :N => 200, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(
            :upwind => create_param_dict(:scheme => "upwind"),
            :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs")
        )
        varied = create_varied_dict(:cfl => [0.2, 0.4, 0.5]) 
    
        compare_config = SimulationConfig(
            shared, methods, [:upwind, :lax_friedrichs];
            varied = varied
        )
        
        set_sim_config!(compare_config)
        click_button!(:run_button)

        # 2. Base setup for a 2D Surface Plot

        
        click_menu!(manager.widgets[:plot_style], :heatmap_surface)
        
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :t)
        click_menu!(manager.widgets[:z_axis], :none)
        
        # 3. Test Compare by Methods
        click_menu!(manager.widgets[:compare_target], :methods)
        click_button!(:layout_apply)
        
        @test haskey(manager.caches, 1) # Subplot 1 (Upwind)
        @test haskey(manager.caches, 2) # Subplot 2 (Lax-Friedrichs)
        
        # 4. Test Compare by CFL (cfl)
        click_menu!(manager.widgets[:compare_target], :cfl)
        click_button!(:layout_apply)
        @test !isempty(manager.caches)
        
        # 5. Test Compare by Components
        click_menu!(manager.widgets[:compare_target], :component)
        click_button!(:layout_apply)
        @test !isempty(manager.caches)
    end

    # The scripting / agent API on the displayed GLMakie window (the `agent` group tests it without a display)
    ingroup("plots-2") && @testset "Scripting API on the GLMakie window" begin
        studio_set!(:compare_target => :none, :plot_style => :lines_1d, :x_axis => :x)
        s = studio_state()
        @test s.backend === :GLMakie && length(s.plots) == 1 && s.style === :lines_1d
        f = studio_snapshot(joinpath(mktempdir(), "gl.png"))       # rendered by the GLMakie window, which is kept
        @test isfile(f) && studio_state().plots == s.plots && Makie.current_backend() === GLMakie
        v = only(studio_zoom!(2))
        @test v.xlims[2] - v.xlims[1] ≈ (s.plots[1].xlims[2] - s.plots[1].xlims[1]) / 2
        @test manager.widgets[:lock_camera_button].label[] == "Camera: Locked"   # the window shows the lock
        studio_reset_view!()
        @test !manager.camera_locked[] && studio_state().plots[1].xlims == s.plots[1].xlims
        # 3D styles and volumes: the GLMakie window renders the snapshot itself (CairoMakie can't draw them here)
        for style in (:heatmap_surface, :volume_3d)
            studio_set!(:plot_style => style, :y_axis => :t, :z_axis => (style === :volume_3d ? :cfl : :none))
            img = PDEStudio.Makie.FileIO.load(studio_snapshot(joinpath(mktempdir(), "$style.png")))
            coloured = count(p -> abs(p.r - p.g) + abs(p.g - p.b) > 0.3, img)       # (the colorbar alone: ~5000)
            @test coloured > 15_000 && studio_state().status.level !== :warn      # drawn, not the empty axes
        end
        studio_set!(:plot_style => :lines_1d, :x_axis => :x)
        screen = PDEStudio.Makie.getscreen(manager.master_fig.scene)
        own = screen.px_per_unit[]
        studio_snapshot(joinpath(mktempdir(), "2x.png"); px_per_unit = 2)
        @test screen.px_per_unit[] == own                                      # the window keeps its resolution
    end

    # =========================================================================
    # --- EXPORT MECHANISMS ---
    # =========================================================================
    ingroup("plots-2") && @testset "Export Mechanisms (Static & Animated)" begin
        # 0. CLEAN SLATE: Wipe the 3D camera and compare modes from the previous test!
        reset_plotter!()
        fig = launch_plotter()
        
        display(fig)

        # Reinject the global config and unlock the UI
        set_sim_config!(config)
        click_button!(:run_button)

        export_dir = mktempdir()
        export_base = joinpath(export_dir, "test_render")
        
        # 1. Setup a standard 2D plot (Lines) to ensure CairoMakie SVG compatibility

        click_menu!(manager.widgets[:plot_style], :lines_1d)
        
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :none)
        click_menu!(manager.widgets[:z_axis], :none)
        click_button!(:layout_apply)

        # 2. Simulate user typing into the Export Textbox
        manager.widgets[:export_text].stored_string[] = export_base
        yield()
        
        # 3. Static Exports (.png, .pdf, .svg)
        manager.ui[:export][:save_formats] = ["png", "pdf", "svg"]
        click_button!(:export_button)
        
        @test isfile(export_base * ".png")
        @test isfile(export_base * ".pdf")
        @test isfile(export_base * ".svg")

        # A static extension in the filename exports exactly that format
        manager.ui[:export][:save_formats] = ["png"]
        manager.widgets[:export_text].stored_string[] = export_base * "_direct.svg"
        click_button!(:export_button)
        @test isfile(export_base * "_direct.svg")
        @test !isfile(export_base * "_direct.png")

        # An unknown "extension" is part of the name
        manager.widgets[:export_text].stored_string[] = joinpath(export_dir, "run_dt0.5")
        click_button!(:export_button)
        @test isfile(joinpath(export_dir, "run_dt0.5.png"))

        # A plain name goes to the figure path: the save path by default, or the folder set with set_figure_path!
        # (e.g. on this computer while the data stays on a server); configuration files are found there, too
        local_dir = joinpath(mktempdir(), "local")
        @test set_figure_path!(local_dir) == local_dir && isdir(local_dir)
        manager.widgets[:export_text].stored_string[] = "plain_name"
        click_button!(:export_button)
        @test isfile(joinpath(local_dir, "figures", "plain_name.png"))
        @test !isfile(joinpath(get_save_path(), "figures", "plain_name.png"))
        @test PDEStudio.find_config_csv("plain_name") == joinpath(local_dir, "figures", "plain_name.csv")
        set_figure_path!()
        click_button!(:export_button)
        @test isfile(joinpath(get_save_path(), "figures", "plain_name.png"))
        
        # 4. Bind the time dimension to the animation target
        click_menu!(manager.widgets[:anim_target], :t)
        click_button!(:layout_apply)
        
        # 5. Speed up tests through the editor (UI → Export page)
        show_editor_page!(:files, PDEStudio.EXPORT_SETTINGS)
        type_into!(:animation_time, "1.0")   # duration 1 s
        type_into!(:animation_FPS, "10")

        # 6. Test MP4 Export (by explicitly typing the extension)
        manager.widgets[:export_text].stored_string[] = export_base * ".mp4"
        click_button!(:export_button)
        @test isfile(export_base * ".mp4")
        
        # 7. Test GIF Export
        manager.widgets[:export_text].stored_string[] = export_base * ".gif"
        click_button!(:export_button)
        @test isfile(export_base * ".gif")

        # 8. A frame rate of NaN is refused by the editor and, set from code, reported by the export; a failed export
        #    releases the render listeners of its export figure
        @test_logs (:warn, r"not a valid frame rate") match_mode = :any type_into!(:animation_FPS, "NaN")
        @test manager.ui[:export][:animation_FPS] == 10
        n_listeners() = Dict(k => length(manager.triggers[k].listeners) for k in (:Plot, :Slider, :PlotData, :UI))
        n0 = n_listeners()
        manager.ui[:export][:animation_FPS] = NaN
        manager.widgets[:export_text].stored_string[] = export_base * "_nan.mp4"
        @test_logs (:warn, r"Not exported: animation_FPS") match_mode = :any click_button!(:export_button)
        @test !isfile(export_base * "_nan.mp4") && n_listeners() == n0
        manager.ui[:export][:animation_FPS] = 10
        blocker = joinpath(export_dir, "blocker")              # a file: no folder can be made below it
        write(blocker, "")
        manager.widgets[:export_text].stored_string[] = joinpath(blocker, "sub", "x.png")
        @test_logs (:error, r"Export Failed") match_mode = :any click_button!(:export_button)
        @test n_listeners() == n0
    end
    # =========================================================================
    # --- CSV PIPELINE & PRESETS ---
    # =========================================================================
    ingroup("editors") && @testset "CSV Pipeline & Presets" begin
        # 0. Clean Slate
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"))
        config = SimulationConfig(shared, methods, [:upwind])
        set_sim_config!(config)
        
        click_button!(:run_button)

        export_dir = mktempdir()
        export_base = joinpath(export_dir, "pipeline_test")
        
        # 1. Export a frame to generate a valid, full-state simulation CSV
        manager.widgets[:export_text].stored_string[] = export_base
        manager.ui[:export][:save_formats] = ["png"]
        click_button!(:export_button)
        
        sim_csv_path = export_base * ".csv"
        @test isfile(sim_csv_path)

        # 2. Load the saved CSV via the UI
        manager.widgets[:export_text].stored_string[] = sim_csv_path
        click_button!(:load_config_button)
        
        # 3. Click Run Simulation to execute the staged CSV configuration
        click_button!(:run_button)
        
        # Verify the simulation lock was properly processed and cleared
        @test manager.flags[:Simulation][] == false
        @test manager.active_config.shared[:N] == 20
        @test manager.active_config.defaults == [:upwind]

        # Keys are written as raw backend names (they used to be display labels that did not always map back)
        parsed = PDEStudio.parse_csv_to_dict(sim_csv_path)
        @test haskey(parsed["UI"]["export"], "animation_FPS")
        @test haskey(parsed["Simulation"]["Shared"], "sim_func_name")

        # 4. Save a custom Preset
        preset_name = "my_custom_preset"
        manager.widgets[:export_text].stored_string[] = preset_name
        
        # The description of the new preset (Files tab)
        manager.widgets[:preset_desc_text].stored_string[] = "A rigorous test preset for the UI pipeline"

        # Click Save Presets
        click_button!(:save_presets_button)
        
        # Verify the preset file was written to the specific Presets directory
        preset_path = joinpath(preset_dir(), preset_name * ".csv")
        @test isfile(preset_path)
        
        # Verify the description was parsed and saved to the backend maps
        sym_name = Symbol(preset_name)
        @test haskey(manager.presets, sym_name)
        @test manager.presets[sym_name] == "A rigorous test preset for the UI pipeline"
    end

    # =========================================================================
    # --- VISUAL PRESETS: ROUND TRIP ---
    # =========================================================================
    ingroup("editors") && @testset "Visual Presets: Round Trip" begin
        # Uses the window and the configuration of the previous testset
        manager.ui[:export][:animation_FPS] = 12
        PDEStudio.set_label!(:component_1, "Density")
        @test save_plot_preset("Round Trip"; description = "round trip test")
        @test isfile(joinpath(preset_dir(), "round_trip.csv"))

        manager.ui[:export][:animation_FPS] = 30
        PDEStudio.set_label!(:component_1, "Other")
        sim_before = deepcopy(manager.active_config.shared)
        set_plot_preset!(:round_trip)
        yield()
        @test manager.ui[:export][:animation_FPS] == 12
        @test PDEStudio.frontend_key(:component_1) == "Density"
        @test manager.presets[:round_trip] == "round trip test"
        @test manager.active_config.shared == sim_before        # visual presets never touch the simulation
    end

    # =========================================================================
    # --- SIMULATION PRESETS (API) ---
    # =========================================================================
    ingroup("editors") && @testset "Simulation Presets (API)" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))
        set_sim_config!(SimulationConfig(shared, methods, [:upwind, :lax_friedrichs]))
        click_button!(:run_button)
        ui_before = deepcopy(manager.ui[:plot_style])

        # 1. Save the simulation category only
        @test save_sim_preset("Coarse"; description = "coarse grid")
        coarse_path = joinpath(sim_preset_dir(), "coarse.csv")
        @test isfile(coarse_path)
        parsed = PDEStudio.parse_csv_to_dict(coarse_path)
        @test haskey(parsed, "Simulation") && !haskey(parsed, "UI") && !haskey(parsed, "Scene")
        @test manager.sim_presets[:coarse] == "coarse grid"

        # 1b. Only the active methods are written
        manager.active_config.defaults = [:upwind]
        @test save_sim_preset("only_upwind")
        parsed_u = PDEStudio.parse_csv_to_dict(joinpath(sim_preset_dir(), "only_upwind.csv"))
        @test haskey(parsed_u["Simulation"], "upwind") && !haskey(parsed_u["Simulation"], "lax_friedrichs")
        @test Symbol.(parsed_u["Simulation"]["Config"]["methods"]) == [:upwind]
        manager.active_config.defaults = [:upwind, :lax_friedrichs]

        # 2. Change the simulation, then switch back with the preset (replace mode)
        manager.active_config.shared[:N] = 40
        manager.active_config.defaults = [:upwind]
        cfg = set_sim_preset!(:coarse)
        @test cfg === manager.active_config
        @test cfg.shared[:N] == 20
        @test cfg.defaults == [:upwind, :lax_friedrichs]   # the order given to set_sim_config! survives the round trip
        @test manager.flags[:Simulation][] == true
        @test manager.ui[:plot_style] == ui_before               # simulation presets never touch the look

        # 3. A hand-written preset only patches what it lists
        write(joinpath(sim_preset_dir(), "hires.csv"),
              "Category,Scope,Parameter,Value\nMetadata,Preset,description,Fine grid\nSimulation,Shared,N,80\n")
        cfg = set_sim_preset!("hires")
        @test cfg.shared[:N] == 80
        @test cfg.shared[:cfl] == 0.5
        @test cfg.defaults == [:upwind, :lax_friedrichs]
        @test manager.sim_presets[:hires] == "Fine grid"

        # 4. Reset to the configuration bound with set_sim_config!
        reset_sim_config!()
        @test manager.active_config.shared[:N] == 20
        @test manager.active_config.defaults == [:upwind, :lax_friedrichs]

        # 5. Run the preset
        set_sim_preset!(:hires)
        click_button!(:run_button)
        @test manager.flags[:Simulation][] == false
        @test isnothing(set_sim_preset!(:does_not_exist))
    end

    # =========================================================================
    # --- SIMULATION PRESETS & EDITOR (UI) ---
    # =========================================================================
    ingroup("editors") && @testset "Simulation Presets & Editor (UI)" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))
        set_sim_config!(SimulationConfig(shared, methods, [:upwind]; varied = create_varied_dict(:cfl => [0.2, 0.5])))
        click_button!(:run_button)
        config = manager.active_config

        # 1. The Shared tab is the page of the shared parameters (sweep and fields: Advanced tab)
        click_button!(:tab_shared)
        @test manager.widgets[:editor_title][] == "Shared parameters"
        @test !manager.widgets[:editor_back].blockscene.visible[]   # one page, no overview

        # 2. Shared parameters (numbers are parsed, the change flags a re-run); ↺ restores the bound configuration
        @test manager.editor_row_keys == [:N, :cfl, :sim_func_name]
        @test editor_row(:N).text.displayed_string[] == "20"
        type_into!(:N, "30")
        @test config.shared[:N] == 30
        @test manager.flags[:Simulation][] == true
        @test manager.widgets[:status][] == "Shared → N = 30. Run Simulation to apply."   # the status line reports it
        @test manager.widgets[:status_color][] == PDEStudio.STATUS_COLORS[:ok]
        @test editor_row(:N).button.label[] == "↺"
        press_row!(:N)
        @test config.shared[:N] == 20
        @test editor_row(:N).text.displayed_string[] == "20"
        type_into!(:N, "25")
        type_into!(:N, "default")                              # typing `default` does the same
        @test config.shared[:N] == 20

        # 3. Text parameters stay text (method parameters are edited in the Methods tab)
        show_editor_page!(:methods, :upwind)
        type_into!(:scheme, "1e3")
        @test config.methods[:upwind][:scheme] == "1e3"
        type_into!(:scheme, "upwind")
        @test config.methods[:upwind][:scheme] == "upwind"

        # 4. The sweep and the fields of the configuration are edited in the Advanced tab (raw literals)
        show_editor_page!(:advanced, :config)
        type_into!(:defaults, "Symbol[:upwind, :lax_friedrichs]")
        @test sort(config.defaults) == [:lax_friedrichs, :upwind]
        type_into!(:reference, ":exact_advection_factory")
        @test config.reference === :exact_advection_factory
        type_into!(:reference, "nothing")
        @test isnothing(config.reference)

        # 6. Save a simulation preset in the Files tab (name and description boxes)
        click_button!(:tab_files)
        manager.widgets[:export_text].stored_string[] = "ui sim preset"
        manager.widgets[:preset_desc_text].stored_string[] = "Both methods, three CFL numbers"
        click_button!(:save_sim_preset_button)
        @test isfile(joinpath(sim_preset_dir(), "ui_sim_preset.csv"))
        @test manager.sim_presets[:ui_sim_preset] == "Both methods, three CFL numbers"
        @test occursin("Saved simulation preset 'ui_sim_preset'", manager.widgets[:status][])
        @test isnothing(manager.widgets[:export_text].stored_string[])   # the boxes are cleared
        click_button!(:save_sim_preset_button)                 # without a name: refused, reported
        @test occursin("Enter a preset name", manager.widgets[:status][])

        # 7. Reset restores the bound configuration, Apply (Files → Simulation presets) loads the preset again
        click_button!(:reset_sim_button)
        @test manager.active_config.defaults == [:upwind]
        open_presets!(:simulation)
        @test manager.widgets[:editor_title][] == "Simulation presets"
        press_preset!(:ui_sim_preset, :a)
        @test sort(manager.active_config.defaults) == [:lax_friedrichs, :upwind]
        click_button!(:run_button)
        @test manager.flags[:Simulation][] == false
        @test sort(manager.methods[]) == [:lax_friedrichs, :upwind]
        manager.method_filter = :active
        show_editor_page!(:methods)
        @test manager.editor_row_keys == [:lax_friedrichs, :upwind]   # active now
        manager.method_filter = :all

        # 8. Values that are no literal are refused for non-text parameters (quoted text is accepted)
        show_editor_page!(:shared)
        type_into!(:N, "[1, 2")
        @test manager.active_config.shared[:N] == 20
        @test occursin("not a valid value", manager.widgets[:status][])
        type_into!(:N, "\"twenty\"")
        @test manager.active_config.shared[:N] == "twenty"
        type_into!(:N, "20")
        show_editor_page!(:methods, :upwind)
        type_into!(:scheme, "1e3")                             # text stays text
        @test manager.active_config.methods[:upwind][:scheme] == "1e3"
        type_into!(:scheme, "upwind")

        # 9. Objects (here a function) come from the source files: neither page overwrites them
        obj = x -> 2x
        manager.active_config.shared[:ic] = obj
        show_editor_page!(:shared)
        type_into!(:ic, "1")
        @test manager.active_config.shared[:ic] === obj && occursin("comes from the source files", manager.widgets[:status][])
        show_editor_page!(:advanced, :shared)
        type_into!(:ic, "2")
        @test manager.active_config.shared[:ic] === obj && occursin("comes from the source files", manager.widgets[:status][])
        delete!(manager.active_config.shared, :ic)
    end

    # =========================================================================
    # --- EDITOR: PRESETS SCOPE & LIVE PRESET LISTS ---
    # =========================================================================
    ingroup("editors") && @testset "Files tab: preset lists & preset files" begin
        reset_plotter!()
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"))
        set_sim_config!(SimulationConfig(shared, methods, [:upwind]))
        fig = launch_plotter()
        display(fig)
        w = manager.widgets
        row_label(i) = w[Symbol("editor_row_", i, "_label")][]

        # 1. Presets › lists the saved presets with Apply and Edit; a preset saved through the API shows up
        open_presets!(:simulation)
        @test w[:editor_title][] == "Simulation presets" && shown_now(:editor_back)
        save_sim_preset("api_saved"; description = "saved from the REPL")
        @test :api_saved in manager.editor_row_keys
        i = findfirst(isequal(:api_saved), manager.editor_row_keys)
        @test occursin("saved from the REPL", w[Symbol("method_row_", i, "_label")][])
        @test w[Symbol("method_row_", i, "_a")].label[] == "Apply" && w[Symbol("method_row_", i, "_b")].label[] == "Edit ›"

        # 2. Edit › shows the rows of the file: values as written, ✕ deletes, the add-row adds or replaces
        press_preset!(:api_saved, :b)
        @test w[:editor_title][] == "Preset: api_saved"
        @test row_label(1) == "description" && editor_row_at(1).text.displayed_string[] == "saved from the REPL"
        editor_row_at(1).text.stored_string[] = "edited description"   # the description row
        @test manager.sim_presets[:api_saved] == "edited description"
        raw_desc = PDEStudio._read_csv(joinpath(sim_preset_dir(), "api_saved.csv"))[2]["Metadata"]["Preset"]["description"]
        @test raw_desc == "edited description"
        n_rows = length(manager.preset_file_rows)
        w[:preset_add_scope].stored_string[] = "Shared"           # a simulation preset may give only the scope
        w[:preset_add_key].stored_string[] = "cfl"
        w[:preset_add_value].stored_string[] = "0.25"
        click_button!(:preset_add_button)
        @test ["Simulation", "Shared", "cfl", "0.25"] in manager.preset_file_rows
        @test length(manager.preset_file_rows) == n_rows         # cfl existed: replaced, not added twice
        w[:preset_add_scope].stored_string[] = "Simulation, Shared"
        w[:preset_add_key].stored_string[] = "extra"
        w[:preset_add_value].stored_string[] = "1"
        click_button!(:preset_add_button)
        @test length(manager.preset_file_rows) == n_rows + 1
        idx = findfirst(r -> r[3] == "extra", manager.preset_file_rows)
        row_i = findfirst(isequal(idx), manager.editor_row_keys)
        isnothing(row_i) && (click_button!(:editor_next); row_i = findfirst(isequal(idx), manager.editor_row_keys))
        editor_row_at(row_i).button.clicks[] += 1                # ✕
        @test !any(r -> r[3] == "extra", manager.preset_file_rows)
        @test !any(r -> r[3] == "extra", PDEStudio._preset_rows(:simulation, :api_saved))   # written to the file
        click_button!(:editor_back)                              # back to the list
        @test w[:editor_title][] == "Simulation presets"
        press_preset!(:api_saved, :a)                            # the edited preset is applied
        @test manager.active_config.shared[:cfl] == 0.25
        @test occursin("Applied simulation preset 'api_saved'", w[:status][])

        # 3. A name and description typed into the Files tab count without pressing Enter
        click_button!(:editor_back)
        manager.widgets[:export_text].displayed_string[] = "typed_only"
        manager.widgets[:preset_desc_text].displayed_string[] = "typed, not submitted"
        click_button!(:save_sim_preset_button)
        @test manager.sim_presets[:typed_only] == "typed, not submitted"

        # 4. A file copied into the preset folder shows up when the list is opened
        mkpath(sim_preset_dir())
        write(joinpath(sim_preset_dir(), "copied.csv"),
              "Category,Scope,Parameter,Value\nMetadata,Preset,description,copied by hand\nSimulation,Shared,N,40\n")
        open_presets!(:simulation)
        @test :copied in manager.editor_row_keys

        # 5. Look presets: the built-in ones can be applied but have no file to edit
        click_button!(:editor_back)
        open_presets!(:visual)
        @test w[:editor_title][] == "Look presets" && :darkmode in manager.editor_row_keys
        @test !(:api_saved in manager.editor_row_keys)
        @test_logs (:warn, r"built in") press_preset!(:darkmode, :b)
        @test w[:editor_title][] == "Look presets"
        save_plot_preset("api_look"; description = "look from the REPL")
        @test :api_look in manager.editor_row_keys
        press_preset!(:api_look, :b)
        @test startswith(w[:editor_title][], "Preset: api_look  (1/")   # a look preset has many rows: ◀ ▶ pages
        @test any(r -> r[1] == "UI", manager.preset_file_rows)
        # ◀ ▶ turn the pages of a preset file ...
        keys1 = copy(manager.editor_row_keys)
        click_button!(:editor_next)
        @test startswith(w[:editor_title][], "Preset: api_look  (2/") && manager.editor_row_keys != keys1
        click_button!(:editor_prev)
        @test startswith(w[:editor_title][], "Preset: api_look  (1/") && manager.editor_row_keys == keys1

        # 6. A preset whose file was removed leaves the list (and Edit › says so, instead of "built in")
        open_presets!(:simulation)
        save_sim_preset("gone"; description = "will be deleted")
        @test :gone in manager.editor_row_keys
        rm(joinpath(sim_preset_dir(), "gone.csv"))
        @test_logs (:warn, r"was removed") press_preset!(:gone, :b)
        @test !(:gone in manager.editor_row_keys) && !occursin("built in", w[:status][])
        rm(joinpath(sim_preset_dir(), "copied.csv"))
        open_presets!(:simulation)
        @test !(:copied in manager.editor_row_keys) && !haskey(manager.sim_presets, :copied)

        # A hand-written preset with spaces after the commas opens like the others; a file that isn't a studio CSV
        # can't be applied or opened, which the status line says (nothing escapes from the click handler)
        write(joinpath(sim_preset_dir(), "spaced.csv"), "Category, Scope, Parameter, Value\nSimulation, Shared, N, 40\n")
        write(joinpath(sim_preset_dir(), "broken.csv"), "a,b\n1,2\n")
        open_presets!(:simulation)
        press_preset!(:spaced, :b)
        @test w[:editor_title][] == "Preset: spaced" && manager.preset_file_rows == [["Simulation", "Shared", "N", "40"]]
        open_presets!(:simulation)
        @test_logs (:error, r"Applying the preset failed") match_mode = :any press_preset!(:broken, :a)
        @test occursin("no studio CSV", w[:status][]) && w[:status_color][] == PDEStudio.STATUS_COLORS[:error]
        @test_logs (:error, r"Opening the preset failed") match_mode = :any press_preset!(:broken, :b)
        @test w[:editor_title][] == "Simulation presets" && occursin("no studio CSV", w[:status][])
        rm(joinpath(sim_preset_dir(), "spaced.csv"))
        rm(joinpath(sim_preset_dir(), "broken.csv"))

        # ... and of a list with more presets than rows
        for k in 1:PDEStudio.EDITOR_ROWS
            save_sim_preset("many_$(lpad(k, 2, '0'))")
        end
        open_presets!(:simulation)
        @test w[:editor_title][] == "Simulation presets  (1/2)"
        keys1 = copy(manager.editor_row_keys)
        click_button!(:editor_next)
        @test w[:editor_title][] == "Simulation presets  (2/2)" && isdisjoint(manager.editor_row_keys, keys1)
    end

    # =========================================================================
    # --- LOADING: JULIA CONFIG FILES, BUNDLED SOURCES, THE FILE DIALOG ---
    # =========================================================================
    ingroup("editors") && @testset "Loading Julia config files & bundled sources" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        w = manager.widgets
        root = mktempdir()
        status() = replace(w[:status][], '\n' => ' ')        # the status line wraps long messages
        function wait_status(pred; timeout = 10)
            t0 = time()
            while !pred(status()) && time() - t0 < timeout; sleep(0.05); end
            return pred(status())
        end

        # A config folder: the config includes a helper next to it (relative path) and ends with the configuration
        orig = joinpath(root, "orig")
        function write_config(dir; list_helper = false)
            mkpath(dir)
            write(joinpath(dir, "helper.jl"), "helper_N() = 24\n")
            write(joinpath(dir, "config.jl"), """
                include("helper.jl")
                SimulationConfig(create_param_dict(:N => helper_N(), :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                                 create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                                 sources = $(list_helper ? "[joinpath(@__DIR__, \"helper.jl\")]" : "String[]"))
                """)
            return joinpath(dir, "config.jl")
        end
        cfg_file = write_config(orig)

        # 1. set_sim_config!(file.jl) runs the file and binds what it returns; the file joins the sources
        @test (@test_logs (:warn, r"runs its code") match_mode=:any set_sim_config!(cfg_file)) == false
        @test manager.active_config.shared[:N] == 24
        @test any(src -> samefile(src, cfg_file), manager.active_config.sources)
        # a function returning the configuration works too; anything else is refused
        fn_file = joinpath(root, "fn_config.jl")
        write(fn_file, "() -> SimulationConfig(create_param_dict(:N => 30, :sim_func_name => :advection_solver_1d), " *
                       "create_method_dict(:upwind => create_param_dict(:scheme => \"upwind\")), [:upwind])\n")
        set_sim_config!(fn_file)
        @test manager.active_config.shared[:N] == 30
        bad_file = joinpath(root, "bad.jl")
        write(bad_file, "1 + 1\n")
        @test_throws ArgumentError set_sim_config!(bad_file)

        # 2. In the Files tab a file that runs code needs a second click (the first one only warns)
        click_button!(:tab_files)
        w[:export_text].stored_string[] = cfg_file
        click_button!(:load_config_button)
        @test occursin("click Load again", status()) && manager.active_config.shared[:N] == 30
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 24 && occursin("Loaded config.jl", status())

        # 3. Exports name their blueprint: a folder with the sources and the files they include (the helper isn't
        #    listed); a reload runs it
        PDEStudio.save_params_to_csv("exp", root, Dict{String, Any}())
        csv = joinpath(root, "exp.csv")
        bp_dir(file) = joinpath(root, PDEStudio._read_csv(file)[2]["Metadata"]["General"]["blueprint"])
        @test all(isfile, joinpath.(bp_dir(csv), ["config.jl", "helper.jl", "blueprint.csv"]))
        @test PDEStudio._load_runs_code(csv)
        set_sim_config!(fn_file)
        set_sim_config!(csv)
        @test manager.active_config.shared[:N] == 24
        # ... on its own: the originals may be edited, or gone, and Run Simulation runs the exported code
        write(cfg_file, replace(read(cfg_file, String), "helper_N()" => "helper_N() + 1"))
        set_sim_config!(fn_file)
        set_sim_config!(csv)
        @test manager.active_config.shared[:N] == 24 && isempty(manager.source_note)
        click_button!(:run_button)
        @test wait_status(s -> occursin("Simulation finished", s); timeout = 60)
        rm(orig; recursive = true)
        set_sim_config!(fn_file)
        set_sim_config!(csv)
        @test manager.active_config.shared[:N] == 24
        click_button!(:run_button)
        @test wait_status(s -> occursin("Simulation finished", s); timeout = 60)
        @test all(src -> startswith(src, bp_dir(csv)), manager.active_config.sources)
        # ... a blueprint that was changed after the load doesn't run: Run Simulation says why
        helper_code = read(joinpath(bp_dir(csv), "helper.jl"), String)
        write(joinpath(bp_dir(csv), "helper.jl"), "helper_N() = 24   # edited\n")
        manager.flags[:Simulation][] = true
        click_button!(:run_button)
        @test wait_status(s -> occursin("Running failed", s) && occursin("changed since the export was loaded", s); timeout = 60)
        write(joinpath(bp_dir(csv), "helper.jl"), helper_code)
        click_button!(:run_button)
        @test wait_status(s -> occursin("Simulation finished", s); timeout = 60)
        # ... the Files tab asks before a blueprint runs that this session hasn't run yet, and only then
        click_button!(:tab_files)
        set_sim_config!(fn_file)
        w[:export_text].stored_string[] = csv
        click_button!(:load_config_button)                       # (this code ran above: no question)
        @test manager.active_config.shared[:N] == 24 && occursin("Loaded exp.csv", status())
        empty!(PDEStudio._CONFIRMED_CODE)
        set_sim_config!(fn_file)
        click_button!(:load_config_button)
        @test occursin("click Load again", status()) && occursin("blueprint", status()) && manager.active_config.shared[:N] == 30
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 24 && occursin("Loaded exp.csv", status())

        # ... a helper that is listed in the sources is a source of the blueprint
        cfg_file = write_config(orig; list_helper = true)
        set_sim_config!(cfg_file)
        PDEStudio.save_params_to_csv("exp2", root, Dict{String, Any}())
        exp2_dir = bp_dir(joinpath(root, "exp2.csv"))
        @test isfile(joinpath(exp2_dir, "helper.jl"))
        rm(orig; recursive = true)
        set_sim_config!(fn_file)
        set_sim_config!(joinpath(root, "exp2.csv"))
        @test manager.active_config.shared[:N] == 24 && length(manager.active_config.sources) == 2

        # 4. Dropping a CSV without sources loads it right away; other files are refused
        plain_csv = joinpath(root, "plain.csv")
        write(plain_csv, "Category,Scope,Parameter,Value\nSimulation,Shared,N,40\nSimulation,Shared,sim_func_name,:advection_solver_1d\n")
        @test !PDEStudio._load_runs_code(plain_csv)
        events(fig.scene).dropped_files[] = [plain_csv]
        @test manager.active_config.shared[:N] == 40
        events(fig.scene).dropped_files[] = [joinpath(root, "notes.txt")]
        @test occursin("Only state files (.toml, .csv), Julia", status())

        # 5. Browse… asks FILE_DIALOG (the system dialog by default) and loads the chosen file
        default_dialog = PDEStudio.FILE_DIALOG[]
        try
            PDEStudio.FILE_DIALOG[] = () -> ""
            click_button!(:browse_button)
            @test wait_status(==("No file chosen."))
            PDEStudio.FILE_DIALOG[] = () -> fn_file             # Julia code: warns first
            click_button!(:browse_button)
            @test wait_status(s -> occursin("click Load again", s))
            @test w[:export_text].displayed_string[] == fn_file
            click_button!(:load_config_button)
            @test manager.active_config.shared[:N] == 30
            PDEStudio.FILE_DIALOG[] = () -> error("no display")
            click_button!(:browse_button)
            @test wait_status(s -> occursin("file dialog failed", s))
        finally
            PDEStudio.FILE_DIALOG[] = default_dialog
        end
        # without zenity/kdialog (as in CI) the system dialog explains what to do instead, and without a desktop too
        if !Sys.isapple() && !Sys.iswindows() && isnothing(Sys.which("zenity")) && isnothing(Sys.which("kdialog"))
            @test isnothing(PDEStudio._system_file_dialog()) && occursin("No file dialog found", status())
        end
        if Sys.islinux()
            withenv("DISPLAY" => nothing, "WAYLAND_DISPLAY" => nothing) do
                @test isnothing(PDEStudio._system_file_dialog()) && occursin("no desktop", status())
            end
        end

        # 6. Uploads from a browser are stored under `<save path>/Uploads/<name>/` and loaded like the Load button
        bytes(file) = read(file)
        up_csv = PDEStudio.receive_upload!(["plain.csv" => bytes(plain_csv)])
        @test up_csv == joinpath(PDEStudio.upload_dir(), "plain", "plain.csv") && isfile(up_csv)
        @test manager.active_config.shared[:N] == 40 && w[:export_text].displayed_string[] == up_csv
        # a CSV with the files of its blueprint folder (chosen together; a browser sends them without their folder, the
        # blueprint.csv among them says where they belong): asks first, then runs the blueprint
        set_sim_config!(fn_file)
        empty!(PDEStudio._CONFIRMED_CODE)
        exp2_files = ["exp2.csv" => bytes(joinpath(root, "exp2.csv"));
                      [f => bytes(joinpath(exp2_dir, f)) for f in readdir(exp2_dir)]]
        up_exp2 = PDEStudio.receive_upload!(exp2_files)
        @test up_exp2 == joinpath(PDEStudio.upload_dir(), "exp2", "exp2.csv")
        @test all(isfile, joinpath.(dirname(up_exp2), basename(exp2_dir), ["config.jl", "helper.jl", "blueprint.csv"]))
        @test occursin("click Load again", status()) && manager.active_config.shared[:N] == 30
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 24
        # a Julia file with the helper it includes: the file nobody mentions is the configuration
        cfg_file = write_config(orig)
        @test PDEStudio.receive_upload!(["helper.jl" => bytes(joinpath(orig, "helper.jl")),
                                         "config.jl" => bytes(cfg_file)]) == joinpath(PDEStudio.upload_dir(), "config", "config.jl")
        set_sim_config!(fn_file)
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 24
        # no single configuration, or a name with a path: refused or reduced to the file name
        @test isnothing(PDEStudio.receive_upload!(["a.jl" => UInt8[], "b.jl" => UInt8[]]))
        @test occursin("Upload one configuration", status())
        @test isnothing(PDEStudio.receive_upload!(Pair{String, Vector{UInt8}}[])) && occursin("Nothing was uploaded", status())
        @test PDEStudio.receive_upload!(["../../evil/x.csv" => bytes(plain_csv)]) == joinpath(PDEStudio.upload_dir(), "x", "x.csv")
        # the confirmation is for the content: another upload under the same name asks again ...
        code(N) = "SimulationConfig(create_param_dict(:N => $N, :sim_func_name => :advection_solver_1d), " *
                  "create_method_dict(:upwind => create_param_dict(:scheme => \"upwind\")), [:upwind])\n"
        set_sim_config!(fn_file)
        PDEStudio.receive_upload!(["same.jl" => Vector{UInt8}(code(26))])
        @test occursin("click Load again", status()) && manager.active_config.shared[:N] == 30
        PDEStudio.receive_upload!(["same.jl" => Vector{UInt8}(code(33))])
        @test occursin("click Load again", status()) && manager.active_config.shared[:N] == 30
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 33
        # ... and so does a file that changed on disk between the two clicks
        local_file = joinpath(root, "local.jl")
        write(local_file, code(27))
        PDEStudio._show_editor_text!(w[:export_text], local_file)   # (as typed or browsed)
        click_button!(:load_config_button)
        @test occursin("click Load again", status())
        write(local_file, code(28))
        click_button!(:load_config_button)
        @test occursin("click Load again", status()) && manager.active_config.shared[:N] == 33
        click_button!(:load_config_button)
        @test manager.active_config.shared[:N] == 28

        # 7. Browse… in a browser opens its picker instead of FILE_DIALOG (a screen that has one)
        picker = PickerScreen(Ref(0))
        push!(fig.scene.current_screens, picker)
        try
            PDEStudio.FILE_DIALOG[] = () -> error("FILE_DIALOG must not be called")
            PDEStudio._browse_for_config()
            @test picker.opened[] == 1 && !occursin("file dialog failed", status())
        finally
            filter!(s -> s !== picker, fig.scene.current_screens)
            PDEStudio.FILE_DIALOG[] = default_dialog
        end

        # 8. The WGLMakie extension turns the browser's messages into uploads
        ext = Base.get_extension(PDEStudio, :PDEStudioWGLMakieExt)
        @test !isnothing(ext)
        ext._handle_message(Dict("files" => [Dict("name" => "plain.csv", "data" => bytes(plain_csv))]))
        @test manager.active_config.shared[:N] == 40
        # in a real browser message the bytes stay a raw MsgPack extension (Uint8Array, 0x12) inside `files`
        set_sim_config!(fn_file)
        ext._handle_message(Dict("files" => [Dict("name" => "plain.csv",
                                                  "data" => WGLMakie.Bonito.MsgPack.Extension(0x12, bytes(plain_csv)))]))
        @test manager.active_config.shared[:N] == 40
        ext._handle_message(Dict("cancelled" => true))
        @test status() == "No file chosen."
        ext._handle_message(Dict("error" => "big.csv is larger than 20 MB."))
        @test occursin("Not uploaded: big.csv", status())
        # a WGLMakie screen that no browser shows yet has no picker: Browse… falls back to FILE_DIALOG
        @test !PDEStudio._open_upload_picker(WGLMakie.Screen())

        # 9. A window opened with the function that builds its configuration: the function is the blueprint its
        #    exports name, and loading one calls it again
        reset_plotter!()
        fig = launch_plotter(test_advection_1d)
        @test manager.blueprint.builds === :function && manager.blueprint.func === :test_advection_1d
        @test manager.active_config.defaults == test_advection_1d().defaults
        manager.active_config.shared[:N] = 44
        PDEStudio.save_params_to_csv("built", root, Dict{String, Any}())
        @test PDEStudio._read_csv(joinpath(root, "built.csv"))[2]["Metadata"]["General"]["blueprint_function"] == "test_advection_1d"
        set_sim_config!(fn_file)
        @test manager.blueprint.builds === :file            # (a configuration file builds this one)
        set_sim_config!(joinpath(root, "built.csv"))
        @test manager.active_config.shared[:N] == 44 && manager.blueprint.func === :test_advection_1d
        @test Set(keys(manager.active_config.methods)) == Set(keys(test_advection_1d().methods))

        # 10. With computing off, a window opened after a CSV was loaded shows what is stored and lists the missing runs
        #     (N = 44 was never run), as Run Simulation does; nothing is computed
        set_compute!(false)
        try
            reset_plotter!()
            set_sim_config!(joinpath(root, "built.csv"))
            fig = launch_plotter()
            t0 = time()
            while isempty(manager.missing_runs) && time() - t0 < 60; sleep(0.1); end
            @test !isempty(manager.missing_runs) && all(r -> r[:N] == 44, manager.missing_runs)
            @test !any(does_sim_data_exist, manager.missing_runs) && manager.blueprint.func === :test_advection_1d
        finally
            set_compute!(true)
        end
    end

    # =========================================================================
    # --- METHOD ORDER FOLLOWS `defaults` ---
    # =========================================================================
    ingroup("editors") && @testset "Method order follows defaults" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"),
                                     :analytic => create_param_dict())
        cfg = SimulationConfig(shared, methods, [:upwind, :lax_friedrichs]; reference = :exact_advection_factory)
        set_sim_config!(cfg)
        @test manager.methods[] == [:upwind, :lax_friedrichs]            # not re-sorted
        click_button!(:run_button)
        first_method() = only(keys(manager.caches[1]))

        # 1. The "compare methods" subplots follow the order of `defaults`

        click_menu!(manager.widgets[:plot_style], :lines_1d)
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:compare_target], :methods)
        click_button!(:layout_apply)
        @test first_method() == :upwind

        # 2. Reordering `defaults` (here in the Advanced tab) is the override; it takes effect with the next run
        show_editor_page!(:advanced, :config)
        type_into!(:defaults, "Symbol[:lax_friedrichs, :upwind]")
        @test manager.active_config.defaults == [:lax_friedrichs, :upwind]
        click_button!(:run_button)
        @test manager.methods[] == [:lax_friedrichs, :upwind]
        click_button!(:layout_apply)
        @test first_method() == :lax_friedrichs

        # 3. Activating a method appends it; a saved preset keeps the order
        toggle_method!(:analytic)
        @test manager.active_config.defaults == [:lax_friedrichs, :upwind, :analytic]
        @test save_sim_preset("ordered")
        manager.active_config.defaults = [:upwind]
        @test set_sim_preset!(:ordered).defaults == [:lax_friedrichs, :upwind, :analytic]

        # 4. Without explicit defaults the automatic order (references first) still applies
        set_sim_config!(SimulationConfig(shared, methods; reference = :exact_advection_factory))
        @test manager.methods[] == [:analytic, :lax_friedrichs, :upwind]
    end

    # =========================================================================
    # --- CONTROL TABS (fixed widgets, hidden panels parked off-screen) ---
    # =========================================================================
    ingroup("editors") && @testset "Control tabs" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))
        cfg = SimulationConfig(shared, methods, [:upwind, :lax_friedrichs])
        set_sim_config!(cfg)
        click_button!(:run_button)
        w = manager.widgets

        # A sample of the widgets each tab shows (the editor tabs open on their overview / the method list)
        tab_widgets = Dict(:plot => (:plot_style, :plot_width, :compare_link, :x_axis, :component),
                           :methods => (:method_filter, :method_row_1_a),
                           :shared => (:editor_row_1_text,), :ui => (:editor_page_1,),
                           :advanced => (:editor_page_1,),
                           :files => (:export_text, :preset_desc_text, :load_config_button, :export_button,
                                      :save_sim_preset_button, :clear_presets_button))
        sample = unique(vcat(collect.(values(tab_widgets))...))
        block(k) = w[k] isa PDEStudio.NumberBox ? w[k].box : w[k] isa PDEStudio.StyleChoice ? w[k].button : w[k]
        onscreen(b) = (bb = b.layoutobservables.computedbbox[]; all(minimum(bb) .>= 0))
        shown(k) = block(k).blockscene.visible[] && onscreen(block(k))
        hidden(k) = !block(k).blockscene.visible[] && !onscreen(block(k))

        @test manager.active_tab[] === :plot                       # a window opens on the Plot tab
        @test PDEStudio.TAB_PANELS[:plot] == (:layout, :plot)      # layout and plot options share a tab

        # 1. Every tab shows exactly its widgets; the always visible controls stay where they are
        always = (:run_button, :layout_apply, :plot_button, :play_anim_button)
        # positions are measured from the top of the tab bar (a rebuilt plot layout may resize the window)
        function from_top(k)
            tab_bb = w[:tab_plot].layoutobservables.computedbbox[]
            bb = block(k).layoutobservables.computedbbox[]
            return round.((maximum(tab_bb)[2] - minimum(bb)[2], minimum(bb)[1] - minimum(tab_bb)[1]); digits = 2)
        end
        always_pos = Dict(k => from_top(k) for k in always)
        for tab in PDEStudio.CONTROL_TABS
            click_button!(Symbol("tab_", tab))
            @test manager.active_tab[] === tab
            tab_bar_bottom = minimum(w[:tab_plot].layoutobservables.computedbbox[])[2]
            for k in sample
                @test k in tab_widgets[tab] ? shown(k) : hidden(k)
                # a panel never reaches into the tab bar (empty grid rows used to squeeze the editor upwards)
                k in tab_widgets[tab] && @test maximum(block(k).layoutobservables.computedbbox[])[2] <= tab_bar_bottom
            end
            @test all(k -> shown(k) && from_top(k) == always_pos[k], always)
        end

        # 2. Clicks reach only the visible widget, never a hidden one at the same place in another tab
        center(b) = (bb = b.layoutobservables.computedbbox[]; Tuple(Float64.(minimum(bb) .+ widths(bb) ./ 2)))
        function mouse_click!(pos)
            e = events(fig)
            e.mouseposition[] = pos
            e.mousebutton[] = Makie.MouseButtonEvent(Mouse.left, Mouse.press)
            e.mousebutton[] = Makie.MouseButtonEvent(Mouse.left, Mouse.release)
            e.mouseposition[] = (0.0, 0.0)
        end
        show_tab!(:methods)
        filter_pos = center(w[:method_filter])
        filter_before = manager.method_filter
        mouse_click!(filter_pos)
        @test manager.method_filter != filter_before               # the visible button reacts …
        show_tab!(:files)
        sleep(0.5)                                                 # (not a double click)
        clicks_before = w[:method_filter].clicks[]
        mouse_click!(filter_pos)                                   # … the parked one doesn't
        @test w[:method_filter].clicks[] == clicks_before
        manager.method_filter = :all
        show_tab!(:plot)
        mouse_click!(center(w[:x_axis]))
        @test w[:x_axis].is_open[]
        w[:x_axis].is_open[] = false

        # 3. Switching tabs releases open menus and the keyboard focus, and never touches the plot
        ax = first(c for c in fig.content if c isa Axis)
        viewport_updates = Ref(0)
        obs = on(_ -> viewport_updates[] += 1, ax.scene.viewport)
        w[:x_axis].is_open[] = true
        show_editor_page!(:shared)
        @test !w[:x_axis].is_open[]
        Makie.focus!(w[:editor_row_1_text])
        show_tab!(:plot)
        @test !w[:editor_row_1_text].focused[]
        for tab in PDEStudio.CONTROL_TABS; show_tab!(tab); end
        show_editor_page!(:ui, :x_axis_1d)
        show_editor_page!(:ui)
        show_editor_page!(:methods, PDEStudio.ORDER_VIEW)
        @test viewport_updates[] == 0
        off(obs)
        @test_throws ArgumentError show_tab!(:nonsense)
        @test_throws ArgumentError show_editor_page!(:nonsense)

        # 4. Editor pages: one row per key, the unused rows and buttons parked; ◀ ▶ pages for long scopes
        n_rows = PDEStudio.EDITOR_ROWS
        many = create_param_dict(:sim_func_name => :advection_solver_1d, (Symbol("p", lpad(i, 2, '0')) => i for i in 1:n_rows + 2)...)
        set_sim_config!(SimulationConfig(many, methods, [:upwind]))
        show_editor_page!(:advanced)
        @test shown(:editor_page_4) && hidden(:editor_page_5)  # shared, sweep, config, methods
        @test hidden(:editor_back) && hidden(:editor_next) && hidden(:method_filter)
        show_editor_page!(:shared)
        @test w[:editor_title][] == "Shared parameters  (1/2)"
        @test length(manager.editor_row_keys) == n_rows
        @test hidden(:editor_back) && shown(:editor_next)
        @test shown(Symbol("editor_row_", n_rows, "_text")) && hidden(:editor_page_1)
        click_button!(:editor_next)
        @test w[:editor_title][] == "Shared parameters  (2/2)"
        last_key = Symbol("p", lpad(n_rows + 2, 2, '0'))
        @test manager.editor_row_keys == [Symbol("p", lpad(n_rows + 1, 2, '0')), last_key, :sim_func_name]
        @test shown(:editor_row_3_text) && hidden(:editor_row_4_text) && hidden(:editor_row_4_button)
        type_into!(last_key, "140")                            # rows write into the scope of the page
        @test manager.active_config.shared[last_key] == 140
        click_button!(:editor_next)                            # stays on the last page
        @test w[:editor_title][] == "Shared parameters  (2/2)"
        click_button!(:editor_prev)
        @test first(manager.editor_row_keys) === :p01
        # Bool values get an on/off button
        show_editor_page!(:ui, :x_axis_1d)
        @test editor_row(:log_scale).button.label[] == "off"
        press_row!(:log_scale)
        @test manager.ui[:x_axis_1d][:log_scale] == true
        @test editor_row(:log_scale).button.label[] == "on" && editor_row(:log_scale).text.displayed_string[] == "true"
        press_row!(:log_scale)
        @test manager.ui[:x_axis_1d][:log_scale] == false

        # 4b. Plot width, height and grid columns take any whole number in range; other input is refused
        show_tab!(:plot)
        width_box = w[:plot_width].box
        width_box.stored_string[] = "abc"
        @test w[:plot_width].selection[] == manager.layout_cache[:plot_width]
        @test occursin("Plot Width", w[:status][]) && w[:status_color][] == PDEStudio.STATUS_COLORS[:warn]
        @test width_box.displayed_string[] == string(w[:plot_width].selection[])   # the old value is shown again
        width_box.stored_string[] = "20"                       # below the minimum
        @test w[:plot_width].selection[] != 20
        width_box.stored_string[] = "650"
        @test w[:plot_width].selection[] == 650 && manager.flags[:Layout][] == true
        w[:compare_columns].box.stored_string[] = "7"          # more than the old menu offered
        @test w[:compare_columns].selection[] == 7
        click_button!(:layout_apply)
        @test manager.layout_cache[:plot_width] == 650 && manager.layout_cache[:compare_columns] == 7
        PDEStudio.apply_layout_options!(Dict{Symbol, Any}(:plot_width => 480, :compare_columns => 2))   # presets / CSV files
        @test w[:plot_width].selection[] == 480 && w[:plot_width].box.displayed_string[] == "480"
        @test w[:compare_columns].selection[] == 2
        click_button!(:layout_apply)

        # 4c. The plot style is chosen on a page of all styles (grouped by base plot, the current one highlighted)
        set_sim_config!(cfg)
        click_button!(:run_button)
        euler_styles = Set(o[2] for opts in values(EULERIAN_PLOT_STYLE_OPTIONS) for o in opts)
        show_tab!(:plot)
        click_button!(:layout_apply)
        style_btn = w[:plot_style].button
        @test style_btn.label[] == "1D Lines  ›"
        style_btn.clicks[] += 1
        @test manager.active_tab[] === :plot && w[:editor_title][] == "Plot style"
        @test hidden(:x_axis) && shown(:editor_back)           # the page replaces the options
        # every grid style, and the particle styles of the 1D data (the particle styles draw Lagrangian data)
        @test Set(manager.editor_page_scopes) == union(euler_styles, Set([:particles_1d, :particles_lines, :particles_colors]))
        @test [w[Symbol("editor_section_", k)].text[] for k in 1:6] == ["Lines", "Scatter", "Contour", "Heatmap", "Volume", "Particles"]
        j_active = findfirst(isequal(:lines_1d), manager.editor_page_scopes)
        @test w[Symbol("editor_page_", j_active)].buttoncolor[] != w[:editor_page_2].buttoncolor[]
        click_button!(:editor_back)                            # back without a change
        @test w[:plot_style].selection[] === :lines_1d && shown(:x_axis)
        style_btn.clicks[] += 1
        j = findfirst(isequal(:scatter_lines), manager.editor_page_scopes)
        w[Symbol("editor_page_", j)].clicks[] += 1
        @test w[:plot_style].selection[] === :scatter_lines && shown(:x_axis)
        @test style_btn.label[] == "Scatter Lines  ›" && manager.flags[:Layout][] == true
        click_button!(:layout_apply)
        @test manager.active_plot_type === :scatter_lines

        # 4d. The UI overview is static: general scopes, every axis variant and every plot type
        show_editor_page!(:ui)
        @test [w[Symbol("editor_section_", k)].text[] for k in 1:4] == ["General", "Labels", "Axes", "Plot styles"]
        @test manager.editor_page_scopes[1:15] == [:axis_general, :hud, :series, :outliers_extrema, :inset,
                                                   :labels, :components, :variables, :methods, :values,
                                                   :x_axis_1d, :y_axis_1d, :x_axis_nd, :y_axis_nd, :z_axis_3d]
        @test w[:editor_page_6].label[] == "Plot"               # the titles and axis labels of the plot
        @test w[:editor_page_3].label[] == "External Series" && w[:editor_page_5].label[] == "Zoom Inset"
        @test w[:editor_page_10].label[] == "Swept Values"
        @test Set(manager.editor_page_scopes[16:end]) == union(euler_styles, Set([:scatter_surface]))   # (particles: their scatter pages)
        @test !(:export in manager.editor_page_scopes)        # the export settings are in the Files tab
        open_scope!(:heatmap_flat)                             # a plot type lists the options it uses
        @test Set(manager.editor_row_keys) == Set(PDEStudio.STYLE_DEPENDENCIES[:heatmap_flat])
        @test w[:editor_title][] == "Heatmap Flat"
        type_into!(:color_map, ":plasma")
        @test manager.ui[:plot_style][:color_map] === :plasma
        # axis variants are kept separately: 1D settings survive a 2D plot and back
        show_editor_page!(:ui, :x_axis_1d)
        type_into!(:padding, "0.3")
        click_menu!(w[:plot_style], :heatmap_flat)
        set_axes_for_dim!(2)
        @test manager.active_plot_type === :heatmap_flat
        @test PDEStudio._axis_ui(:x_axis) === manager.ui[:x_axis_nd]
        click_menu!(w[:plot_style], :lines_1d)
        set_axes_for_dim!(1)
        @test PDEStudio._axis_ui(:x_axis) === manager.ui[:x_axis_1d] && manager.ui[:x_axis_1d][:padding] == 0.3
        # older files and the built-in presets name the active variant `x_axis`
        PDEStudio.set_ui_opt!(:x_axis, :padding, 0.1)
        @test manager.ui[:x_axis_1d][:padding] == 0.1 && !haskey(manager.ui, :x_axis)

        # 4e. The export settings are a page of the Files tab
        click_button!(:tab_files)
        click_button!(:export_settings_button)
        @test w[:editor_title][] == "Export settings" && :animation_FPS in manager.editor_row_keys
        @test hidden(:load_config_button)
        click_button!(:editor_back)
        @test shown(:load_config_button) && manager.active_tab[] === :files

        # 4f. The resolution of the data and the references is a page of the Files tab
        click_button!(:resolution_button)
        @test startswith(w[:editor_title][], "Resolution")
        @test first(manager.editor_row_keys) == (:x, false) && (:t, true) in manager.editor_row_keys
        i = findfirst(isequal((:x, false)), manager.editor_row_keys)
        w[Symbol("editor_row_", i, "_text")].stored_string[] = "300"
        @test PDEStudio.get_resolution(:x) == 300 && manager.flags[:Simulation][] == true
        w[Symbol("editor_row_", i, "_text")].stored_string[] = "abc"
        @test PDEStudio.get_resolution(:x) == 300 && occursin("whole number", w[:status][])
        w[Symbol("editor_row_", i, "_button")].clicks[] += 1   # ↺ restores the default
        @test PDEStudio.get_resolution(:x) == 100
        j = findfirst(isequal((:t, true)), manager.editor_row_keys)
        @test w[Symbol("editor_row_", j, "_text")].displayed_string[] == string(PDEStudio.get_resolution(:t; is_ref = true))
        click_button!(:editor_back)
        @test shown(:load_config_button)
        click_button!(:run_button)

        # 4g. The display names (Labels) and the titles and axis labels of the plot ("Plot") are UI pages
        show_editor_page!(:ui, :methods)
        @test w[:editor_title][] == "Methods" && :upwind in manager.editor_row_keys
        type_into!(:upwind, "Upwind scheme")
        @test manager.labels[:upwind] == "Upwind scheme"
        press_row!(:upwind)                                    # ↺: the built-in name
        @test manager.labels[:upwind] == "Upwind"
        show_editor_page!(:ui, :labels)
        @test w[:editor_title][] == "Plot" && :title in manager.editor_row_keys
        type_into!(:title, "My run")
        @test manager.ui[:labels][:title] == "My run"
        type_into!(:title, "default")

        # 5. Slider rows: only the sliders with a choice to make are shown (no sweep, X on the plot axis here)
        show_tab!(:plot)
        @test shown(:t)
        @test hidden(:param_1) && hidden(:x) && hidden(:y)
        sweep_cfg = SimulationConfig(shared, methods, [:upwind]; varied = create_varied_dict(:cfl => [0.2, 0.5]))
        set_sim_config!(sweep_cfg)
        click_button!(:run_button)
        @test shown(:param_1) && shown(:t)
        @test maximum(w[:param_1].layoutobservables.computedbbox[])[2] > maximum(w[:t].layoutobservables.computedbbox[])[2]
        @test all(k -> from_top(k) == always_pos[k], always)   # the rest stays put

        # 6. Setting a configuration doesn't switch tabs; a rebuilt window opens on the Plot tab and the overviews
        show_tab!(:files)
        set_sim_config!(cfg)
        @test manager.active_tab[] === :files
        show_editor_page!(:ui, :methods)
        fig = launch_plotter()
        display(fig)
        @test manager.active_tab[] === :plot
        @test manager.widgets[:x_axis].blockscene.visible[] && !manager.widgets[:editor_page_1].blockscene.visible[]
        click_button!(:tab_ui)
        @test isnothing(first(manager.editor_view[:ui]))       # the overview again
    end

    # =========================================================================
    # --- METHODS TAB: LIST, FILTER, EDIT, DRAWING ORDER ---
    # =========================================================================
    ingroup("editors") && @testset "Methods tab" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"),
                                     :analytic => create_param_dict())
        cfg = SimulationConfig(shared, methods, [:upwind, :lax_friedrichs]; reference = :exact_advection_factory)
        set_sim_config!(cfg)
        click_button!(:run_button)
        w = manager.widgets
        row_button(m, which) = w[Symbol("method_row_", findfirst(isequal(m), manager.editor_row_keys), "_", which)]
        row_label(m) = w[Symbol("method_row_", findfirst(isequal(m), manager.editor_row_keys), "_label")][]

        # 1. The list: every method in the automatic order, with its state
        manager.method_filter = :all
        click_button!(:tab_methods)
        @test manager.editor_row_keys == [:analytic, :lax_friedrichs, :upwind]
        @test w[:editor_title][] == "Methods  (2 of 3 active)"
        @test row_button(:upwind, :a).label[] == "active" && row_button(:analytic, :a).label[] == "off"
        @test row_button(:upwind, :b).label[] == "Edit ›"

        # 2. The filter cycles active → disabled → all
        click_button!(:method_filter)                          # all → active
        @test manager.method_filter === :active && manager.editor_row_keys == [:lax_friedrichs, :upwind]
        @test w[:method_filter].label[] == "Show: active"
        click_button!(:method_filter)
        @test manager.editor_row_keys == [:analytic]
        click_button!(:method_filter)
        @test manager.method_filter === :all

        # 3. Activating appends to the drawing order and flags a run; deactivating removes the method
        row_button(:analytic, :a).clicks[] += 1
        @test manager.active_config.defaults == [:upwind, :lax_friedrichs, :analytic]
        @test manager.flags[:Simulation][] == true
        @test row_button(:analytic, :a).label[] == "active"
        @test w[:status][] == "analytic activated. Run Simulation to apply."
        row_button(:lax_friedrichs, :a).clicks[] += 1
        @test manager.active_config.defaults == [:upwind, :analytic]
        row_button(:lax_friedrichs, :a).clicks[] += 1
        @test manager.active_config.defaults == [:upwind, :analytic, :lax_friedrichs]

        # 4. Edit opens the parameters of a method, also of an inactive one; ◀ Back returns to the list
        row_button(:upwind, :b).clicks[] += 1
        @test w[:editor_title][] == "upwind" && manager.editor_row_keys == [:scheme]
        @test !w[:method_filter].blockscene.visible[]          # the tools belong to the list
        click_button!(:editor_back)
        @test manager.editor_row_keys == [:analytic, :lax_friedrichs, :upwind]

        # 5. The drawing order: active methods in `defaults` order, moved with ▲ ▼
        click_button!(:method_order)
        @test w[:editor_title][] == "Drawing order (top first)"
        @test manager.editor_row_keys == [:upwind, :analytic, :lax_friedrichs]
        @test row_label(:analytic) == "2.  analytic"
        @test w[:method_order].label[] == "◀ Method list"
        row_button(:lax_friedrichs, :a).clicks[] += 1          # ▲
        @test manager.active_config.defaults == [:upwind, :lax_friedrichs, :analytic]
        row_button(:upwind, :a).clicks[] += 1                  # ▲ on the first: nothing happens
        row_button(:analytic, :b).clicks[] += 1                # ▼ on the last: nothing happens
        @test manager.active_config.defaults == [:upwind, :lax_friedrichs, :analytic]
        row_button(:upwind, :b).clicks[] += 1                  # ▼
        @test manager.editor_row_keys == [:lax_friedrichs, :upwind, :analytic]
        @test occursin("position 2", w[:status][])
        # … the order is the drawing order after the next run
        click_button!(:run_button)
        @test manager.methods[] == [:lax_friedrichs, :upwind, :analytic]
        click_button!(:tab_methods)
        @test first(manager.editor_view[:methods]) === PDEStudio.ORDER_VIEW   # the tab keeps its view
        click_button!(:method_order)
        @test isnothing(first(manager.editor_view[:methods]))

        # 6. Long lists get pages; the page of a method that no longer exists falls back to the list
        lots = create_method_dict((Symbol("m", lpad(i, 2, '0')) => create_param_dict(:scheme => "upwind") for i in 1:PDEStudio.EDITOR_ROWS + 1)...)
        set_sim_config!(SimulationConfig(shared, lots, sort!(collect(keys(lots)))))
        show_editor_page!(:methods)
        @test w[:editor_title][] == "Methods  ($(PDEStudio.EDITOR_ROWS + 1) of $(PDEStudio.EDITOR_ROWS + 1) active)  (1/2)"
        @test length(manager.editor_row_keys) == PDEStudio.EDITOR_ROWS
        click_button!(:editor_next)
        @test manager.editor_row_keys == [Symbol("m", lpad(PDEStudio.EDITOR_ROWS + 1, 2, '0'))]
        @test w[:method_row_1_a].blockscene.visible[] && !w[:method_row_2_a].blockscene.visible[]
        show_editor_page!(:methods, Symbol("m", lpad(PDEStudio.EDITOR_ROWS + 1, 2, '0')))
        @test manager.editor_row_keys == [:scheme]
        set_sim_config!(cfg)
        @test isnothing(first(manager.editor_view[:methods]))
        @test :upwind in manager.editor_row_keys

        # 7. Without methods nothing runs, and the status line says why
        manager.method_filter = :active
        show_editor_page!(:methods)
        for m in copy(manager.editor_row_keys)
            row_button(m, :a).clicks[] += 1
        end
        @test isempty(manager.active_config.defaults)
        click_button!(:run_button)
        @test occursin("No methods selected", w[:status][]) && w[:status_color][] == PDEStudio.STATUS_COLORS[:warn]
        manager.method_filter = :all
    end

    # =========================================================================
    # --- ADVANCED TAB: THE SIMULATIONCONFIG ITSELF ---
    # =========================================================================
    ingroup("editors") && @testset "Advanced tab (raw configuration)" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                     :lax_friedrichs => create_param_dict(:scheme => "lax_friedrichs"))
        set_sim_config!(SimulationConfig(shared, methods, [:upwind]; varied = create_varied_dict(:cfl => [0.2, 0.5])))
        click_button!(:run_button)
        w = manager.widgets
        config = manager.active_config
        function add_raw!(key, T, value)
            w[:raw_add_key].stored_string[] = key
            w[:raw_add_type].i_selected[] = findfirst(o -> o[2] === T, w[:raw_add_type].options[])
            w[:raw_add_value].stored_string[] = value
            click_button!(:raw_add_button)
        end

        # 1. The overview: the raw scopes and every method (inactive ones too)
        click_button!(:tab_advanced)
        @test manager.editor_page_scopes == [:shared, :sweep, :config, PDEStudio.ADV_METHODS]
        @test w[:editor_page_4].label[] == "Methods (2) ›"
        open_scope!(PDEStudio.ADV_METHODS)                       # every method, on full-width rows
        @test manager.editor_row_keys == [:lax_friedrichs, :upwind]
        @test w[:method_row_2_label][] == "upwind  (active)"
        click_button!(:editor_back)

        # 2. Values are shown and parsed as Julia literals: types are visible, text needs quotes
        open_scope!(:shared)
        @test w[:editor_title][] == "Shared  (raw)"
        @test editor_row(:sim_func_name).text.displayed_string[] == ":advection_solver_1d"
        @test editor_row(:N).button.label[] == "✕"
        type_into!(:N, "30")
        @test config.shared[:N] === 30 && manager.flags[:Simulation][] == true
        type_into!(:N, "abc")                                   # no literal: refused
        @test config.shared[:N] === 30 && occursin("no literal", w[:status][])
        type_into!(:N, "\"abc\"")                             # quoted text is text
        @test config.shared[:N] == "abc"
        type_into!(:N, "20")
        show_editor_page!(:advanced, :lax_friedrichs)           # an inactive method
        @test editor_row(:scheme).text.displayed_string[] == "\"lax_friedrichs\""

        # 3. The sweep takes vectors only (no conversion of single values)
        show_editor_page!(:advanced, :sweep)
        @test editor_row(:cfl).text.displayed_string[] == "Float64[0.2, 0.5]"
        type_into!(:cfl, "0.3")
        @test config.varied[:cfl] == [0.2, 0.5] && occursin("vector", w[:status][])
        type_into!(:cfl, "[0.2, 0.3, 0.5]")
        @test config.varied[:cfl] == [0.2, 0.3, 0.5]

        # 4. The fields of the configuration: raw values, no ✕
        show_editor_page!(:advanced, :config)
        @test manager.editor_row_keys == [:defaults, :reference, :postprocess, :sources]
        @test editor_row(:defaults).text.displayed_string[] == "Symbol[:upwind]"
        @test editor_row(:reference).text.displayed_string[] == "nothing"
        @test hidden_now(:raw_add_key)                          # nothing can be added here
        press_row!(:defaults)
        @test config.defaults == [:upwind]

        # 5. Adding keys with a type; existing keys and impossible values are refused; ✕ deletes
        show_editor_page!(:advanced, :shared)
        add_raw!("p", :Float64, "1")
        @test config.shared[:p] === 1.0
        add_raw!("names", Symbol("Vector{Symbol}"), "[a, b]")
        @test config.shared[:names] == [:a, :b] && eltype(config.shared[:names]) === Symbol
        add_raw!("tag", :String, "upwind")
        @test config.shared[:tag] == "upwind"
        add_raw!("bad", :auto, "abc")
        @test !haskey(config.shared, :bad) && occursin("no literal", w[:status][])
        add_raw!("bad", :Int, "1.5")
        @test !haskey(config.shared, :bad)
        add_raw!("N", :Int, "5")
        @test config.shared[:N] === 20 && occursin("exists already", w[:status][])
        press_row!(:p)
        @test !haskey(config.shared, :p)
        show_editor_page!(:advanced, :sweep)
        add_raw!("N", :auto, "[10, 20]")
        @test config.varied[:N] == [10, 20]
        @test :N in values(manager.param_map)                  # a new swept key gets a slider
        press_row!(:N)
        @test !haskey(config.varied, :N)

        # 6. The method list: Edit ›, ✕ deletes (also from the active methods), a new method is added (inactive)
        show_editor_page!(:advanced, PDEStudio.ADV_METHODS)
        @test shown_now(:method_add_button)
        w[:method_add_name].stored_string[] = "#order"                # the name of the drawing-order page: refused
        @test_logs (:warn, r"reserved name") click_button!(:method_add_button)
        @test !haskey(config.methods, Symbol("#order"))
        w[:method_add_name].stored_string[] = "new_scheme"
        click_button!(:method_add_button)
        @test haskey(config.methods, :new_scheme) && !(:new_scheme in config.defaults)
        @test w[:editor_title][] == "new_scheme  (raw)"         # its page is open
        add_raw!("scheme", :String, "upwind")
        @test config.methods[:new_scheme][:scheme] == "upwind"
        click_button!(:editor_back)                            # back to the method list
        @test first(manager.editor_view[:advanced]) === PDEStudio.ADV_METHODS
        i = findfirst(isequal(:upwind), manager.editor_row_keys)
        w[Symbol("method_row_", i, "_b")].clicks[] += 1         # ✕
        @test !haskey(config.methods, :upwind) && isempty(config.defaults)
        @test !(:upwind in manager.editor_row_keys)
        i = findfirst(isequal(:lax_friedrichs), manager.editor_row_keys)
        w[Symbol("method_row_", i, "_a")].clicks[] += 1         # Edit ›
        @test w[:editor_title][] == "lax_friedrichs  (raw)"
    end

    # =========================================================================
    # --- COMPARE OVER TIME & NON-NUMERIC SWEEPS ---
    # =========================================================================
    ingroup("plots-2") && @testset "Compare over Time & Non-numeric Sweeps" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        # A swept key must exist in the parameters (here: shared) to be applied by the backend
        shared = create_param_dict(:cfl => 0.5, :N => 40, :scheme => "upwind", :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:fd => create_param_dict())
        varied = create_varied_dict(:scheme => ["upwind", "lax_friedrichs"])
        set_sim_config!(SimulationConfig(shared, methods, [:fd]; varied = varied))
        click_button!(:run_button)


        click_menu!(manager.widgets[:plot_style], :lines_1d)
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :none)
        click_menu!(manager.widgets[:z_axis], :none)
        click_button!(:layout_apply)

        # The text-valued sweep gets an index slider that shows the swept value
        @test manager.reverse_map[:scheme] == :param_1
        @test manager.widgets[:param_1].range[] == [1, 2]
        @test PDEStudio._slider_value_text(:param_1, 2) == "lax_friedrichs"
        set_close_to!(manager.widgets[:param_1], 2)
        yield()
        @test haskey(manager.caches[1][:fd].primitives, :lines_1d)

        # Compare over the text-valued parameter: one subplot per value
        click_menu!(manager.widgets[:compare_target], :scheme)
        click_button!(:layout_apply)
        @test length(manager.caches) == 2

        # Compare over time: at most MAX_COMPARE_PLOTS evenly spaced time steps
        click_menu!(manager.widgets[:compare_target], :time)
        click_button!(:layout_apply)
        @test 2 <= length(manager.caches) <= MAX_COMPARE_PLOTS
        @test first(manager.compare_state) === :time

        click_menu!(manager.widgets[:compare_target], :none)
        click_button!(:layout_apply)
        @test length(manager.caches) == 1
    end

    # =========================================================================
    # --- INBUILT PRESETS (API & UI) ---
    # =========================================================================
    ingroup("editors") && @testset "Inbuilt Presets & Global Reset" begin
        # 0. Clean Slate
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"))
        config = SimulationConfig(shared, methods, [:upwind])
        set_sim_config!(config)
        
        click_button!(:run_button)

        # 1. Test via Direct API Function Call
        set_plot_preset!(:publication)
        yield()
        @test manager.ui[:labels][:title] == ""
        @test manager.ui[:plot_style][:line_width] == 2.5
        # publication sets every 2D axis variant (3D label offsets keep their defaults), compact3d those of the 3D
        # styles (whatever style is shown)
        @test all(s -> manager.ui[s][:label_offset] == 5.0, filter(!=(:z_axis_3d), PDEStudio.UI_AXIS_SCOPES))
        @test manager.ui[:z_axis_3d][:label_offset] == PDEStudio.MASTER_UI_DICT[:z_axis_3d][:label_offset]
        @test manager.ui[:x_axis_nd][:label_offset_3d] == PDEStudio.MASTER_UI_DICT[:x_axis_nd][:label_offset_3d]
        @test manager.ui[:x_axis_1d][:padding] == 0.0 && manager.ui[:x_axis_nd][:padding] == 0.0
        set_plot_preset!()
        yield()
        x1d_offset = manager.ui[:x_axis_1d][:label_offset]
        set_plot_preset!(:compact3d)
        yield()
        @test manager.ui[:x_axis_nd][:label_offset_3d] == 5.0 && manager.ui[:y_axis_nd][:label_offset_3d] == 5.0
        @test manager.ui[:x_axis_nd][:label_offset] == 15.0   # (the 2D axes of heatmaps keep theirs)
        @test manager.ui[:x_axis_1d][:label_offset] == x1d_offset
        
        y1d_padding = manager.ui[:y_axis_1d][:padding]
        set_plot_preset!(:heatmap)
        yield()
        @test manager.layout_cache[:plot_style] == :heatmap_flat
        # its axis options go to the axes of the heatmap, not to those of the style shown before (1D lines)
        @test manager.ui[:x_axis_nd][:label_offset] == 10.0 && manager.ui[:y_axis_nd][:padding] == 0.0
        @test manager.ui[:y_axis_1d][:padding] == y1d_padding
        
        set_plot_preset!(:compact3d)
        yield()
        @test manager.ui[:z_axis_3d][:label_offset] == 15.0
        
        set_plot_preset!(:nolabels)
        yield()
        @test manager.ui[:labels][:x_label] == ""
        @test manager.ui[:labels][:y_label] == ""

        # 2. Test via the editor: UI → Presets, the Apply button of a preset's row

        click_menu!(manager.widgets[:plot_style], :lines_1d)
        
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :none)
        click_menu!(manager.widgets[:z_axis], :none)
        click_button!(:layout_apply)

        open_presets!(:visual)
        press_preset!(:darkmode, :a)
        yield()
        
        @test manager.ui[:plot_style][:colors] == [:cyan, :magenta, :yellow, :white]
        
        # 3. Test the Global Reset Mechanism
        click_button!(:clear_presets_button)
        yield()
        
        # Verify the UI successfully restored the master default templates rather than being bare empty
        @test haskey(manager.ui, :plot_style)
        @test manager.ui[:plot_style][:line_width] == 3.0 # Master default value
    end
    # =========================================================================
    # --- PLOTTING UTILS (HUD, Outliers & Reference Lines) ---
    # =========================================================================
    # =========================================================================
    # --- PLOTTING UTILS (HUD, Outliers & Reference Lines) ---
    # =========================================================================
    ingroup("plots-2") && @testset "Plotting Utilities: HUD, Outliers & Reference Lines" begin
        # 0. Clean Slate & 1D Scatter Setup
        reset_plotter!()
        fig = launch_plotter()
        display(fig)

        shared = create_param_dict(:cfl => 0.5, :N => 50, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"))
        config = SimulationConfig(shared, methods, [:upwind])
        set_sim_config!(config)
        
        click_button!(:run_button)

        # Set up a 1D Scatter plot configuration

        click_menu!(manager.widgets[:plot_style], :scatter_1d)
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :none)
        click_menu!(manager.widgets[:z_axis], :none)
        click_button!(:layout_apply)
        yield()

        # Safely extract the active Makie Axis from the figure
        ax = nothing
        for c in fig.content
            if c isa Axis
                ax = c
                break
            elseif hasproperty(c, :content) && c.content isa Axis
                ax = c.content
                break
            end
        end

        # 1. Test HUD Injection (Direct Local Call)
        manager.ui[:hud][:visible] = true
        manager.ui[:hud][:mode] = "lines"
        manager.ui[:hud][:points] = Any[(0.1, 0.1), (0.9, 0.9)]
        manager.ui[:hud][:close_loop] = false
        
        plot_HUD!(ax)
        yield()

        hud_plots = [p for p in ax.scene.plots if haskey(p, :label) && p.label[] == "HUD"]
        @test !isempty(hud_plots)

        # 1b. An invalid HUD colour falls back to the default instead of failing inside the render loop
        manager.ui[:hud][:color] = "rde"
        @test_logs (:warn, r"Invalid HUD color") plot_HUD!(ax)
        hud_plots = [p for p in ax.scene.plots if haskey(p, :label) && p.label[] == "HUD"]
        @test !isempty(hud_plots) && Makie.to_color(hud_plots[1].color[]) == Makie.to_color(:red)
        manager.ui[:hud][:color] = :red
        # ... and the editor refuses to store one
        show_editor_page!(:ui, :hud)
        @test_logs (:warn, r"not a valid colour") type_into!(:color, "rde")
        @test manager.ui[:hud][:color] == :red
        type_into!(:color, ":blue")
        @test manager.ui[:hud][:color] == :blue
        type_into!(:color, ":red")

        # 2. Test Reference Lines (Direct Local Call)
        ref_lines = plot_reference_lines!(ax, [-1.0, -2.0]; label="Convergence Ref")
        yield()
        
        @test length(ref_lines) == 2
        @test any(p -> haskey(p, :label) && p.label[] == "Convergence Ref", ax.scene.plots)

        # 3. Test Extrema & Outliers Manager via Pipeline
        manager.ui[:outliers_extrema][:track_max] = true
        manager.ui[:outliers_extrema][:track_min] = true
        manager.ui[:outliers_extrema][:mark_outliers] = true
        manager.ui[:outliers_extrema][:remove_outliers] = false 
        
        # A threshold of 0.0 guarantees any point outside the 25th-75th percentile is flagged
        manager.ui[:outliers_extrema][:outlier_threshold] = 0.0

        # Trigger a plot rebuild so the backend pipeline applies the outlier masks
        click_button!(:plot_button)
        yield()

        extrema_max_plots = [p for p in ax.scene.plots if haskey(p, :label) && p.label[] == "Extrema_Max"]
        outlier_plots = [p for p in ax.scene.plots if haskey(p, :label) && p.label[] == "Outlier"]
        
        @test !isempty(extrema_max_plots)
        @test !isempty(outlier_plots)
    end
    # =========================================================================
    # --- LAGRANGIAN RENDER PIPELINE ---
    # =========================================================================
    ingroup("plots-2") && @testset "Lagrangian Render Pipeline" begin
        # 0. Clean Slate
        reset_plotter!()
        set_mode!(:lagrangian)

        fig = launch_plotter()
        display(fig)

        # 1. Setup Config with 3D data space (x, t, param_1)
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        methods = create_method_dict(:upwind => create_param_dict(:scheme => "upwind"))
        varied = create_varied_dict(:cfl => [0.2, 0.4, 0.5]) 
        
        config = SimulationConfig(
            shared, methods, [:upwind];
            varied = varied
        )
        
        run_all_simulations(config; force_overwrite=true)
        set_sim_config!(config)
        
        click_button!(:run_button)

        # Lagrangian data offers only the scatter styles of its dimension (1D here)
        @test manager.allowed_styles == [:scatter_1d, :scatter_lines, :scatter_colors]

        # --- Test 1D Lagrangian ---
        click_menu!(manager.widgets[:x_axis], :x)
        click_menu!(manager.widgets[:y_axis], :none)
        click_menu!(manager.widgets[:z_axis], :none)
        click_menu!(manager.widgets[:plot_style], :scatter_1d)
        
        click_button!(:layout_apply)
        yield()
        
        @test manager.active_plot_type == :scatter_1d
        @test haskey(manager.caches[1][:upwind].primitives, :scatter_1d)
        # Verify the backend correctly allocated a Lagrangian cache
        @test typeof(manager.caches[1][:upwind]).name.name == :LagrangianPlotCache
    end
    # Particle styles: choosing one shows the data as particles (Lagrangian), any other style on a grid (Eulerian);
    # the switch is live (same window, configuration and look), the data is reloaded for the new kind
    ingroup("editors") && @testset "Particle styles (live switch)" begin
        reset_plotter!()
        set_mode!(:eulerian)
        w() = manager.widgets
        status() = replace(w()[:status][], '\n' => ' ')
        lag = SimulationConfig(create_param_dict(:N => 12, :sim_func_name => :particle_solver_1d),
                               create_method_dict(:a => create_param_dict(), :b => create_param_dict(:v => 2.0)), [:a, :b])
        fig = launch_plotter()
        display(fig)
        @test !haskey(w(), :mode_button)   # no mode toggle: the style decides
        set_sim_config!(lag)
        force_simulation()
        sim(m) = PDEStudio._get_first_valid(manager.plot_data[][m])
        @test sim(:a) isa ESimData                                   # particle data on a grid (converted)

        # the style page offers every grid style and the particle styles of the particles' dimension (1D here)
        w()[:plot_style].button.clicks[] += 1
        @test :heatmap_flat in manager.editor_page_scopes && :particles_1d in manager.editor_page_scopes
        @test !(:particles_2d in manager.editor_page_scopes)
        PDEStudio._choose_plot_style!(:particles_lines)
        @test manager.mode[] === :lagrangian && manager.master_fig === fig && manager.active_config.shared == lag.shared
        @test w()[:plot_style].selection[] === :scatter_lines && w()[:plot_style].button.label[] == "Particle Lines  ›"
        @test sim(:a) isa LSimData && occursin("as particles", status())
        @test haskey(manager.listeners, :Lagrangian_Chain_A) && !haskey(manager.listeners, :Eulerian_Chain_A)
        @test all(last, PDEStudio._resolution_items())               # only the references have a resolution
        # within the particle styles: Apply Layout as usual
        PDEStudio._choose_plot_style!(:particles_colors)
        @test manager.mode[] === :lagrangian && occursin("Apply Layout", status())
        # files store the user-facing name, and loading it restores the particles
        dir = mktempdir()
        PDEStudio.save_params_to_csv("particles", dir, Dict{String, Any}())
        rows = readlines(joinpath(dir, "particles.csv"))
        @test "Scene,Layout,plot_style,:particles_colors" in rows && !any(startswith("Config,Dimensions,mode"), rows)
        PDEStudio._choose_plot_style!(:lines_1d)
        @test manager.mode[] === :eulerian && sim(:a) isa ESimData && w()[:plot_style].button.label[] == "1D Lines  ›"
        @test haskey(manager.listeners, :Eulerian_Chain_A) && !haskey(manager.listeners, :Lagrangian_Chain_A)
        set_sim_config!(joinpath(dir, "particles.csv"))
        @test manager.mode[] === :lagrangian && w()[:plot_style].selection[] === :scatter_colors && manager.master_fig === fig
        # Reset look keeps the kind of data (the default particle style)
        set_plot_preset!()
        @test manager.mode[] === :lagrangian && manager.layout_cache[:plot_style] === :particles_1d
        # names: groups, particle styles, the particle-only type
        @test PDEStudio._resolve_plot_style(:particles) === :particles_1d
        @test PDEStudio._resolve_plot_style(:scatter_surface) === :particles_surface
        @test PDEStudio._resolve_plot_style(:scatter) === :scatter_1d
        set_mode!(:eulerian)
    end

    # launch_plotter(; style), @launch and data whose axes the window doesn't have yet
    ingroup("plots-1") && @testset "Launcher: styles, @launch and the axes of the data" begin
        reset_plotter!()
        set_mode!(:eulerian)
        w() = manager.widgets
        status() = replace(w()[:status][], '\n' => ' ')
        one_method(solver; kw...) = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :sim_func_name => solver, kw...),
                                                     create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind])
        adv = one_method(:advection_solver_1d)

        # a style before any data: a group means its first style; unknown styles are refused
        launch_plotter(; style = :heatmap)
        @test w()[:plot_style].selection[] === :heatmap_flat
        @test_throws ArgumentError launch_plotter(; style = :bogus)

        # @launch style config: runs it and shows 1D data over time as an x-t heatmap
        fig = @launch heatmap adv
        @test fig isa Figure && manager.master_fig === fig
        @test w()[:plot_style].selection[] === :heatmap_flat
        @test w()[:x_axis].selection[] === :x && w()[:y_axis].selection[] === :t
        @test haskey(manager.plot_data[], :upwind) && startswith(status(), "Simulation finished")
        @launch contour_3d adv
        @test w()[:plot_style].selection[] === :contour_3d
        @test_throws ArgumentError PDEStudio._launch_and_show(42, nothing)   # not a configuration

        # Lagrangian data opens as particles; a grid style keeps the Eulerian mode (the particles are converted)
        lag = SimulationConfig(create_param_dict(:N => 10, :sim_func_name => :particle_solver_1d),
                               create_method_dict(:a => create_param_dict()), [:a])
        @launch lag
        @test manager.mode[] === :lagrangian && haskey(manager.plot_data[], :a)
        @launch heatmap lag
        @test manager.mode[] === :eulerian && haskey(manager.plot_data[], :a)

        # a time axis named :iteration: @launch adds it to the dimensions of the window
        iter = one_method(:advection_iterations_1d)
        @launch heatmap iter
        @test :iteration in manager.allowed_dims && haskey(manager.plot_data[], :upwind)
        @test w()[:y_axis].selection[] === :iteration
        @test manager.resolution_base[:iteration] == manager.resolution_base[:t]   # the resolution of a time axis

        # ... window first: the run explains it and stages a rebuild, Run Simulation does it
        set_allowed_dims!((:x, :y, :z, :t))
        fig = launch_plotter()
        display(fig)
        set_sim_config!(iter)
        force_simulation()
        @test !isnothing(manager.pending_domain) && isempty(manager.plot_data[])
        @test occursin("Run Simulation rebuilds the window", status()) && w()[:run_button].buttoncolor[] === :orange
        w()[:run_button].clicks[] += 1
        yield()
        @test :iteration in manager.allowed_dims && manager.master_fig !== fig && isnothing(manager.pending_domain)
        @test haskey(manager.plot_data[], :upwind) && startswith(status(), "Simulation finished")

        set_allowed_dims!((:x, :y, :z, :t))
        set_mode!(:eulerian)
    end

    # A relaunch with another configuration while the animation of the old window plays: the old window must not move
    # the sliders of the new one
    ingroup("plots-1") && @testset "Relaunch while an animation plays" begin
        reset_plotter!()
        set_mode!(:eulerian)
        adv = SimulationConfig(create_param_dict(:N => 100, :c => 1.0, :T => 1.0, :cfl => 0.5, :scheme => "upwind",
                                                 :sim_func_name => :solve_advection_1d),
                               create_method_dict(:fd => create_param_dict()), [:fd];
                               varied = create_varied_dict(:scheme => ["upwind", "lax_friedrichs"]))
        display(launch_plotter(adv; style = :lines))   # (t on a slider, to animate it)
        studio_set!(:scheme => "lax_friedrichs")
        at = manager.widgets[:anim_target]
        at.i_selected[] = findfirst(o -> o[2] === :t, at.options[])
        manager.ui[:export][:animation_time] = 5.0
        click_button!(:play_anim_button)
        sleep(0.5)
        @test manager.is_animating[]
        heat = test_heat_2d()
        display(launch_plotter(heat; style = :heatmap))
        sleep(0.5)
        s = studio_state()
        @test !manager.is_animating[] && s.axes.x === :x && s.axes.y === :y
        @test Dict(sl.name => sl.value for sl in s.sliders) == Dict(:r => first(heat.varied[:r]), :t => 0.0)
        # ... and binding another configuration into the window stops its animation, too
        reset_plotter!()
        display(launch_plotter(adv; style = :lines))
        studio_set!(:scheme => "lax_friedrichs")
        at = manager.widgets[:anim_target]
        at.i_selected[] = findfirst(o -> o[2] === :scheme, at.options[])
        click_button!(:play_anim_button)
        sleep(0.3)
        @test manager.is_animating[]
        set_sim_config!(heat)
        force_simulation()
        sleep(0.5)
        s = studio_state()
        @test !manager.is_animating[] && manager.widgets[:play_anim_button].label[] == "Play Anim"
        @test Dict(sl.name => sl.value for sl in s.sliders)[:r] == first(heat.varied[:r])
        reset_plotter!()
    end

    # Play Anim / Stop, Lock Camera, menus that follow labels and order, and a configuration with fewer methods
    ingroup("plots-1") && @testset "Animation, camera, menus and fewer methods" begin
        reset_plotter!()
        set_mode!(:eulerian)
        fig = launch_plotter()
        display(fig)
        w() = manager.widgets
        status() = replace(w()[:status][], '\n' => ' ')
        shared = create_param_dict(:cfl => 0.5, :N => 20, :sim_func_name => :advection_solver_1d)
        one = SimulationConfig(shared, create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind])
        set_sim_config!(one)
        click_button!(:run_button)
        show_tab!(:plot)
        click_menu!(w()[:plot_style], :lines_1d)
        set_axes_for_dim!(1)

        # 1. Play Anim drives the slider of the animation target, Stop stops it; a plot axis can't be animated
        at = w()[:anim_target]
        at.i_selected[] = findfirst(o -> o[2] === :t, at.options[])
        t_slider = w()[get(manager.reverse_map, :t, :t)]
        v0 = t_slider.value[]
        manager.ui[:export][:animation_time] = 1.0
        click_button!(:play_anim_button)
        @test manager.is_animating[] && w()[:play_anim_button].label[] == "Stop Anim"
        sleep(0.6)
        @test t_slider.value[] != v0
        click_button!(:play_anim_button)
        @test !manager.is_animating[] && isnothing(manager.animation_timer[]) && w()[:play_anim_button].label[] == "Play Anim"
        v1 = t_slider.value[]
        sleep(0.3)
        @test t_slider.value[] == v1
        at.i_selected[] = something(findfirst(o -> o[2] === :x, at.options[]), 1)
        click_button!(:play_anim_button)
        @test !manager.is_animating[]
        # ... and it needs a positive frame rate and duration (warned, the button stays "Play Anim")
        at.i_selected[] = findfirst(o -> o[2] === :t, at.options[])
        for (key, bad) in ((:animation_FPS, 0), (:animation_time, 0.0))
            good = manager.ui[:export][key]
            manager.ui[:export][key] = bad
            @test_logs (:warn, r"Can't animate") click_button!(:play_anim_button)
            @test !manager.is_animating[] && isnothing(manager.animation_timer[]) && occursin("positive numbers", status())
            @test w()[:play_anim_button].label[] == "Play Anim"
            manager.ui[:export][key] = good
        end

        # 2. Lock Camera
        click_button!(:lock_camera_button)
        @test manager.camera_locked[] && w()[:lock_camera_button].label[] == "Camera: Locked"
        click_button!(:lock_camera_button)
        @test !manager.camera_locked[] && isempty(manager.camera_cache) && w()[:lock_camera_button].label[] == "Lock Camera"

        # 3. Renaming a variable (UI → Labels → Variables) relabels the axis menus
        click_button!(:layout_apply)
        @test !manager.flags[:Layout][] && !manager.flags[:Plot][]
        show_editor_page!(:ui, :variables)
        type_into!(:x, "Space")
        @test any(o -> o == ("Space", :x), w()[:x_axis].options[])
        @test !manager.flags[:Layout][] && !manager.flags[:Plot][]   # (only names changed: nothing to apply)
        show_editor_page!(:ui, :components)
        type_into!(:component_1, "Density")
        @test w()[:component].options[][1] == ("Density", 1) && !manager.flags[:Plot][]
        type_into!(:component_1, "default")
        show_editor_page!(:ui, :variables)
        type_into!(:x, "<empty>")                                   # `<empty>` is the empty text, as on other pages
        @test manager.labels[:x] == ""
        @test any(o -> o == ("x", :x), w()[:x_axis].options[])      # a menu shows the key for an empty name
        type_into!(:x, "default")
        @test !any(o -> o[1] == "Space", w()[:x_axis].options[])
        show_tab!(:plot)

        # 4. Two methods and a sweep
        two = SimulationConfig(shared, create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                          :upwind2 => create_param_dict(:scheme => "upwind", :N => 30)),
                               [:upwind, :upwind2]; varied = create_varied_dict(:cfl => [0.4, 0.5]))
        set_sim_config!(two)
        click_button!(:run_button)
        # the compare targets keep their order (not sorted by label)
        @test [o[2] for o in w()[:compare_target].options[]] == [:none, :methods, :component, :time, :cfl, :fields]

        # 5. Compare = methods, then a configuration with fewer active methods (not run yet): plot updates still work
        click_menu!(w()[:compare_target], :methods)
        click_button!(:layout_apply)
        @test length(manager.caches) == 2
        set_sim_config!(one)
        logger = Test.TestLogger(min_level = Base.CoreLogging.Error)
        Base.CoreLogging.with_logger(logger) do
            show_editor_page!(:ui, :x_axis_1d)
            press_row!(:log_scale)                    # an option that replots
            press_row!(:log_scale)
            show_tab!(:plot)
            set_close_to!(w()[:t], 1.0)
            yield()
        end
        @test isempty(logger.logs)
        click_menu!(w()[:compare_target], :none)
        click_button!(:run_button)
        @test length(manager.caches) == 1 && haskey(manager.caches[1], :upwind)
    end

    # What is drawn: references on the domain and at the times of the data, titles with the drawn time, slider
    # positions restored from a CSV over other data, reference lines, style values
    ingroup("plots-1") && @testset "Drawn data: references, times, titles and restored sliders" begin
        reset_plotter!()
        set_mode!(:eulerian)
        fig = launch_plotter()
        display(fig)
        w() = manager.widgets
        cfg = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :sim_func_name => :advection_solver_1d),
                               create_method_dict(:analytical_solution => create_param_dict(),
                                                  :upwind => create_param_dict(:scheme => "upwind")),
                               [:upwind, :analytical_solution]; varied = create_varied_dict(:cfl => [0.2, 0.4, 0.5]),
                               reference = :exact_advection_factory)
        set_sim_config!(cfg)
        click_button!(:run_button)
        click_menu!(w()[:plot_style], :lines_1d)
        set_axes_for_dim!(1)
        cfl_slider() = w()[manager.reverse_map[:cfl]]
        nearest(a, v) = a[findmin(x -> abs(x - v), a)[2]]

        # 1. The numerical curve, the reference and the title show the same time at every slider position
        set_close_to!(cfl_slider(), 0.2)
        yield()
        pdn, pdr = manager.plot_data[][:upwind], manager.plot_data[][:analytical_solution]
        k = findfirst(==(0.2), pdn.active_param_values[1])
        dn, dr = pdn.data[k], pdr.data[k]
        @test dr.axes[2] == dn.axes[2]                 # the reference is evaluated at the times of the data
        for ts in (0.3, 0.598, 1.0, 1.73)
            set_close_to!(w()[:t], ts)
            yield()
            t_drawn = nearest(dn.axes[2], w()[:t].value[])
            @test nearest(dr.axes[2], w()[:t].value[]) == t_drawn
            @test occursin("Time (T) = $(PDEStudio._fmt_value(t_drawn))", manager.plot_titles[1])
            ca = manager.caches[1][:analytical_solution]
            @test maximum(abs.(ca.obs_u[] .- (sin.(ca.obs_x[] .- t_drawn) .+ 2))) < 1e-5
        end

        # 2. Reference lines don't stack listeners on the axis limits (one UI step per slider drag frame)
        ax = first(c for c in fig.content if c isa Axis)
        manager.ui[:plot_style][:reference] = Any[-1.0]
        manager.triggers[:UI][] += 1
        yield()
        n0 = length(ax.finallimits.listeners)
        for _ in 1:20
            manager.triggers[:UI][] += 1
            yield()
        end
        @test length(ax.finallimits.listeners) - n0 < 3
        @test count(p -> haskey(p, :label) && p.label[] == "Reference Lines", ax.scene.plots) == 2   # (the line and its label)
        manager.ui[:plot_style][:reference] = Any[]

        # 3. Style values the renderer can't draw are refused by the editor; filled contours draw with levels = 1
        show_editor_page!(:ui, :contour_f)
        @test_logs (:warn, r"not a valid number of contour levels") type_into!(:levels, "1")
        @test manager.ui[:plot_style][:levels] == 15
        show_tab!(:plot)
        manager.ui[:plot_style][:levels] = 1           # e.g. from a hand-written file
        logger = Test.TestLogger(min_level = Base.CoreLogging.Error)
        Base.CoreLogging.with_logger(logger) do
            click_menu!(w()[:plot_style], :contour_f)
            set_axes_for_dim!(2)
        end
        @test isempty(logger.logs) && manager.active_plot_type === :contour_f
        manager.ui[:plot_style][:levels] = 15
        click_menu!(w()[:plot_style], :lines_1d)
        set_axes_for_dim!(1)
        # ... the same values from a file (CSV, look preset) are ignored with a warning, the current values stay
        bad = joinpath(mktempdir(), "bad_style.csv")
        write(bad, "Category,Scope,Parameter,Value\nUI,plot_style,color_range,\"[1.0]\"\nUI,plot_style,colors,Any[]\n" *
                   "UI,plot_style,line_styles,Any[]\nUI,plot_style,line_width,4.0\n")
        before = deepcopy(manager.ui[:plot_style])
        @test_logs (:warn, r"color_range") (:warn, r"colors") (:warn, r"line_styles") match_mode = :any PDEStudio.load_and_apply_csv!(bad)
        @test manager.ui[:plot_style][:color_range] == before[:color_range] && manager.ui[:plot_style][:colors] == before[:colors]
        @test manager.ui[:plot_style][:line_styles] == before[:line_styles] && manager.ui[:plot_style][:line_width] == 4.0
        # ... and a value that gets in anyway (set from code) doesn't throw out of the UI step
        manager.ui[:plot_style][:color_range] = Any[1.0]
        logger = Test.TestLogger(min_level = Base.CoreLogging.Error)
        Base.CoreLogging.with_logger(logger) do
            click_menu!(w()[:plot_style], :heatmap_flat)
            set_axes_for_dim!(2)
        end
        @test isempty(logger.logs) && manager.active_plot_type === :heatmap_flat
        manager.ui[:plot_style][:color_range] = Any[]
        manager.ui[:plot_style][:line_width] = before[:line_width]
        click_menu!(w()[:plot_style], :lines_1d)
        set_axes_for_dim!(1)

        # 4. A CSV loaded while other data is shown restores its slider positions after Run Simulation
        set_close_to!(cfl_slider(), 0.4)
        yield()
        dir = mktempdir()
        @test PDEStudio.save_params_to_csv("state", dir, Dict("Save Type" => "test"))
        other = deepcopy(cfg)
        other.varied[:cfl] = [0.1, 0.15]
        set_sim_config!(other)
        click_button!(:run_button)
        @test cfl_slider().range[] == [0.1, 0.15]
        PDEStudio.load_and_apply_csv!(joinpath(dir, "state.csv"))
        yield()
        click_button!(:run_button)
        @test cfl_slider().range[] == [0.2, 0.4, 0.5] && cfl_slider().value[] == 0.4
        @test isempty(manager.pending_sliders)
        # ... a position outside the range of the file's own data doesn't stay pending: moving the slider drops it,
        # and without a move the next run applies it (clamped)
        beyond = joinpath(dir, "beyond.csv")
        write(beyond, "Category,Scope,Parameter,Value\nScene,Plot,t,5.0\n")
        PDEStudio.load_and_apply_csv!(beyond)
        @test haskey(manager.pending_sliders, :t) && w()[:t].value[] == last(w()[:t].range[])
        set_close_to!(w()[:t], 0.5)
        yield()
        @test !haskey(manager.pending_sliders, :t)
        set_sim_config!(other)
        click_button!(:run_button)
        @test abs(w()[:t].value[] - 0.5) < 0.05
        PDEStudio.load_and_apply_csv!(beyond)
        click_button!(:run_button)
        @test isempty(manager.pending_sliders) && w()[:t].value[] == last(w()[:t].range[])

        # 5. A sweep that changes the domain (final time): each reference covers the domain of its own sweep point
        tcfg = SimulationConfig(create_param_dict(:cfl => 0.5, :N => 40, :T_end => 1.0, :sim_func_name => :exact_transport_1d),
                                create_method_dict(:analytical_solution => create_param_dict(), :transport => create_param_dict()),
                                [:transport, :analytical_solution]; varied = create_varied_dict(:T_end => [1.0, 2.0]),
                                reference = :exact_advection_factory)
        set_sim_config!(tcfg)
        click_button!(:run_button)
        set_axes_for_dim!(1)
        pdn, pdr = manager.plot_data[][:transport], manager.plot_data[][:analytical_solution]
        for k in 1:2
            @test pdr.data[k].axes[2] == pdn.data[k].axes[2]
            @test extrema(pdr.data[k].axes[1]) == (pdn.data[k].domain.mins[1], pdn.data[k].domain.maxs[1])
        end
        set_close_to!(w()[manager.reverse_map[:T_end]], 2.0)
        yield()
        set_close_to!(w()[:t], last(w()[:t].range[]))
        yield()
        t_drawn = nearest(pdn.data[2].axes[2], w()[:t].value[])
        @test t_drawn > 2.0
        ca = manager.caches[1][:analytical_solution]
        @test maximum(abs.(ca.obs_u[] .- (sin.(ca.obs_x[] .- t_drawn) .+ 2))) < 1e-5   # (the data is exact too)
    end

    # The built-in examples of PDEStudioCore (the quick start of the README) load and run in the studio
    ingroup("plots-2") && @testset "Built-in examples (PDEStudioCore)" begin
        if !isdefined(PDEStudioCore, :test_advection_1d)
            @info "PDEStudioCore $(pkgversion(PDEStudioCore)) has no built-in examples yet; skipping their test."
            @test_skip false
        else
            for (name, mode) in ((:test_advection_1d, :eulerian), (:test_burgers_1d, :eulerian), (:test_heat_1d, :eulerian),
                                 (:test_heat_2d, :eulerian), (:test_poisson_2d, :eulerian), (:test_particles_2d, :lagrangian))
                @testset "$name" begin
                    reset_plotter!()
                    set_mode!(mode)
                    fig = launch_plotter()
                    display(fig)
                    set_sim_config!(getfield(PDEStudioCore, name)())
                    force_simulation()
                    @test startswith(manager.widgets[:status][], "Simulation finished")
                    @test !isempty(manager.plot_data[])
                end
            end
            set_mode!(:eulerian)
        end
    end

    ingroup("plots-1") && @testset "Label offsets of 2D and 3D axes; blank labels from a CSV" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        set_sim_config!(test_heat_2d())
        force_simulation()
        # a heatmap's axes are 2D axes: the compact label gap of the 1D lines, not the distance of the 3D axes
        studio_set!(:plot_style => :heatmap_flat, :x_axis => :x, :y_axis => :y)
        ax = only(PDEStudio._plot_axes())
        @test ax isa Makie.Axis && ax.xlabelpadding[] == 15.0 && ax.ylabelpadding[] == 15.0
        studio_option!(:x_axis_nd, :label_offset, 7.0)
        @test only(PDEStudio._plot_axes()).xlabelpadding[] == 7.0
        studio_set!(:plot_style => :heatmap_surface)
        ax3 = only(PDEStudio._plot_axes())
        @test ax3 isa Makie.Axis3 && ax3.xlabeloffset[] == 60.0 && ax3.ylabeloffset[] == 60.0 && ax3.zlabeloffset[] == 65.0
        studio_option!(:y_axis_nd, :label_offset_3d, 30.0)
        @test only(PDEStudio._plot_axes()).ylabeloffset[] == 30.0
        studio_option!(:x_axis_nd, :label_offset, 15.0)
        studio_option!(:y_axis_nd, :label_offset_3d, 60.0)

        # a quoted label of spaces (to hide a label but keep its room) keeps them; unquoted cells are stripped
        path = joinpath(mktempdir(), "blank.csv")
        write(path, "Category,Scope,Parameter,Value\nUI,labels,y_label,\" \"\nUI,labels,x_label, padded \n")
        PDEStudio.load_and_apply_csv!(path)
        @test manager.ui[:labels][:y_label] == " " && manager.ui[:labels][:x_label] == "padded"
        # ... and the studio's own files write it quoted
        rows = PDEStudio._CSVRows(); PDEStudio._add_ui_rows!(rows)
        path2 = joinpath(mktempdir(), "ui.csv"); PDEStudio._write_rows(path2, rows)
        PDEStudio.set_ui_opt!(:labels, :y_label, "default")
        PDEStudio.load_and_apply_csv!(path2)
        @test manager.ui[:labels][:y_label] == " "
        PDEStudio.set_ui_opt!(:labels, :y_label, "default"); PDEStudio.set_ui_opt!(:labels, :x_label, "default")
    end

    # B9: a legend above the plots in the window wraps to the plots' width and stays inside the plot area of the
    # window (beside the controls, not over them), through the legend menus
    ingroup("plots-1") && @testset "Legend above the plots wraps in the window (B9)" begin
        reset_plotter!()
        fig = launch_plotter(test_heat_1d(); style = :lines_1d)
        display(fig)
        click_menu!(manager.widgets[:legend_base], :top); click_menu!(manager.widgets[:legend_add], :detached)
        studio_set!(:plot_width => 1000)
        leg() = only(filter(b -> b isa Legend, manager.master_fig.content))
        box(x) = x.layoutobservables.computedbbox[]
        within(a, b) = minimum(a)[1] >= minimum(b)[1] - 0.5 && maximum(a)[1] <= maximum(b)[1] + 0.5
        lay() = PDEStudio.Makie.GridLayoutBase.gridcontent(leg()).parent
        @test leg().nbanks[] == 1
        for (i, l) in enumerate(["a long series label number one", "a long series label number two", "a third long label"])
            studio_add_series!(l, [0.0, 0.5, 1.0], [0.1, 0.2, 0.1] .* i; style = :markers)
        end
        for w in (1000, 400, 150)
            studio_set!(:plot_width => w)
            @test within(box(leg()), box(lay())) && maximum(box(leg()))[1] <= size(manager.master_fig.scene)[1] + 0.5
        end
        @test leg().nbanks[] == 7
        png = joinpath(mktempdir(), "legend_wrap_window.png"); save(png, manager.master_fig)
        @test isfile(png)
        studio_set!(:plot_width => 1000)                                 # (wide again: fewer rows)
        @test 2 <= leg().nbanks[] < 7
        studio_clear_series!()
        click_menu!(manager.widgets[:legend_base], :none)
        reset_plotter!()
    end

    # Particle pictures (R6 a–c) through the widgets: the 3D Scatter page of the UI tab lists the marker unit, the
    # categories and the clip, and typing into its rows redraws (the headless testset at the end checks the API)
    ingroup("plots-2") && @testset "Particle pictures on the 3D Scatter page" begin
        reset_plotter!()
        @eval Main function pp_widget_3d(p)
            K = p[:K]; g = range(0.5 / K, 1 - 0.5 / K, length = K)
            x0 = vec([SVector(a, b, c) for a in g, b in g, c in g])
            d = create_sim_data([x0, x0], [[SVector(q[1] + 2q[2] + 4q[3]) for q in x0] for _ in 1:2], [0.0, 1.0], p)
            add_stat!(d, :tags, [[q[3] < 1 / K ? 1.0 : 0.0 for q in x0] for _ in 1:2], :all)
            return d
        end
        cfg = SimulationConfig(create_param_dict(:K => 6, :sim_func_name => :pp_widget_3d),
                               create_method_dict(:a => create_param_dict()), [:a])
        fig = launch_plotter(cfg; style = :particles_3d)
        display(fig)
        w = manager.widgets
        prim() = manager.caches[1][:a].primitives[:scatter_3d]
        pts() = manager.caches[1][:a].obs_pts[]
        @test length(pts()) == 216
        click_button!(:tab_ui)
        open_scope!(:scatter_3d)
        @test Set(manager.editor_row_keys) == Set(PDEStudio.STYLE_DEPENDENCIES[:scatter_3d]) &&
              all(in(manager.editor_row_keys), (:marker_unit, :categorical, :clip_axis, :clip_value, :clip_side, :clip_thickness))
        # the clip: axis, position, side, slab
        type_into!(:clip_value, "0.5")
        type_into!(:clip_axis, ":z")
        @test manager.ui[:plot_style][:clip_axis] === :z && length(pts()) == 108 && all(p -> p[3] <= 0.5, pts())
        type_into!(:clip_side, ":above")
        @test length(pts()) == 108 && all(p -> p[3] >= 0.5, pts())
        type_into!(:clip_side, ":left")                                  # (refused: stays)
        @test manager.ui[:plot_style][:clip_side] === :above
        type_into!(:clip_thickness, "0.2")
        @test length(pts()) == 72                                        # (the slab: the two layers at z = 5/12, 7/12)
        type_into!(:clip_axis, ":none")
        @test length(pts()) == 216
        # markers in spacings (the pixel size 8 kept: a warning in the status line and the log, the size unchanged)
        @test_logs (:warn, r"particle spacings") match_mode = :any type_into!(:marker_unit, ":spacing")
        @test prim().markerspace[] === :data && manager.ui[:plot_style][:marker_size] == 8
        @test studio_state().status.level === :warn && occursin("8 spacings wide", studio_state().status.text)
        press_row!(:marker_unit)                                         # (↺: back to the default)
        @test manager.ui[:plot_style][:marker_unit] === :px && prim().markerspace[] === :pixel
        # categorical colours: the on/off button of the row; the legend replaces the colorbar
        studio_set!(:u_axis => :tags)
        show_editor_page!(:ui); open_scope!(:scatter_3d)               # (the overview again, the page)
        press_row!(:categorical)
        @test manager.ui[:plot_style][:categorical] === true && editor_row(:categorical).button.label[] == "on"
        @test first.(studio_categories(1)) == [0.0, 1.0] && length(manager.category_legends) == 1
        @test !any(b -> b isa Makie.Colorbar, fig.content)
        press_row!(:categorical)
        @test isempty(studio_categories(1)) && isempty(manager.category_legends) && any(b -> b isa Makie.Colorbar, fig.content)
    end

    ingroup("plots-2") && @testset "External Series: styles, error bars and CSV columns in the window" begin
        reset_plotter!()
        fig = launch_plotter()
        display(fig)
        set_sim_config!(test_advection_1d())
        force_simulation()
        studio_set!(:x_axis => :x, :u_axis => :Solution)
        sp = manager.ui[:series]
        series_plots() = [p for p in first(PDEStudio._plot_axes()).scene.plots if haskey(p, :label) && p.label[] == "External Series"]
        dir = mktempdir()
        csv = joinpath(dir, "table.csv")
        write(csv, "case;pos;val;e\nA;0,2;0,5;0,05\nA;0,4;0,6;0,05\nB;0,2;0,3;0,02\nB;0,4;0,35;0,02\n")
        # the columns are options of the page UI → External Series; Load (or a drop) reads them by name
        show_editor_page!(:ui, :series)
        @test all(k -> k in manager.editor_row_keys, (:series_styles, :series_errors, :csv_x, :csv_y, :csv_errors, :csv_group))
        type_into!(:csv_x, "pos"); type_into!(:csv_y, "val"); type_into!(:csv_errors, "e"); type_into!(:csv_group, "case")
        @test sp[:csv_x] == "pos" && sp[:csv_group] == "case"
        PDEStudio._handle_load(csv)
        @test Set(keys(sp[:data])) == Set(["A", "B"]) && sp[:data]["A"] == [(0.2, 0.5), (0.4, 0.6)]
        @test sp[:series_errors]["B"] == [(0.02, 0.02), (0.02, 0.02)]
        @test occursin("columns by name", manager.widgets[:status][])
        @test count(p -> p isa Makie.Errorbars, series_plots()) == 2
        # a look and error bars per series, typed into the page
        show_editor_page!(:ui, :series)
        type_into!(:series_styles, "Dict(\"A\" => Dict(:style => :markers, :marker => :diamond, :marker_size => 14))")
        @test sp[:series_styles]["A"][:style] === :markers
        @test any(p -> p isa Makie.Scatter && p.marker[] == Makie.to_spritemarker(:diamond) && all(==(14), p.markersize[]), series_plots())
        @test_logs (:warn, r"not a valid looks of series") match_mode = :any type_into!(:series_styles, "Dict(\"A\" => Dict(:style => :bars))")
        @test sp[:series_styles]["A"][:style] === :markers
        type_into!(:series_errors, "Dict(\"B\" => [(0.1, 0.2), (0.1, 0.2)])")
        @test sp[:series_errors] == Dict("B" => [(0.1, 0.2), (0.1, 0.2)]) && count(p -> p isa Makie.Errorbars, series_plots()) == 1
        # the export carries them; dropped into the studio again it draws the same
        @test PDEStudio.save_params_to_csv("win", dir, Dict("Save Type" => "Test"))
        studio_clear_series!()
        @test isempty(series_plots())
        PDEStudio._handle_load(joinpath(dir, "win.csv"))
        force_simulation()
        @test sp === manager.ui[:series] || (sp = manager.ui[:series]; true)
        @test manager.ui[:series][:series_errors] == Dict("B" => [(0.1, 0.2), (0.1, 0.2)])
        @test manager.ui[:series][:series_styles]["A"][:marker] === :diamond
        @test count(p -> p isa Makie.Errorbars, series_plots()) == 1
        # empty column options: Load reads the first two numbers of each line, as before
        show_editor_page!(:ui, :series)
        for k in (:csv_x, :csv_y, :csv_errors, :csv_group)
            type_into!(k, "default")
        end
        @test manager.ui[:series][:csv_x] == "" && !first(PDEStudio._series_csv_options())
        studio_clear_series!()
    end
    ingroup("plots-2") && @testset "Panel renderer seam on the GLMakie window" begin
        # (the private `_render_panel!` of the publication figures with a window shown; the headless checks are in
        # the agent group, "Panel renderer seam: ...")
        reset_plotter!(); reset_manager!(); studio_clear_series!()
        set_save_path!(mktempdir()); set_figure_path!(mktempdir())
        fig = launch_plotter(test_heat_2d(); style = :heatmap)
        display(fig)
        m = PDEStudio.manager
        exported = studio_export("window_panel"; formats = [:png])
        listeners = Dict(k => length(o.listeners) for (k, o) in m.triggers)
        window_plots = length(m.main_render_observers)
        panel = Figure(); gl = panel[1, 1] = GridLayout()
        axes = PDEStudio._render_panel!(panel, gl)
        resize_to_layout!(panel)
        file = joinpath(mktempdir(), "panel.png")
        save(file, panel; backend = PDEStudio.CairoMakie, px_per_unit = get(m.ui[:export], :dpi, 300) / 96)
        @test read(file) == read(exported[1])                     # (the export of the same state, byte for byte)
        @test Dict(k => length(o.listeners) for (k, o) in m.triggers) == listeners
        @test length(m.main_render_observers) == window_plots && m.is_open && !m.is_exporting
        @test !isempty(PDEStudio._plot_axes()) && studio_state().status.level !== :error
        # the window goes on working, the panel stays as drawn
        drawn = [hash(p.args[]) for p in first(axes).scene.plots]
        studio_set!(:plot_style => :contour_colors)
        @test studio_state().style === :contour_colors && [hash(p.args[]) for p in first(axes).scene.plots] == drawn
        reset_plotter!(); reset_manager!()
    end
    ingroup("plots-2") && @testset "Grids at their own points on the GLMakie window (B4)" begin
        # (the headless checks are in the rendering group, "Grids at their own points: ...")
        reset_plotter!(); reset_manager!(); studio_clear_series!()
        set_save_path!(mktempdir()); set_figure_path!(mktempdir())
        @eval Main grid_own_window(p) = (g = collect(range(0.0, 1.0, length = p[:n]));
                                         create_sim_data((g, g), [sin(3x) * cos(2y) for x in g, y in g], p))
        fig = launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :grid_own_window, :n => 31));
                             style = :heatmap)
        display(fig)
        w = manager.widgets
        drawn() = size(only(values(studio_data(1).methods)).u)
        @test drawn() == (31, 31) && only(values(manager.caches[1])).obs_x[] == collect(range(0.0, 1.0, length = 31))
        # The Resolution page says that an unset data resolution is a limit; a number typed there is used exactly
        click_button!(:tab_files)
        click_button!(:resolution_button)
        i = findfirst(isequal((:x, false)), manager.editor_row_keys)
        label = w[Symbol("editor_row_", i, "_label")]
        @test endswith(label[], "data, at most")
        w[Symbol("editor_row_", i, "_text")].stored_string[] = "200"
        @test :x in manager.resolution_set && endswith(label[], "data") && manager.flags[:Simulation][]
        click_button!(:run_button)
        @test drawn() == (200, 31)
        # ↺ makes it a limit again: the grid at its own points
        w[Symbol("editor_row_", i, "_button")].clicks[] += 1
        @test !(:x in manager.resolution_set) && PDEStudio.get_resolution(:x) == 100 && endswith(label[], "at most")
        click_button!(:run_button)
        @test drawn() == (31, 31)
        @test studio_state().status.level !== :error
        click_button!(:editor_back)
        reset_plotter!(); reset_manager!()
    end
    ingroup("editors") && @testset "State files as TOML in the window: Export, Load, drop, Browse, presets" begin
        # (the format of new state files is TOML in this testset only: the others of the group write CSV)
        reset_plotter!(); reset_manager!()
        PDEStudio.DEFAULT_STATE_FORMAT[] = :toml
        try
            root = mktempdir()
            mkconfig(N) = SimulationConfig(create_param_dict(:cfl => 0.5, :N => N, :sim_func_name => :advection_solver_1d),
                                           create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind])
            set_sim_config!(mkconfig(20))
            fig = launch_plotter()
            display(fig)
            w = manager.widgets
            status() = replace(w[:status][], '\n' => ' ')
            function wait_status(pred; timeout = 10)
                t0 = time()
                while !pred(status()) && time() - t0 < timeout; sleep(0.05); end
                return pred(status())
            end
            click_button!(:run_button)

            # 1. Export: the figure and the state as TOML next to it
            w[:export_text].stored_string[] = joinpath(root, "win")
            manager.ui[:export][:save_formats] = ["png"]
            click_button!(:export_button)
            toml = joinpath(root, "win.toml")
            @test isfile(joinpath(root, "win.png")) && isfile(toml) && !isfile(joinpath(root, "win.csv"))
            @test PDEStudio.TOML.parsefile(toml)["meta"]["format"] == "pdestudio-state"

            # 2. Load (the path in the box) and Run Simulation: the TOML's configuration
            set_sim_config!(mkconfig(33))
            w[:export_text].stored_string[] = toml
            click_button!(:load_config_button)
            @test occursin("Loaded win.toml", status())
            click_button!(:run_button)
            @test manager.active_config.shared[:N] == 20 && !manager.flags[:Simulation][]

            # 3. A drop of the TOML loads it; a figure manifest dropped on the studio is refused with a clear message
            set_sim_config!(mkconfig(33))
            events(fig.scene).dropped_files[] = [toml]
            @test manager.active_config.shared[:N] == 20 && occursin("Loaded win.toml", status())
            page = joinpath(root, "page.figure.toml")
            write(page, "[figure]\nversion = 1\nwidth = 9\n\n[[panel]]\nid = \"a\"\ncsv = \"win.toml\"\nrow = 1\ncol = 1\n")
            set_sim_config!(mkconfig(33))
            events(fig.scene).dropped_files[] = [page]
            @test occursin("page.figure.toml is a figure manifest", status()) && occursin("render_figure", status())
            @test w[:status_color][] == PDEStudio.STATUS_COLORS[:error] && manager.active_config.shared[:N] == 33
            events(fig.scene).dropped_files[] = [joinpath(root, "notes.txt")]
            @test occursin("Only state files (.toml, .csv)", status())

            # 4. Browse… loads the chosen TOML like Load
            PDEStudio.FILE_DIALOG[] = () -> toml
            click_button!(:browse_button)
            @test wait_status(s -> occursin("Loaded win.toml", s))
            @test manager.active_config.shared[:N] == 20
            # (a browser upload, WGLMakie's picker or drop, stores the TOML and loads it the same way)
            set_sim_config!(mkconfig(33))
            stored = PDEStudio.receive_upload!(["win.toml" => read(toml)])
            @test endswith(stored, joinpath("win", "win.toml")) && manager.active_config.shared[:N] == 20

            # 5. Save (look) on the Files tab writes a TOML preset; the list shows it with a CSV preset; Apply, Edit ›
            manager.ui[:export][:animation_FPS] = 12
            PDEStudio._show_editor_text!(w[:export_text], "Window Look")      # (the box shows what was typed)
            PDEStudio._show_editor_text!(w[:preset_desc_text], "a look as TOML")
            click_button!(:save_presets_button)
            @test isfile(joinpath(preset_dir(), "window_look.toml"))
            PDEStudio.DEFAULT_STATE_FORMAT[] = :csv
            @test save_plot_preset("Window CSV Look"; description = "a look as CSV")
            PDEStudio.DEFAULT_STATE_FORMAT[] = :toml
            manager.ui[:export][:animation_FPS] = 7
            open_presets!(:visual)
            @test :window_look in manager.editor_row_keys && :window_csv_look in manager.editor_row_keys
            press_preset!(:window_look, :a)
            @test manager.ui[:export][:animation_FPS] == 12
            press_preset!(:window_look, :b)
            @test startswith(w[:editor_title][], "Preset: window_look")
            @test ["UI", "export", "animation_FPS", "12"] in manager.preset_file_rows
            click_button!(:editor_back)
        finally
            PDEStudio.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT
            PDEStudio.FILE_DIALOG[] = DEFAULT_FILE_DIALOG
            reset_plotter!(); reset_manager!()
        end
    end
    reset_plotter!()
end

ingroup("rendering") && @testset "Bug hunt 2026-12-08: plot rendering (headless)" begin
    fresh_studio!()

    # 1. Colour, marker and line style of a drawn method come from its style index (as in the legend), also when an
    #    earlier method has no data
    cfg = test_advection_1d()
    cfg.methods[:bogus] = create_param_dict(:scheme => "bogus")   # (its runs fail)
    cfg.defaults = [:exact, :upwind, :bogus, :lax_wendroff]
    as_mk(m) = Makie.scatter!(Makie.Axis(Makie.Figure()[1, 1]), [0.0], [0.0]; marker = m).marker[]   # (the converted marker)
    as_ls(x) = x isa Makie.Linestyle ? x : Makie.to_linestyle(x)
    for (style, prim) in ((:scatter_lines, :scatter_lines), (:scatter_colors, :scatter_colors), (:lines, :lines_1d))
        launch_plotter(cfg; style)
        studio_option!(:plot_style, :dashed_lines, true)
        ui = manager.ui[:plot_style]
        @test haskey(manager.caches[1], :lax_wendroff) && !haskey(manager.caches[1], :bogus)
        for (m, cache) in manager.caches[1]
            k = PDEStudio._style_index(m)
            p = cache.primitives[prim]
            @test Makie.to_value(p.color) == Makie.to_color(ui[:colors][k])
            style === :lines || @test as_mk(p.marker[]) == as_mk(ui[:markers][k])
            style === :scatter_colors || @test as_ls(p.linestyle[]) == as_ls(ui[:line_styles][k])
        end
    end

    # 2. A log axis on a 2D particle plot masks the particles by their position, not by their value (the colour)
    @eval Main function particles_log_mask_sim(p)
        g = range(0.1, 1.0, length = p[:K])
        x0 = vec([SVector(a, b) for a in g, b in g])
        return create_sim_data([x0, x0], [[SVector(sin(2π * q[1])) for q in x0] for _ in 1:2], [0.0, 1.0], p)
    end
    pcfg = SimulationConfig(create_param_dict(:K => 6, :sim_func_name => :particles_log_mask_sim),
                            create_method_dict(:a => create_param_dict()), [:a])
    launch_plotter(pcfg; style = :particles_2d)
    d0 = studio_data(1).methods[:a]
    @test any(<=(0), d0.u) && all(p -> p[2] > 0, d0.points)
    studio_option!(:y_axis_nd, :log_scale, true)
    d1 = studio_data(1).methods[:a]
    @test count(isnan, d1.u) == 0 && length(d1.u) == length(d0.u)   # (the values, hence the colour range, are untouched)
    @test PDEStudio._plot_axes()[1].yscale[] == log10
    pm, um = PDEStudio.apply_log_mask(PDEStudio._plot_axes()[1], ([[SVector(1.0, -1.0), SVector(2.0, 3.0)]], [[-5.0, 2.0]]))
    @test all(isnan, pm[1][1]) && pm[1][2] == SVector(2.0, 3.0) && um == [[-5.0, 2.0]]   # (a particle off the log axis is left out)
    studio_option!(:y_axis_nd, :log_scale, false)

    # 3. A series without a finite point (the reference method of an error statistic) has no legend entry and no
    #    column in the exported data
    set_stat_preset!("hyperbolic")
    launch_plotter(test_advection_1d(); style = :lines)
    studio_set!(:x_axis => :cfl, :u_axis => :l1error)
    studio_set!(:t => 1.0)
    @test !any(isfinite, studio_data(1).methods[:exact].u) && any(isfinite, studio_data(1).methods[:upwind].u)
    labels = last(PDEStudio._collect_legend_elements(manager.ui[:plot_style]))
    @test "upwind" in labels && !("Exact" in labels)
    md = read(studio_export_data(joinpath(mktempdir(), "conv.md")), String)
    @test occursin("upwind", md) && !occursin("Exact", md)
    csv = read(studio_export_data(joinpath(mktempdir(), "conv.csv")), String)
    @test occursin("upwind", csv) && !occursin("Exact", csv)
end

ingroup("rendering") && @testset "Squares in spacings tile: nearest-neighbour spacing, overlap, border, size warning (N2, N6, headless)" begin
    # 0.9.8 drew markers in spacings with PDEStudioCore's `(V/N)^(1/DS)`, a fence-post short for a lattice (2.5 % for
    # n = 40) and far off for a cloud that doesn't fill its box; squares that only touch showed seams; the axis limits cut
    # the border squares in half; switching to spacings kept the pixel size 8 without a word.
    fresh_studio!()
    nn = PDEStudio._nn_spacing
    g = [SVector(0.1i, 0.1j) for i in 0:9 for j in 0:9]
    @test isapprox(nn(g), 0.1; rtol = 1e-9)
    @test isapprox(nn(vcat(g, g)), 0.1; rtol = 1e-9)                                  # (particles at the same place)
    @test isapprox(nn([SVector(0.1i, 0.1j, 0.1k) for i in 0:5 for j in 0:5 for k in 0:5]), 0.1; rtol = 1e-9)
    @test isapprox(nn(vcat(g, [SVector(50.0, 50.0)])), 0.1; rtol = 1e-9)              # (a far particle: the median)
    @test isapprox(nn([Point2f(0.1i, 0.05) for i in 0:20]), 0.1; rtol = 1e-5)         # (a row: one dimension)
    @test isnan(nn([SVector(0.0, 0.0)])) && isnan(nn([SVector(1.0, 1.0), SVector(1.0, 1.0)]))
    # shape: :full (an n × n lattice, no bounds), :disk (the lattice points in a disk: the box isn't filled)
    @eval Main function tile_lattice_2d(p)
        n = p[:n]; h = 1 / n
        xs = [SVector(i * h, j * h) for i in 0:n-1 for j in 0:n-1]
        p[:shape] === :disk && filter!(q -> (q[1] - 0.5)^2 + (q[2] - 0.5)^2 < 0.45^2, xs)
        return create_sim_data(xs, [1 + 0.2 * sin(2π * q[1]) + 0.3 * q[2] for q in xs], p)
    end
    cfg(n, shape) = SimulationConfig(Dict{Symbol, Any}(:sim_func_name => :tile_lattice_2d, :n => n, :shape => shape))
    ps() = manager.ui[:plot_style]
    ax() = PDEStudio._plot_axes()[1]
    # the largest step from a pixel to the lighter of its neighbours two pixels away inside the cloud: a seam
    function seam(path)
        img = PDEStudio.Makie.FileIO.load(path)
        gr = [Float64(PDEStudio.Makie.Colors.Gray(c)) for c in img]
        H, W = size(gr)
        return maximum(max(gr[y, x] - max(gr[y, x-2], gr[y, x+2]), gr[y, x] - max(gr[y-2, x], gr[y+2, x]))
                       for y in round(Int, 0.4H):round(Int, 0.5H), x in round(Int, 0.4W):round(Int, 0.5W))
    end
    dir = mktempdir()
    for (n, shape, cm) in ((40, :full, 6.0), (40, :disk, 6.0), (120, :full, 4.0))
        launch_plotter(cfg(n, shape); style = :particles_2d)
        # N6: the pixel size 8 kept after switching to spacings: a warning, the size unchanged
        @test_logs (:warn, r"particle spacings") match_mode = :any studio_option!(:plot_style, :marker_unit, :spacing)
        @test ps()[:marker_size] == 8
        studio_option!(:plot_style, :markers, Any[:rect]); studio_option!(:plot_style, :marker_size, 1.0)
        # N2: the spacing of the drawn particles is the lattice spacing (0.9.8: 0.024375 and 0.0294 for n = 40)
        @test isapprox(manager.marker_spacing[1], 1 / n; rtol = 1e-5)
        # the half square at the border inside the limits (0.9.8: the limits at the particle centres)
        e = PDEStudio._drawn_marker_extent(ps(), 1)
        @test isapprox(e, (1 + PDEStudio.RECT_OVERLAP) / n; rtol = 1e-5)
        lims = ax().finallimits[]
        x0 = shape === :full ? 0.0 : minimum(q -> q[1], only(values(manager.caches[1])).obs_pts[])
        @test lims.origin[1] <= x0 - e / 2 + 1e-6 && lims.origin[1] > x0 - e
        shape === :full && @test lims.origin[2] <= -e / 2 + 1e-6 && lims.origin[1] + lims.widths[1] >= (n - 1) / n + e / 2 - 1e-6
        # the squares tile: no seams at two resolutions (0.9.8: about 0.4 at size 1)
        for dpi in (150, 317)
            p = studio_export(joinpath(dir, "tile_$(n)_$(shape)_$dpi"); formats = [:png], axis_size = (cm, cm, :cm), dpi = dpi)[1]
            @test seam(p) < 0.05
        end
        reset_manager!()
    end
    # the limits follow a marker size in spacings (a replot); in pixels nothing changes
    launch_plotter(cfg(10, :full); style = :particles_2d)
    studio_option!(:plot_style, :marker_size, 1.0)
    @test_logs studio_option!(:plot_style, :marker_unit, :spacing)                     # (size 1: no warning)
    @test PDEStudio._plot_axes()[1].finallimits[].origin[1] ≈ -0.05 atol = 1e-6       # (circles: half a spacing)
    studio_option!(:plot_style, :marker_size, 2.0)
    @test ax().finallimits[].origin[1] ≈ -0.1 atol = 1e-6
    # squares keep their overlap through a change of the look alone (the look step sets the size again)
    studio_option!(:plot_style, :markers, Any[:rect]); studio_option!(:plot_style, :marker_size, 1.0)
    rect_size() = to_value(only(values(manager.caches[1])).primitives[:scatter_2d].markersize)
    e10 = 0.1 * (1 + PDEStudio.RECT_OVERLAP) / PDEStudio._marker_extent(:rect)
    @test length(rect_size()) == 2 && all(m -> e10 < m < 1.2e10, rect_size())
    studio_option!(:plot_style, :color_map, :plasma)
    @test length(rect_size()) == 2 && all(m -> e10 < m < 1.2e10, rect_size())
    studio_option!(:plot_style, :markers, Any[:circle]); studio_option!(:plot_style, :marker_size, 2.0)
    # a size in spacings above 3 set on its own is meant: no warning; a stored look loads with its own values
    @test_logs studio_option!(:plot_style, :marker_size, 6.0)
    look = joinpath(dir, "look.csv")
    write(look, "Category,Scope,Parameter,Value\nUI,plot_style,marker_unit,:spacing\nUI,plot_style,marker_size,8.0\n")
    studio_option!(:plot_style, :marker_unit, :px)
    PDEStudio.load_and_apply_csv!(look); manager.triggers[:Layout][] += 1
    @test ps()[:marker_unit] === :spacing && ps()[:marker_size] == 8.0
    studio_option!(:plot_style, :marker_unit, :px)
    @test ax().finallimits[].origin[1] > -0.05                                         # (pixels: no margin of markers)
    reset_manager!()
end

ingroup("rendering") && @testset "Usability 0.9.8: line styles note, default colours, External Series in the numbers (N7, headless)" begin
    fresh_studio!()
    P = PDEStudio
    # N7: `line_styles` are drawn only with `dashed_lines`; describe_studio says so where the style has both
    launch_plotter(test_advection_1d(); style = :lines_1d)
    @test manager.ui[:plot_style][:dashed_lines] === false
    @test occursin("line_styles inactive: dashed_lines = false", sprint(describe_studio))
    studio_option!(:plot_style, :dashed_lines, true)
    @test !occursin("line_styles inactive", sprint(describe_studio))
    studio_option!(:plot_style, :dashed_lines, false)
    studio_set!(:plot_style => :heatmap); studio_press!(:update_plot)
    @test !occursin("line_styles inactive", sprint(describe_studio))   # (a style without line styles: no note)

    # default colours: no yellow, every colour legible on white (contrast ≥ 3, as WCAG asks of graphics), and
    # distinct also for red-green colour blindness (CIEDE2000 ≥ 15 between any two, simulated deuteranopia)
    C = P.Makie.Colors
    defaults = P.MASTER_UI_DICT[:plot_style][:colors]
    @test !(:yellow in defaults) && length(defaults) == 6
    rgb(c) = (c0 = P.Makie.to_color(c); C.RGB(C.red(c0), C.green(c0), C.blue(c0)))
    lin(v) = v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055)^2.4
    contrast(c) = 1.05 / (0.2126lin(C.red(c)) + 0.7152lin(C.green(c)) + 0.0722lin(C.blue(c)) + 0.05)
    @test all(c -> contrast(rgb(c)) >= 3, defaults[2:end])   # (the first: black at 0.8)
    cols = rgb.(defaults[2:end])
    @test minimum(C.colordiff(C.deuteranopic(a), C.deuteranopic(b)) for (i, a) in enumerate(cols) for b in cols[i+1:end]) >= 15
    @test manager.ui[:plot_style][:colors] == defaults
    # a state file keeps the colours it stores (the old default list, with yellow)
    old = Any[(:black, 0.8), :blue, :green, :orange, :purple, :yellow]
    studio_set!(:plot_style => :lines_1d); studio_press!(:update_plot)
    studio_option!(:plot_style, :colors, deepcopy(old))
    csv = only(filter(endswith(".csv"), studio_export("old_colours"; formats = :png)))
    studio_option!(:plot_style, :colors, deepcopy(defaults))
    P.load_and_apply_csv!(csv); manager.triggers[:Layout][] += 1
    @test manager.ui[:plot_style][:colors] == old
    studio_option!(:plot_style, :colors, deepcopy(defaults))

    # External Series in studio_data, studio_rates and studio_export_data
    set_stat_preset!("hyperbolic")
    launch_plotter(test_advection_1d(); style = :scatter_lines)
    studio_set!(:x_axis => :cfl, :u_axis => :l1error)
    studio_set!(:t => 1.0)
    studio_add_series!("paper", [0.25, 0.5, 1.0], [0.4, 0.1, 0.025]; errors = [0.01, 0.01, 0.005])
    d = studio_data(1)
    @test collect(keys(d.series)) == ["paper"] && d.series["paper"].x == [0.25, 0.5, 1.0] &&
          d.series["paper"].y == [0.4, 0.1, 0.025] && d.series["paper"].errors == [(0.01, 0.01), (0.01, 0.01), (0.005, 0.005)]
    @test !haskey(d.methods, :paper)   # (the methods as before)
    r = studio_rates(1)
    @test r[:paper] ≈ [-2.0, -2.0] && all(m -> haskey(r, m), keys(d.methods))
    @test occursin("paper: log-log slopes -2, -2", sprint(describe_studio))
    md = read(studio_export_data(joinpath(mktempdir(), "s.md")), String)
    @test occursin("| paper | 0.25 | 0.4 |  |", md) && occursin("| paper | 1 | 0.025 | -2 |", md)
    csvl = readlines(studio_export_data(joinpath(mktempdir(), "s.csv")))
    @test any(==("1,$(P._csv_field(studio_state().plots[1].title)),paper,0.5,0.1,-2.0"), csvl)
    @test count(l -> occursin(",paper,", l), csvl) == 3
    # a label that is also a method's key: its own key in studio_rates
    studio_add_series!("upwind", [0.25, 1.0], [1.0, 0.0625])
    r = studio_rates(1)
    @test r[Symbol("upwind (series)")] ≈ [-2.0] && haskey(r, :upwind) && length(r[:upwind]) == 3
    # series under other axes are not drawn, hence not in the numbers
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    @test isempty(studio_data(1).series) && !haskey(studio_rates(1), :paper)
    studio_clear_series!()
    reset_manager!()
end

ingroup("rendering") && @testset "Grids at their own points: the display resolution as a limit (B4, headless)" begin
    fresh_studio!()
    P = PDEStudio
    @eval Main grid_own_table(p) = create_sim_data(collect(Float64, p[:xs]), collect(Float64, p[:ys]), p)
    @eval Main grid_own_square(p) = (g = collect(range(0.0, 1.0, length = p[:n]));
                                     create_sim_data((g, g), [sin(3x) * cos(2y) + (x > 0.5) for x in g, y in g], p))
    @eval Main grid_own_uneven(p) = (xs = [(i / (p[:n] - 1))^2 for i in 0:p[:n]-1]; create_sim_data(xs, sin.(3 .* xs), p))
    logs_of(f) = first(Test.collect_test_logs(f; min_level = Base.CoreLogging.Info))
    has_log(logs, r) = any(l -> occursin(r, string(l.message)), logs)
    only_cache() = only(values(manager.caches[1]))
    xs = [0.0, 0.005, 0.05, 0.5, 2.0, 100.0]
    table = SimulationConfig(create_param_dict(:sim_func_name => :grid_own_table, :xs => xs,
                                               :ys => [1.0, 0.9995, 0.994, 0.94, 0.77, 0.05]))
    square(n) = SimulationConfig(create_param_dict(:sim_func_name => :grid_own_square, :n => n))

    # 1. The handover's table (six uneven points) is drawn at its six points without set_resolution!
    logs = logs_of(() -> launch_plotter(table; style = :scatter_lines))
    @test only_cache().obs_x[] == xs && !has_log(logs, r"Resampling")
    @test isempty(manager.resolution_set) && P.get_resolution(:x) == 100   # (the setting is unchanged: a limit)

    # 2. A 31 × 31 grid loads as 31 × 31 (no "Resampling" Info), and its run file stays byte for byte as it was, with
    #    the conversion cache off and on
    cfg = square(31)
    run_all_simulations(cfg)
    files = filter(endswith(".jld2"), readdir(joinpath(get_save_path(), "data"); join = true))
    stored = Dict(f => read(f) for f in files)
    set_compute!(false)
    for cache in (false, true)
        enable_cache!(cache)
        logs = logs_of(() -> launch_plotter(cfg; style = :heatmap))
        d = only(values(studio_data(1).methods))
        @test size(d.u) == (31, 31) && length(d.x) == 31 && !has_log(logs, r"Resampling")
        @test all(f -> read(f) == stored[f], files)
    end
    enable_cache!(false); set_compute!(true)

    # 3. A resolution set by the user wins: set_resolution!(:x, 200) still resamples (also above the grid's points)
    set_resolution!(:x, 200)
    @test :x in manager.resolution_set
    logs = logs_of(() -> launch_plotter(cfg; style = :heatmap))
    @test size(only(values(studio_data(1).methods)).u) == (200, 31) && has_log(logs, r"Resampling")
    reset_manager!()
    @test isempty(manager.resolution_set)

    # 4. A finer uneven axis is still resampled to even points, with one warning for the whole load (two runs)
    @test P._is_uneven_axis([0.0, 0.1, 0.4, 1.0]) && !P._is_uneven_axis(collect(range(0.0, 3.0, length = 300)))
    @test !P._is_uneven_axis([0.0, 1.0]) && !P._is_uneven_axis(Float32.(collect(range(0, 1, length = 1000))))
    uneven = SimulationConfig(create_param_dict(:sim_func_name => :grid_own_uneven),
                              create_method_dict(:a => create_param_dict(:n => 300), :b => create_param_dict(:n => 320)),
                              [:a, :b])
    logs = logs_of(() -> launch_plotter(uneven; style = :lines))
    warns = filter(l -> l.level == Base.CoreLogging.Warn && occursin("uneven", string(l.message)), logs)
    @test length(warns) == 1
    @test occursin("x: 300 uneven points → 100 even ones", string(only(warns).message)) &&
          occursin("x: 320 uneven points", string(only(warns).message)) &&
          occursin("set_resolution!(:x, n)", string(only(warns).message))
    @test all(c -> length(c.obs_x[]) == 100, values(manager.caches[1]))
    @test studio_state().status.level === :warn && occursin("uneven", studio_state().status.text)
    # (shown again: the data comes from the plot cache, nothing warns; an even fine grid never warns)
    logs = logs_of(() -> studio_set!(:plot_style => :scatter_lines))
    @test !has_log(logs, r"uneven")
    logs = logs_of(() -> launch_plotter(square(150); style = :heatmap))
    @test !has_log(logs, r"uneven") && size(only(values(studio_data(1).methods)).u) == (100, 100)

    # 5. State files: the data resolutions set are a row of their own, so an export loads as it was drawn; a file
    #    without the row (written by 0.9.6 or earlier: every Resolution_Base row) keeps its resolutions exactly
    for fmt in (:csv, :toml)
        reset_manager!()
        launch_plotter(cfg; style = :heatmap)
        dir = mktempdir()
        @test P.save_params_to_csv("own", dir, Dict{String, Any}(); format = fmt)
        file = joinpath(dir, "own." * string(fmt))
        @test occursin("resolution_set", read(file, String))
        set_resolution!(:y, 7)                                  # (a session setting the file replaces)
        P.load_and_apply_csv!(file)
        @test isempty(manager.resolution_set)
        launch_plotter(cfg; style = :heatmap)
        @test size(only(values(studio_data(1).methods)).u) == (31, 31)
        set_resolution!(:x, 40)
        @test P.save_params_to_csv("set", dir, Dict{String, Any}(); format = fmt)
        reset_manager!()
        P.load_and_apply_csv!(joinpath(dir, "set." * string(fmt)))
        @test manager.resolution_set == Set([:x]) && P.get_resolution(:x) == 40
    end
    reset_manager!()
    old = joinpath(mktempdir(), "old.csv")   # (the Config rows a 0.9.6 export writes)
    write(old, "Category,Scope,Parameter,Value\nConfig,Dimensions,allowed_dims,\"(:x, :y, :z, :t)\"\n" *
               "Config,Dimensions,max_params,2\nConfig,Resolution_Base,t,50\nConfig,Resolution_Base,x,100\n" *
               "Config,Resolution_Base,y,100\nConfig,Resolution_Base,z,100\n")
    P.load_and_apply_csv!(old)
    @test manager.resolution_set == Set([:t, :x, :y, :z])
    launch_plotter(cfg; style = :heatmap)
    @test size(only(values(studio_data(1).methods)).u) == (100, 100)   # (drawn as 0.9.6 drew it)
    reset_manager!()
    bad = joinpath(mktempdir(), "bad.csv")
    write(bad, "Category,Scope,Parameter,Value\nConfig,Dimensions,resolution_set,3\nConfig,Resolution_Base,x,60\n")
    @test_logs (:warn, r"Ignoring the Dimensions row resolution_set") match_mode = :any P.load_and_apply_csv!(bad)
    @test manager.resolution_set == Set([:x])
    reset_manager!()
end
ingroup("rendering") && @testset "Run file lists of any type, External Series without data (B6, B3, headless)" begin
    # B6: `run_all_simulations(…).files` is a `Vector{Union{Nothing, String}}` and `filter(!isnothing, …)` keeps that
    # type, so `launch_plotter(files)` threw a MethodError; any vector is taken now, `nothing` entries are refused.
    # B3: `studio_add_series!` in a studio with no data said "a 3D plot has no plane"; it says to bind a configuration.
    fresh_studio!()
    if PDEStudio._HAS_CONFIG_FROM_FILES
        store = mktempdir(); set_save_path!(store)
        s = run_all_simulations(test_heat_1d())
        @test s.files isa Vector{Union{Nothing, String}}
        files = filter(!isnothing, s.files)
        @test eltype(files) === Union{Nothing, String} && length(files) >= 2
        # 1. the list as it comes opens: one method per file, computing off
        launch_plotter(files[1:2]; style = :lines)
        st = studio_state()
        @test st.config.methods == [:run_1, :run_2] && st.opened_files == abspath.(files[1:2])
        @test !PDEStudio._COMPUTE[]
        # set_sim_config! takes it too (a Vector{Any} as well)
        set_sim_config!(Any[files[2], files[1]]; labels = ["b", "a"])
        @test studio_state().opened_files == abspath.([files[2], files[1]])
        # 2. a `nothing` entry (a run that isn't stored) is refused with a message saying what to do
        with_gap = Union{Nothing, String}[files[1], nothing]
        for f in (() -> launch_plotter(with_gap), () -> set_sim_config!(with_gap))
            err = try f(); nothing catch e; e end
            @test err isa ArgumentError && occursin("entry 2 is `nothing`", err.msg) &&
                  occursin("filter(!isnothing, s.files)", err.msg)
        end
        err = try launch_plotter(Any[files[1], 3]); nothing catch e; e end
        @test err isa ArgumentError && occursin("entry 2 is 3, not the path of a run file", err.msg)
        reset_plotter!()
    else
        @test_skip "run file lists (needs PDEStudioCore with config_from_files)"
    end

    # 3. External Series in a studio with no data: the message says to bind a configuration, not "3D"
    fresh_studio!()
    launch_plotter(; style = :lines_1d)
    err = try studio_add_series!("table", [1.0, 2.0, 3.0], [1.0, 4.0, 9.0]; style = :markers); nothing catch e; e end
    @test err isa ArgumentError && occursin("no data is plotted yet", err.msg) &&
          occursin("bind a configuration first", err.msg) && !occursin("3D", err.msg)
    @test isempty(manager.ui[:series][:data])
    # a 3D plot still says that it has no plane; a 1D plot of data takes the series
    launch_plotter(test_heat_2d(); style = :heatmap_surface)
    err = try studio_add_series!("table", [0.0, 1.0], [0.0, 1.0]); nothing catch e; e end
    @test err isa ArgumentError && occursin("a 3D plot has no plane", err.msg)
    launch_plotter(test_heat_1d(); style = :lines_1d)
    @test studio_add_series!("table", [0.0, 0.5, 1.0], [0.1, 0.2, 0.1]) == 1
    studio_clear_series!()
    reset_plotter!()
end

ingroup("rendering") && @testset "External Series in the order added: series_order, old files alphabetical (B5, headless)" begin
    # B5: the series were drawn alphabetically (`data` is a Dict); they follow the order added now, kept in the look key
    # `series_order`. Files written before it have no `series_order` and draw alphabetically, as then.
    fresh_studio!()
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    launch_plotter(test_advection_1d(); style = :lines_1d)
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    ui() = manager.ui[:series]
    shown() = first.(PDEStudio._shown_series())
    legend() = filter(in(Set(keys(ui()[:data]))), PDEStudio._collect_legend_elements(manager.ui[:plot_style])[2])
    series_colors() = [p.color[] for p in first(PDEStudio._plot_axes()).scene.plots
                       if haskey(p, :label) && p.label[] == "External Series" && p isa Makie.ScatterLines]
    xs = [0.1, 0.5, 0.9]
    add!(name, y) = studio_add_series!(name, xs, y; style = :markers_lines)

    # 1. legend, colours and markers in the order added; the same label again keeps its place
    add!("zeta", [0.2, 0.4, 0.6]); add!("alpha", [0.6, 0.4, 0.2]); add!("mid", [0.0, 0.1, 0.0])
    @test ui()[:series_order] == ["zeta", "alpha", "mid"]
    @test shown() == ["zeta", "alpha", "mid"] && legend() == ["zeta", "alpha", "mid"]
    k0 = length(manager.methods[])
    colors = manager.ui[:plot_style][:colors]
    @test series_colors() == [Makie.to_color(colors[mod1(k0 + j, end)]) for j in 1:3]
    add!("alpha", [0.5, 0.4, 0.3])
    @test shown() == ["zeta", "alpha", "mid"] && ui()[:data]["alpha"][1] == (0.1, 0.5)

    # 2. the option: typed lists reorder; unlisted labels follow alphabetically, unknown ones are ignored
    studio_option!(:series, :series_order, ["mid", "zeta"])
    @test shown() == ["mid", "zeta", "alpha"] && legend() == ["mid", "zeta", "alpha"]
    studio_option!(:series, :series_order, Any[:alpha, "gone", "alpha"])
    @test shown() == ["alpha", "mid", "zeta"]
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_order, "zeta"))
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_order, [1, 2]))
    @test isnothing(PDEStudio._invalid_ui_reason(:series_order, String[]))
    @test_throws ArgumentError studio_option!(:series, :series_order, Dict("a" => 1))
    # a series added after a reorder goes to the end, the shown order kept as a list of all labels
    add!("beta", [0.3, 0.3, 0.3])
    @test ui()[:series_order] == ["alpha", "mid", "zeta", "beta"] && shown()[end] == "beta"
    # the window: the row on UI → External Series, typed into
    show_tab!(:ui); show_editor_page!(:ui, :series)
    i = findfirst(==(:series_order), manager.editor_row_keys)
    @test !isnothing(i)
    manager.widgets[Symbol("editor_row_", i, "_text")].stored_string[] = "[\"beta\", \"zeta\"]"; yield()
    @test shown() == ["beta", "zeta", "alpha", "mid"]
    @test_logs (:warn, r"not a valid order of series") match_mode = :any (manager.widgets[Symbol("editor_row_", i, "_text")].stored_string[] = "42"; yield())
    @test shown() == ["beta", "zeta", "alpha", "mid"]
    # clearing empties the order; the next session starts anew
    studio_clear_series!()
    @test isempty(ui()[:series_order])
    add!("zeta", [0.2, 0.4, 0.6]); add!("alpha", [0.6, 0.4, 0.2]); add!("mid", [0.0, 0.1, 0.0])
    @test shown() == ["zeta", "alpha", "mid"]

    # 3. round trip through CSV and TOML: the order, legend and picture come back
    dir = mktempdir()
    shot(name) = Makie.FileIO.load(only(filter(endswith(".png"), quiet(() -> studio_export(joinpath(dir, name); formats = [:png])))))
    img = shot("new")
    for fmt in (:csv, :toml)
        @test PDEStudio.save_params_to_csv("rt", dir, Dict("Save Type" => "Test"); format = fmt)
        set_plot_preset!()
        @test isempty(ui()[:data]) && isempty(ui()[:series_order])
        PDEStudio.load_and_apply_csv!(joinpath(dir, "rt.$fmt"))
        studio_press!(:run)
        @test ui()[:series_order] == ["zeta", "alpha", "mid"] && legend() == ["zeta", "alpha", "mid"]
        @test shot("rt_$fmt") == img
    end
    @test any(==("series_order = [\"zeta\", \"alpha\", \"mid\"]"), readlines(joinpath(dir, "rt.toml")))

    # 4. a file written before the key (the rows of 0.9.6: no series_order) draws alphabetically, also into a studio
    #    that holds another order of the same labels; a series added then goes after them
    PDEStudio.save_params_to_csv("cur", dir, Dict("Save Type" => "Test"); format = :csv)
    PDEStudio.save_params_to_csv("cur", dir, Dict("Save Type" => "Test"); format = :toml)
    write(joinpath(dir, "old.csv"), join(filter(l -> !startswith(l, "UI,series,series_order,"), readlines(joinpath(dir, "cur.csv"))), "\n") * "\n")
    write(joinpath(dir, "old.toml"), join(filter(l -> !startswith(l, "series_order ="), readlines(joinpath(dir, "cur.toml"))), "\n") * "\n")
    for fmt in (:csv, :toml)
        @test !occursin("series_order", read(joinpath(dir, "old.$fmt"), String))
        studio_option!(:series, :series_order, ["mid", "zeta", "alpha"])   # (the studio's order before the load)
        PDEStudio.load_and_apply_csv!(joinpath(dir, "old.$fmt"))
        studio_press!(:run)
        @test isempty(ui()[:series_order]) && shown() == ["alpha", "mid", "zeta"] && legend() == ["alpha", "mid", "zeta"]
        @test series_colors() == [Makie.to_color(colors[mod1(k0 + j, end)]) for j in 1:3]
    end
    add!("beta", [0.3, 0.3, 0.3])
    @test shown() == ["alpha", "mid", "zeta", "beta"]
    # 5. changed axes replace the series and their order
    studio_set!(:u_axis => :Solution, :x_axis => :t)
    quiet(() -> add!("t1", [1.0, 2.0, 3.0]))
    @test ui()[:series_order] == ["t1"]
    studio_clear_series!()
    reset_plotter!()
end

ingroup("rendering") && @testset "Display transforms of 1D curves, hint for missing statistics (R3, headless)" begin
    fresh_studio!()
    # A solution whose mass drifts by a known amount: M(t) = M(0)(1 + a t²); `:conserved` keeps it exactly
    src = mktempdir()
    write(joinpath(src, "drift_solver.jl"), """
        function drift_solver(p)
            N, a = p[:N], p[:a]
            x = collect(range(0.0, step = 2π / N, length = N))
            t = collect(range(0.0, 1.0, length = 11))
            u = [SVector{1, Float64}((sin(xi) + 2) * (1 + a * tj^2)) for xi in x, tj in t]
            return create_sim_data(x, u, t, p; time_dim = :t, dims = :x)
        end
        """)
    write(joinpath(src, "drift_cfg.jl"), """
        include("drift_solver.jl")
        SimulationConfig(create_param_dict(:N => 32, :sim_func_name => :drift_solver),
                         create_method_dict(:small => create_param_dict(:a => 1e-6), :large => create_param_dict(:a => 1e-3),
                                            :conserved => create_param_dict(:a => 0.0)),
                         [:small, :large, :conserved]; sources = [@__FILE__, joinpath(@__DIR__, "drift_solver.jl")])
        """)
    Base.include(Main, joinpath(src, "drift_solver.jl"))
    set_stat_preset!("hyperbolic")
    PDEStudio.load_config_file!(joinpath(src, "drift_cfg.jl"))
    launch_plotter(manager.active_config; style = :scatter_lines)
    studio_set!(:x_axis => :t, :u_axis => :mass)
    tdata(m) = studio_data(1).methods[m]
    ylabel() = studio_state().plots[1].ylabel
    @test manager.ui[:y_axis_1d][:transform] === :none && ylabel() == "Mass"
    t = tdata(:large).x
    M = Dict(m => copy(tdata(m).u) for m in (:small, :large, :conserved))
    @test M[:large][end] / M[:large][1] - 1 ≈ 1e-3 rtol = 1e-6
    datafiles() = Dict(f => read(f) for (root, _, fs) in walkdir(get_save_path()) for f in joinpath.(root, fs) if endswith(f, ".jld2"))
    stored = datafiles()
    @test !isempty(stored)

    @testset "the values drawn, studied and exported are the transformed ones" begin
        expect = Dict(:abs => m -> abs.(m), :change => m -> m .- m[1], :relative_change => m -> m ./ m[1] .- 1,
                      :abs_relative_change => m -> abs.(m ./ m[1] .- 1), :diff => m -> [NaN; diff(m)],
                      :ratio_to => m -> m ./ M[:large])
        labels = Dict(:abs => "|Mass|", :change => "Mass − Mass₀", :relative_change => "Mass / Mass₀ − 1",
                      :abs_relative_change => "|Mass / Mass₀ − 1|", :diff => "ΔMass", :ratio_to => "Mass / Mass (large)")
        studio_option!(:y_axis_1d, :transform_reference, :large)
        for (kind, f) in expect
            studio_option!(:y_axis_1d, :transform, kind)
            for m in (:small, :large, :conserved)
                @test isequal(tdata(m).u, f(M[m])) || all(isapprox.(filter(isfinite, tdata(m).u), filter(isfinite, f(M[m])); atol = 1e-14))
                @test tdata(m).x == t   # (the x values are untouched)
            end
            @test ylabel() == labels[kind]
            st = studio_state().transform
            @test st.kind === kind && st.applied && isempty(st.notes)
            @test occursin("Transform of the 1D curves (y_axis_1d.transform): $(repr(kind))", sprint(describe_studio))
            kind === :ratio_to && @test all(≈(1.0), tdata(:large).u)
        end
        # the exported numbers and the observed rates: of the drift, whose order in t is 2
        studio_option!(:y_axis_1d, :transform, :abs_relative_change)
        rates = studio_rates(1)
        @test all(r -> isapprox(r, 2.0; atol = 1e-4), rates[:large][2:end]) && isnan(rates[:large][1])
        md = read(studio_export_data(joinpath(mktempdir(), "drift.md")), String)
        @test occursin("Values: |Mass / Mass₀ − 1| (display transform", md)
        csv = readlines(studio_export_data(joinpath(mktempdir(), "drift.csv")))
        row = split(only(filter(l -> startswith(l, "1,,large,1.0,"), csv)), ",")
        @test parse(Float64, row[5]) ≈ 1e-3 rtol = 1e-6
        # nothing was written into the runs
        @test datafiles() == stored
    end

    @testset "log axis: the zeros are left out, the axis stays logarithmic" begin
        studio_option!(:y_axis_1d, :transform, :abs_relative_change)
        studio_option!(:y_axis_1d, :log_scale, true)
        ax = first(PDEStudio._plot_axes())
        @test ax.yscale[] == log10
        @test isnan(tdata(:large).u[1]) && all(isfinite, tdata(:large).u[2:end])
        @test !any(isfinite, tdata(:conserved).u)                       # exactly conserved: nothing to draw
        legend = last(PDEStudio._collect_legend_elements(manager.ui[:plot_style]))
        @test "large" in legend && "small" in legend && !("conserved" in legend)
        lo, hi = ax.finallimits[].origin[2], ax.finallimits[].origin[2] + ax.finallimits[].widths[2]
        @test lo < 1e-8 < 1e-3 < hi && lo > 1e-10                  # (the limits follow the drawn drift, not the mass)
        studio_option!(:y_axis_1d, :log_scale, false)
    end

    @testset "what can't be drawn is said; invalid values are refused" begin
        @test_throws ArgumentError studio_option!(:y_axis_1d, :transform, :log)
        @test_throws ArgumentError studio_option!(:y_axis_1d, :transform, "abs")
        @test_throws ArgumentError studio_option!(:y_axis_1d, :transform_reference, :nope)
        studio_option!(:y_axis_1d, :transform_reference, :none)
        studio_option!(:y_axis_1d, :transform, :ratio_to)
        @test occursin("ratio_to needs a method", only(unique(values(studio_state().transform.notes))))
        @test !any(isfinite, tdata(:large).u) && occursin("ratio_to needs a method", studio_state().status.text)
        v, note = PDEStudio._transform_values(:relative_change, [0.0, 1.0, 2.0], [0.0, 1.0, 2.0])
        @test all(isnan, v) && occursin("first value is 0", note)
        # the first value is the one at the smallest x, whatever the order of the points
        @test PDEStudio._transform_values(:change, [2.0, 0.0, 1.0], [5.0, 1.0, 3.0])[1] == [4.0, 0.0, 2.0]
        @test isequal(PDEStudio._transform_values(:diff, [2.0, 0.0, 1.0], [5.0, 1.0, 3.0])[1], [2.0, NaN, 2.0])
        # other styles draw the data as it is
        studio_option!(:y_axis_1d, :transform, :abs_relative_change)
        studio_set!(:plot_style => :heatmap_flat, :x_axis => :x, :y_axis => :t, :u_axis => :Solution)
        studio_press!(:apply_layout); studio_press!(:update_plot)
        @test !studio_state().transform.applied && minimum(filter(isfinite, only(values(studio_data(1).methods)).u)) > 0.9
        @test occursin("not applied", sprint(describe_studio))
        studio_set!(:plot_style => :scatter_lines, :x_axis => :t, :y_axis => :none, :u_axis => :mass)
        studio_press!(:apply_layout); studio_press!(:update_plot)
        @test studio_state().transform.applied && isapprox(tdata(:large).u[end], 1e-3; rtol = 1e-6)
    end

    @testset "the window: UI → Y Axis (1D), the button steps through the transforms, typing sets one" begin
        studio_option!(:y_axis_1d, :transform, :none)
        show_tab!(:ui)
        show_editor_page!(:ui, :y_axis_1d)
        i = findfirst(==(:transform), manager.editor_row_keys)
        @test !isnothing(i)
        btn = manager.widgets[Symbol("editor_row_", i, "_button")]
        @test btn.label[] == "›"
        btn.clicks[] += 1
        @test manager.ui[:y_axis_1d][:transform] === :abs && ylabel() == "|Mass|"
        for _ in 1:3; btn.clicks[] += 1; end
        @test manager.ui[:y_axis_1d][:transform] === :abs_relative_change && isapprox(tdata(:large).u[end], 1e-3; rtol = 1e-6)
        manager.widgets[Symbol("editor_row_", i, "_text")].stored_string[] = ":diff"
        @test manager.ui[:y_axis_1d][:transform] === :diff && ylabel() == "ΔMass"
        manager.widgets[Symbol("editor_row_", i, "_text")].stored_string[] = ":wavy"   # refused
        @test manager.ui[:y_axis_1d][:transform] === :diff
        # (the page has more rows than fit: transform_reference is on its second page)
        show_editor_page!(:ui, :y_axis_1d; page = 2)
        j = findfirst(==(:transform_reference), manager.editor_row_keys)
        rbtn = manager.widgets[Symbol("editor_row_", j, "_button")]
        rbtn.clicks[] += 1
        @test manager.ui[:y_axis_1d][:transform_reference] === :small
        studio_option!(:y_axis_1d, :transform_reference, :none)
    end

    @testset "the state CSV reproduces the plot; files without the keys load unchanged" begin
        studio_option!(:y_axis_1d, :transform, :abs_relative_change)
        studio_option!(:y_axis_1d, :log_scale, true)
        out1 = studio_export("rt1")
        csv1 = only(filter(endswith(".csv"), out1))
        @test occursin("UI,y_axis_1d,transform,:abs_relative_change", read(csv1, String))
        d1 = read(studio_export_data(joinpath(mktempdir(), "rt1.csv")), String)
        u1 = copy(tdata(:large).u)
        # a reset look, then the export loaded again (the Load button / a drop of the CSV with its blueprint)
        set_plot_preset!()
        @test manager.ui[:y_axis_1d][:transform] === :none
        PDEStudio.load_and_apply_csv!(csv1)
        @test :Simulation in studio_state().pending   # (as the Load button: Run Simulation shows it, from the stored runs)
        studio_press!(:run)
        @test manager.ui[:y_axis_1d][:transform] === :abs_relative_change && isequal(tdata(:large).u, u1)
        @test ylabel() == "|Mass / Mass₀ − 1|" && first(PDEStudio._plot_axes()).yscale[] == log10
        out2 = studio_export("rt2")
        csv2 = only(filter(endswith(".csv"), out2))
        rows(f) = sort(filter(l -> startswith(l, "UI,") || startswith(l, "Scene,"), readlines(f)))
        @test rows(csv1) == rows(csv2)
        @test read(studio_export_data(joinpath(mktempdir(), "rt2.csv")), String) == d1
        # a CSV of an earlier version (no transform rows) loads as before: the data as it is
        old = joinpath(dirname(csv1), "old.csv")   # (next to its blueprint folder)
        write(old, join(filter(l -> !occursin(r"^UI,y_axis_1d,transform", l), readlines(csv1)), "\n") * "\n")
        studio_option!(:y_axis_1d, :transform, :abs)   # (an export is the whole view: it draws without one, also here)
        PDEStudio.load_and_apply_csv!(old)
        studio_press!(:run)
        @test manager.ui[:y_axis_1d][:transform] === :none && ylabel() == "Mass" && tdata(:large).u ≈ M[:large]
        # look presets keep it too, and an older look without the keys applies as before
        studio_option!(:y_axis_1d, :transform, :abs)
        save_plot_preset("t12_look")
        studio_option!(:y_axis_1d, :transform, :none)
        set_plot_preset!(:t12_look)
        @test manager.ui[:y_axis_1d][:transform] === :abs
        look = joinpath(preset_dir(), "t12_look.csv")
        write(look, join(filter(l -> !occursin("transform", l), readlines(look)), "\n") * "\n")
        set_plot_preset!()
        set_plot_preset!(:t12_look)
        @test manager.ui[:y_axis_1d][:transform] === :none
        @test datafiles() == stored
    end

    @testset "why a registered statistic is not offered" begin
        err = try studio_set!(:u_axis => :mass_error); nothing catch e; sprint(showerror, e) end
        @test occursin(":mass_error is a registered statistic that compares with the reference", err)
        @test occursin("the configuration has no reference", err) && occursin(":abs_relative_change", err)
        @test occursin(":mass_error", only(c.label for c in studio_controls() if c.name === :u_axis))
    end
    reset_plotter!(); reset_manager!()   # (the loaded drift configuration would stay bound for the next testset)
end

ingroup("rendering") && @testset "External Series with line width 0 (headless)" begin
    fresh_studio!()
    figs = mktempdir()
    set_figure_path!(figs)
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    launch_plotter(test_advection_1d())
    studio_add_series!("paper", [0.1, 0.2, 0.5], [2.0, 2.5, 2.2])
    studio_option!(:labels, :title, "Zero width")
    series_plots(ax) = [p for p in ax.scene.plots if haskey(p, :label) && p.label[] == "External Series"]
    dark(img, rows, cols) = count(c -> Makie.Colors.Gray(c) < 0.5, img[rows, cols])
    function shot(name)
        files = quiet(() -> studio_export(name; formats = [:png]))
        return Makie.FileIO.load(first(files))
    end

    # a dashed series of width 0 used to make Cairo drop the series, the legend texts and the axis frame
    imgs = Dict{Symbol, Any}()
    for style in (:dash, :solid)
        studio_option!(:series, :line_style, style)
        studio_option!(:series, :line_width, 0.0)
        ps = series_plots(first(PDEStudio._plot_axes()))
        @test length(ps) == 1 && only(ps) isa Makie.Scatter      # markers only, no line
        img = shot("zero_$style")
        h, w = size(img)
        @test dark(img, 1:(h ÷ 8), 1:w) > 200                     # the title
        @test dark(img, 1:h, (3w ÷ 4):w) > 500                    # legend texts and frame
        @test dark(img, (h ÷ 2):h, 1:(w ÷ 8)) > 200               # axis label and ticks
        imgs[style] = img
    end
    @test imgs[:dash] == imgs[:solid]                            # (whatever the line style)
    labels = PDEStudio._collect_legend_elements(manager.ui[:plot_style])[2]
    @test "paper" in labels

    # width > 0 still draws the line, and the width can go back and forth
    studio_option!(:series, :line_style, :dash)
    studio_option!(:series, :line_width, 2.0)
    @test only(series_plots(first(PDEStudio._plot_axes()))) isa Makie.Plot && !(only(series_plots(first(PDEStudio._plot_axes()))) isa Makie.Scatter)
    @test size(shot("two")) == size(imgs[:dash])

    # a method line with a dashed style and width 0 doesn't break the drawing either
    studio_option!(:plot_style, :dashed_lines, true)
    studio_option!(:plot_style, :line_width, 0.0)
    img = shot("method0")
    h, w = size(img)
    @test dark(img, 1:(h ÷ 8), 1:w) > 200 && dark(img, 1:h, (3w ÷ 4):w) > 500
    studio_clear_series!(); reset_plotter!(); reset_manager!()   # (the "paper" series and the line options would stay)
end

ingroup("rendering") && @testset "Component names on the colourbar and the y label (R7, headless)" begin
    fresh_studio!()
    vcfg() = SimulationConfig(create_param_dict(:N => 16, :sim_func_name => :vector_solver_1d), create_method_dict(), Symbol[];
                              varied = create_varied_dict(:N => [16, 32]))
    colorbars() = [c.content for c in PDEStudio._plot_layout().content if c.content isa PDEStudio.Makie.Colorbar]
    ylab(i = 1) = PDEStudio._plot_axes()[i].ylabel[]

    # 1. 1D plot: the y label is "Solution" until the component has a name; the name replaces it
    launch_plotter(vcfg(); style = :lines)
    studio_set!(:component => 2)
    @test ylab() == "Solution"
    PDEStudio.set_label!(:component_2, "momentum")
    studio_set!(:component => 2)
    @test ylab() == "momentum"
    studio_set!(:component => 1)
    @test ylab() == "Solution"                                   # (component 1 has no name)
    PDEStudio.set_label!(:component_1, "Component 1")            # (the default name is no name)
    studio_set!(:component => 1)
    @test ylab() == "Solution"
    studio_set!(:component => 2)
    @test ylab() == "momentum"

    # 2. the explicit label options win over the component name, and so does set_label!(:Solution, ...)
    studio_option!(:labels, :y_label, "my y")
    @test ylab() == "my y"
    studio_option!(:labels, :y_label, "default")
    @test ylab() == "momentum"
    PDEStudio.set_label!(:Solution, "u")
    studio_set!(:component => 2)
    @test ylab() == "u"
    delete!(PDEStudio.manager.labels, :Solution)
    studio_set!(:component => 2)
    @test ylab() == "momentum"

    # 3. Compare: component: each subplot its own name (the compared components 3, 2)
    PDEStudio.set_label!(:component_3, "energy")
    studio_set!(:compare_target => :component, :compare_values => [3, 2])
    @test [ylab(i) for i in 1:2] == ["energy", "momentum"]
    studio_set!(:compare_target => :none)

    # 4. 2D heatmap: the colourbar label
    launch_plotter(vcfg(); style = :heatmap)
    studio_set!(:x_axis => :x, :y_axis => :t, :component => 2)
    @test only(colorbars()).label[] == "momentum"
    studio_set!(:component => 1)
    @test only(colorbars()).label[] == "Solution"
    studio_option!(:labels, :colorbar_label, "density ρ")
    @test only(colorbars()).label[] == "density ρ"
    studio_option!(:labels, :colorbar_label, "default")
    studio_set!(:component => 3)
    @test only(colorbars()).label[] == "energy"
    studio_set!(:compare_target => :component, :compare_values => [3, 2], :compare_link => :colorbar_only)
    @test colorbars() isa Vector                                  # (linked: one colourbar)
    studio_set!(:compare_link => :decoupled)
    @test sort([cb.label[] for cb in colorbars()]) == ["energy", "momentum"]
    studio_set!(:compare_target => :none)

    # 5. A look with labels written before loads unchanged: labels are saved as they are, the names only change the display
    dir = mktempdir()
    studio_export(joinpath(dir, "look"); formats = [:png])
    csv = read(joinpath(dir, "look.csv"), String)
    @test occursin("Scene,Labels,component_2,momentum", csv) && !occursin("Labels,Solution,momentum", csv)
    PDEStudio.manager.labels[:component_2] = "other"
    PDEStudio.load_and_apply_csv!(joinpath(dir, "look.csv"))
    @test PDEStudio.manager.labels[:component_2] == "momentum"
    studio_set!(:component => 2)
    @test only(colorbars()).label[] == "momentum"

    # 6. a scalar field keeps its label, whatever name component_1 has
    reset_plotter!()
    launch_plotter(test_advection_1d(); style = :lines)
    PDEStudio.set_label!(:component_1, "scalar")
    studio_set!(:t => 0.0)
    @test ylab() == "Solution"
    reset_plotter!(); reset_manager!()   # (the component names, e.g. component_1 = "scalar", would stay)
end

# Particle pictures (R6 a–c): marker size in particle spacings, one colour and a legend entry per value of a field,
# and the clip of the 3D particles; all of it part of the look (CSV), a look written before loads as it was drawn
ingroup("rendering") && @testset "Particle pictures: markers in spacings, categories, clip (headless)" begin
    fresh_studio!()
    # K×K (K×K×K) lattices in the unit square (cube), tags 1 bottom, 2 top, 3 sides, 0 inside
    @eval Main function pp_lattice_2d(p)
        K = p[:K]; g = range(0.5 / K, 1 - 0.5 / K, length = K)
        x0 = vec([SVector(a, b) for a in g, b in g])
        tag(q) = q[2] < 1 / K ? 1.0 : q[2] > 1 - 1 / K ? 2.0 : (q[1] < 1 / K || q[1] > 1 - 1 / K) ? 3.0 : 0.0
        d = create_sim_data([x0, x0], [[SVector(sin(2π * q[1]) * cos(2π * q[2])) for q in x0] for _ in 1:2], [0.0, 1.0], p)
        add_stat!(d, :tags, [[tag(q) for q in x0] for _ in 1:2], :all)
        return d
    end
    @eval Main function pp_lattice_3d(p)
        K = p[:K]; g = range(0.5 / K, 1 - 0.5 / K, length = K)
        x0 = vec([SVector(a, b, c) for a in g, b in g, c in g])
        d = create_sim_data([x0, x0], [[SVector(q[1] + 2q[2] + 4q[3]) for q in x0] for _ in 1:2], [0.0, 1.0], p)
        add_stat!(d, :tags, [[q[3] < 1 / K ? 1.0 : 0.0 for q in x0] for _ in 1:2], :all)
        return d
    end
    cfg2 = SimulationConfig(create_param_dict(:K => 12, :sim_func_name => :pp_lattice_2d),
                            create_method_dict(:a => create_param_dict()), [:a]; varied = create_varied_dict(:K => [6, 12]))
    cfg3 = SimulationConfig(create_param_dict(:K => 8, :sim_func_name => :pp_lattice_3d),
                            create_method_dict(:a => create_param_dict()), [:a])
    spacing(K) = 1 / K   # (the nearest-neighbour distance of the drawn particles; PDEStudioCore's spacing is (1 - 1/K)/K)
    ps() = manager.ui[:plot_style]

    # --- (a) marker size in particle spacings ---
    launch_plotter(cfg2; style = :particles_2d)
    studio_set!(:K => 12)
    sc() = manager.caches[1][:a].primitives[:scatter_2d]
    msz(p = sc()) = (m = p.markersize[]; m isa Real ? m : first(m))   # (Makie may hold it as a 2-vector)
    @test ps()[:marker_unit] === :px && sc().markerspace[] === :pixel && msz() == 8
    studio_option!(:plot_style, :marker_unit, :spacing)
    studio_option!(:plot_style, :marker_size, 1.0)
    circ = 0.705f0   # (Makie's :circle is 0.705 of `markersize` wide: size 1 in spacings is a circle one spacing across)
    @test sc().markerspace[] === :data && msz() ≈ spacing(12) / circ
    # the markers are in data units: the same size in data at two export sizes, twice the pixels on twice the axis
    function marker_px(w)
        studio_set!(:plot_width => w, :plot_height => w)
        studio_snapshot(joinpath(mktempdir(), "m.png"))
        ax = PDEStudio._plot_axes()[1]
        return msz(), msz() * ax.scene.viewport[].widths[1] / ax.finallimits[].widths[1]
    end
    (d1, p1), (d2, p2) = marker_px(300), marker_px(600)
    @test d1 == d2 ≈ spacing(12) / circ && isapprox(p2 / p1, 2; rtol = 0.05)
    studio_option!(:plot_style, :marker_size, 0.5)
    @test msz() ≈ 0.5 * spacing(12) / circ   # (an option change: the look step)
    studio_set!(:K => 6)                           # another run: its spacing
    @test msz() ≈ 0.5 * spacing(6) / circ
    @test_throws ArgumentError studio_option!(:plot_style, :marker_unit, :mm)
    studio_option!(:plot_style, :marker_unit, :px)
    @test sc().markerspace[] === :pixel && msz() == 0.5
    studio_option!(:plot_style, :marker_size, 8.0)

    # --- (b) categorical colours with a legend ---
    studio_set!(:K => 12, :u_axis => :tags)
    studio_option!(:plot_style, :color_map, :Set1_4)
    set_value_label!(:tags, 1 => "bottom", 2 => "top")
    @test isempty(studio_categories(1))
    studio_option!(:plot_style, :categorical, true)
    @test studio_categories(1) == [0.0 => "0", 1.0 => "bottom", 2.0 => "top", 3.0 => "3"]
    fig = manager.master_fig
    leg = only(manager.category_legends)
    @test leg isa Makie.Legend && first(only(leg.entrygroups[])) == "Tags" && leg in fig.content
    @test !any(b -> b isa Makie.Colorbar, fig.content)               # (the legend takes the colorbar's place)
    pal = PDEStudio._category_palette(:Set1_4, 4)
    @test pal == Makie.RGBAf.(Makie.to_colormap(:Set1_4))
    tags = studio_data(1).methods[:a].u
    cols = Makie.to_value(sc().color)
    @test cols isa AbstractVector{<:Makie.RGBAf} && all(cols[j] == pal[Int(tags[j]) + 1] for j in eachindex(tags))
    @test occursin("categories (legend): 0 = 0, 1 = bottom, 2 = top, 3 = 3", sprint(describe_studio))
    set_value_label!(:tags, 3 => "sides")
    studio_option!(:labels, :colorbar_label, "patch")                # (a look change redraws the legend)
    @test last(studio_categories(1)[end]) == "sides" && first(only(only(manager.category_legends).entrygroups[])) == "patch"
    studio_option!(:labels, :colorbar_label, "default")
    # a field with more than MAX_CATEGORIES values is drawn with the colormap; studio_option! refuses it
    studio_set!(:u_axis => :Solution)
    @test isempty(studio_categories(1)) && isempty(manager.category_legends) && any(b -> b isa Makie.Colorbar, fig.content)
    @test occursin("refused", studio_state().status.text)
    studio_option!(:plot_style, :categorical, false)
    @test_throws ArgumentError studio_option!(:plot_style, :categorical, true)
    @test ps()[:categorical] === false && isempty(studio_categories(1))
    studio_set!(:u_axis => :tags)
    studio_option!(:plot_style, :categorical, true)
    @test length(studio_categories(1)) == 4
    dir = mktempdir()
    PDEStudio.save_params_to_csv("cats", dir, Dict{String, Any}())
    rows = readlines(joinpath(dir, "cats.csv"))
    @test "UI,plot_style,categorical,true" in rows && "UI,plot_style,marker_unit,:px" in rows

    # --- (c) the clip of the 3D particles ---
    launch_plotter(cfg3; style = :particles_3d)
    studio_option!(:plot_style, :categorical, false)
    pts() = studio_data(1).methods[:a].points
    ax = PDEStudio._plot_axes()[1]
    @test length(pts()) == 512 && ps()[:clip_axis] === :none
    studio_clip!(:z, 0.5)
    @test length(pts()) == 256 && all(p -> p[3] <= 0.5, pts())
    lo, hi = 0.5 / 8, 1 - 0.5 / 8
    @test all(l -> l[1] ≈ lo && l[2] ≈ hi, ax.limits[])            # (the box of all particles)
    studio_clip!(:z, 0.5; side = :above)
    @test length(pts()) == 256 && all(p -> p[3] >= 0.5, pts())
    studio_clip!(:x, 0.5; thickness = 0.3)
    @test length(pts()) == 128 && all(p -> abs(p[1] - 0.5) <= 0.15, pts())
    @test occursin("clip (studio_clip!): the slab |x - 0.5| ≤ 0.15", sprint(describe_studio))
    @test_throws ArgumentError studio_clip!(:w, 0.0)
    @test_throws ArgumentError studio_clip!(:x, 0.0; side = :left)
    @test_throws ArgumentError studio_clip!(:x, 0.0; thickness = -1)
    @test_throws ArgumentError studio_option!(:plot_style, :clip_side, :left)
    @test ps()[:clip_axis] === :x && ps()[:clip_thickness] == 0.3    # (refused calls change nothing)
    # categories and markers in spacings work in 3D, also with the clip
    studio_set!(:u_axis => :tags)
    studio_option!(:plot_style, :categorical, true)
    @test studio_categories(1) == [0.0 => "0", 1.0 => "bottom"]        # (the names of the values stay)
    studio_option!(:plot_style, :marker_unit, :spacing)
    @test manager.caches[1][:a].primitives[:scatter_3d].markerspace[] === :data
    @test isfile(studio_snapshot(joinpath(mktempdir(), "clip.png")))
    # saved with the look and restored from it
    PDEStudio.save_params_to_csv("clip", dir, Dict{String, Any}())
    rows = readlines(joinpath(dir, "clip.csv"))
    @test all(in(rows), ("UI,plot_style,clip_axis,:x", "UI,plot_style,clip_value,0.5", "UI,plot_style,clip_side,:below",
                         "UI,plot_style,clip_thickness,0.3"))
    studio_clear_clip!()
    @test length(pts()) == 512 && ps()[:clip_axis] === :none && ax.limits[] == (nothing, nothing, nothing)
    look = joinpath(dir, "clip_look.csv")   # (the look of the export: its UI rows)
    write(look, join(filter(r -> startswith(r, "Category") || startswith(r, "UI,"), rows), "\n") * "\n")
    PDEStudio.load_and_apply_csv!(look); manager.triggers[:Layout][] += 1   # (as a look preset is applied)
    @test ps()[:clip_axis] === :x && length(PDEStudio._plot_axes()) == 1 && length(pts()) == 128
    # a look written before these options (no such rows) draws as it was drawn: their defaults, not the current values
    old = joinpath(dir, "old_look.csv")
    write(old, "Category,Scope,Parameter,Value\nUI,plot_style,marker_size,6.0\nUI,plot_style,color_map,:plasma\n")
    PDEStudio.load_and_apply_csv!(old); manager.triggers[:Layout][] += 1
    @test ps()[:clip_axis] === :none && ps()[:categorical] === false && ps()[:marker_unit] === :px
    @test ps()[:marker_size] == 6.0 && ps()[:color_map] === :plasma && length(pts()) == 512
    @test manager.caches[1][:a].primitives[:scatter_3d].markerspace[] === :pixel
    # (a file without plot_style rows leaves them alone)
    studio_clip!(:y, 0.5)
    write(old, "Category,Scope,Parameter,Value\nUI,labels,title,clipped\n")
    PDEStudio.load_and_apply_csv!(old)
    @test ps()[:clip_axis] === :y
    studio_clear_clip!()
    reset_plotter!()
    reset_manager!()   # (the look files above set UI options, e.g. the title `clipped`: later testsets start fresh)
end

ingroup("rendering") && @testset "Markers in spacings: size 1 is the drawn extent (B10, headless)" begin
    # `marker_unit = :spacing` passed `marker_size · spacing` to Makie, whose `:circle` is only 0.705 of `markersize`
    # across (`:rect` 0.63): circles of size 1 covered about half the lattice. The size is the marker's drawn extent now.
    fresh_studio!()
    @eval Main function ms_lattice_2d(p)
        K = p[:K]; g = range(0.5 / K, 1 - 0.5 / K, length = K)
        x0 = vec([SVector(a, b) for a in g, b in g])
        return create_sim_data([x0], [[SVector(q[1] + q[2]) for q in x0]], [0.0], p)
    end
    cfg = SimulationConfig(create_param_dict(:K => 10, :sim_func_name => :ms_lattice_2d),
                           create_method_dict(:a => create_param_dict()), [:a])
    h = 1 / 10                       # (the nearest-neighbour distance of the lattice; PDEStudioCore says (1 - 1/10)/10)
    ext = PDEStudio._marker_extent
    @test isapprox(ext(:circle), 0.705; atol = 1e-3) && isapprox(ext(:rect), 0.6314; atol = 1e-3)
    @test ext('o') == 1.0 && ext(:no_such_marker) == 1.0   # (no bounding box: the size as given)
    launch_plotter(cfg; style = :particles_2d)
    sc() = manager.caches[1][:a].primitives[:scatter_2d]
    msz() = (m = sc().markersize[]; m isa Real ? m : first(m))
    ps() = manager.ui[:plot_style]
    drawn() = msz() * ext(ps()[:markers][1])               # the drawn extent in data units
    @test sc().markerspace[] === :pixel && msz() == 8        # (pixels: unchanged)
    studio_option!(:plot_style, :marker_unit, :spacing)
    studio_option!(:plot_style, :marker_size, 1.0)
    @test sc().markerspace[] === :data && ps()[:markers][1] === :circle && isapprox(drawn(), h; rtol = 1e-5)
    # the extent of each marker: squares of size 1 tile the lattice (an option change, the look step; squares overlap by
    # `RECT_OVERLAP` and half a figure unit, so the drawn size is a little larger)
    studio_option!(:plot_style, :markers, Any[:rect, :circle])
    o = 1 + PDEStudio.RECT_OVERLAP
    @test isapprox(PDEStudio._drawn_marker_extent(ps(), 1), o * h; rtol = 1e-5) && h * o < drawn() < h * (o + 0.05)
    studio_option!(:plot_style, :marker_size, 0.5)
    @test isapprox(PDEStudio._drawn_marker_extent(ps(), 1), 0.5o * h; rtol = 1e-5) && 0.5o * h < drawn() < h * (0.5o + 0.05)
    # in the picture: a circle of size 0.8 is 0.8 spacings across (the rows through the centres: runs of coloured pixels
    # as long as the diameter, their starts one lattice distance 1/K apart; at size 1 they touch and the runs join)
    studio_option!(:plot_style, :markers, Any[:circle, :rect]); studio_option!(:plot_style, :marker_size, 0.8)
    studio_set!(:plot_width => 400, :plot_height => 400)
    img = PDEStudio.Makie.FileIO.load(studio_snapshot(joinpath(mktempdir(), "m.png")))
    coloured(c) = (r = (Float64(c.r), Float64(c.g), Float64(c.b)); maximum(r) - minimum(r) > 0.15)
    function runs(row)   # (start, length) of each run of coloured pixels
        out = Tuple{Int, Int}[]; k = 0
        for (n, c) in enumerate(row)
            if coloured(c)
                k == 0 && push!(out, (n, 0)); k += 1; out[end] = (out[end][1], k)
            else
                k = 0
            end
        end
        return out
    end
    # (the colourbar is a run of its own in each row: the median run of a row and the median distance of the starts)
    med(v) = sort(v)[(length(v) + 1) ÷ 2]
    rows = filter(r -> length(r) >= 5, [runs(view(img, j, :)) for j in axes(img, 1)])
    dpx = maximum(r -> med(last.(r)), rows)
    centre = rows[findfirst(r -> med(last.(r)) == dpx, rows)]
    starts = [first(x) for x in centre if abs(last(x) - dpx) <= 1]
    pitch = med(diff(starts))
    @test isapprox(dpx / pitch, 0.8; rtol = 0.06)            # (0.9.8: 0.72, PDEStudioCore's spacing; before: 0.705 of that)
    # a look written before (the same keys) loads and draws in the new meaning
    dir = mktempdir(); old = joinpath(dir, "old_look.csv")
    write(old, "Category,Scope,Parameter,Value\nUI,plot_style,marker_unit,:spacing\nUI,plot_style,marker_size,1.0\n")
    studio_option!(:plot_style, :marker_unit, :px)
    PDEStudio.load_and_apply_csv!(old); manager.triggers[:Layout][] += 1   # (as a look preset is applied)
    @test sc().markerspace[] === :data && isapprox(drawn(), h; rtol = 1e-5)
    reset_plotter!()
    reset_manager!()
end

ingroup("rendering") && @testset "Legends above or below the plots wrap to their width (B9, headless)" begin
    # A detached legend at the top or bottom is one row of entries whose cell (the plots' columns) doesn't make room
    # for it: a long one ran off both sides of the window and the export. It is wrapped into more rows now, and one too
    # wide even with one entry per row pads the plot layout on the side where it reaches past the labels.
    fresh_studio!()
    P = PDEStudio
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_set!(:legend_base => :top, :legend_add => :detached, :plot_width => 1000)
    fig() = manager.master_fig
    leg() = only(filter(b -> b isa Legend, fig().content))
    lay() = P.Makie.GridLayoutBase.gridcontent(leg()).parent
    fits(l = leg()) = !P._legend_overflows(l, 1)
    inside(l = leg()) = (b = l.layoutobservables.computedbbox[]; minimum(b)[1] >= -0.5 && maximum(b)[1] <= size(fig().scene)[1] + 0.5)
    am0 = lay().alignmode[]
    # 1. a legend that fits stays one row, its layout untouched
    @test leg().orientation[] === :horizontal && leg().nbanks[] == 1 && fits() && lay().alignmode[] == am0
    # 2. long entries: wrapped into the fewest rows that fit the plots' width
    for (i, l) in enumerate(["a long series label number one", "a long series label number two", "a third long label"])
        studio_add_series!(l, [0.0, 0.5, 1.0], [0.1, 0.2, 0.1] .* i; style = :markers)
    end
    n = P._legend_entry_count(leg())
    @test n == 7
    k = Int(leg().nbanks[])
    @test 2 <= k < n && fits() && inside() && lay().alignmode[] == am0
    leg().nbanks[] = k - 1                                             # (one row fewer doesn't fit)
    @test !fits()
    leg().nbanks[] = k
    # 3. narrow plots: one entry per row is still too wide; the layout is padded, the legend lies inside the figure
    studio_set!(:plot_width => 150)
    @test leg().nbanks[] == n && !fits() && inside() && haskey(P._WIDENED_LAYOUTS, lay())
    w_axis = PDEStudio._plot_axes()[1].layoutobservables.computedbbox[].widths[1]
    @test isapprox(w_axis, 150; atol = 1)                              # (the axis keeps its width)
    # 4. wide plots again: back to fewer rows, the padding goes; without a legend nothing stays behind
    studio_set!(:plot_width => 1000)
    @test leg().nbanks[] == k && fits() && lay().alignmode[] == am0 && !haskey(P._WIDENED_LAYOUTS, lay())
    studio_set!(:plot_width => 150)
    gl = lay()
    studio_set!(:legend_base => :none)
    @test !any(b -> b isa Legend, fig().content) && gl.alignmode[] == am0 && !haskey(P._WIDENED_LAYOUTS, gl)
    # 5. the export (the handover's case: the publication preset, an axis of 6 cm): the legend's frame lies inside the
    #    image, clear of its left and right edges, in more than one row; the same at the bottom
    set_plot_preset!(:publication)
    for (pos, name) in ((:top, "top"), (:bottom, "bottom"))
        studio_set!(:legend_base => pos, :legend_add => :detached)
        f = studio_export(joinpath(mktempdir(), "legend_$name"); formats = [:png], axis_size = (6.0, 4.0, :cm))[1]
        img = P.Makie.FileIO.load(f)
        dark(c) = Float64(c.r) + Float64(c.g) + Float64(c.b) < 0.6
        rows = pos === :top ? (1:size(img, 1) ÷ 3) : (2size(img, 1) ÷ 3:size(img, 1))   # (the legend's part)
        cols = [j for j in axes(img, 2) if any(i -> dark(img[i, j]), rows)]
        @test first(cols) > 10 && last(cols) < size(img, 2) - 10
    end
    # (the window afterwards: as before the export)
    studio_set!(:plot_width => 1000)
    studio_clear_series!()
    @test leg().nbanks[] == 1 && lay().alignmode[] == am0
    set_plot_preset!()
    reset_plotter!()
    reset_manager!()
end

ingroup("rendering") && @testset "3D axis labels and colourbar gap (headless)" begin
    fresh_studio!()

    # a vessel of particles: tick labels like "−0.1" and "0.15" at the default sizes
    @eval Main function vessel_particles_3d(p)
        n = p[:n]
        pts = vec([SVector(0.15 * j / n * cos(2π * i / n), 0.15 * j / n * sin(2π * i / n), 0.6 * k / n)
                   for i in 1:n, j in 1:n, k in 1:n])
        return create_sim_data([pts, pts], [[SVector(1000.0 + 50 * q[3]) for q in pts] for _ in 1:2], [0.0, 1.0], p)
    end
    vessel = SimulationConfig(create_param_dict(:n => 5, :sim_func_name => :vessel_particles_3d),
                              create_method_dict(:a => create_param_dict()), [:a])
    cb_gap() = (gl = PDEStudio._plot_layout(); c = last(only(manager.layout_dict[][:Colorbars]));
                gl.addedcolgaps[c - 1].x)
    window_width() = PDEStudio._studio_window().scene.viewport[].widths[1]

    # 1. defaults: the labels clear the tick labels, the margins make room for them, the colourbar is near the box
    @test PDEStudio.MASTER_UI_DICT[:x_axis_nd][:label_offset_3d] == 60.0
    @test PDEStudio.MASTER_UI_DICT[:y_axis_nd][:label_offset_3d] == 60.0
    @test PDEStudio.MASTER_UI_DICT[:z_axis_3d][:label_offset] == 65.0
    @test PDEStudio.MASTER_UI_DICT[:axis_general][:colorbar_gap] == 16.0
    launch_plotter(vessel; style = :particles_3d)
    ax = only(PDEStudio._plot_axes())
    @test ax isa Makie.Axis3 && (ax.xlabeloffset[], ax.ylabeloffset[], ax.zlabeloffset[]) == (60.0, 60.0, 65.0)
    @test ax.protrusions[] == (45.0, 30.0, 50.0, 30.0)   # (z label on the left, x and y labels below)
    @test cb_gap() == 16.0 - 30.0                        # (Makie's 30 px margin of the 3D axis counted in)

    # 2. the gap is an option (studio_option! and the UI tab), negative values move the colourbar closer
    studio_option!(:axis_general, :colorbar_gap, -10.0)
    @test cb_gap() == -40.0
    show_editor_page!(:ui, :axis_general)
    i = findfirst(isequal(:colorbar_gap), manager.editor_row_keys)
    @test !isnothing(i)
    row_text, row_button = manager.widgets[Symbol("editor_row_", i, "_text")], manager.widgets[Symbol("editor_row_", i, "_button")]
    row_text.stored_string[] = "4"; yield()
    @test manager.ui[:axis_general][:colorbar_gap] == 4.0 && cb_gap() == 4.0 - 30.0
    @test PDEStudio._apply_editor_input!(:ui, :axis_general, :colorbar_gap, manager.ui[:axis_general], ":far", nothing) == false
    @test manager.ui[:axis_general][:colorbar_gap] == 4.0
    row_button.clicks[] += 1; yield()                      # (the row's button: back to the default)
    @test manager.ui[:axis_general][:colorbar_gap] == 16.0 && cb_gap() == -14.0
    @test_throws Exception studio_option!(:axis_general, :colorbar_gap, "far")
    studio_option!(:axis_general, :colorbar_gap, 16.0)

    # 3. a turned camera: the z label on the right gets its whole room there (clear of the colourbar), the window grows
    w0 = window_width()
    studio_view!(azimuth = rad2deg(1.275π) + 90)
    ax = only(PDEStudio._plot_axes())
    @test ax.protrusions[] == (30.0, 65.0 + 24.0 + 6.0, 50.0, 30.0)
    @test window_width() > w0
    @test cb_gap() == -14.0
    studio_reset_view!()
    ax = only(PDEStudio._plot_axes())
    @test ax.protrusions[] == (45.0, 30.0, 50.0, 30.0)
    # (the side of the z axis, as Makie draws it: left at the default camera, right after a quarter turn, reversed axes)
    @test !PDEStudio._axis3_z_on_right(1.275π) && PDEStudio._axis3_z_on_right(1.775π)
    @test !PDEStudio._axis3_z_on_right(0.275π) && PDEStudio._axis3_z_on_right(0.775π)
    studio_option!(:x_axis_nd, :reversed, true)             # (a reversed axis: the z axis stays on its side)
    @test only(PDEStudio._plot_axes()).protrusions[] == (45.0, 30.0, 50.0, 30.0)
    studio_option!(:x_axis_nd, :reversed, false)
    # (a camera from below: the x and y labels above the box)
    @test PDEStudio._axis3_protrusions(60.0, 60.0, 65.0, 24.0, false, false) == (45.0, 30.0, 30.0, 50.0)

    # 4. a 2D colourbar: the gap as given, the default as before
    launch_plotter(test_heat_2d(); style = :heatmap_flat)
    studio_set!(:x_axis => :x, :y_axis => :y)
    @test only(PDEStudio._plot_axes()) isa Makie.Axis && cb_gap() == 16.0
    studio_option!(:axis_general, :colorbar_gap, 40.0)
    @test cb_gap() == 40.0

    # 5. the CSV state keeps the gap; a look written before (Makie's label distances, no gap) loads unchanged and
    #    draws with Makie's margins
    rows = PDEStudio._CSVRows(); PDEStudio._add_ui_rows!(rows)
    path = joinpath(mktempdir(), "look.csv"); PDEStudio._write_rows(path, rows)
    @test occursin("UI,axis_general,colorbar_gap,40.0", read(path, String))
    studio_option!(:axis_general, :colorbar_gap, 16.0)
    PDEStudio.load_and_apply_csv!(path)
    @test manager.ui[:axis_general][:colorbar_gap] == 40.0
    studio_option!(:axis_general, :colorbar_gap, 16.0)
    launch_plotter(vessel; style = :particles_3d)
    old = joinpath(mktempdir(), "old_look.csv")
    write(old, """
        Category,Scope,Parameter,Value
        UI,axis_general,label_size,24
        UI,x_axis_nd,label_offset,15.0
        UI,x_axis_nd,label_offset_3d,40.0
        UI,y_axis_nd,label_offset_3d,40.0
        UI,z_axis_3d,label_offset,50.0
        """)
    PDEStudio.load_and_apply_csv!(old)
    studio_press!(:update_plot)
    ax = only(PDEStudio._plot_axes())
    @test (ax.xlabeloffset[], ax.ylabeloffset[], ax.zlabeloffset[]) == (40.0, 40.0, 50.0)
    @test ax.protrusions[] == (30.0, 30.0, 30.0, 30.0)
    @test manager.ui[:axis_general][:colorbar_gap] == 16.0
    # (the presets that move the labels in keep Makie's margins)
    set_plot_preset!(:compact3d)
    @test only(PDEStudio._plot_axes()).protrusions[] == (30.0, 30.0, 30.0, 30.0)
    reset_plotter!()
    reset_manager!()   # (the preset and the colourbar gap are UI options: later testsets start fresh)
end

ingroup("rendering") && @testset "Publication preset keeps the 3D label offsets (B11, headless)" begin
    # `:publication` set the label offset 5 for every axis scope, `:z_axis_3d` and `label_offset_3d` included: in 3D
    # plots the axis labels then sat on the tick labels. It sets the 2D axes only now; `:compact3d` is unchanged.
    fresh_studio!()
    D = PDEStudio.MASTER_UI_DICT
    @eval Main function cube_particles_3d(p)
        n = p[:n]
        pts = vec([SVector(0.15 * i / n, 0.2 * j / n, 0.6 * k / n) for i in 1:n, j in 1:n, k in 1:n])
        return create_sim_data([pts, pts], [[SVector(1000.0 + 50 * q[3]) for q in pts] for _ in 1:2], [0.0, 1.0], p)
    end
    cube = SimulationConfig(create_param_dict(:n => 4, :sim_func_name => :cube_particles_3d),
                            create_method_dict(:a => create_param_dict()), [:a])
    launch_plotter(cube; style = :particles_3d)
    set_plot_preset!(:publication)
    # 1. the 3D offsets are the defaults, the 3D axis draws with them
    @test manager.ui[:x_axis_nd][:label_offset_3d] == D[:x_axis_nd][:label_offset_3d] == 60.0
    @test manager.ui[:y_axis_nd][:label_offset_3d] == D[:y_axis_nd][:label_offset_3d] == 60.0
    @test manager.ui[:z_axis_3d][:label_offset] == D[:z_axis_3d][:label_offset] == 65.0
    ax = only(PDEStudio._plot_axes())
    @test ax isa Makie.Axis3 && (ax.xlabeloffset[], ax.ylabeloffset[], ax.zlabeloffset[]) == (60.0, 60.0, 65.0)
    # 2. the 2D values as before: offset 5 on the 2D axes, no padding, the sizes and line styles of the preset
    @test all(s -> manager.ui[s][:label_offset] == 5.0, (:x_axis_1d, :y_axis_1d, :x_axis_nd, :y_axis_nd))
    @test manager.ui[:x_axis_1d][:padding] == 0.0 && manager.ui[:x_axis_nd][:padding] == 0.0
    @test manager.ui[:axis_general][:label_size] == 18 && manager.ui[:plot_style][:line_width] == 2.5
    launch_plotter(test_heat_2d(); style = :heatmap_flat)
    studio_set!(:x_axis => :x, :y_axis => :y)
    ax2 = only(PDEStudio._plot_axes())
    @test ax2 isa Makie.Axis && ax2.xlabelpadding[] == 5.0 && ax2.ylabelpadding[] == 5.0
    # 3. `:compact3d` still pulls the 3D labels in
    set_plot_preset!(:compact3d)
    @test manager.ui[:x_axis_nd][:label_offset_3d] == 5.0 && manager.ui[:z_axis_3d][:label_offset] == 15.0
    reset_plotter!()
    reset_manager!()   # (look options: later testsets start fresh)
end

ingroup("rendering") && @testset "Log axes with zeros: floor and symlog scale (R4, headless)" begin
    fresh_studio!()
    # The mass drift of the R3 tests: M(t) = M(0)(1 + a t²); its relative change is 0 at t = 0, and 0 everywhere for
    # `:conserved`
    src = mktempdir()
    write(joinpath(src, "lz_solver.jl"), """
        function lz_solver(p)
            N, a = p[:N], p[:a]
            x = collect(range(0.0, step = 2π / N, length = N))
            t = collect(range(0.0, 1.0, length = 11))
            u = [SVector{1, Float64}((sin(xi) + 2) * (1 + a * tj^2)) for xi in x, tj in t]
            return create_sim_data(x, u, t, p; time_dim = :t, dims = :x)
        end
        """)
    write(joinpath(src, "lz_cfg.jl"), """
        include("lz_solver.jl")
        SimulationConfig(create_param_dict(:N => 32, :sim_func_name => :lz_solver),
                         create_method_dict(:small => create_param_dict(:a => 1e-6), :large => create_param_dict(:a => 1e-3),
                                            :conserved => create_param_dict(:a => 0.0)),
                         [:small, :large, :conserved]; sources = [@__FILE__, joinpath(@__DIR__, "lz_solver.jl")])
        """)
    Base.include(Main, joinpath(src, "lz_solver.jl"))
    set_stat_preset!("hyperbolic")
    PDEStudio.load_config_file!(joinpath(src, "lz_cfg.jl"))
    launch_plotter(manager.active_config; style = :scatter_lines)
    studio_set!(:x_axis => :t, :u_axis => :mass)
    studio_option!(:y_axis_1d, :transform, :abs_relative_change)
    tdata(m) = studio_data(1).methods[m]
    ax() = first(PDEStudio._plot_axes())
    ylims() = (l = ax().finallimits[]; (l.origin[2], l.origin[2] + l.widths[2]))
    floor_lines(a = ax()) = [p for p in a.scene.plots if haskey(p, :label) && p.label[] == "Log Floor"]
    datafiles() = Dict(f => read(f) for (root, _, fs) in walkdir(get_save_path()) for f in joinpath.(root, fs) if endswith(f, ".jld2"))
    stored = datafiles()
    @test !isempty(stored)
    @test all(manager.ui[s][k] == v for s in (:x_axis_1d, :y_axis_1d) for (k, v) in (:symlog => false, :linthresh => 0.0, :log_floor => 0.0))

    @testset "floor: the values at or below it are drawn at it, marked as the floor" begin
        studio_option!(:y_axis_1d, :log_scale, true)
        @test isnan(tdata(:large).u[1]) && !any(isfinite, tdata(:conserved).u)   # (without a floor: left out, as before)
        @test isempty(floor_lines())
        studio_option!(:y_axis_1d, :log_floor, 1e-12)
        @test ax().yscale[] === log10
        @test all(==(1e-12), tdata(:conserved).u)                         # exactly conserved: on the floor
        @test tdata(:large).u[1] == 1e-12 && isapprox(tdata(:large).u[end], 1e-3; rtol = 1e-6)
        legend = last(PDEStudio._collect_legend_elements(manager.ui[:plot_style]))
        @test "conserved" in legend
        lo, hi = ylims()
        @test lo < 1e-12 < 1e-3 < hi && lo > 1e-13
        # the floor is a dotted line and a tick labelled `≤ floor`
        @test length(floor_lines()) == 1
        ticks = Makie.get_tickvalues(ax().yticks[], log10, lo, hi)
        @test first(ticks) == 1e-12 && all(>(1e-12), ticks[2:end]) && issorted(ticks)
        labels = ax().ytickformat[](ticks)
        @test startswith(string(labels[1] isa Makie.RichText ? labels[1].children[1] : labels[1]), "≤")
        @test !any(l -> occursin("≤", string(l isa Makie.RichText ? l.children[1] : l)), labels[2:end])
        # what is drawn is reported, and the floor is not taken for data
        sc = studio_state().plots[1].scales
        @test sc.y.kind === :log && sc.y.floor == 1e-12 && sc.x.kind === :linear && isnothing(sc.x.floor)
        @test occursin("y axis: log, values ≤ 1e-12 are drawn at the floor", sprint(describe_studio))
        r = studio_rates(1)
        @test isnan(r[:large][1]) && all(isnan, r[:conserved]) && isapprox(r[:large][end], 2.0; atol = 0.1)
        md = read(studio_export_data(joinpath(mktempdir(), "floor.md")), String)
        @test occursin("are drawn at the floor of the log axis (`y_axis_1d.log_floor`)", md)
        csv = readlines(studio_export_data(joinpath(mktempdir(), "floor.csv")))
        @test parse(Float64, split(only(filter(l -> startswith(l, "1,,conserved,0.0,"), csv)), ",")[5]) == 1e-12
        # a floor above some values: those are drawn at it too
        studio_option!(:y_axis_1d, :log_floor, 1e-7)
        @test tdata(:small).u[2] == 1e-7 && isapprox(tdata(:small).u[end], 1e-6; rtol = 1e-6)
        # External Series on the axis: at the floor as well (zeros and negative values)
        studio_add_series!("paper", [0.0, 0.5, 1.0], [0.0, -1.0, 5e-4]; color = :black)
        s = only(p for p in ax().scene.plots if haskey(p, :label) && p.label[] == "External Series")
        @test [p[2] for p in s[1][]] ≈ [1e-7, 1e-7, 5e-4]
        studio_clear_series!()
        # the floor is an option of log axes only
        studio_option!(:y_axis_1d, :log_scale, false)
        @test isempty(floor_lines()) && tdata(:conserved).u == zeros(11) && ax().yscale[] === identity
        studio_option!(:y_axis_1d, :log_scale, true)
        studio_option!(:y_axis_1d, :log_floor, 0.0)
        @test isnan(tdata(:large).u[1]) && isempty(floor_lines())
        # on the x axis: the first time (0) at the floor, with a vertical line
        studio_option!(:x_axis_1d, :log_scale, true)
        studio_option!(:x_axis_1d, :log_floor, 0.05)
        @test ax().xscale[] === log10 && tdata(:large).x[1] == 0.05 && length(floor_lines()) == 1
        @test studio_state().plots[1].scales.x.floor == 0.05
        studio_option!(:x_axis_1d, :log_floor, 0.0); studio_option!(:x_axis_1d, :log_scale, false)
        @test tdata(:large).x[1] == 0.0
    end

    @testset "symlog: linear around zero, logarithmic beyond" begin
        studio_option!(:y_axis_1d, :symlog, true)
        @test manager.ui[:y_axis_1d][:log_scale] === false        # (one or the other)
        s = ax().yscale[]
        @test s isa Makie.Symlog10
        # the automatic linear range: the decade of the smallest magnitude drawn that isn't zero (1e-8 at t = 0.1)
        @test s.upper ≈ 1e-9 || s.upper ≈ 1e-8
        @test tdata(:conserved).u == zeros(11) && tdata(:large).u[1] == 0.0  # (every value drawn as it is)
        lo, hi = ylims()
        @test lo < 0 < 1e-3 < hi
        ticks = Makie.get_tickvalues(ax().yticks[], s, lo, hi)
        @test 0.0 in ticks && all(t -> t == 0 || isapprox(log10(abs(t)), round(log10(abs(t))); atol = 1e-9), ticks)
        @test ax().ytickformat[]([0.0, 1e-6, -1e-6])[1] == "0"
        sc = studio_state().plots[1].scales.y
        @test sc.kind === :symlog && sc.linthresh == s.upper && isnothing(sc.floor)
        @test occursin("y axis: symlog, linear for |y| ≤", sprint(describe_studio))
        studio_option!(:y_axis_1d, :linthresh, 1e-10)
        @test ax().yscale[].upper == 1e-10 && studio_state().plots[1].scales.y.linthresh == 1e-10
        # zoom and pan move on the scale; the limits are those of the data coordinates
        before = ylims()
        studio_zoom!(2; dims = :y)
        s = ax().yscale[]
        a, b = s.(before); c, d = s.(ylims())
        @test isapprox(d - c, (b - a) / 2; rtol = 1e-3) && isapprox((c + d) / 2, (a + b) / 2; atol = 1e-3 * (b - a))
        studio_pan!(0, 0.5)
        e, f = s.(ylims())
        @test isapprox(e - c, (d - c) / 2; rtol = 1e-3)
        studio_reset_view!()
        # manual limits and a reversed axis
        studio_option!(:y_axis_1d, :lims, [-1e-6, 1e-2])
        @test all(isapprox.(ylims(), (-1e-6, 1e-2); rtol = 1e-6))
        studio_option!(:y_axis_1d, :reversed, true)
        @test ax().yreversed[] && ax().yscale[] isa Makie.Symlog10
        studio_option!(:y_axis_1d, :reversed, false)
        studio_option!(:y_axis_1d, :lims, Any[])
        # a signed curve (the relative change; a series below zero) on both sides
        studio_option!(:y_axis_1d, :transform, :relative_change)
        studio_add_series!("below", [0.2, 0.6], [-2e-4, -1e-5]; color = :black)
        lo, hi = ylims()
        @test lo < -1e-5 && hi > 1e-3
        studio_clear_series!()
        studio_option!(:y_axis_1d, :transform, :abs_relative_change)
        # an inset gets the scale and its ticks
        studio_inset!((0.0, 0.3), (-1e-9, 1e-4))
        ia = only(only(values(manager.inset_axes)))
        @test ia.yscale[] isa Makie.Symlog10 && ia.yticks[] isa PDEStudio._SymlogTicks
        studio_clear_insets!()
        # the x axis takes it too (t from 0)
        studio_option!(:x_axis_1d, :symlog, true)
        @test ax().xscale[] isa Makie.Symlog10 && studio_state().plots[1].scales.x.kind === :symlog
        studio_option!(:x_axis_1d, :symlog, false)
        @test ax().xscale[] === identity
        # switching log_scale on switches symlog off; an inset with a floor shows the floor line
        studio_option!(:y_axis_1d, :log_scale, true)
        @test manager.ui[:y_axis_1d][:symlog] === false && ax().yscale[] === log10
        studio_option!(:y_axis_1d, :log_floor, 1e-12)
        studio_inset!((0.0, 0.3), (1e-13, 1e-4))
        @test length(floor_lines(only(only(values(manager.inset_axes))))) == 1
        studio_clear_insets!()
        @test !isempty(studio_export("lz_png"; formats = [:png]))
        studio_option!(:y_axis_1d, :log_floor, 0.0); studio_option!(:y_axis_1d, :linthresh, 0.0)
        studio_option!(:y_axis_1d, :log_scale, false)
    end

    @testset "invalid values are refused" begin
        @test_throws ArgumentError studio_option!(:y_axis_1d, :log_floor, -1.0)
        @test_throws ArgumentError studio_option!(:y_axis_1d, :log_floor, Inf)
        @test_throws ArgumentError studio_option!(:y_axis_1d, :linthresh, -1e-3)
        @test_throws ArgumentError studio_option!(:y_axis_1d, :linthresh, "auto")
        @test_throws ArgumentError studio_option!(:y_axis_1d, :symlog, 1)
        @test_throws ArgumentError studio_option!(:x_axis_nd, :symlog, true)   # (1D axes only)
        @test manager.ui[:y_axis_1d][:log_floor] == 0.0 && manager.ui[:y_axis_1d][:symlog] === false
    end

    @testset "the window: UI → Y Axis (1D) toggles symlog, typing sets the floor" begin
        show_tab!(:ui)
        show_editor_page!(:ui, :y_axis_1d)
        row(k) = findfirst(==(k), manager.editor_row_keys)
        @test all(!isnothing, row.((:symlog, :linthresh, :log_floor, :log_scale)))
        btn = manager.widgets[Symbol("editor_row_", row(:symlog), "_button")]
        btn.clicks[] += 1
        @test manager.ui[:y_axis_1d][:symlog] === true && ax().yscale[] isa Makie.Symlog10
        manager.widgets[Symbol("editor_row_", row(:linthresh), "_text")].stored_string[] = "1e-10"
        @test manager.ui[:y_axis_1d][:linthresh] == 1e-10 && ax().yscale[].upper == 1e-10
        manager.widgets[Symbol("editor_row_", row(:log_scale), "_button")].clicks[] += 1
        @test manager.ui[:y_axis_1d][:log_scale] === true && manager.ui[:y_axis_1d][:symlog] === false
        manager.widgets[Symbol("editor_row_", row(:log_floor), "_text")].stored_string[] = "1e-12"
        @test manager.ui[:y_axis_1d][:log_floor] == 1e-12 && all(==(1e-12), tdata(:conserved).u)
        manager.widgets[Symbol("editor_row_", row(:log_floor), "_text")].stored_string[] = "-3"   # refused
        @test manager.ui[:y_axis_1d][:log_floor] == 1e-12
        show_editor_page!(:ui, :x_axis_1d)
        @test !isnothing(findfirst(==(:symlog), manager.editor_row_keys))
    end

    @testset "the state CSV reproduces the plot; files without the keys load unchanged" begin
        for (opts, check) in (((:log_scale => true, :symlog => false, :log_floor => 1e-12), () -> ax().yscale[] === log10),
                              ((:symlog => true, :linthresh => 1e-10), () -> ax().yscale[] == Makie.Symlog10(1e-10)))
            studio_option!(:y_axis_1d, :log_floor, 0.0); studio_option!(:y_axis_1d, :linthresh, 0.0)
            for (k, v) in opts; studio_option!(:y_axis_1d, k, v); end
            csv1 = only(filter(endswith(".csv"), studio_export("lz1")))
            for (k, v) in opts
                @test occursin("UI,y_axis_1d,$k,$(v isa Bool ? v : repr(v))", read(csv1, String))
            end
            d1 = read(studio_export_data(joinpath(mktempdir(), "lz1.csv")), String)
            u1 = copy(tdata(:conserved).u)
            set_plot_preset!()
            @test manager.ui[:y_axis_1d][:symlog] === false && manager.ui[:y_axis_1d][:log_floor] == 0.0
            PDEStudio.load_and_apply_csv!(csv1)
            studio_press!(:run)
            @test check() && isequal(tdata(:conserved).u, u1)
            csv2 = only(filter(endswith(".csv"), studio_export("lz2")))
            rows(f) = sort(filter(l -> startswith(l, "UI,") || startswith(l, "Scene,"), readlines(f)))
            @test rows(csv1) == rows(csv2)
            @test read(studio_export_data(joinpath(mktempdir(), "lz2.csv")), String) == d1
        end
        # an export of an earlier version (no rows of the new keys) draws as before: log, zeros left out
        studio_option!(:y_axis_1d, :log_scale, true); studio_option!(:y_axis_1d, :log_floor, 0.0)
        csv1 = only(filter(endswith(".csv"), studio_export("lz_old")))
        old = joinpath(dirname(csv1), "lz_old_version.csv")
        write(old, join(filter(l -> !occursin(r"^UI,[xy]_axis_1d,(symlog|linthresh|log_floor),", l), readlines(csv1)), "\n") * "\n")
        @test !occursin("symlog", read(old, String)) && !occursin("log_floor", read(old, String))
        studio_option!(:y_axis_1d, :symlog, true); studio_option!(:x_axis_1d, :log_floor, 0.5)   # (replaced by the export)
        PDEStudio.load_and_apply_csv!(old)
        studio_press!(:run)
        @test manager.ui[:y_axis_1d][:symlog] === false && manager.ui[:y_axis_1d][:log_scale] === true
        @test manager.ui[:x_axis_1d][:log_floor] == 0.0 && manager.ui[:y_axis_1d][:log_floor] == 0.0
        @test ax().yscale[] === log10 && !any(isfinite, tdata(:conserved).u) && isnan(tdata(:large).u[1])
        # looks keep the options, and an older look without them applies as before
        studio_option!(:y_axis_1d, :log_floor, 1e-12)
        save_plot_preset("lz_look")
        studio_option!(:y_axis_1d, :log_floor, 0.0)
        set_plot_preset!(:lz_look)
        @test manager.ui[:y_axis_1d][:log_floor] == 1e-12
        look = joinpath(preset_dir(), "lz_look.csv")
        write(look, join(filter(l -> !occursin(r"symlog|linthresh|log_floor", l), readlines(look)), "\n") * "\n")
        set_plot_preset!()
        set_plot_preset!(:lz_look)
        @test manager.ui[:y_axis_1d][:log_floor] == 0.0 && manager.ui[:y_axis_1d][:log_scale] === true
        @test datafiles() == stored
    end
    reset_plotter!(); reset_manager!()   # (the loaded lz_cfg configuration would stay bound for the next testset)
end

ingroup("rendering") && @testset "External Series: style and error bars per series, CSV columns by name (headless)" begin
    fresh_studio!()
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    launch_plotter(test_advection_1d())
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    ui() = manager.ui[:series]
    series_plots() = [p for p in first(PDEStudio._plot_axes()).scene.plots if haskey(p, :label) && p.label[] == "External Series"]
    of_type(T) = filter(p -> p isa T, series_plots())
    legend_of(label) = (r = PDEStudio._collect_legend_elements(manager.ui[:plot_style]); r[1][findfirst(==(label), r[2])])
    xs = [0.1, 0.3, 0.5, 0.7]

    # 1. a look per series: markers only, line only, both; legend entries follow it
    studio_add_series!("a", xs, [0.2, 0.4, 0.6, 0.8]; style = :markers, marker = :rect, marker_size = 12, color = :black)
    studio_add_series!("b", xs, [0.3, 0.3, 0.3, 0.3]; style = :lines, line_style = :dot, line_width = 3)
    studio_add_series!("c", xs, [0.5, 0.6, 0.7, 0.8]; style = :markers_lines, marker = :utriangle, errors = [0.05, 0.05, 0.1, 0.1])
    @test length(of_type(Makie.Scatter)) == 1 && length(of_type(Makie.Lines)) == 1 &&
          length(of_type(Makie.ScatterLines)) == 1 && length(of_type(Makie.Errorbars)) == 1
    sc = only(of_type(Makie.Scatter))
    @test sc.marker[] == Makie.to_spritemarker(:rect) && all(==(12), sc.markersize[]) && sc.color[] == Makie.to_color(:black)
    @test only(of_type(Makie.Lines)).linewidth[] == 3
    @test only(of_type(Makie.ScatterLines)).marker[] === :utriangle
    @test only(legend_of("a")) isa Makie.MarkerElement && only(legend_of("b")) isa Makie.LineElement
    @test length(legend_of("c")) == 2
    @test ui()[:series_styles]["a"] == Dict(:style => :markers, :marker => :rect, :marker_size => 12.0)
    @test ui()[:series_errors]["c"] == [(0.05, 0.05), (0.05, 0.05), (0.1, 0.1), (0.1, 0.1)]
    # the same label again keeps its look (given entries replace those) and has error bars only if given
    studio_add_series!("c", xs, [0.5, 0.6, 0.7, 0.8]; marker = :diamond)
    @test ui()[:series_styles]["c"][:marker] === :diamond && ui()[:series_styles]["c"][:style] === :markers_lines
    @test !haskey(ui()[:series_errors], "c") && isempty(of_type(Makie.Errorbars))
    studio_add_series!("c", xs, [0.5, 0.6, 0.7, 0.8]; errors = ([0.01, 0.02, 0.03, 0.04], [0.1, 0.1, 0.1, 0.1]))   # asymmetric
    @test ui()[:series_errors]["c"] == [(0.01, 0.1), (0.02, 0.1), (0.03, 0.1), (0.04, 0.1)]
    @test only(of_type(Makie.Errorbars))[1][][2] ≈ [0.3, 0.6, 0.02, 0.1]
    # the bars count for the limits
    @test maximum(reduce(vcat, PDEStudio._with_series(Any[Float64[]], :y))) ≈ 0.9
    # what isn't valid is refused, in the API and as UI option
    for kw in ((; style = :bars), (; marker = :nonsense), (; line_width = -1), (; line_style = :wavy), (; errors = [1.0]),
               (; errors = [-1.0, 1.0, 1.0, 1.0]), (; errors = ([1.0, 1.0, 1.0, 1.0], [1.0])))
        @test_throws ArgumentError studio_add_series!("x", xs, xs; kw...)
    end
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_styles, Dict("a" => Dict(:style => :bars))))
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_styles, Dict("a" => Dict(:colour => :red))))
    @test isnothing(PDEStudio._invalid_ui_reason(:series_styles, Dict("a" => Dict(:marker => 'x', :line_width => 0))))
    @test !isnothing(PDEStudio._invalid_ui_reason(:series_errors, Dict("a" => [(0.1, -0.2)])))
    @test isnothing(PDEStudio._invalid_ui_reason(:series_errors, Dict("a" => [(0.1, 0.2)])))
    @test_throws ArgumentError studio_option!(:series, :series_styles, Dict("a" => Dict(:style => :bars)))
    # error bars of another count than the points (an edit of the points) are not drawn
    studio_option!(:series, :series_errors, Dict("c" => [(0.1, 0.1)]))
    @test isempty(of_type(Makie.Errorbars)) && length(series_plots()) == 3

    # 2. log axis: the points it can't show are left out, and their error bars; a bar reaching ≤ 0 is left out
    studio_clear_series!()
    @test isempty(ui()[:series_styles]) && isempty(ui()[:series_errors])
    studio_option!(:y_axis_1d, :log_scale, true)
    studio_add_series!("log", xs, [0.5, 0.0, -0.2, 0.4]; style = :markers_lines, errors = ([0.1, 0.1, 0.1, 0.45], fill(0.1, 4)))
    sl = only(of_type(Makie.ScatterLines))
    @test count(p -> isnan(p[2]), sl[1][]) == 2
    eb = only(of_type(Makie.Errorbars))
    @test length(eb[1][]) == 1 && eb[1][][1][1] == 0.1
    @test first(PDEStudio._plot_axes()).yscale[] === log10
    @test all(v -> !(v <= 0), reduce(vcat, PDEStudio._with_series(Any[Float64[]], :y)))
    @test !isempty(quiet(() -> studio_export("log_series"; formats = [:png])))
    studio_option!(:y_axis_1d, :log_scale, false)
    studio_clear_series!()

    # 3. CSV columns by name, groups, error columns (symmetric and asymmetric)
    dir = mktempdir()
    csv = joinpath(dir, "forces.csv")
    write(csv, "label,t,CD_cv,err,lo,hi\nA,0.1,0.5,0.05,0.01,0.02\nA,0.2,0.6,0.05,0.01,0.02\n" *
               "B,0.1,0.3,0.02,0.01,0.03\nB,0.2,x,0.02,0.01,0.03\nB,0.3,0.35,0.02,0.01,0.03\n")
    @test studio_add_series!("cd", csv; x = :t, y = :CD_cv, errors = :err) == 1
    @test ui()[:data]["cd"] == [(0.1, 0.5), (0.2, 0.6), (0.1, 0.3), (0.3, 0.35)]   # (the row with "x" is left out)
    @test ui()[:series_errors]["cd"] == [(0.05, 0.05), (0.05, 0.05), (0.02, 0.02), (0.02, 0.02)]
    studio_clear_series!()
    @test studio_add_series!(csv; x = "t", y = "CD_cv", errors = (:lo, :hi), group = :label, style = :markers) == 2
    @test Set(keys(ui()[:data])) == Set(["A", "B"]) && ui()[:series_errors]["B"] == [(0.01, 0.03), (0.01, 0.03)]
    @test ui()[:series_styles]["A"][:style] === :markers && length(of_type(Makie.Scatter)) == 2
    studio_clear_series!()
    @test studio_add_series!("ref", csv; group = :label) == 2               # default columns: the first numeric ones
    @test ui()[:data]["ref: A"] == [(0.1, 0.5), (0.2, 0.6)] && !haskey(ui()[:series_errors], "ref: A")
    @test studio_add_series!(csv) == 3                                     # like a plain table, named after the file
    @test ui()[:data]["forces"][1] == (0.1, 0.5)
    err = try studio_add_series!("bad", csv; y = :nope); nothing catch e; e end
    @test err isa ArgumentError && occursin("columns: label, t, CD_cv", err.msg)
    @test_throws ArgumentError studio_add_series!("bad", joinpath(dir, "none.csv"))
    studio_clear_series!()

    # 4. round trip: export, reset the look, load, export again: the same CSV, the same numbers and the same picture
    studio_add_series!("paper", xs, [0.2, 0.4, 0.6, 0.8]; style = :markers, marker = :rect, color = :black, errors = fill(0.05, 4))
    studio_add_series!("fit", xs, [0.25, 0.45, 0.65, 0.85]; style = :lines, line_style = :dash, line_width = 1.5,
                       errors = ([0.01, 0.02, 0.03, 0.04], [0.05, 0.06, 0.07, 0.08]))
    ui_rows(path) = filter(l -> startswith(l, "UI,") || startswith(l, "Scene,"), readlines(path))
    shot(name) = Makie.FileIO.load(only(filter(endswith(".png"), quiet(() -> studio_export(name; formats = [:png])))))
    before = (; data = deepcopy(ui()[:data]), errors = deepcopy(ui()[:series_errors]), styles = deepcopy(ui()[:series_styles]))
    img1 = shot("rt1")
    @test PDEStudio.save_params_to_csv("rt1", dir, Dict("Save Type" => "Test"))
    set_plot_preset!()                                                    # Look → Reset
    @test isempty(manager.ui[:series][:data]) && isempty(manager.ui[:series][:series_errors])
    PDEStudio.load_and_apply_csv!(joinpath(dir, "rt1.csv"))
    studio_press!(:run)
    @test ui()[:data] == before.data && ui()[:series_errors] == before.errors && ui()[:series_styles] == before.styles
    @test PDEStudio.save_params_to_csv("rt2", dir, Dict("Save Type" => "Test"))
    @test ui_rows(joinpath(dir, "rt2.csv")) == ui_rows(joinpath(dir, "rt1.csv"))
    @test any(startswith("UI,series,series_errors,"), ui_rows(joinpath(dir, "rt1.csv")))
    @test shot("rt2") == img1

    # 5. a look written before the new keys loads unchanged: the series with the scope's look, without error bars
    old = filter(l -> !occursin(r"^UI,series,(series_styles|series_errors|csv_)", l), readlines(joinpath(dir, "rt1.csv")))
    write(joinpath(dir, "old.csv"), join(old, "\n") * "\n")
    set_plot_preset!()
    PDEStudio.load_and_apply_csv!(joinpath(dir, "old.csv"))
    studio_press!(:run)
    @test ui()[:data] == before.data && isempty(ui()[:series_styles]) && isempty(ui()[:series_errors])
    @test isempty(of_type(Makie.Errorbars)) && length(of_type(Makie.ScatterLines)) == 2   # (the default look: line and marker)
    studio_clear_series!()
end
ingroup("rendering") && @testset "Publication layout: font, axis size in cm, math labels through the CSV (headless)" begin
    fresh_studio!()
    figs = mktempdir()
    set_figure_path!(figs)
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    LaTeXString = PDEStudio.Makie.LaTeXStrings.LaTeXString
    family(f) = f.family_name * " " * f.style_name
    launch_plotter(test_advection_1d(); style = :lines)
    studio_press!(:run)
    ax() = first(PDEStudio._plot_axes())
    legend() = only(c.content for c in PDEStudio._plot_layout().content if c.content isa PDEStudio.Makie.Legend)
    row_text(key) = manager.widgets[Symbol("editor_row_", findfirst(isequal(key), manager.editor_row_keys), "_text")]
    type_into!(key, s) = (row_text(key).stored_string[] = s; yield())

    @testset "font: every text of the plot, refused when it isn't installed" begin
        @test manager.ui[:axis_general][:font] == "default"
        @test family(ax().xticklabelfont[]) == "TeX Gyre Heros Makie Regular"
        # (Noto Sans ships with Makie: installed on every machine that runs Makie)
        studio_option!(:axis_general, :font, "Noto Sans")
        a = ax()
        for f in (a.xlabelfont[], a.ylabelfont[], a.xticklabelfont[], a.yticklabelfont[], legend().labelfont[])
            @test family(f) == "Noto Sans Regular"
        end
        @test family(a.titlefont[]) == "Noto Sans Bold" && family(legend().titlefont[]) == "Noto Sans Bold"
        studio_set!(:plot_style => :heatmap_flat)   # (the colourbar)
        cb = only(c.content for c in PDEStudio._plot_layout().content if c.content isa PDEStudio.Makie.Colorbar)
        @test family(cb.labelfont[]) == "Noto Sans Regular" && family(cb.ticklabelfont[]) == "Noto Sans Regular"
        studio_set!(:plot_style => :lines_1d)
        @test family(ax().xticklabelfont[]) == "Noto Sans Regular"   # (a new axis is created with the font)
        # an unknown font, or one Makie's search would replace by another ("Noto Serif" matches "Noto Sans"), is refused
        for bad in ("No Such Font 4711", "Noto Serif", "Noto", 12)
            err = try studio_option!(:axis_general, :font, bad); nothing catch e; e end
            @test err isa ArgumentError && occursin("font", err.msg)
            @test manager.ui[:axis_general][:font] == "Noto Sans"
        end
        err = try studio_option!(:axis_general, :font, "Noto Serif"); nothing catch e; e end
        @test occursin("is installed", err.msg) && occursin("closest installed font", err.msg)   # (names the closest one)
        # a font file
        path = PDEStudio.Makie.assetpath("fonts", "TeXGyreHerosMakie-Italic.otf")
        studio_option!(:axis_general, :font, path)
        @test family(ax().ylabelfont[]) == "TeX Gyre Heros Makie Italic"
        # the text box of UI → Axis General: an unknown name is refused there too, `default` goes back
        show_editor_page!(:ui, :axis_general)
        quiet(() -> type_into!(:font, "No Such Font 4711"))
        @test manager.ui[:axis_general][:font] == path && studio_state().status.level === :warn
        type_into!(:font, "Noto Sans")
        @test manager.ui[:axis_general][:font] == "Noto Sans" && family(ax().xlabelfont[]) == "Noto Sans Regular"
        type_into!(:font, "default")
        @test manager.ui[:axis_general][:font] == "default" && family(ax().xlabelfont[]) == "TeX Gyre Heros Makie Regular"
        # a CSV with an unknown font: a warning, the font stays
        bad = joinpath(mktempdir(), "badfont.csv")
        write(bad, "Category,Scope,Parameter,Value\nUI,axis_general,font,No Such Font 4711\n")
        @test_logs (:warn, r"font") match_mode = :any PDEStudio.load_and_apply_csv!(bad)
        @test manager.ui[:axis_general][:font] == "default"
    end

    @testset "math labels: a label enclosed in dollar signs is math, also after a CSV or a look preset" begin
        studio_option!(:labels, :x_label, PDEStudio.Makie.LaTeXStrings.L"\delta")
        studio_option!(:labels, :y_label, "cost in \$ per run")      # (dollar signs inside a text: text)
        studio_option!(:labels, :legend_label, "\$\\mu\$")
        @test ax().xlabel[] isa LaTeXString && ax().ylabel[] == "cost in \$ per run" && !(ax().ylabel[] isa LaTeXString)
        legend_title() = first(only(legend().entrygroups[]))
        @test legend_title() isa LaTeXString
        studio_option!(:labels, :title, "\$\$")                     # (nothing between the dollar signs: text)
        @test !(ax().title[] isa LaTeXString)
        studio_option!(:labels, :title, "default")
        # the state CSV of an export stores the text; loading it draws math again
        studio_option!(:axis_general, :font, "Noto Sans")
        files = studio_export("mathlabels"; formats = [:png])
        csv = files[end]
        @test occursin("UI,labels,x_label,\$\\delta\$", read(csv, String))
        for k in (:x_label, :y_label, :legend_label); studio_option!(:labels, k, k === :legend_label ? "Methods" : "default"); end
        studio_option!(:axis_general, :font, "default")
        PDEStudio.load_and_apply_csv!(csv)
        studio_press!(:run)
        @test ax().xlabel[] isa LaTeXString && String(ax().xlabel[]) == "\$\\delta\$"
        @test ax().ylabel[] == "cost in \$ per run" && !(ax().ylabel[] isa LaTeXString)
        @test legend_title() isa LaTeXString && family(ax().xlabelfont[]) == "Noto Sans Regular"
        # a look preset
        save_plot_preset(:t16_math)
        studio_option!(:labels, :x_label, "default"); studio_option!(:axis_general, :font, "default")
        set_plot_preset!(:t16_math)
        @test manager.ui[:labels][:x_label] == "\$\\delta\$" && ax().xlabel[] isa LaTeXString
        @test manager.ui[:axis_general][:font] == "Noto Sans"
        # typed into the text box of UI → Labels
        show_editor_page!(:ui, :labels)
        type_into!(:x_label, "\$\\alpha_1\$")
        @test ax().xlabel[] isa LaTeXString && String(ax().xlabel[]) == "\$\\alpha_1\$"
        # a file written before (no font, no axis size): loads as before, its `$…$` label is now drawn as math
        old = joinpath(mktempdir(), "old.csv")
        write(old, "Category,Scope,Parameter,Value\nUI,axis_general,label_size,20\nUI,labels,x_label,\$\\delta\$\n" *
                   "UI,labels,y_label,cost in \$ (text)\nUI,export,dpi,150\n")
        studio_option!(:axis_general, :font, "default")
        PDEStudio.load_and_apply_csv!(old)
        studio_press!(:update_plot)
        @test manager.ui[:axis_general][:label_size] == 20 && manager.ui[:export][:dpi] == 150
        @test manager.ui[:axis_general][:font] == "default" && isempty(manager.ui[:export][:axis_size])
        @test ax().xlabel[] isa LaTeXString && ax().ylabel[] == "cost in \$ (text)"
        manager.ui[:export][:dpi] = 300
        for k in (:x_label, :y_label); studio_option!(:labels, k, "default"); end
        studio_option!(:labels, :legend_label, "Methods")
    end

    # The size of a PNG (IHDR) and the page of a PDF (its MediaBox, in the page objects, which Cairo compresses: inflated
    # with the zlib Julia ships)
    png_size(f) = (b = read(f); (Int(ntoh(reinterpret(UInt32, b[17:20])[1])), Int(ntoh(reinterpret(UInt32, b[21:24])[1]))))
    function pdf_mediabox(f)
        libz = Base.Libc.Libdl.dlopen("libz")
        inflate(d) = (n = 64 * length(d) + 4096; out = Vector{UInt8}(undef, n); len = Ref{Culong}(n);
                      r = ccall(Base.Libc.Libdl.dlsym(libz, :uncompress), Cint, (Ptr{UInt8}, Ref{Culong}, Ptr{UInt8}, Culong),
                                out, len, d, length(d)); r == 0 ? String(resize!(out, len[])) : "")
        bytes = read(f); text = String(copy(bytes))
        for chunk in [text; [inflate(bytes[m.offset + length(m.match):first(something(findnext("endstream", text, m.offset), 0:0)) - 1])
                             for m in eachmatch(r"stream\r?\n", text) if !isnothing(findnext("endstream", text, m.offset))]]
            m = match(r"/MediaBox\s*\[\s*([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s*\]", chunk)
            isnothing(m) || return parse.(Float64, m.captures)
        end
        return nothing
    end
    cm(u) = u * 2.54 / 96   # (Makie's unit is 1/96 inch)

    @testset "axis size of the export in cm: PDF page and PNG pixels follow" begin
        studio_option!(:axis_general, :font, "Noto Sans")
        studio_option!(:labels, :x_label, "\$\\delta\$")
        window_w = manager.widgets[:plot_width].selection[]
        files = studio_export("column"; formats = [:pdf, :png], axis_size = (8.5, 6.0, :cm))
        w, h = only(manager.last_export_axes)
        @test abs(cm(w) - 8.5) < 0.01 && abs(cm(h) - 6.0) < 0.01
        @test occursin("axis 8.50 × 6.00 cm", studio_state().status.text)
        dpi = manager.ui[:export][:dpi]
        pw, ph = png_size(files[2])
        box = pdf_mediabox(files[1])
        @test !isnothing(box) && box[1] == 0 && box[2] == 0
        # the page in pt (1 unit = 0.75 pt) and the PNG in pixels (dpi / 96 per unit) show the same figure
        # (Cairo gives the page in whole points)
        @test isapprox(box[3], pw * 72 / dpi; atol = 1)
        @test isapprox(box[4], ph * 72 / dpi; atol = 1)
        @test box[3] > 8.5 / 2.54 * 72   # (the page holds the axis and its labels and legend)
        # the axis in the PNG: 8.5 cm at the dpi
        @test abs(w * dpi / 96 - 8.5 / 2.54 * dpi) < 1
        # the window keeps its size; the state CSV holds the axis size (it reproduces the export)
        @test manager.widgets[:plot_width].selection[] == window_w && isempty(manager.ui[:export][:axis_size])
        @test occursin("UI,export,axis_size,\"(8.5, 6.0, :cm)\"", read(files[3], String))
        cp(files[2], joinpath(mktempdir(), "column.png"))
        # the width alone keeps the window's ratio; other units
        studio_export("col_w"; formats = [:png], axis_size = (85, :mm))
        w, h = only(manager.last_export_axes)
        @test abs(cm(w) - 8.5) < 0.01 && abs(h / w - manager.widgets[:plot_height].selection[] / window_w) < 1e-3
        studio_export("col_in"; formats = [:png], axis_size = (3.0, 2.0, :in))
        @test all(isapprox.(only(manager.last_export_axes), (288.0, 192.0); atol = 0.5))
        studio_export("col_pt"; formats = [:png], axis_size = (241.0, 170.0, :pt))
        @test all(isapprox.(only(manager.last_export_axes), (241.0, 170.0) .* (96 / 72); atol = 0.5))
        # without it, the axis is the window's Plot Width
        studio_export("col_px"; formats = [:png])
        @test abs(first(only(manager.last_export_axes)) - window_w) < 0.5
        for bad in ((8.5, 6.0), (8.5, :furlong), (-1.0, :cm), (0, 6.0, :cm), (8.5, 6.0, 1.0, :cm), :cm, (NaN, :cm))
            @test_throws ArgumentError studio_export("bad"; formats = [:png], axis_size = bad)
        end
        # the export settings page (Files → Settings): the row and the Export button
        show_editor_page!(:files, PDEStudio.EXPORT_SETTINGS)
        @test :axis_size in manager.editor_row_keys
        quiet(() -> type_into!(:axis_size, "(8.5, :furlong)"))
        @test isempty(manager.ui[:export][:axis_size])
        type_into!(:axis_size, "(8.5, 6.0, :cm)")
        @test manager.ui[:export][:axis_size] == (8.5, 6.0, :cm)
        manager.widgets[:export_text].stored_string[] = "from_button"
        manager.widgets[:export_button].clicks[] += 1
        @test isfile(joinpath(figs, "figures", "from_button.png")) && abs(cm(first(only(manager.last_export_axes))) - 8.5) < 0.01
        # loading the export's CSV restores the axis size
        manager.ui[:export][:axis_size] = Any[]
        PDEStudio.load_and_apply_csv!(joinpath(figs, "figures", "from_button.csv"))
        @test manager.ui[:export][:axis_size] == (8.5, 6.0, :cm)
        manager.ui[:export][:axis_size] = Any[]
        studio_option!(:axis_general, :font, "default")
        studio_option!(:labels, :x_label, "default")
    end
    reset_plotter!()
end
ingroup("rendering") && @testset "Names that are math as a whole, font search places (B8, B7, headless)" begin
    # B8: a name given with `set_label!` (dimension, component, method) or an External Series label that is math as a
    # whole (`raw"$\xi$"`) was drawn with its dollar signs: only the `:labels` options went through `_math_label`. The
    # default axis and colourbar labels and the legend entries follow the same rule now; composed texts stay text.
    # B7: a font name that isn't found says where it was searched and to give the file path.
    fresh_studio!()
    M = PDEStudio.Makie
    LaTeXString = M.LaTeXStrings.LaTeXString
    ax() = first(PDEStudio._plot_axes())
    legend() = only(c.content for c in PDEStudio._plot_layout().content if c.content isa M.Legend)
    entries() = Dict(string(M.to_value(e.label)) => M.to_value(e.label) for (_, es) in legend().entrygroups[] for e in es)
    set_label!(:x, raw"$\xi$")
    set_label!(:Solution, raw"$\rho$")                # (the field name: y label, colourbar label)
    set_label!(:explicit, raw"$\theta=1$")
    set_label!(:implicit, raw"$\theta$ (implicit)")   # (composed: text)
    set_label!(:crank_nicolson, "cost in \$")          # (a dollar sign inside a text: text)
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_add_series!(raw"$u_{\mathrm{ref}}$", [0.0, 0.5, 1.0], [0.1, 0.2, 0.1])
    studio_add_series!("table (paper)", [0.0, 0.5, 1.0], [0.2, 0.3, 0.2])
    # 1. default axis labels: math
    @test ax().xlabel[] isa LaTeXString && ax().xlabel[] == raw"$\xi$"
    @test ax().ylabel[] isa LaTeXString && ax().ylabel[] == raw"$\rho$"
    # 2. legend entries: whole math is math, composed texts and plain names stay text
    e = entries()
    @test e[raw"$\theta=1$"] isa LaTeXString && e[raw"$u_{\mathrm{ref}}$"] isa LaTeXString
    @test !(e[raw"$\theta$ (implicit)"] isa LaTeXString) && !(e["cost in \$"] isa LaTeXString)
    @test !(e["table (paper)"] isa LaTeXString)
    # the options still win over the default labels; the state reports the text
    studio_option!(:labels, :x_label, "position")
    @test ax().xlabel[] == "position" && !(ax().xlabel[] isa LaTeXString)
    @test only(studio_state().plots).ylabel == raw"$\rho$"
    studio_option!(:labels, :x_label, "default")
    # the export draws them too
    png = first(studio_export(joinpath(mktempdir(), "labels"); formats = [:png]))
    @test isfile(png) && ax().xlabel[] isa LaTeXString   # (the window's axis after the export)
    studio_clear_series!()
    # 3. the default colourbar label of a heatmap (the field name): math
    launch_plotter(test_heat_2d(); style = :heatmap_flat)
    studio_set!(:x_axis => :x, :y_axis => :y)
    cb = only(c.content for c in PDEStudio._plot_layout().content if c.content isa M.Colorbar)
    @test cb.label[] isa LaTeXString && cb.label[] == raw"$\rho$"
    # 4. B7: a font name that isn't found names the places searched and says to give the file path
    err = try studio_option!(:axis_general, :font, "No Such Font 4711"); nothing catch e; e end
    @test err isa ArgumentError && occursin("is installed where Makie looks for fonts", err.msg)
    @test occursin("Makie's own fonts", err.msg) && occursin("give the path of its file", err.msg) &&
          occursin("fc-list", err.msg)
    dirs = PDEStudio.Makie.FreeTypeAbstraction.valid_fontpaths
    @test isempty(dirs) || occursin(first(dirs), err.msg)
    @test manager.ui[:axis_general][:font] == "default"
    reset_plotter!()
end

ingroup("rendering") && @testset "Composed texts with math names: mixed text and math, literal on any doubt (B8, headless)" begin
    # B8, decision 8: a text the studio composes from names ("$t$ = 0.25", "|$\rho$|", a legend entry "$\rho$ (paper)")
    # is drawn as mixed text and math when every part in dollar signs is a name that is math as a whole and nothing
    # else could break; otherwise it stays the literal text. The labels options keep the whole-text rule.
    fresh_studio!()
    M = PDEStudio.Makie
    LaTeXString = M.LaTeXStrings.LaTeXString
    C = PDEStudio._composed_math_label
    ismath(x) = x isa LaTeXString
    set_label!(:Solution, raw"$\rho$")
    set_label!(:t, raw"$t$")
    set_label!(:x, "position")
    set_value_label!(:N, 20 => raw"$N_{20}$")

    # 1. the rule, on weird strings
    @test PDEStudio._math_names() == Set([raw"$\rho$", raw"$t$", raw"$N_{20}$"])
    @test ismath(C(raw"$t$ = 0.25")) && C(raw"$t$ = 0.25") == raw"$t$ = 0.25"     # (the text is kept as it is)
    @test ismath(C(raw"|$\rho$|")) && ismath(C(raw"Δ$\rho$ / $\rho$")) && ismath(C(raw"Euler, $N_{20}$"))
    @test ismath(C(raw"Lösung $\rho$ für α ≥ 1 😀"))                             # (unicode in the text parts)
    @test ismath(C(raw"50% of $\rho$ & more #2"))                                 # (% & # are text in the engine)
    @test C(raw"$ $") isa Union{String, LaTeXString}                              # (whole: the engine decides)
    for s in ("", "plain", raw"$", raw"$$", raw"$\rho$ and $", raw"cost in $ for $\rho$",   # unbalanced
              raw"\$\rho$ x $t$", raw"price \$5 for $\rho$",                     # an escaped dollar
              raw"$\rho$ (mood_u2)", raw"$\rho$ x^2", raw"$\rho$ {a}", raw"$\rho$ ~ 1", raw"$\rho$ \alpha",   # TeX in text
              raw"$\alpha$ (Euler)", raw"$\rho\,$ (Euler)", raw"$5 to $10",       # a part that is no known name
              "\$\\rho\$ =\n0.5",                                                 # a title broken into lines
              raw"$$\rho$$ x")
        r = C(s)
        @test !ismath(r) && r == s
    end
    @test C(nothing) === nothing && C(:sym) === :sym && C(LaTeXString(raw"$\rho$")) == raw"$\rho$"
    long = join(fill(raw"$\rho$ = 1, ", 2000))                                     # very long: no error, either way
    @test C(long) == long && C(long * "x_") == long * "x_" && !ismath(C(long * "x_"))
    @test ismath(C(long))
    # a name the math engine can't lay out stays text, as a whole and inside a composed text
    set_label!(:Solution, raw"$\frac{1$")
    @test !ismath(PDEStudio._math_label(raw"$\frac{1$")) && !ismath(C(raw"|$\frac{1$|"))
    @test !ismath(PDEStudio._math_label(raw"$x^{$"))
    set_label!(:Solution, raw"$\rho$")
    # the labels options keep the whole-text rule: a typed "$5 to $10" or "|$\rho$|" is text
    @test !ismath(PDEStudio._math_label(raw"|$\rho$|")) && !ismath(PDEStudio._math_label(raw"$5 to $10"))

    # 2. in the plot: title "name = value", the transformed y label, the legend entry of a series named with a name
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_set!(:x_axis => :x, :u_axis => :Solution)
    ax() = first(PDEStudio._plot_axes())
    legend() = only(c.content for c in PDEStudio._plot_layout().content if c.content isa M.Legend)
    entries() = Dict(string(M.to_value(e.label)) => M.to_value(e.label) for (_, es) in legend().entrygroups[] for e in es)
    @test ismath(ax().title[]) && occursin(raw"$t$ = ", string(ax().title[]))
    @test only(studio_state().plots).title == string(ax().title[])                 # (the state reports the text)
    @test ismath(ax().ylabel[]) && ax().ylabel[] == raw"$\rho$" && ax().xlabel[] == "position"
    studio_option!(:y_axis_1d, :transform, :abs)
    @test ismath(ax().ylabel[]) && ax().ylabel[] == raw"|$\rho$|"
    studio_option!(:y_axis_1d, :transform, :none)
    studio_add_series!(raw"$\rho$ (paper)", [0.0, 0.5, 1.0], [0.1, 0.2, 0.1])
    studio_add_series!("ref_a (table)", [0.0, 0.5, 1.0], [0.2, 0.3, 0.2])
    e = entries()
    @test ismath(e[raw"$\rho$ (paper)"]) && !ismath(e["ref_a (table)"])
    # options win and keep their rule; "default" composes again
    studio_option!(:labels, :title, raw"$t$ = custom")
    @test !ismath(ax().title[]) && ax().title[] == raw"$t$ = custom"
    studio_option!(:labels, :title, "default")
    @test ismath(ax().title[])
    # a name that is no longer math: the same texts are literal again (the cache follows the names)
    set_label!(:t, "time")
    studio_press!(:update_plot)
    @test !ismath(ax().title[]) && occursin("time = ", string(ax().title[]))
    set_label!(:t, raw"$t$")
    studio_press!(:update_plot)
    @test ismath(ax().title[])
    # the export draws them (CairoMakie lays the mixed texts out)
    dir = mktempdir()
    png = only(filter(endswith(".png"), Base.CoreLogging.with_logger(() -> studio_export(joinpath(dir, "composed"); formats = [:png, :pdf]),
                                                                    Base.CoreLogging.NullLogger())))
    @test isfile(png) && isfile(joinpath(dir, "composed.pdf"))

    # 3. heatmap: the default colourbar label composed from the name
    studio_clear_series!()
    launch_plotter(test_heat_2d(); style = :heatmap_flat)
    studio_set!(:x_axis => :x, :y_axis => :y)
    cb = only(c.content for c in PDEStudio._plot_layout().content if c.content isa M.Colorbar)
    @test ismath(cb.label[]) && cb.label[] == raw"$\rho$"
    reset_plotter!()
end

ingroup("rendering") && @testset "Open stored runs: run files as one configuration, computing off (headless)" begin
    fresh_studio!()
    if !PDEStudio._HAS_CONFIG_FROM_FILES
        # (the PDEStudioCore installed has no `config_from_files`: the features say so instead of failing late)
        @info "Skipping the tests of opening stored runs: the installed PDEStudioCore " *
              "$(pkgversion(PDEStudioCore)) has no `config_from_files` (needs the release after 0.12.3)."
        err = try launch_plotter([joinpath(mktempdir(), "a.jld2")]); nothing catch e; e end
        @test err isa ErrorException && occursin("newer PDEStudioCore", err.msg)
        @test_throws ErrorException set_sim_config!(joinpath(mktempdir(), "a.jld2"))
        @test_skip "opening stored runs (needs PDEStudioCore with config_from_files)"
    else
        store = mktempdir()
        set_save_path!(store); set_figure_path!(mktempdir())
        data_dir = joinpath(store, "data")
        ex = test_advection_1d(); ex.shared[:N] = 24
        s = run_all_simulations(ex)
        files = String[f for f in s.files if f !== nothing]
        params = [PDEStudioCore._store_params(f) for f in files]
        pick(scheme) = files[findfirst(p -> p[:scheme] == scheme && p[:cfl] == 0.5, params)]
        two = [pick("upwind"), pick("lax_wendroff")]
        sums() = Dict(f => bytes2hex(open(PDEStudioCore.sha256, joinpath(data_dir, f))) for f in readdir(data_dir))
        before = sums()
        unchanged() = all(get(sums(), f, "") == c for (f, c) in before)
        status() = studio_state().status

        # 1. launch_plotter(files): one configuration, one method per file, computing off; restored afterwards
        set_compute!(true)
        launch_plotter(two; labels = ["upwind", "lw"], style = :lines)
        st = studio_state()
        @test st.config.methods == [:lw, :upwind] && st.config.active_methods == [:upwind, :lw]
        @test isempty(st.config.swept) && st.config.solver === :solve_advection_1d
        @test st.opened_files == abspath.(two)
        @test !PDEStudio._COMPUTE[] && isempty(st.missing_runs)
        @test all(r -> r !== nothing, values(st.plots[1].value_ranges)) && length(st.plots[1].value_ranges) == 2
        @test occursin("Stored runs", sprint(describe_studio))
        # (computing stays off for them: also with statistics registered that the files lack, nothing is written)
        @test set_compute!(true) == false && !PDEStudio._COMPUTE[]
        set_stat_preset!("hyperbolic")
        studio_press!(:run)
        @test unchanged() && readdir(data_dir) == sort!(collect(keys(before)))
        @test occursin("Stored runs, computing off: 2 runs, 2 shown", status().text)
        reset_stat_registry!()
        # (another configuration gets the setting back: set_compute!(true) was asked for while the runs were shown)
        launch_plotter(test_heat_1d(); style = :lines, compute = false)
        @test !PDEStudio._COMPUTE[] && isempty(studio_state().opened_files)
        launch_plotter(two; style = :lines)
        @test studio_state().config.methods == [:run_1, :run_2] && !PDEStudio._COMPUTE[]
        set_sim_config!(test_heat_1d())
        @test !PDEStudio._COMPUTE[]   # (it was off before the runs)
        set_compute!(true)

        # 2. set_sim_config!(files) in an open window, a single run file (no methods), labels refused by Core
        launch_plotter(test_heat_1d(); style = :lines)
        @test PDEStudio._COMPUTE[]
        set_sim_config!(two; labels = [:a, :b]); studio_press!(:run)
        @test studio_state().config.active_methods == [:a, :b] && !PDEStudio._COMPUTE[]
        set_sim_config!(two[1]); studio_press!(:run)                     # (one .jld2 path)
        @test studio_state().config.active_methods == [PDEStudio.DEFAULT_METHOD]
        @test studio_state().opened_files == [abspath(two[1])]
        @test_throws ArgumentError set_sim_config!(two; labels = ["default", "b"])
        @test_throws ArgumentError set_sim_config!(two; labels = ["a"])

        # 3. files outside the store are refused with the remedy, and nothing is copied
        listing = readdir(data_dir)
        elsewhere = mktempdir()
        outside = joinpath(elsewhere, basename(two[1])); cp(two[1], outside)
        err = try set_sim_config!([outside]); nothing catch e; e end
        @test err isa ArgumentError && occursin("import_sim_data", err.msg)
        other_store = mktempdir(); mkpath(joinpath(other_store, "data"))
        foreign = joinpath(other_store, "data", basename(two[2])); cp(two[2], foreign)
        err = try launch_plotter([foreign]); nothing catch e; e end
        @test err isa ArgumentError && occursin("set_save_path!", err.msg)
        @test readdir(data_dir) == listing && readdir(elsewhere) == [basename(outside)]

        # 4. The window: Load (path box, several paths and names of the store), drop, Browse (a .jld2 path)
        launch_plotter(test_heat_1d(); style = :lines)
        w = PDEStudio.manager.widgets
        load!(text) = (PDEStudio._show_editor_text!(w[:export_text], text); w[:load_config_button].clicks[] += 1)
        load!(join(basename.(two), "; "))                                 # (names: looked up in the store)
        @test studio_state().config.active_methods == [:run_1, :run_2] && !PDEStudio._COMPUTE[]
        @test occursin("Opened 2 stored runs", status().text) && status().level === :ok
        @test length(studio_state().plots[1].value_ranges) == 2          # (shown at once)
        load!(outside)                                                     # (refused; the studio stays as it was)
        @test status().level === :error && occursin("Not opened", status().text) &&
              occursin("import_sim_data", status().text)
        @test studio_state().opened_files == abspath.(two)
        launch_plotter(test_heat_1d(); style = :lines)
        @test PDEStudio._COMPUTE[]
        events(PDEStudio.manager.master_fig.scene).dropped_files[] = reverse(two)
        @test studio_state().opened_files == abspath.(reverse(two)) && !PDEStudio._COMPUTE[]
        events(PDEStudio.manager.master_fig.scene).dropped_files[] = [foreign]
        @test status().level === :error && occursin("set_save_path!", status().text)
        PDEStudio._request_load(two[2])                                    # (Browse… gives one path)
        @test studio_state().opened_files == [abspath(two[2])]

        # 5. Browser uploads: a run the store holds (same content) opens from the store, any other is refused
        @test PDEStudio.receive_upload!([basename(f) => read(f) for f in two]) == two[1]
        @test studio_state().opened_files == abspath.(two)
        listing = readdir(data_dir)
        changed = read(two[1]); changed[end] ⊻= 0x01
        @test isnothing(PDEStudio.receive_upload!([basename(two[1]) => changed]))
        @test status().level === :warn && occursin("isn't a run of the store", status().text)
        @test readdir(data_dir) == listing && !isdir(joinpath(PDEStudio.upload_dir(), first(splitext(basename(two[1])))))

        # 6. The state CSV reloads the view: from the CSV alone, or dropped together with the run files
        launch_plotter(two; labels = ["upwind", "lw"], style = :lines)
        studio_set!(:t => 1.0)
        studio_option!(:labels, :title, "two stored runs")
        studio_set!(:methods => [:lw, :upwind]); studio_press!(:run)
        view() = (s = studio_state(); (s.config.methods, s.config.active_methods, s.axes, s.style,
                  [(sl.name, round(sl.value; digits = 6)) for sl in s.sliders], [p.value_ranges for p in s.plots],
                  PDEStudio.manager.ui[:labels][:title]))
        exported = view()
        csv = studio_export("two_runs"; formats = [:png])[end]
        rows = readlines(csv)
        @test any(startswith("Metadata,General,opened_files,"), rows) && any(startswith("Metadata,General,opened_labels,"), rows)
        launch_plotter(test_heat_1d(); style = :lines)
        set_sim_config!(csv); studio_press!(:run)
        @test view() == exported && !PDEStudio._COMPUTE[] && studio_state().opened_files == abspath.(two)
        launch_plotter(test_heat_1d(); style = :lines)
        events(PDEStudio.manager.master_fig.scene).dropped_files[] = [csv; two]
        studio_press!(:run)
        @test view() == exported
        launch_plotter(test_heat_1d(); style = :lines)
        set_sim_config!([csv; two]); studio_press!(:run)
        @test view() == exported
        @test_throws ArgumentError set_sim_config!([csv; outside])        # (the run files must be runs of the store)
        # (a run the store doesn't hold any more is left out, with a note; none at all: an error saying what to do)
        moved = joinpath(mktempdir(), basename(two[2])); mv(two[2], moved)
        try
            set_sim_config!(csv); studio_press!(:run)
            @test studio_state().config.methods == [:upwind] && occursin("1 of its 2 runs are not in", status().text * PDEStudio.manager.source_note)
        finally
            mv(moved, two[2])
        end
        set_save_path!(mktempdir())
        err = try set_sim_config!(csv); nothing catch e; e end
        @test err isa ArgumentError && occursin("set_save_path!", err.msg)
        set_save_path!(store)
        # (a CSV of an ordinary configuration with run files is refused)
        launch_plotter(test_heat_1d(); style = :lines)
        plain = studio_export("plain"; formats = [:png])[end]
        @test_throws ArgumentError set_sim_config!([plain; two])
        @test !any(startswith("Metadata,General,opened_files,"), readlines(plain))

        # nothing was written into the run files
        @test unchanged()
        set_compute!(true)
    end
    reset_plotter!(); reset_manager!()
end
ingroup("rendering") && @testset "Equal aspect and custom ticks of the axes (R5, headless)" begin
    # `axis_general.aspect = :equal` draws one unit of x as long as one unit of y in the 2D plots: exports and figure
    # panels keep the axis width and take the height from the drawn limits (maintainer decision 9), the window fits
    # the plot area into its cell. 1D plots, 3D plots and log axes are drawn as with :auto.
    fresh_studio!()
    P = PDEStudio
    figs = mktempdir(); set_figure_path!(figs)
    cm(u) = u * 2.54 / 96
    @eval Main aspect_rect(p) = (xs = collect(range(p[:x0], p[:x0] + 2.0, length = 41)); ys = collect(range(1.0, 2.0, length = 21));
                                 create_sim_data((xs, ys), [sin(3x) * cos(2y) + 2 for x in xs, y in ys], p))
    rect = SimulationConfig(create_param_dict(:sim_func_name => :aspect_rect, :x0 => 0.0))
    launch_plotter(rect; style = :heatmap)
    ax() = first(P._plot_axes())
    ratio(ax) = (l = ax.finallimits[]; abs(l.widths[2] / l.widths[1]))

    @testset "aspect: the axis width stays, the height follows the limits" begin
        @test manager.ui[:axis_general][:aspect] === :auto && studio_state().plots[1].aspect === :auto
        @test isnothing(ax().aspect[])
        studio_export("auto"; formats = [:png], axis_size = (8.0, 6.0, :cm))
        w, h = only(manager.last_export_axes)
        @test abs(cm(w) - 8.0) < 0.01 && abs(cm(h) - 6.0) < 0.01   # (as before: the box of axis_size)
        studio_option!(:axis_general, :aspect, :equal)
        @test ax().aspect[] isa P.Makie.DataAspect && studio_state().plots[1].aspect === :equal
        @test isapprox(ratio(ax()), 0.5; rtol = 1e-6)
        out = studio_export("equal"; formats = [:png], axis_size = (8.0, 6.0, :cm))
        w, h = only(manager.last_export_axes)
        @test abs(cm(w) - 8.0) < 0.01 && abs(h / w - 0.5) < 1e-3
        @test occursin("axis 8.00 × 4.00 cm", studio_state().status.text)
        # without axis_size: the window's Plot Width, the height from the limits
        studio_export("equal_window"; formats = [:png])
        w, h = only(manager.last_export_axes)
        @test abs(w - manager.widgets[:plot_width].selection[]) < 0.5 && abs(h / w - 0.5) < 1e-3
        @test occursin("aspect: equal", sprint(describe_studio))
        # manual limits: the height follows them
        studio_option!(:x_axis_nd, :lims, Any[0.0, 1.0])
        studio_export("equal_lims"; formats = [:png], axis_size = (6.0, :cm))
        w, h = only(manager.last_export_axes)
        @test abs(h / w - 1.0) < 1e-3
        studio_option!(:x_axis_nd, :lims, Any[])
    end

    @testset "aspect: refused values; 1D, 3D and log axes are drawn as with :auto, and say so" begin
        for bad in (:square, "equal", true, 1.0)
            @test_throws ArgumentError studio_option!(:axis_general, :aspect, bad)
        end
        @test manager.ui[:axis_general][:aspect] === :equal
        studio_set!(:plot_style => :lines_1d)
        @test isnothing(ax().aspect[]) && studio_state().plots[1].aspect === :auto
        @test occursin("not applied: a 1D plot", sprint(describe_studio))
        studio_set!(:plot_style => :heatmap_surface)
        @test ax() isa P.Makie.Axis3 && occursin("not applied: a 3D plot", sprint(describe_studio))
        # a log axis (positive coordinates: the heatmap keeps the log scale)
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :aspect_rect, :x0 => 1.0)); style = :heatmap)
        studio_option!(:axis_general, :aspect, :equal)
        @test ax().aspect[] isa P.Makie.DataAspect
        studio_option!(:x_axis_nd, :log_scale, true)
        @test ax().xscale[] === log10
        @test isnothing(ax().aspect[]) && occursin("not applied: a log or symlog axis", sprint(describe_studio))
        studio_option!(:x_axis_nd, :log_scale, false)
        @test ax().aspect[] isa P.Makie.DataAspect
        launch_plotter(rect; style = :heatmap)
        studio_option!(:axis_general, :aspect, :equal)
    end

    @testset "aspect: the UI tab's row steps through :auto and :equal; typing sets one" begin
        show_tab!(:ui)
        show_editor_page!(:ui, :axis_general)
        i = findfirst(==(:aspect), manager.editor_row_keys)
        @test !isnothing(i)
        btn = manager.widgets[Symbol("editor_row_", i, "_button")]
        @test btn.label[] == "›"
        btn.clicks[] += 1
        @test manager.ui[:axis_general][:aspect] === :auto && isnothing(ax().aspect[])
        btn.clicks[] += 1
        @test manager.ui[:axis_general][:aspect] === :equal && ax().aspect[] isa P.Makie.DataAspect
        text = manager.widgets[Symbol("editor_row_", i, "_text")]
        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
            text.stored_string[] = ":square"   # refused
        end
        @test manager.ui[:axis_general][:aspect] === :equal
        text.stored_string[] = ":auto"
        @test manager.ui[:axis_general][:aspect] === :auto
        studio_option!(:axis_general, :aspect, :equal)
    end

    @testset "aspect: CSV and TOML reproduce it; files without the key draw as before" begin
        csv = studio_export("rt_equal"; formats = [:png])[end]
        @test endswith(csv, ".csv") && occursin("UI,axis_general,aspect,:equal", read(csv, String))
        P.DEFAULT_STATE_FORMAT[] = :toml
        toml = studio_export("rt_equal_toml"; formats = [:png])[end]
        P.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT
        t = P.TOML.parsefile(toml)
        @test t["ui"]["axis_general"]["aspect"] == "equal" && !haskey(get(get(t, "types", Dict()), "ui", Dict()), "axis_general")
        for f in (csv, toml)
            studio_option!(:axis_general, :aspect, :auto)
            P.load_and_apply_csv!(f)
            studio_press!(:run)
            @test manager.ui[:axis_general][:aspect] === :equal && ax().aspect[] isa P.Makie.DataAspect
        end
        # a CSV of 0.9.7 (no aspect row): an export is the whole view, drawn as it was then (without), also here
        old = joinpath(dirname(csv), "old_aspect.csv")
        write(old, join(filter(l -> !startswith(l, "UI,axis_general,aspect,"), readlines(csv)), "\n") * "\n")
        P.load_and_apply_csv!(old)
        studio_press!(:run)
        @test manager.ui[:axis_general][:aspect] === :auto && isnothing(ax().aspect[])
        # a look preset keeps it; an older look without the key leaves it as it is (looks change what they list)
        studio_option!(:axis_general, :aspect, :equal)
        save_plot_preset("aspect_look")
        studio_option!(:axis_general, :aspect, :auto)
        set_plot_preset!(:aspect_look)
        @test manager.ui[:axis_general][:aspect] === :equal
    end

    @testset "ticks: values and texts of one's own, ∞ at a stand-in value (Kn = ∞)" begin
        @eval Main kn_table(p) = create_sim_data(collect(Float64, p[:xs]), collect(Float64, p[:ys]), p)
        kn = SimulationConfig(create_param_dict(:sim_func_name => :kn_table, :xs => [0.01, 0.1, 1.0, 10.0, 1000.0],
                                                :ys => [1.0, 0.8, 0.5, 0.3, 0.25]))
        launch_plotter(kn; style = :scatter_lines)
        studio_option!(:x_axis_1d, :log_scale, true)
        @test ax().xticks[] isa P._Log10Ticks && ax().xtickformat[] === P._log10_labels   # (automatic, as before)
        studio_option!(:x_axis_1d, :ticks, [0.01, 0.1, 1, 10, 1000])
        studio_option!(:x_axis_1d, :tick_labels, Dict(1000 => raw"$\infty$"))
        @test ax().xticks[] == [0.01, 0.1, 1.0, 10.0, 1000.0]
        labels = ax().xtickformat[]([0.01, 1.0, 1000.0])
        @test labels[1:2] == P._log10_labels([0.01, 1.0]) && labels[3] isa P.Makie.LaTeXStrings.LaTeXString
        @test labels[3] == raw"$\infty$"
        # the data is drawn where it is: the stand-in value
        @test only(values(manager.caches[1])).obs_x[][end] == 1000.0
        @test occursin("x axis: ticks at 0.01, 0.1, 1, 10, 1000; labelled 1000 → \$\\infty\$", sprint(describe_studio))
        # a log axis drops ticks that aren't positive; a text of a value off the ticks changes nothing
        studio_option!(:x_axis_1d, :ticks, Any[-1, 0, 1, 1000])
        @test ax().xticks[] == [1.0, 1000.0]
        studio_option!(:x_axis_1d, :tick_labels, Dict(1000.0 => "∞", 3.0 => "three"))
        @test ax().xtickformat[]([1.0, 1000.0]) == Any[P._log10_labels([1.0])[1], "∞"]
        # labels without ticks of one's own: the automatic ticks, relabelled where they meet a value
        studio_option!(:x_axis_1d, :ticks, Any[])
        @test ax().xticks[] isa P._Log10Ticks && ax().xtickformat[] isa P._TickLabels
        # composes with the floor of a log axis and a custom tick format of a linear one
        studio_option!(:x_axis_1d, :log_floor, 0.05)
        @test ax().xtickformat[].base == P._FloorLabels(0.05)
        studio_option!(:x_axis_1d, :log_floor, 0.0)
        studio_option!(:x_axis_1d, :log_scale, false)
        studio_option!(:y_axis_1d, :tick_format, "{:.2f}")
        studio_option!(:y_axis_1d, :tick_labels, Dict(0.5 => "half"))
        @test ax().ytickformat[]([0.25, 0.5]) == Any["0.25", "half"]
        studio_option!(:y_axis_1d, :tick_format, "default")
        @test ax().ytickformat[]([0.25, 0.5]) == Any["0.25", "half"]
        # empty again: Makie's own ticks and labels
        studio_option!(:x_axis_1d, :tick_labels, Dict{Float64, String}())
        studio_option!(:y_axis_1d, :tick_labels, Dict{Float64, String}())
        @test ax().xtickformat[] === P.Makie.automatic && ax().ytickformat[] === P.Makie.automatic
        # refused values
        for (k, bad) in ((:ticks, [1, NaN]), (:ticks, [true]), (:ticks, ["a"]), (:ticks, 3.0), (:tick_labels, Dict(1 => 2)),
                         (:tick_labels, Dict(Inf => "x")), (:tick_labels, "∞"), (:tick_labels, Dict("a" => "b")))
            @test_throws ArgumentError studio_option!(:x_axis_1d, k, bad)
        end
        # 2D and 3D axes: x_axis_nd, y_axis_nd, z_axis_3d
        launch_plotter(rect; style = :heatmap)
        studio_option!(:x_axis_nd, :ticks, [0, 1, 2])
        studio_option!(:x_axis_nd, :tick_labels, Dict(2 => "L"))
        @test ax().xticks[] == [0.0, 1.0, 2.0] && ax().xtickformat[]([0.0, 2.0]) == Any["0", "L"]
        studio_set!(:plot_style => :heatmap_surface)
        studio_option!(:z_axis_3d, :tick_labels, Dict(2 => "two"))
        @test ax() isa P.Makie.Axis3 && ax().xticks[] == P._LimitedTicks([0.0, 1.0, 2.0]) && ax().ztickformat[] isa P._TickLabels
        @test ax().xtickformat[]([1.0, 2.0])[2] == "L"
        studio_option!(:z_axis_3d, :tick_labels, Dict{Float64, String}())
        @test ax().ztickformat[] === P.Makie.automatic
        studio_set!(:plot_style => :heatmap_flat)
    end

    @testset "ticks: the UI tab's rows take a list and a dictionary" begin
        show_tab!(:ui)
        show_editor_page!(:ui, :x_axis_nd)
        row(key) = manager.widgets[Symbol("editor_row_", findfirst(==(key), manager.editor_row_keys), "_text")]
        row(:ticks).stored_string[] = "[0.5, 1.5]"
        @test manager.ui[:x_axis_nd][:ticks] == [0.5, 1.5] && ax().xticks[] == [0.5, 1.5]
        row(:tick_labels).stored_string[] = "Dict(1.5 => \"∞\")"
        @test ax().xtickformat[]([0.5, 1.5])[2] == "∞"
        row(:tick_labels).stored_string[] = raw"Dict(1.5 => \"\$x_1\$\")"   # (math: the dollar signs escaped, as shown)
        @test ax().xtickformat[]([0.5, 1.5])[2] == raw"$x_1$"
        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
            row(:ticks).stored_string[] = "[0.5, :a]"         # refused
            row(:tick_labels).stored_string[] = "Dict(1 => 2)"
        end
        @test manager.ui[:x_axis_nd][:ticks] == [0.5, 1.5] && manager.ui[:x_axis_nd][:tick_labels] == Dict(1.5 => raw"$x_1$")
    end

    @testset "ticks: CSV and TOML ([types] where the value needs one) reproduce them; old files draw as before" begin
        studio_option!(:x_axis_nd, :ticks, Any[0, 1, 2])
        studio_option!(:x_axis_nd, :tick_labels, Dict(2 => "∞"))          # (Int keys: TOML says the type)
        studio_option!(:y_axis_nd, :tick_labels, Dict(1.5 => raw"$\frac{3}{2}$"))
        csv = studio_export("rt_ticks"; formats = [:png])[end]
        P.DEFAULT_STATE_FORMAT[] = :toml
        toml = studio_export("rt_ticks_toml"; formats = [:png])[end]
        P.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT
        t = P.TOML.parsefile(toml)
        @test t["ui"]["x_axis_nd"]["ticks"] == [0, 1, 2] && t["ui"]["y_axis_nd"]["tick_labels"] == [[1.5, raw"$\frac{3}{2}$"]]
        @test t["types"]["ui"]["x_axis_nd"]["tick_labels"] == "Dict{Int64, String}"
        @test !haskey(t["types"]["ui"], "y_axis_nd")   # (the default's type: no entry)
        # an empty dictionary of float keys is written as no pairs (not a literal); a hand-written {} reads as empty
        @test t["ui"]["x_axis_1d"]["tick_labels"] == [] && !haskey(t["types"]["ui"], "x_axis_1d")
        @test P._from_toml(Dict{String, Any}(), Dict{Float64, String}()) == Dict{Float64, String}()
        for f in (csv, toml)
            for s in (:x_axis_nd, :y_axis_nd)
                studio_option!(s, :ticks, Any[]); studio_option!(s, :tick_labels, Dict{Float64, String}())
            end
            P.load_and_apply_csv!(f)
            studio_press!(:run)
            @test manager.ui[:x_axis_nd][:ticks] == Any[0, 1, 2] && manager.ui[:x_axis_nd][:tick_labels] == Dict(2 => "∞")
            @test ax().xticks[] == [0.0, 1.0, 2.0] && ax().xtickformat[]([1.0, 2.0])[2] == "∞"
            @test ax().ytickformat[]([1.5])[1] == raw"$\frac{3}{2}$"
        end
        @test isfile(convert_state_file(toml; dest = joinpath(mktempdir(), "c.csv")))
        # a CSV of 0.9.7 (no tick rows, no aspect row): drawn as it was then, automatic ticks
        old = joinpath(dirname(csv), "old_ticks.csv")
        write(old, join(filter(l -> !occursin(r"^UI,[a-z_0-9]+,(ticks|tick_labels|aspect),", l), readlines(csv)), "\n") * "\n")
        P.load_and_apply_csv!(old)
        studio_press!(:run)
        @test isempty(manager.ui[:x_axis_nd][:ticks]) && isempty(manager.ui[:y_axis_nd][:tick_labels])
        @test ax().xticks[] === P.Makie.automatic && ax().xtickformat[] === P.Makie.automatic
    end
    reset_plotter!(); reset_manager!()
end
ingroup("rendering") && @testset "Handover fixes A: tick labels, 3D ticks, aspect sizes, labels, own grids (headless)" begin
    # Regressions of the handover review A (plans/2026-12-27-hunt-A.md): every check fails without its fix.
    fresh_studio!()
    P = PDEStudio
    ax() = first(P._plot_axes())
    png_dir = mktempdir()   # (the pictures drawn: looked at when the fixes were made)
    labels_of(base, d, vals) = P._with_tick_labels(base, Dict{Symbol, Any}(:tick_labels => d))(vals)

    @testset "tick labels: every value on its own nearest tick, also in wide log and symlog ranges" begin
        # (the loop over ticks and values stopped at the first match, and the tolerance grew with the largest tick)
        @test labels_of(P.Makie.automatic, Dict(1 => "first", 2 => "second", 3 => "third"), [1.0, 2.0, 3.0]) ==
              Any["first", "second", "third"]
        sym = [-1e-6, 0.0, 1e-6, 1e6]
        out = labels_of(P._symlog_labels, Dict(0 => "zero only"), sym)
        @test out[2] == "zero only" && out[[1, 3, 4]] == P._symlog_labels(sym)[[1, 3, 4]]
        logv = [0.01, 0.1, 1.0, 1e9]
        out = labels_of(P._log10_labels, Dict(0.1 => "tenth", 1e9 => "∞"), logv)
        @test out[2] == "tenth" && out[4] == "∞" && out[[1, 3]] == P._log10_labels(logv)[[1, 3]]
        # round-off still matches (a zero tick of a linear range), a value between ticks matches none
        @test labels_of(P.Makie.automatic, Dict(0 => "zero"), [-0.5, 1e-17, 0.5])[2] == "zero"
        @test labels_of(P.Makie.automatic, Dict(0.25 => "q"), [0.0, 0.5, 1.0]) == Any["0.0", "0.5", "1.0"]
        # in the studio: a symlog axis and a log axis with ticks of one's own
        @eval Main hfa_wide(p) = create_sim_data([0.01, 0.1, 1.0, 1e3, 1e9], [2.0, 4.0, 5.0, 4.0, 2.0], p)
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :hfa_wide)); style = :lines)
        studio_option!(:x_axis_1d, :log_scale, true)
        studio_option!(:x_axis_1d, :ticks, logv)
        studio_option!(:x_axis_1d, :tick_labels, Dict(0.1 => "tenth"))
        out = ax().xtickformat[](ax().xticks[])
        @test out[2] == "tenth" && repr(out[1]) == repr(P._log10_labels(logv)[1])
        studio_option!(:x_axis_1d, :log_scale, false)
        studio_option!(:x_axis_1d, :symlog, true)
        studio_option!(:x_axis_1d, :ticks, sym)
        studio_option!(:x_axis_1d, :tick_labels, Dict(0 => "zero only"))
        @test ax().xtickformat[](ax().xticks[])[1:2] == Any[P._symlog_labels(sym)[1], "zero only"]
        studio_option!(:x_axis_1d, :symlog, false)

        # an inset of a log axis with one text keeps the log labels of its other ticks (Makie's automatic formatter,
        # wrapped, wrote them as decimals)
        studio_option!(:x_axis_1d, :log_scale, true)
        studio_option!(:x_axis_1d, :ticks, Any[])
        studio_option!(:x_axis_1d, :tick_labels, Dict(1.0 => "one unit"))
        studio_inset!((0.1, 10.0), (3.0, 5.5))
        ia = only(only(values(manager.inset_axes)))
        # (the labels Makie draws: its log locator's ticks and labels with the texts overlaid, see "Handover fixes 2")
        l = ia.finallimits[]
        vals, out = P.Makie.get_ticks(ia.xticks[], ia.xscale[], ia.xtickformat[], l.origin[1], l.origin[1] + l.widths[1])
        i1 = findfirst(v -> isapprox(v, 1.0), vals)
        @test !isnothing(i1) && out[i1] == "one unit" && all(x -> x isa P.Makie.RichText, out[setdiff(eachindex(out), i1)])
        studio_clear_insets!()

        # tick values are checked as the Float64 the axis draws: a finite BigFloat beyond it is refused
        @test_throws ArgumentError studio_option!(:x_axis_1d, :ticks, [big"1e500"])
        @test_throws ArgumentError studio_option!(:x_axis_1d, :tick_labels, Dict(big"1e500" => "big"))
        @test P._custom_ticks(Dict{Symbol, Any}(:ticks => Any[big"1e500", 1.0]), identity) == [1.0]
        @test P._tick_label_pairs(Dict{Symbol, Any}(:tick_labels => Dict(big"1e500" => "big"))) == Pair{Float64, Any}[]
    end

    @testset "3D ticks: only those inside the limits, also after a view change; the tick format as in 2D" begin
        @eval Main hfa_rect(p) = (x = [1.0, 2.0, 3.0]; y = [1.0, 1.5, 2.0];
                                  create_sim_data((x, y), [a + b for a in x, b in y], p))
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :hfa_rect)); style = :heatmap_surface)
        @test ax() isa P.Makie.Axis3
        drawn(axis) = (l = ax().finallimits[]; i = axis; first(P.Makie.get_ticks(getproperty(ax(), (:xticks, :yticks, :zticks)[i])[],
                       identity, getproperty(ax(), (:xtickformat, :ytickformat, :ztickformat)[i])[],
                       l.origin[i], l.origin[i] + l.widths[i])))
        studio_option!(:x_axis_nd, :ticks, [0.65, 1.0, 2.0, 3.0, 3.35])
        lims = ax().finallimits[]
        @test lims.origin[1] > 0.65 && lims.origin[1] + lims.widths[1] < 3.35
        @test drawn(1) == [1.0, 2.0, 3.0]
        @test isfile(studio_snapshot(joinpath(png_dir, "ticks3d.png")))   # (drawn without error)
        studio_option!(:x_axis_nd, :lims, Any[0.5, 3.5])           # (a later view change: recomputed)
        @test drawn(1) == [0.65, 1.0, 2.0, 3.0, 3.35]
        studio_option!(:x_axis_nd, :lims, Any[1.5, 2.5])
        @test drawn(1) == [2.0]
        studio_option!(:x_axis_nd, :lims, Any[])
        # the base format of the scope (`tick_format`, `scale_offset`) composes with the texts, as on a 2D axis
        studio_option!(:x_axis_nd, :ticks, [1.0, 1.5, 2.0])
        studio_option!(:x_axis_nd, :tick_format, "{:.2f}")
        studio_option!(:x_axis_nd, :tick_labels, Dict(2 => "two"))
        @test ax().xtickformat[]([1.0, 1.5, 2.0]) == Any["1.00", "1.50", "two"]
        studio_option!(:x_axis_nd, :tick_labels, Dict{Float64, String}())
        @test ax().xtickformat[] == "{:.2f}"
        studio_option!(:z_axis_3d, :scale_offset, 2.0)
        @test ax().ztickformat[]([2.5]) == ["2.0 + 5.0e-01"]
        studio_option!(:y_axis_nd, :scale_offset, 1.0)
        @test ax().ytickformat[]([0.5]) == ["1.0 - 5.0e-01"]   # (the vertical axes say the sign, as in 2D)
        studio_set!(:plot_style => :heatmap)
        @test ax().ytickformat[]([0.5]) == ["1.0 - 5.0e-01"]
    end

    @testset "equal aspect: export sizes and figure reports are the drawn plot areas, not the row's cell" begin
        fresh_studio!()
        figs = mktempdir(); set_figure_path!(figs)
        cm(u) = u * 2.54 / 96
        @eval Main hfa_aspect(p) = (x = collect(range(0.0, 2.0, length = 11)); y = collect(range(0.0, p[:h], length = 4));
                                    create_sim_data((x, y), [a + b for a in x, b in y], p))
        cc = SimulationConfig(create_param_dict(:sim_func_name => :hfa_aspect),
                              create_method_dict(:a => create_param_dict(:h => 1.0), :b => create_param_dict(:h => 3.0)),
                              [:a, :b])
        launch_plotter(cc; style = :heatmap)
        studio_set!(:compare_target => :methods, :compare_columns => 2, :compare_link => :decoupled)
        studio_option!(:axis_general, :aspect, :equal)
        out = studio_export("aspect_pair"; formats = [:png], axis_size = (6.0, 4.0, :cm))
        (w1, h1), (w2, h2) = manager.last_export_axes
        # (the short first plot is 6 × 3 cm beside a 6 × 9 cm one: before, both reported the row's 6 × 9 cm)
        @test abs(cm(w1) - 6.0) < 0.02 && abs(cm(h1) - 3.0) < 0.02
        @test abs(cm(w2) - 6.0) < 0.02 && abs(cm(h2) - 9.0) < 0.02
        @test occursin("axis 6.00 × 3.00 cm", studio_state().status.text)
        cp(only(filter(endswith(".png"), out)), joinpath(png_dir, "aspect-pair.png"); force = true)
        # the rectangle is the one Makie draws (its scene, rounded to whole units)
        axes = P._plot_axes()
        @test all(a -> (r = P._drawn_plot_rect(a); v = a.scene.viewport[];
                        all(abs.(r.widths .- v.widths) .<= 1.01) && all(abs.(r.origin .- v.origin) .<= 1.01)), axes)
        # without an aspect: the layout cell, as before
        studio_option!(:axis_general, :aspect, :auto)
        @test all(a -> P._drawn_plot_rect(a) == a.layoutobservables.computedbbox[], P._plot_axes())
        # a figure page reports the drawn plot area of its first axis: here the short one
        studio_option!(:axis_general, :aspect, :equal)
        paper = mktempdir()
        studio_export(joinpath(paper, "pair"); formats = [:png], axis_size = (6.0, :cm))
        reset_plotter!(); reset_manager!()
        file = joinpath(paper, "pair.figure.toml")
        write(file, """
        [figure]
        version = 1
        width = 16
        [[panel]]
        id = "a"
        csv = "pair.csv"
        row = 1
        col = 1
        """)
        files = render_figure(file; formats = [:png])
        report = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
        e = only(report["panel"])
        @test e["aspect"] == "equal" && isapprox(e["first_axis_box"][4] / e["first_axis_box"][3], 0.5; rtol = 1e-2)
        reset_plotter!()
    end

    @testset "explicit LaTeXStrings are checked like plain texts" begin
        fresh_studio!()
        @eval Main hfa_line(p) = create_sim_data([0.0, 0.1, 0.3, 1.0], [1.0, 2.0, 4.0, 3.0], p)
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :hfa_line)); style = :lines)
        bad = P.Makie.LaTeXStrings.LaTeXString(raw"$\frac{1$")
        logs = first(Test.collect_test_logs(() -> studio_option!(:labels, :title, bad); min_level = Base.CoreLogging.Warn))
        @test isempty(logs)
        @test ax().title[] == raw"$\frac{1$" && !(ax().title[] isa P.Makie.LaTeXStrings.LaTeXString)
        good = P.Makie.LaTeXStrings.latexstring(raw"\frac{1}{2}")
        studio_option!(:labels, :title, good)
        @test ax().title[] isa P.Makie.LaTeXStrings.LaTeXString
        @test P._composed_math_label(bad) == raw"$\frac{1$" && P._composed_math_label(good) === good
        studio_option!(:labels, :title, bad)
        @test isfile(studio_snapshot(joinpath(png_dir, "title.png")))
    end

    @testset "grids at their own points: the run's own axes and time axis, one raw read" begin
        fresh_studio!()
        g = collect(range(0.0, 1.0; length = 403))
        tmpl(p) = create_sim_data(g, g, p).domain
        # a run over other axes than the template (r instead of x): an explicit resolution is used exactly, a coarser
        # axis is kept, an uneven finer one warns
        fine = create_sim_data(g .^ 2, g, create_param_dict(:hfa => :fine); dims = :r)
        coarse = create_sim_data([0.0, 0.1, 0.4, 0.5, 1.0], [1.0, 2.0, 3.0, 4.0, 5.0], create_param_dict(:hfa => :coarse); dims = :r)
        foreach(save_sim_data, (fine, coarse))
        set_allowed_dims!((:x, :r, :y, :z, :t))
        d = P._load_for_display(coarse.params, tmpl(create_param_dict(:hfa => :t)), Val(:eulerian))
        @test length(d.axes[1]) == 5
        set_resolution!(:r, 10)
        d = P._load_for_display(coarse.params, tmpl(create_param_dict(:hfa => :t)), Val(:eulerian))
        @test length(d.axes[1]) == 10                                   # (it kept 5 points before)
        reset_manager!(); set_allowed_dims!((:x, :r, :y, :z, :t))
        empty!(manager.resample_notes)
        d = P._load_for_display(fine.params, tmpl(create_param_dict(:hfa => :t)), Val(:eulerian))
        @test length(d.axes[1]) == 100 && manager.resample_notes == ["r: 403 uneven points → 100 even ones"]
        empty!(manager.resample_notes)
        # static x-y data against a template whose y is time: drawn at its own 2 × 3 points (it grew to 2 × 100)
        st = create_sim_data(([0.0, 1.0], [0.0, 0.4, 1.0]), [i + j for i in [0.0, 1.0], j in [0.0, 0.4, 1.0]],
                             create_param_dict(:hfa => :static))
        tr = create_sim_data([0.0, 1.0], [i + j for i in [0.0, 1.0], j in [0.0, 0.4, 1.0]], [0.0, 0.4, 1.0],
                             create_param_dict(:hfa => :transient); dims = :x, time_dim = :y)
        save_sim_data(st)
        @test size(P._load_for_display(st.params, tr.domain, Val(:eulerian)).u) == (2, 3)

        # the stored data is read once for the warning and the snapshots (the count of snapshots from the metadata)
        C = PDEStudioCore
        src = read(joinpath(dirname(pathof(C)), "IOUtils.jl"), String)
        pos = first(findfirst("function _load_key(", src))
        def = src[pos:prevind(src, last(Meta.parse(src, pos)))]
        reads = String[]
        @eval C _HFA_READS = $reads
        try
            Base.include_string(C, replace(def, "\n" => "\n    push!(_HFA_READS, String(key))\n"; count = 1), "hfa_count_reads.jl")
            tg = create_sim_data((g .^ 2, g), [a + b + c for a in g, b in g, c in (0.0, 1.0, 2.0)], [0.0, 1.0, 2.0],
                                 create_param_dict(:hfa => :transient_grid))
            save_sim_data(tg)
            reset_manager!()
            set_resolution!(:t, 2)   # (fewer than the stored snapshots: they are picked from the raw data)
            empty!(reads)
            d = P._load_for_display(tg.params, tg.domain, Val(:eulerian))
            @test size(d.u) == (100, 100, 2) && count(==("raw"), reads) == 1   # (three reads before)
            @test !isempty(manager.resample_notes)
        finally
            Base.include_string(C, def, "IOUtils.jl")
            empty!(manager.resample_notes)
        end
        reset_manager!()
    end
    reset_plotter!(); reset_manager!()
end
ingroup("rendering") && @testset "Handover fixes 2: tick matching, inset labels, 3D bounds, tick formats (headless)" begin
    # Regressions of the re-check of the handover fix round (plans/2026-12-28-recheck-2.md): each check fails without
    # its fix.
    fresh_studio!()
    P = PDEStudio
    ax() = first(P._plot_axes())
    png_dir = mktempdir()
    matches(vals, d) = sort!(P._tick_label_matches(vals, sort!([Float64(k) => v for (k, v) in d]; by = first)); by = first)

    @testset "tick matching: bounded by the local spacing, no ambiguity, no overflow, sorted search" begin
        # close ticks at a large offset: a value between them names neither (it went to the first candidate)
        @test isempty(matches([1e12, 1e12 + 10, 1e12 + 20], Dict(1e12 + 15 => "x")))
        @test isempty(matches([1e12, 1e12 + 10, 1e12 + 20], Dict(1e12 + 12 => "x")))
        @test matches([1e12, 1e12 + 10, 1e12 + 20], Dict(1e12 + 10 => "x")) == [2 => "x"]
        # ticks whose spacing overflows: no value in between is eligible at either end
        @test isempty(matches([-1e308, 1e308], Dict(1.0 => "x")))
        @test matches([-1e308, 1e308], Dict(1e308 => "x")) == [2 => "x"]
        # times as numbers of milliseconds: 30 s after a tick isn't that tick
        Dt = P.Dates   # (PDEStudio's dependency; not one of the test environment)
        t0 = Dt.DateTime(2026, 1, 1, 1, 0); ms(t) = Float64(Dt.value(t))
        minutes = ms.([t0, t0 + Dt.Minute(1), t0 + Dt.Minute(5)])
        @test isempty(matches(minutes, Dict(ms(t0 + Dt.Second(30)) => "x")))
        @test isempty(matches(minutes, Dict(ms(t0 + Dt.Second(10)) => "x")))
        @test matches(minutes, Dict(ms(t0 + Dt.Minute(5)) => "x")) == [3 => "x"]
        # exactly between two ticks: ambiguous, none
        @test isempty(matches([0.0, 1.0], Dict(0.5 => "x")))
        # round-off still matches: 0.1 + 0.2 on a tick 0.3, a computed zero tick, a lone tick
        @test matches([0.0, 0.1, 0.2, 0.3], Dict(0.1 + 0.2 => "x")) == [4 => "x"]
        @test matches([-0.5, 1e-17, 0.5], Dict(0 => "z")) == [2 => "z"]
        @test matches([1e12], Dict(1e12 + 1e-4 => "x")) == [1 => "x"]
        @test isempty(matches([1.0], Dict(2.0 => "x")))                   # (a lone tick: round-off of the value only)
        # unsorted ticks and repeated ones
        @test matches([3.0, 1.0, 2.0], Dict(1 => "a", 3 => "c")) == [1 => "c", 2 => "a"]
        @test matches([1.0, 1.0, 2.0], Dict(1 => "a")) == [1 => "a", 2 => "a"]
        # 10,000 ticks and as many texts: a sorted search, not a scan per text (231 ms and 728 MB before)
        n = 10_000
        vals = collect(1.0:n); d = [Float64(k) => "l$k" for k in 1:n]
        P._tick_label_matches(vals, d)
        st = minimum(_ -> (s = @timed(P._tick_label_matches(vals, d)); (s.time, s.bytes)), 1:3)
        @test length(P._tick_label_matches(vals, d)) == n
        @test st[1] < 0.05 && st[2] < 20 * 2^20
        # the labels: the formatter with the texts (nothing changes where nothing matches)
        f = P._TickLabels(P.Makie.automatic, Pair{Float64, Any}[1e12 + 15 => "x"])
        @test f([1e12, 1e12 + 10, 1e12 + 20]) == P.Makie.get_ticklabels(P.Makie.automatic, [1e12, 1e12 + 10, 1e12 + 20])
    end

    @testset "log inset: Makie's own labels, the texts only where they name a tick" begin
        @eval Main hf2_log(p) = create_sim_data(collect(10 .^ range(-2, 2, length = 41)), collect(range(1.0, 5.0, length = 41)), p)
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :hf2_log)); style = :lines)
        studio_option!(:x_axis_1d, :log_scale, true)
        studio_inset!((0.1, 10.0), (1.5, 4.5))
        ia() = only(only(values(manager.inset_axes)))
        # (the ticks and labels Makie draws in the inset, from its own locator)
        function drawn()
            a = ia(); l = a.finallimits[]
            v, t = P.Makie.get_ticks(a.xticks[], a.xscale[], a.xtickformat[], l.origin[1], l.origin[1] + l.widths[1])
            return v, map(repr, t)
        end
        stock = drawn()
        @test length(stock[1]) >= 3 && all(occursin("RichText", s) for s in stock[2])   # (powers of ten)
        stock_png = read(studio_snapshot(joinpath(png_dir, "inset-stock.png")))
        # a text for a value the inset has no tick at: every label as before (they became 0.1, 0.316228, …), the
        # same picture
        studio_option!(:x_axis_1d, :tick_labels, Dict(123.0 => "absent"))
        @test drawn() == stock
        @test read(studio_snapshot(joinpath(png_dir, "inset-unmatched.png"))) == stock_png
        # a text for a tick of the inset: that label changes, the others stay
        studio_option!(:x_axis_1d, :tick_labels, Dict(1.0 => "one unit"))
        v, t = drawn()
        i1 = findfirst(x -> isapprox(x, 1.0), v)
        @test v == stock[1] && t[i1] == repr("one unit") && t[setdiff(eachindex(t), i1)] == stock[2][setdiff(eachindex(t), i1)]
        @test read(studio_snapshot(joinpath(png_dir, "inset-matched.png"))) != stock_png
        # the main axis's tick format doesn't reach the inset, with texts or without (it did only with texts)
        studio_option!(:x_axis_1d, :tick_format, "{:.2f}")
        @test drawn()[2][setdiff(eachindex(t), i1)] == stock[2][setdiff(eachindex(t), i1)]
        studio_option!(:x_axis_1d, :tick_labels, Dict{Float64, String}())
        @test drawn() == stock
        studio_clear_insets!()
    end

    @testset "3D ticks: the bound tolerance is the rounding of the bounds" begin
        get(t, lo, hi) = P.Makie.get_tickvalues(P._LimitedTicks(t), lo, hi)
        @test get([1e9 - 0.5, 1e9, 1e9 + 2048.5], 1e9, 1e9 + 2048) == [1e9]   # (both outer ones were admitted)
        @test get([1.0, 2.0, 3.0], 1.0 + 4e-16, 3.0 - 4e-16) == [1.0, 2.0, 3.0]   # (rounding at the bounds: kept)
        @test get([0.65, 1.0, 2.0, 3.0, 3.35], 0.9, 3.1) == [1.0, 2.0, 3.0]
        @test get([-1e308, 0.0, 1e308], -1e308, 1e308) == [-1e308, 0.0, 1e308]
        @test get([-1e308, 0.0, 1e308], -1.0, 1.0) == [0.0]                # (the span doesn't overflow)
    end

    @testset "tick_format is checked: refused when set, the automatic labels for an old invalid one" begin
        @eval Main hf2_rect(p) = (x = [1.0, 2.0, 3.0]; y = [1.0, 1.5, 2.0];
                                  create_sim_data((x, y), [a + b for a in x, b in y], p))
        launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :hf2_rect)); style = :heatmap_surface)
        @test ax() isa P.Makie.Axis3
        for (scope, bad) in ((:x_axis_nd, "{"), (:z_axis_3d, "{:d}"), (:y_axis_1d, "{:nope"))
            err = try studio_option!(scope, :tick_format, bad); nothing catch e; e end
            @test err isa ArgumentError && occursin("tick format", err.msg)
            @test studio_options(scope)[:tick_format] == "default"
        end
        @test ax().xtickformat[] === P.Makie.automatic   # (a formatter that throws was installed)
        studio_option!(:x_axis_nd, :tick_format, "{:.2f}")
        @test ax().xtickformat[] == "{:.2f}"
        # the UI tab refuses it as well
        P._apply_editor_input!(:ui, :x_axis_nd, :tick_format, manager.ui[:x_axis_nd], "\"{\"", nothing)
        @test manager.ui[:x_axis_nd][:tick_format] == "{:.2f}" && studio_state().status.level === :warn
        # a format kept in the look by an older version: the automatic labels, the drawing works
        @test P._ui_tick_format(Dict{Symbol, Any}(:tick_format => "{"), false) === P.Makie.automatic
        manager.ui[:x_axis_nd][:tick_format] = "{"
        studio_option!(:x_axis_nd, :grid_visibility, true)
        @test ax().xtickformat[] === P.Makie.automatic && studio_state().status.level !== :error
        @test isfile(studio_snapshot(joinpath(png_dir, "axis3-old-format.png")))
        # … and one in a state file written before: refused with a warning when read
        manager.ui[:x_axis_nd][:tick_format] = "{:.3f}"
        files = studio_export("hf2_state"; formats = [:png])
        state = only(filter(f -> endswith(f, ".csv") || endswith(f, ".toml"), files))
        text = read(state, String)
        @test occursin("{:.3f}", text)
        write(state, replace(text, "{:.3f}" => "{"))
        reset_plotter!(); reset_manager!()
        logs = first(Test.collect_test_logs(() -> P.load_and_apply_csv!(state); min_level = Base.CoreLogging.Warn))
        @test any(l -> occursin("tick_format", string(l.message)) && occursin("tick format", string(l.message)), logs)
        @test studio_options(:x_axis_nd)[:tick_format] == "default"
    end
    reset_plotter!(); reset_manager!()
end

ingroup("figures-1") && @testset "Panel renderer seam: a state CSV drawn into a cell, frozen and read-only (headless)" begin
    # Phase 1 of the publication figures (plans/2026-12-25-review-publication-plan.md §5): the private
    # `_render_panel!` / `_render_panel_csv!` draw what the export draws into a layout of another figure.
    P = PDEStudio
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!();
                set_compute!(true); enable_cache!(false))
    fresh_studio!()
    store = mktempdir(); set_save_path!(store); set_figure_path!(mktempdir())
    data_dir = joinpath(store, "data")
    sums() = Dict(f => bytes2hex(open(PDEStudioCore.sha256, joinpath(data_dir, f))) for f in readdir(data_dir))
    png_ppu() = get(P.manager.ui[:export], :dpi, 300) / 96
    loadpng(f) = P.Makie.FileIO.load(f)
    # (the store's own conversion cache is on for the panels below; the studio's normal loads go without it, they
    # would write converted data into the runs of a fixture shown at another resolution)
    quiet(f) = (on = P._conversion_cache_on(); enable_cache!(false); try f() finally enable_cache!(on) end)
    plain_load(csv) = quiet(() -> (set_sim_config!(csv); studio_press!(:run)))

    # What a panel shows, compactly: per block of its layout (place, kind) the limits, scales, labels, camera and the
    # data of every plot (hashed), the colourbars' ranges and maps, the legends' entries
    plot_data(p) = hash(p.args[])
    function describe(gl)
        out = Any[]
        for c in sort(collect(gl.content); by = c -> (first(c.span.rows), first(c.span.cols)))
            b, at = c.content, (c.span.rows, c.span.cols)
            if b isa Union{Axis, Axis3}
                l = b.finallimits[]
                push!(out, (at, nameof(typeof(b)), round.(vcat(collect(l.origin), collect(l.widths)); sigdigits = 7),
                            b.title[], b.xlabel[], b.ylabel[], b isa Axis3 ? b.zlabel[] : "",
                            b isa Axis ? (string(b.xscale[]), string(b.yscale[]), b.xreversed[], b.yreversed[]) :
                                         (b.azimuth[], b.elevation[], b.perspectiveness[]),
                            [(string(Makie.plotfunc(p)), plot_data(p), to_value(p.visible)) for p in b.scene.plots]))
            elseif b isa Colorbar
                push!(out, (at, :Colorbar, b.limits[], b.label[], string(b.colormap[]), b.scale[]))
            elseif b isa Legend
                push!(out, (at, :Legend, [(string(e.label[])) for g in b.entrygroups[] for e in g[2]]))
            else
                push!(out, (at, nameof(typeof(b))))
            end
        end
        return out
    end
    panel_axes(gl) = Any[c.content for c in gl.content if c.content isa Union{Axis, Axis3}]

    # A state CSV of the studio as it is now (the export: its PNG and CSV)
    function export_state(name)
        files = studio_export(name; formats = [:png])
        return (png = files[1], csv = files[end])
    end
    # The state CSV drawn alone through the seam: the figure, the panel's layout, the PNG at the export's DPI
    function render_alone(csv; ppu = png_ppu())
        fig = Figure(); gl = fig[1, 1] = GridLayout()
        P._render_panel_csv!(fig, gl, csv)
        resize_to_layout!(fig)
        file = joinpath(mktempdir(), "alone.png")
        save(file, fig; backend = P.CairoMakie, px_per_unit = ppu)
        return (fig = fig, gl = gl, png = file, desc = describe(gl))
    end
    # Two (or more) state CSVs side by side in one figure, drawn in the order `order` (indices of `csvs`)
    function render_row(csvs, order; ppu = 1)
        fig = Figure(); colgap!(fig.layout, 60)
        gls = [fig[1, i] = GridLayout() for i in eachindex(csvs)]
        for i in order
            P._render_panel_csv!(fig, gls[i], csvs[i])
        end
        resize_to_layout!(fig)
        file = joinpath(mktempdir(), "row.png")
        save(file, fig; backend = P.CairoMakie, px_per_unit = ppu)
        return (fig = fig, gls = gls, png = file)
    end
    # The panel's pixels in the composed figure against the panel drawn alone, at the same scale (1 px per unit),
    # aligned at the plot area of the first axis; the figure padding of the lone panel is left out. Returns the
    # fraction of pixels that differ by more than 0.1 in a channel and the offset's fractional parts (sub-pixel placement smooths edges).
    function pixel_difference(alone, row_png, gl; shift = 0)
        a = loadpng(alone.png); r = loadpng(row_png)
        box_a = first(panel_axes(alone.gl)).layoutobservables.computedbbox[]
        box_r = first(panel_axes(gl)).layoutobservables.computedbbox[]
        fx = box_r.origin[1] - box_a.origin[1]
        fy = (size(r, 1) - box_r.origin[2]) - (size(a, 1) - box_a.origin[2])
        dx, dy = round(Int, fx) + shift, round(Int, fy)
        pad = 16
        rows, cols = (1 + pad):(size(a, 1) - pad), (1 + pad):(size(a, 2) - pad)
        bad = 0
        for i in rows, j in cols
            ca, cr = a[i, j], r[i + dy, j + dx]
            d = max(abs(Float64(P.Makie.red(ca)) - Float64(P.Makie.red(cr))),
                    abs(Float64(P.Makie.green(ca)) - Float64(P.Makie.green(cr))),
                    abs(Float64(P.Makie.blue(ca)) - Float64(P.Makie.blue(cr))))
            d > 0.1 && (bad += 1)
        end
        return bad / (length(rows) * length(cols)), (abs(fx - dx), abs(fy - dy))
    end
    # The fraction of pixels of two PNGs of the same size that differ visibly
    function pixel_fraction(f1, f2)
        a, b = loadpng(f1), loadpng(f2)
        size(a) == size(b) || return 1.0
        return count(((x, y),) -> max(abs(Float64(P.Makie.red(x)) - Float64(P.Makie.red(y))),
                                      abs(Float64(P.Makie.green(x)) - Float64(P.Makie.green(y))),
                                      abs(Float64(P.Makie.blue(x)) - Float64(P.Makie.blue(y)))) > 0.25, zip(a, b)) / length(a)
    end
    # The studio's own state: listeners per trigger, camera, the window's view and drawn plots
    trig_listeners() = Dict(k => length(o.listeners) for (k, o) in P.manager.triggers)
    function studio_snapshot_state()
        m = P.manager
        return (listeners = trig_listeners(), window = length(m.main_render_observers), locked = m.camera_locked[],
                camera = copy(m.camera_cache), exporting = m.is_exporting, axis_px = m.export_axis_px,
                view = [P._view_limits(ax) for ax in P._plot_axes()], plots = describe(P._plot_layout()),
                compute = P._compute_setting(), cache = P._conversion_cache_on())
    end

    # --- the fixtures: state CSVs of several configurations and styles, exported by the studio -------------------
    launch_plotter(test_heat_1d(); style = :lines)
    set_resolution!(:t, 10_000); set_resolution!(:x, 37)    # (shown at another resolution: needs a conversion)
    studio_press!(:run)
    lines = export_state("lines")
    studio_set!(:compare_target => :methods)
    compare = export_state("compare")                          # (a comparison grid: one subplot per method)
    launch_plotter(test_heat_2d(); style = :heatmap)
    heat = export_state("heatmap")
    studio_set!(:plot_style => :heatmap_surface)
    studio_rotate!(30, 10)
    surface = export_state("surface")                          # (3D: the camera of the window is copied)
    # a blueprint: the configuration built by a file, which the export copies next to its CSV
    bpdir = mktempdir()
    write(joinpath(bpdir, "panel_cfg.jl"), "c = test_advection_1d(); c.shared[:N] = 30; c\n")
    launch_plotter(test_heat_1d(); style = :lines)
    set_sim_config!(joinpath(bpdir, "panel_cfg.jl")); studio_press!(:run)
    blueprint = export_state("blueprint")
    @test any(startswith("Metadata,General,blueprint,"), readlines(blueprint.csv))
    # stored runs opened from their files (a state CSV naming `opened_files`)
    stored = nothing
    if P._HAS_CONFIG_FROM_FILES
        ex = test_advection_1d(); ex.shared[:N] = 24
        s = run_all_simulations(ex)
        runs = String[f for f in s.files if f !== nothing][1:2]
        launch_plotter(runs; labels = ["a", "b"], style = :lines)
        stored = export_state("stored")
        @test any(startswith("Metadata,General,opened_files,"), readlines(stored.csv))
    else
        @test_skip "a stored-run state CSV (needs PDEStudioCore with config_from_files)"
    end
    styles = [("lines", lines), ("comparison grid", compare), ("heatmap", heat), ("3D surface", surface),
              ("blueprint", blueprint)]
    isnothing(stored) || push!(styles, ("stored runs", stored))

    # (another configuration first; `reset_manager!`: launching a configuration after a loaded blueprint export
    # fails on main, the blueprint of the export is still bound while the new configuration runs)
    fresh_launch() = quiet(() -> (reset_plotter!(); reset_manager!(); launch_plotter(test_burgers_1d(); style = :lines)))
    fresh_launch()
    # The run files are never written while panels are drawn, also with PDEStudioCore's conversion cache on
    enable_cache!(true)
    files_before, sums_before = readdir(data_dir), sums()

    # 1. Alone, a panel is the export of its CSV: the same PNG, byte for byte, at the export's DPI and size
    alone = Dict{String, Any}()
    @testset "alone: $name" for (name, st) in styles
        fresh_launch()
        r = render_alone(st.csv)
        alone[name] = r
        name == "3D surface" || @test read(r.png) == read(st.png)
        @test !isempty(r.desc) && any(d -> d[2] in (:Axis, :Axis3), r.desc)
        # (the panel equals what the studio shows after loading the CSV as a person does)
        fresh_launch(); plain_load(st.csv)
        again = export_state("again_" * replace(name, " " => "_")).png
        @test read(r.png) == read(again)
        if name == "3D surface"
            # (the 3D view goes through the CSV with a rounding: the studio's own reload may differ from the export
            # in a few pixels as well, the seam draws what the reload shows, byte for byte)
            frac = pixel_fraction(r.png, st.png)
            @info "3D surface: seam vs original export: $(round(100frac; digits = 3)) % of the pixels differ"
            @test frac < 0.01
        else
            @test read(again) == read(st.png)
        end
    end
    @test P._conversion_cache_on() && P._compute_setting()   # (both settings are back)
    # (the 3D panel has the window's rotated camera, the comparison grid one axis per method)
    @test count(d -> d[2] === :Axis3, alone["3D surface"].desc) == 1
    @test count(d -> d[2] === :Axis, alone["comparison grid"].desc) >= 2

    # 2. Two different configurations in one figure, in both orders: each panel unchanged, no state leaks
    fresh_launch()
    pair = [lines.csv, heat.csv]
    ab = render_row(pair, [1, 2])
    ba = render_row(pair, [2, 1])
    @test read(ab.png) == read(ba.png)
    for (i, name) in enumerate(("lines", "heatmap"))
        @test describe(ab.gls[i]) == describe(ba.gls[i])
        # (the same data, limits, labels and guides as alone; layout places can't differ)
        @test describe(ab.gls[i]) == alone[name].desc
        a1 = render_alone(pair[i]; ppu = 1)
        frac, sub = pixel_difference(a1, ab.png, ab.gls[i])
        @test frac < (all(<(0.01), sub) ? 1e-9 : 0.005)
        # (the control: misaligned, it differs by more than any pass allows)
        @test pixel_difference(a1, ab.png, ab.gls[i]; shift = 2)[1] > 0.005
    end
    # a comparison grid next to the 3D surface, then the stored runs, blueprint and lines in one row
    row = render_row([compare.csv, surface.csv], [2, 1])
    @test describe(row.gls[1]) == alone["comparison grid"].desc && describe(row.gls[2]) == alone["3D surface"].desc
    many = [st.csv for (_, st) in styles]
    r1, r2 = render_row(many, eachindex(many)), render_row(many, reverse(eachindex(many)))
    @test read(r1.png) == read(r2.png)
    @test all(describe(r1.gls[i]) == alone[name].desc for (i, (name, _)) in enumerate(styles))

    # the studio after panels: what it showed and its listeners are as after loading the last CSV by hand
    before = studio_snapshot_state()
    fig = Figure(); gl = fig[1, 1] = GridLayout()
    P._render_panel!(fig, gl)                                 # (the bound configuration, without loading anything)
    @test studio_snapshot_state() == before
    @test describe(gl) == alone[styles[1][1]].desc            # (the last CSV r2 loaded)
    # the drawn panel is frozen: the studio moving on doesn't reach it
    frozen = describe(gl)
    quiet(() -> launch_plotter(test_heat_2d(); style = :heatmap))
    @test describe(gl) == frozen

    # 3. A failure in the middle of the second panel: the first stays as drawn, the studio usable, the next works
    fresh_launch()
    fig = Figure(); colgap!(fig.layout, 60)
    g1 = fig[1, 1] = GridLayout(); g2 = fig[1, 2] = GridLayout()
    P._render_panel_csv!(fig, g1, lines.csv)
    first_panel = describe(g1)
    plain_load(heat.csv)
    listeners = trig_listeners()
    for priority in (10, -10)                                 # (before the panel's plot step, and after it)
        fired = Ref(false)
        hook = on(P.manager.triggers[:Plot]; priority = priority) do _
            fired[] && return
            fired[] = true
            error("injected failure")
        end
        err = try P._render_panel!(fig, g2); nothing catch e; e end
        off(hook)
        @test fired[] && err isa ErrorException && occursin("injected failure", err.msg)
        @test isempty(g2.content)                             # (no half-drawn panel)
        @test describe(g1) == first_panel
        @test trig_listeners() == listeners                   # (the draw's listeners are off)
        @test !P.manager.is_exporting && isnothing(P.manager.export_axis_px)
        @test !isempty(P._plot_axes()) && studio_state().status.level !== :error
    end
    P._render_panel!(fig, g2)                                 # (the next render works)
    resize_to_layout!(fig)
    failed = joinpath(mktempdir(), "after_failure.png")
    save(failed, fig; backend = P.CairoMakie, px_per_unit = 1)
    @test read(failed) == read(ab.png)                        # (the same figure as without the failure)

    # Refused, nothing drawn and the settings back: a style without fidelity tests, missing runs, a CSV of a look only
    quiet(() -> launch_plotter(test_heat_2d(); style = :contour))
    fig = Figure(); gl = fig[1, 1] = GridLayout()
    err = try P._render_panel!(fig, gl); nothing catch e; e end
    @test err isa ArgumentError && occursin("doesn't support the plot style", err.msg) && isempty(gl.content)
    look = joinpath(mktempdir(), "look.csv")
    write(look, join(filter(l -> !startswith(l, "Simulation,") && !occursin("opened_", l), readlines(lines.csv)), "\n"))
    @test_throws ArgumentError P._render_panel_csv!(fig, gl, look)
    @test_throws ArgumentError P._render_panel_csv!(fig, gl, joinpath(mktempdir(), "none.csv"))
    empty_store = mktempdir()
    set_save_path!(empty_store)
    err = try P._render_panel_csv!(fig, gl, lines.csv); nothing catch e; e end
    @test err isa ErrorException && occursin("not in the store", err.msg) && isempty(gl.content)
    @test P._COMPUTE[] && P._conversion_cache_on()
    @test !isdir(joinpath(empty_store, "data")) || isempty(readdir(joinpath(empty_store, "data")))
    set_save_path!(store)

    # nothing was written into the run files (the fixture converts: shown as the studio would, the cache writes)
    @test readdir(data_dir) == files_before && sums() == sums_before
    fresh_launch(); set_sim_config!(lines.csv); studio_press!(:run)   # (with the cache on)
    @test sums() != sums_before                               # (the control: the conversion is cached by a normal load)
    enable_cache!(false)
    fresh!()
end
ingroup("figures-1") && @testset "Figure manifest and render_figure: a page of panel CSVs (headless)" begin
    # Phase 2 of the publication figures (plans/2026-12-25-review-publication-plan.md §3, §5): a `.figure.toml` points
    # to panel state CSVs; `render_figure` draws them through the panel renderer onto one page of an exact width.
    P = PDEStudio
    # (between steps a fresh studio that keeps the store and PDEStudioCore's conversion cache: the cache is on for the
    # renders below, they must not write; the studio's own loads go without it, they would cache the conversion of
    # the lines fixture in its runs)
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!(); set_compute!(true))
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    loadpng(f) = P.Makie.FileIO.load(f)
    png_size(f) = (b = read(f); (Int(ntoh(reinterpret(UInt32, b[17:20])[1])), Int(ntoh(reinterpret(UInt32, b[21:24])[1]))))
    # (the page of a PDF: its MediaBox, in the page objects Cairo compresses, inflated with the zlib Julia ships)
    function pdf_mediabox(f)
        libz = Base.Libc.Libdl.dlopen("libz")
        inflate(d) = (n = 64 * length(d) + 4096; out = Vector{UInt8}(undef, n); len = Ref{Culong}(n);
                      r = ccall(Base.Libc.Libdl.dlsym(libz, :uncompress), Cint, (Ptr{UInt8}, Ref{Culong}, Ptr{UInt8}, Culong),
                                out, len, d, length(d)); r == 0 ? String(resize!(out, len[])) : "")
        bytes = read(f); text = String(copy(bytes))
        for chunk in [text; [inflate(bytes[m.offset + length(m.match):first(something(findnext("endstream", text, m.offset), 0:0)) - 1])
                             for m in eachmatch(r"stream\r?\n", text) if !isnothing(findnext("endstream", text, m.offset))]]
            m = match(r"/MediaBox\s*\[\s*([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s*\]", chunk)
            isnothing(m) || return parse.(Float64, m.captures)
        end
        return nothing
    end
    # every file of the store with its checksum (and the folders): nothing may be written there
    function tree(dir)
        out = Dict{String, String}()
        for (d, dirs, files) in walkdir(dir)
            for x in dirs; out[relpath(joinpath(d, x), dir)] = "dir"; end
            for f in files; out[relpath(joinpath(d, f), dir)] = bytes2hex(open(PDEStudioCore.sha256, joinpath(d, f))); end
        end
        return out
    end
    # a manifest: the [figure] table and the panels as (id, csv, row, col[, extra lines])
    function manifest(file, panels; figure = "width = 17\ncolgap = 0.5\nmargin = 0.2")
        io = IOBuffer()
        println(io, "[figure]\nversion = 1\n", occursin("unit", figure) ? "" : "unit = \"cm\"\n", figure)
        for p in panels
            println(io, "\n[[panel]]\nid = \"$(p[1])\"\ncsv = \"$(p[2])\"\nrow = $(p[3])\ncol = $(p[4])")
            length(p) > 4 && println(io, p[5])
        end
        write(file, String(take!(io)))
        return file
    end
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    # the pixels of a panel in a page against the panel drawn alone at the same scale, aligned at the plot area of the
    # first axis (boxes in units, from the bottom left; ppu pixels per unit); the fraction that differ by > 0.1
    function crop_difference(alone_png, alone_box, page_png, page_box, ppu; shift = 0, pad = 16)
        a = loadpng(alone_png); r = loadpng(page_png)
        fx = (page_box[1] - alone_box[1]) * ppu
        fy = (size(r, 1) - page_box[2] * ppu) - (size(a, 1) - alone_box[2] * ppu)
        dx, dy = round(Int, fx) + shift, round(Int, fy)
        rows, cols = (1 + pad):(size(a, 1) - pad), (1 + pad):(size(a, 2) - pad)
        bad = 0
        for i in rows, j in cols
            ca, cr = a[i, j], r[i + dy, j + dx]
            d = max(abs(Float64(P.Makie.red(ca)) - Float64(P.Makie.red(cr))),
                    abs(Float64(P.Makie.green(ca)) - Float64(P.Makie.green(cr))),
                    abs(Float64(P.Makie.blue(ca)) - Float64(P.Makie.blue(cr))))
            d > 0.1 && (bad += 1)
        end
        return bad / (length(rows) * length(cols))
    end
    # two pages of the same size compared in a box (units, from the bottom left): the fraction of pixels that differ
    function crop_difference_pages(p1, p2, box, ppu)
        a, b = loadpng(p1), loadpng(p2)
        size(a) == size(b) || return 1.0
        cols = max(1, floor(Int, box[1] * ppu)):min(size(a, 2), ceil(Int, (box[1] + box[3]) * ppu))
        rows = max(1, floor(Int, size(a, 1) - (box[2] + box[4]) * ppu)):min(size(a, 1), ceil(Int, size(a, 1) - box[2] * ppu))
        return count(((x, y),) -> max(abs(Float64(P.Makie.red(x)) - Float64(P.Makie.red(y))),
                                      abs(Float64(P.Makie.green(x)) - Float64(P.Makie.green(y))),
                                      abs(Float64(P.Makie.blue(x)) - Float64(P.Makie.blue(y)))) > 0.1,
                     zip(a[rows, cols], b[rows, cols])) / (length(rows) * length(cols))
    end
    # a panel CSV drawn alone through the seam (a studio is opened for it and closed again): its PNG and first axis box
    function alone(csv; ppu = 1)
        fresh!(); launch_plotter()
        fig = Figure(); gl = fig[1, 1] = GridLayout()
        axes = P._render_panel_csv!(fig, gl, csv)
        resize_to_layout!(fig)
        file = joinpath(mktempdir(), "alone.png")
        save(file, fig; backend = P.CairoMakie, px_per_unit = ppu)
        box = first(axes).layoutobservables.computedbbox[]
        w = size(fig.scene)[1]
        fresh!()
        return (png = file, box = Float64[box.origin..., box.widths...], width = w)
    end

    # --- the fixtures: panel CSVs exported by the studio into the paper folder ----------------------------------
    launch_plotter(test_heat_1d(); style = :lines)
    set_resolution!(:t, 10_000); set_resolution!(:x, 37)     # (shown at another resolution: needs a conversion)
    studio_press!(:run)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    launch_plotter(test_heat_2d(); style = :heatmap)
    studio_export(joinpath(paper, "heat"); formats = [:png])
    studio_set!(:plot_style => :contour)
    studio_export(joinpath(paper, "contour"); formats = [:png])  # (a style the panel renderer doesn't support)
    bpdir = joinpath(paper, "cfg"); mkpath(bpdir)
    write(joinpath(bpdir, "panel_cfg.jl"), "c = test_advection_1d(); c.shared[:N] = 30; c\n")
    reset_plotter!(); reset_manager!(); launch_plotter(test_heat_1d(); style = :lines)
    set_sim_config!(joinpath(bpdir, "panel_cfg.jl")); studio_press!(:run)
    studio_export(joinpath(paper, "blueprint"); formats = [:png])
    @test any(startswith("Metadata,General,blueprint,"), readlines(joinpath(paper, "blueprint.csv")))
    fresh!()
    enable_cache!(true)                                          # (on: the renderer turns it off for its panels)
    store_before = tree(store)

    # 1. One panel: the page is the lone panel (margins = the figure padding, width = its width, 96 dpi: scale 1)
    a1 = alone(joinpath(paper, "lines.csv"))
    one = manifest(joinpath(paper, "one.figure.toml"), [("a", "lines.csv", 1, 1)];
                   figure = "unit = \"pt\"\nwidth = $(a1.width * 0.75)\nmargin = 12\ndpi = 96")
    files = render_figure(one; formats = [:png])
    @test basename.(files) == ["one.png", "one.render.toml"] && all(isfile, files)
    rep = report(files)
    @test rep["page"]["scale"] ≈ 1 atol = 1e-12
    @test png_size(files[1]) == png_size(a1.png)
    @test crop_difference(a1.png, a1.box, files[1], rep["panel"][1]["first_axis_box"], 1) < 1e-9
    @test !P.manager.is_open && P._conversion_cache_on() && P._COMPUTE[]   # (its studio closed, settings back)

    # 2. Two panels side by side, at scale 1 (the width chosen from a first render): each equals the lone panel
    two = manifest(joinpath(paper, "two.figure.toml"), [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2)];
                   figure = "unit = \"pt\"\nwidth = 600\ncolgap = 9\nmargin = 6\ndpi = 96")
    # (the figure's size in units is whole, so scale 1 needs a width of whole units: two renders find it)
    figure2(w) = "unit = \"pt\"\nwidth = $w\ncolgap = 9\nmargin = 6\ndpi = 96"
    r0 = report(render_figure(two; formats = [:png]))["page"]
    K = (9 + 12) * 96 / 72                                       # (the page lengths in units)
    manifest(two, [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2)]; figure = figure2((r0["panel_units"][1] - K / r0["scale"] + K) * 0.75))
    r1 = report(render_figure(two; formats = [:png]))["page"]
    manifest(two, [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2)]; figure = figure2(r1["panel_units"][1] * 0.75))
    files2 = render_figure(two; formats = [:png])
    rep2 = report(files2)
    @test rep2["page"]["scale"] ≈ 1 atol = 1e-12
    b1 = alone(joinpath(paper, "heat.csv"))
    for (i, lone) in enumerate((a1, b1))
        box = rep2["panel"][i]["first_axis_box"]
        @test crop_difference(lone.png, lone.box, files2[1], box, 1) < 0.005
        @test crop_difference(lone.png, lone.box, files2[1], box, 1; shift = 2) > 0.005   # (the control: above any pass)
    end

    # 3. Three panels with tags in two rows (a span), from another working directory: the page width contract
    three_panels = [("a", "lines.csv", 1, 1, "tag = \"(a)\""), ("b", "heat.csv", 1, 2, "tag = \"(b)\""),
                    ("c", "blueprint.csv", 2, 1, "colspan = 2\ntag = \"(c)\"")]
    fig3 = manifest(joinpath(paper, "fig3.figure.toml"), three_panels; figure = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2")
    files3 = cd(mktempdir()) do
        render_figure(relpath(fig3))
    end
    @test basename.(files3) == ["fig3.png", "fig3.pdf", "fig3.render.toml"] && all(f -> dirname(f) == paper, files3)
    rep3 = report(files3)
    @test abs(png_size(files3[1])[1] - 17 / 2.54 * 300) <= 1                  # (whole pixels at 300 dpi)
    box = pdf_mediabox(files3[2])
    @test !isnothing(box) && abs(box[3] - box[1] - 17 / 2.54 * 72) <= 0.5      # (whole points)
    @test rep3["page"]["pdf_page_pt"][1] == round(Int, box[3] - box[1]) && rep3["page"]["width_cm"] ≈ 17
    @test rep3["page"]["png_px"] == collect(png_size(files3[1]))
    @test rep3["page"]["scale"] < 1 && haskey(rep3["page"], "note")
    png3 = read(files3[1])
    # the report: per panel its CSV, the run files resolved in the store, the blueprint, warnings; loaded versions
    @test [p["id"] for p in rep3["panel"]] == ["a", "b", "c"]
    @test rep3["render"]["store"] == store && rep3["render"]["manifest"] == fig3
    for p in rep3["panel"]
        @test isfile(p["csv"]) && !isempty(p["run_files"]) && p["warnings"] isa Vector
        @test all(f -> f["bytes"] == filesize(joinpath(store, "data", f["name"])), p["run_files"])
    end
    @test startswith(rep3["panel"][3]["blueprint"]["folder"], joinpath(paper, "panel_cfg-")) &&
          !isempty(rep3["panel"][3]["blueprint"]["digest"]) && !haskey(rep3["panel"][1], "blueprint")
    @test rep3["panel"][1]["style"] == "lines_1d" && rep3["panel"][2]["style"] == "heatmap_flat"
    @test rep3["render"]["loaded"]["PDEStudio"]["version"] == string(pkgversion(PDEStudio))
    @test rep3["render"]["loaded"]["PDEStudioCore"]["version"] == string(pkgversion(PDEStudioCore))
    @test rep3["render"]["loaded"]["julia"] == string(VERSION)

    # 4. The panels listed in the reverse order: the same page
    manifest(fig3, reverse(three_panels); figure = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2")
    @test read(render_figure(fig3; formats = [:png])[1]) == png3

    # 5. The whole tree moved (manifest, CSVs, blueprint): the store given explicitly, the same page
    moved = joinpath(root, "moved")
    cp(paper, moved)
    set_save_path!(mktempdir())                                  # (the configured save path is another store now)
    m3 = joinpath(moved, "fig3.figure.toml")
    files_m = render_figure(m3; save_path = store, formats = [:png])
    by_id(rep, id) = only(filter(p -> p["id"] == id, rep["panel"]))
    @test read(files_m[1]) == png3 && startswith(by_id(report(files_m), "c")["blueprint"]["folder"], joinpath(moved, "panel_cfg-"))
    page_m = joinpath(mktempdir(), "before_edit.png"); cp(files_m[1], page_m)

    # 6. Edit one panel (its CSV opened in the studio, a look option changed, the standard export): only it changes
    moved_b = report(files_m)["panel"]
    set_save_path!(store); fresh!(); enable_cache!(false)
    launch_plotter(); set_sim_config!(joinpath(moved, "lines.csv")); studio_press!(:run)
    studio_option!(:plot_style, :line_width, 6)
    studio_export(joinpath(moved, "lines"); formats = [:png])
    fresh!(); enable_cache!(true)
    files_e = render_figure(m3; save_path = store, formats = [:png])
    rep_e = report(files_e)
    @test rep_e["page"]["scale"] == report(files_m)["page"]["scale"]   # (a look change of the same size)
    ppu = rep_e["page"]["scale"] * 300 / 96
    for i in 1:3
        id = rep_e["panel"][i]["id"]
        @test rep_e["panel"][i]["first_axis_box"] == moved_b[i]["first_axis_box"]
        # (the page before against after, aligned at the same box: the edited panel differs, the others don't)
        frac = crop_difference_pages(page_m, files_e[1], moved_b[i]["first_axis_box"], ppu)
        id == "a" ? (@test frac > 0.001) : (@test frac == 0)
    end

    # 7. Failures name the panel and leave the earlier output untouched; nothing written to the store
    before = Dict(f => read(f) for f in files3)
    function fails(f, fragments...; closed = true)
        err = try f(); nothing catch e; e end
        @test !isnothing(err)
        msg = isnothing(err) ? "" : sprint(showerror, err)
        for frag in fragments
            @test occursin(frag, msg)
        end
        @test all(read(f) == b for (f, b) in before)                # (the previous figure is still there)
        @test !any(startswith(".render_figure_"), readdir(paper))  # (no staging folder left)
        closed && @test !P.manager.is_open
        return msg
    end
    manifest(fig3, three_panels; figure = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2")
    empty_store = mktempdir(); mkpath(joinpath(empty_store, "data"))
    fails(() -> render_figure(fig3; save_path = empty_store), "panel \"a\"", "not in the store", "repair:", "save_path")
    fails(() -> render_figure(fig3; save_path = mktempdir()), "no store")
    # a run missing from a copy of the store
    partial = joinpath(root, "partial"); cp(store, partial)
    rm(joinpath(partial, "data", rep3["panel"][2]["run_files"][1]["name"]))
    fails(() -> render_figure(fig3; save_path = partial), "panel \"b\"", "not in the store")
    # an unsupported style
    manifest(fig3, [("a", "lines.csv", 1, 1), ("k", "contour.csv", 1, 2)])
    fails(() -> render_figure(fig3), "panel \"k\"", "plot style", "repair:", "supported plot styles")
    # an invalid manifest (a look option in a panel), a look-only CSV
    manifest(fig3, [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2, "colormap = \"magma\"")])
    fails(() -> render_figure(fig3), "panel \"b\"", "unknown key `colormap`")
    write(joinpath(paper, "look.csv"),
          join(filter(l -> !startswith(l, "Simulation,") && !occursin("opened_", l), readlines(joinpath(paper, "lines.csv"))), "\n"))
    manifest(fig3, [("a", "lines.csv", 1, 1), ("l", "look.csv", 1, 2)])
    fails(() -> render_figure(fig3), "panel \"l\"", "holds no configuration")
    # an open studio is not replaced
    manifest(fig3, three_panels; figure = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2")
    launch_plotter(test_heat_1d(); style = :lines)
    fails(() -> render_figure(fig3), "studio of its own"; closed = false)
    fresh!()
    @test_throws ArgumentError render_figure(fig3; formats = [:gif])
    sub = joinpath(root, "build", "fig3")                        # (a new output folder; a single format)
    @test basename.(render_figure(fig3; out = sub, formats = :png)) == ["fig3.png", "fig3.render.toml"] && isfile(sub * ".png")
    @test P._conversion_cache_on()                               # (on through all the renders above)
    @test tree(store) == store_before                            # (no file of the store written, none added)
    # (the control: the studio's normal load of the lines panel with the cache on writes the conversion into the runs)
    launch_plotter(); set_sim_config!(joinpath(paper, "lines.csv")); studio_press!(:run)
    @test tree(store) != store_before
    fresh!()
    enable_cache!(false)

    # 8. The minimum page scale (`min_scale`): below it the render fails without naming a panel, earlier output stays;
    # above it the report records it; without it a scale below 0.5 is only warned about (in the log and the report)
    @test rep3["page"]["scale"] < 0.5 && haskey(rep3["page"], "warning") && !haskey(rep3["page"], "min_scale")
    s3 = rep3["page"]["scale"]
    fig3_text(extra) = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2\n" * extra
    manifest(fig3, three_panels; figure = fig3_text("min_scale = 0.9"))
    msg = fails(() -> render_figure(fig3), "page scale $(round(s3; digits = 3)) is below min_scale 0.9",
                "widen the page or shrink the panels' window size", "repair:", "axis_size")
    @test !occursin("panel \"", msg)                             # (a page problem, not one of a panel)
    manifest(fig3, three_panels; figure = fig3_text("min_scale = $(round(s3 / 2; digits = 4))"))
    rep_min = report(render_figure(fig3; out = joinpath(root, "build", "min"), formats = [:png]))
    @test rep_min["page"]["min_scale"] == round(s3 / 2; digits = 4) && !haskey(rep_min["page"], "warning")
    @test rep_min["page"]["scale"] ≈ s3
    @test isnothing(P._read_figure(joinpath(paper, "one.figure.toml")).min_scale)   # (no key: no limit)

    # 9. The tags sit at the cell's outer top-left corner: left of the plot area (over the y labels) and above it,
    # beside the title, never on a title, label or the plot; the plot areas of a row stay aligned with tags in only
    # some cells. Tags in magenta, found in the page's pixels.
    magenta(c) = Float64(P.Makie.red(c)) > 0.8 && Float64(P.Makie.green(c)) < 0.3 && Float64(P.Makie.blue(c)) > 0.8
    # (a box in units from the bottom left as the pixel ranges of a page of height h pixels, ppu pixels per unit)
    pixels(box, h, ppu) = ((h - ceil(Int, (box[2] + box[4]) * ppu) + 1):(h - floor(Int, box[2] * ppu)),
                           (floor(Int, box[1] * ppu) + 1):ceil(Int, (box[1] + box[3]) * ppu))
    for (name, panels) in (("every cell", three_panels),
                           ("some cells", [("a", "lines.csv", 1, 1), three_panels[2], three_panels[3]]))
        manifest(fig3, panels; figure = fig3_text("dpi = 150\ntag_color = \"#ff00ff\""))
        files_t = render_figure(fig3; out = joinpath(root, "build", "tags"), formats = [:png])
        rep_t = report(files_t)
        img = loadpng(files_t[1]); h = size(img, 1)
        ppu = rep_t["page"]["scale"] * 150 / 96
        @test abs(png_size(files_t[1])[1] - 17 / 2.54 * 150) <= 1                # (the width contract with tags)
        tagged = filter(p -> !isempty(p["tag"]), rep_t["panel"])
        @test length(tagged) == (name == "every cell" ? 3 : 2) && all(p -> haskey(p, "tag_box"), tagged)
        @test !any(p -> haskey(p, "tag_box"), filter(p -> isempty(p["tag"]), rep_t["panel"]))
        inside = falses(size(img))
        for p in tagged
            tb, ab = p["tag_box"], p["first_axis_box"]
            @test tb[1] < ab[1]                                  # (starts left of the plot area: over the y labels)
            @test tb[2] >= ab[2] + ab[4]                         # (and lies above the plot area)
            rows, cols = pixels(tb, h, ppu)
            inside[rows, cols] .= true
            # (the text's box: the tag's box without its padding below and to the right, which may reach a tick label)
            gap = 0.3 * 10 * 96 / 72 / rep_t["page"]["scale"]
            rows, cols = pixels([tb[1], tb[2] + gap, tb[3] - gap, tb[4] - gap], h, ppu)
            region = img[rows, cols]
            @test count(magenta, region) > 20                    # (the tag is drawn there)
            # (nothing but the tag and the background in the tag's text box: no title, label or plot on it)
            @test all(c -> magenta(c) || (Float64(P.Makie.red(c)) > 0.75 && Float64(P.Makie.blue(c)) > 0.75), region)
        end
        @test !any(magenta(img[i]) && !inside[i] for i in eachindex(img))   # (no tag pixels elsewhere)
        by = Dict(p["id"] => p for p in rep_t["panel"])
        m = 0.2 / 2.54 * 96 / rep_t["page"]["scale"]             # (the page margin in units)
        # (the cell's outer edge: at or right of the page margin, where the cell's labels start; the page aligns the
        # plot areas, so a cell whose labels are narrower than its column's widest starts a little further right)
        haskey(by["a"], "tag_box") && @test m - 1 <= by["a"]["tag_box"][1] < by["a"]["first_axis_box"][1]
        ta, tb_ = by["a"]["first_axis_box"], by["b"]["first_axis_box"]
        @test ta[2] + ta[4] ≈ tb_[2] + tb_[4]                    # (the plot areas of row 1 aligned at the top)
        name == "some cells" && cp(files_t[1], joinpath(root, "tags_some.png"))
    end
    manifest(fig3, three_panels; figure = "width = 17\ncolgap = 0.5\nrowgap = 0.3\nmargin = 0.2")
    fresh!()

    # 10. The manifest's checks, each case alone
    base_fig = "[figure]\nversion = 1\nwidth = 17\n"
    pa = "[[panel]]\nid = \"a\"\ncsv = \"lines.csv\"\nrow = 1\ncol = 1\n"
    pb(rest = "row = 1\ncol = 2") = "[[panel]]\nid = \"b\"\ncsv = \"heat.csv\"\n" * rest * "\n"
    cases = [
        ("an unknown table",      base_fig * "[style]\nx = 1\n" * pa,                        "unknown top-level key or table `style`"),
        ("an unknown figure key", base_fig * "font = \"Arial\"\n" * pa,                       "unknown key `font`"),
        ("an unknown panel key",  base_fig * pa * "x_label = \"t\"\n",                       "unknown key `x_label`"),
        ("no figure table",       pa,                                                         "no [figure] table"),
        ("no version",            "[figure]\nwidth = 17\n" * pa,                              "`version` is missing"),
        ("a future version",      "[figure]\nversion = 2\nwidth = 17\n" * pa,                 "version = 2 is not supported"),
        ("no width",              "[figure]\nversion = 1\n" * pa,                             "`width` is missing"),
        ("a zero width",          "[figure]\nversion = 1\nwidth = 0\n" * pa,                  "width = 0 must be a positive"),
        ("a negative gap",        base_fig * "colgap = -1\n" * pa,                            "colgap = -1"),
        ("a bad margin",          base_fig * "margin = [1, 2]\n" * pa,                        "margin = [1, 2]"),
        ("a zero dpi",            base_fig * "dpi = 0\n" * pa,                                "dpi = 0"),
        ("an unknown unit",       base_fig * "unit = \"px\"\n" * pa,                          "unit = \"px\""),
        ("a bad tag font",        base_fig * "tag_font = \"huge\"\n" * pa,                    "tag_font"),
        ("a bad colour",          base_fig * "background = \"nocolour\"\n" * pa,              "background"),
        ("no panels",             base_fig,                                                   "no panels"),
        ("a duplicate id",        base_fig * pa * replace(pb(), "\"b\"" => "\"a\""),          "panel id \"a\" is used 2 times"),
        ("the same cell",         base_fig * pa * pb("row = 1\ncol = 1"),                     "overlap in the cell row 1, col 1"),
        ("overlapping spans",     base_fig * pa * pb("row = 1\ncol = 2") * "[[panel]]\nid = \"c\"\ncsv = \"blueprint.csv\"\nrow = 1\ncol = 1\ncolspan = 2\n",
                                                                                              "overlap"),
        ("an empty column",       base_fig * pa * pb("row = 1\ncol = 3"),                     "column 2 has no panel"),
        ("a position 0",          base_fig * pa * pb("row = 0\ncol = 2"),                     "row = 0 must be a whole number"),
        ("a missing CSV",         base_fig * replace(pa, "lines.csv" => "none.csv"),          "no such state CSV"),
        ("an absolute CSV path",  base_fig * replace(pa, "lines.csv" => joinpath(paper, "lines.csv")), "must be relative"),
        ("a look-only CSV",       base_fig * replace(pa, "lines.csv" => "look.csv"),          "holds no configuration"),
        ("no TOML",               "[figure\nversion = 1",                                     "no valid TOML"),
        ("a duplicate key",       "[figure]\nversion = 1\nversion = 1\nwidth = 17\n" * pa,    "no valid TOML"),
        ("a zero min_scale",      base_fig * "min_scale = 0\n" * pa,                         "min_scale = 0 must be a number in (0, 1]"),
        ("a negative min_scale",  base_fig * "min_scale = -0.5\n" * pa,                      "min_scale = -0.5"),
        ("a min_scale above 1",   base_fig * "min_scale = 1.5\n" * pa,                       "min_scale = 1.5"),
        ("a min_scale as text",   base_fig * "min_scale = \"half\"\n" * pa,                  "min_scale = \"half\""),
    ]
    @testset "manifest refused: $name" for (name, text, fragment) in cases
        file = joinpath(paper, "case.figure.toml"); write(file, text)
        err = try P._read_figure(file); nothing catch e; e end
        @test err isa ArgumentError && occursin(fragment, sprint(showerror, err))
    end
    file = joinpath(paper, "case.toml"); write(file, base_fig * pa)
    @test_throws ArgumentError P._read_figure(file)              # (the suffix .figure.toml)
    # a valid manifest with every key (the documented example's keys)
    write(joinpath(paper, "full.figure.toml"), """
        [figure]
        version = 1
        unit = "mm"
        width = 170
        colgap = 4
        rowgap = 3
        margin = [2, 2, 2, 2]
        dpi = 600
        background = "white"
        tag_fontsize = 9
        tag_font = "regular"
        tag_color = "#333333"
        min_scale = 0.5

        [[panel]]
        id = "a"
        csv = "lines.csv"
        row = 1
        col = 1
        rowspan = 1
        colspan = 2
        tag = "(a)"
        """)
    spec = P._read_figure(joinpath(paper, "full.figure.toml"))
    enable_cache!(false)
    @test spec.unit === :mm && spec.width == 170 && spec.margin == (2.0, 2.0, 2.0, 2.0) && spec.tag_font === :regular &&
          only(spec.panels).colspan == 2 && only(spec.panels).csv == joinpath(paper, "lines.csv")
    @test spec.min_scale == 0.5
    fresh_studio!()
end

ingroup("figures-1") && @testset "Figure guides: shared legends and colourbars in render_figure (headless)" begin
    # Phase 3 of the publication figures (plans/2026-12-25-review-publication-plan.md §2, §5): `[[guide]]` shares a
    # legend or colourbar of panels whose guides agree as drawn; it hides the members' own (space kept) and draws one
    # copy of the first member's; nothing else of the page changes. Refused groups fail before anything is written.
    P = PDEStudio
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!(); set_compute!(true))
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    loadpng(f) = P.Makie.FileIO.load(f)
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    png(files) = only(filter(endswith(".png"), files))
    # a manifest without page lengths (no gaps, margins or tags): its laid-out width doesn't depend on the scale, so
    # `width = :scale1` (from a first render) draws it at scale 1 and 96 dpi, one pixel per unit
    function manifest(file, panels, guides = ""; width = 17)
        body = "[figure]\nversion = 1\nunit = \"pt\"\nwidth = $width\ndpi = 96\n"
        for (id, csv, r, c) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n"
        end
        write(file, body * guides)
        return file
    end
    function render1(file, panels, guides = "")
        manifest(file, panels, guides; width = 400)
        w = report(render_figure(file; formats = [:png]))["page"]["panel_units"][1]
        manifest(file, panels, guides; width = w * 0.75)
        files = render_figure(file; formats = [:png])
        @test report(files)["page"]["scale"] ≈ 1 atol = 1e-12
        return files
    end
    guide(id, kind, members, place) = "\n[[guide]]\nid = \"$id\"\nkind = \"$kind\"\nmembers = [$(join(repr.(members), ", "))]\n$place\n"
    # pixel (row, col) from the top left of a box [x, y, w, h] (units = pixels, from the bottom left) of a page `h` high
    inbox(i, j, box, h; pad = 1) = box[1] - pad <= j - 0.5 <= box[1] + box[3] + pad &&
                                   h - (box[2] + box[4]) - pad <= i - 0.5 <= h - box[2] + pad
    # the pixels of a box (with `pad` pixels more or less) of a page
    function pixels(file, box; pad = 0)
        img = loadpng(file); h = size(img, 1)
        return img[max(1, floor(Int, h - box[2] - box[4]) - pad):min(h, ceil(Int, h - box[2]) + pad),
                   max(1, floor(Int, box[1]) - pad):min(size(img, 2), ceil(Int, box[1] + box[3]) + pad)]
    end
    white(c) = P.Makie.red(c) == 1 && P.Makie.green(c) == 1 && P.Makie.blue(c) == 1
    # (inside: a neighbour may touch the box; a box must lie on the page and keep pixels, or `all` would accept nothing)
    function blank(file, box)
        img = loadpng(file)
        @test box[3] > 4 && box[4] > 4 && box[1] >= -1 && box[2] >= -1 &&
              box[1] + box[3] <= size(img, 2) + 1 && box[2] + box[4] <= size(img, 1) + 1
        px = pixels(file, box; pad = -2)
        @test !isempty(px)
        return all(white, px)
    end
    # a plot area of two pages (boxes from the bottom left) aligned at the rounded offset: the fraction of its pixels
    # that differ by more than 0.1
    function area_difference(p1, b1, p2, b2; shift = 0)
        a, r = loadpng(p1), loadpng(p2)
        dx = round(Int, b2[1] - b1[1]) + shift
        dy = round(Int, (size(r, 1) - b2[2] - b2[4]) - (size(a, 1) - b1[2] - b1[4]))
        rows = ceil(Int, size(a, 1) - b1[2] - b1[4]) + 2:floor(Int, size(a, 1) - b1[2]) - 2
        cols = ceil(Int, b1[1]) + 2:floor(Int, b1[1] + b1[3]) - 2
        bad = count(((i, j) for i in rows, j in cols)) do (i, j)
            x, y = a[i, j], r[i + dy, j + dx]
            max(abs(Float64(P.Makie.red(x)) - Float64(P.Makie.red(y))), abs(Float64(P.Makie.green(x)) - Float64(P.Makie.green(y))),
                abs(Float64(P.Makie.blue(x)) - Float64(P.Makie.blue(y)))) > 0.1
        end
        return bad / (length(rows) * length(cols))
    end
    # the pixels where two pages differ, compared in their common top-left area
    function differing(p1, p2)
        a, b = loadpng(p1), loadpng(p2)
        H, W = min(size(a, 1), size(b, 1)), min(size(a, 2), size(b, 2))
        return [(i, j) for i in 1:H, j in 1:W if a[i, j] != b[i, j]], size(a, 1)
    end

    # --- the fixtures: panel CSVs exported by the studio ---------------------------------------------------------
    launch_plotter(test_heat_1d(); style = :lines)
    studio_export(joinpath(paper, "lines_a"); formats = [:png])
    studio_set!(:t => 0.05)
    studio_export(joinpath(paper, "lines_b"); formats = [:png])
    studio_option!(:plot_style, :line_width, 1.5)                            # (another glyph)
    studio_export(joinpath(paper, "lines_thin"); formats = [:png])
    studio_option!(:plot_style, :line_width, 3.0)
    studio_option!(:labels, :legend_label, "Schemes")                        # (another title)
    studio_export(joinpath(paper, "lines_title"); formats = [:png])
    studio_option!(:labels, :legend_label, "Methods")
    studio_set!(:methods => [:exact, :explicit])                             # (fewer methods)
    studio_export(joinpath(paper, "lines_two"); formats = [:png])
    studio_set!(:methods => [:exact, :explicit, :implicit, :crank_nicolson], :compare_target => :methods)
    studio_export(joinpath(paper, "lines_grid"); formats = [:png])           # (a comparison grid)
    launch_plotter(test_advection_1d(); style = :lines)                      # (other methods)
    studio_export(joinpath(paper, "advection"); formats = [:png])
    # (interpolated to 100 × 100 as set resolutions: the pictures compared aligned to less than a unit below are
    # smooth, not the coarse grid's cells, whose edges move with the rounding)
    set_resolution!(:x, 100); set_resolution!(:y, 100)
    launch_plotter(test_heat_2d(); style = :heatmap)
    studio_option!(:plot_style, :color_range, [0.0, 1.0])                    # (a fixed range: the times agree)
    studio_export(joinpath(paper, "heat_a"); formats = [:png])
    studio_set!(:t => 0.05)
    studio_export(joinpath(paper, "heat_b"); formats = [:png])
    studio_option!(:plot_style, :color_range, [0.0, 2.0])
    studio_export(joinpath(paper, "heat_range"); formats = [:png])
    studio_option!(:plot_style, :color_range, Any[])                         # (automatic: the data's range)
    studio_export(joinpath(paper, "heat_auto"); formats = [:png])
    studio_option!(:plot_style, :color_range, [0.0, 1.0])
    studio_option!(:plot_style, :color_map, :plasma)
    studio_export(joinpath(paper, "heat_plasma"); formats = [:png])
    studio_option!(:plot_style, :color_map, :viridis)
    studio_option!(:labels, :colorbar_label, "u [K]")                        # (another label / unit)
    studio_export(joinpath(paper, "heat_label"); formats = [:png])
    fresh!()

    # 1. Sharing off: no [[guide]], every panel keeps its own guides (the page as before phase 3)
    L = [("a", "lines_a.csv", 1, 1), ("b", "lines_b.csv", 1, 2)]
    off = render1(joinpath(paper, "off.figure.toml"), L)
    # (the operations: the scale, the tags and the margin widened for text at the page edge, none of a guide)
    @test !haskey(report(off), "guide") &&
          count(!contains("page margin widened"), report(off)["render"]["operations"]) == 2

    # 2. A shared legend at the bottom edge: only the logged guide operations change the page
    on = render1(joinpath(paper, "on.figure.toml"), L, guide("leg", "legend", ["a", "b"], "edge = \"bottom\""))
    ron, roff = report(on), report(off)
    g = only(ron["guide"])
    @test g["id"] == "leg" && g["kind"] == "legend" && g["members"] == ["a", "b"] && g["source"] == "a" &&
          g["placement"] == "bottom" && g["cols"] == [1, 2] && g["rows"] == Int[] && length(g["removed"]) == 2 &&
          length(g["removed_boxes"]) == 2 && length(g["box"]) == 4
    @test any(occursin("shared legend \"leg\" of panels \"a\", \"b\", drawn from \"a\" at the bottom edge", o)
              for o in ron["render"]["operations"])
    # (each panel: the same plot area (its size; its place from the top left within the page's whole-unit rounding
    # slack, less than a unit: the legend adds to the page's bottom), limits and colour range as unshared)
    from_top(r, b) = [b[1], r["page"]["panel_units"][2] - b[2] - b[4], b[3], b[4]]
    for i in 1:2
        b_on, b_off = from_top(ron, ron["panel"][i]["first_axis_box"]), from_top(roff, roff["panel"][i]["first_axis_box"])
        @test b_on[3:4] == b_off[3:4] && all(abs.(b_on[1:2] .- b_off[1:2]) .< 1)
        @test ron["panel"][i]["first_axis_limits"] == roff["panel"][i]["first_axis_limits"]
    end
    # the shared legend below the panels, the page taller by it; pixels differ only where the own legends were
    H_on, H_off = size(loadpng(png(on)), 1), size(loadpng(png(off)), 1)
    @test H_on > H_off && g["box"][2] + g["box"][4] <= minimum(p["first_axis_box"][2] for p in ron["panel"]) - 0
    diff_px, _ = differing(png(off), png(on))
    @test !isempty(diff_px)                                                  # (the control: the legends are gone)
    offenders = filter(((i, j),) -> !any(b -> inbox(i, j, b, H_on), [g["removed_boxes"]; [g["box"]]]), diff_px)
    @test isempty(offenders) || (@info "pixels changed outside the guides" first(offenders, 20); false)
    @test all(b -> blank(png(on), b), g["removed_boxes"]) && !blank(png(on), g["box"])
    @test all(((i, j),) -> !any(p -> inbox(i, j, p["first_axis_box"], H_off; pad = -1), roff["panel"]), diff_px)
    # the members listed the other way round: the copy is drawn from "b", which agrees, so the page is the same
    rev = render1(joinpath(paper, "rev.figure.toml"), L, guide("leg", "legend", ["b", "a"], "edge = \"bottom\""))
    @test read(png(rev)) == read(png(on)) && only(report(rev)["guide"])["source"] == "b"

    # 3. A shared colourbar at the right edge (equal fixed colour ranges), and one in a cell of its own
    C = [("a", "heat_a.csv", 1, 1), ("b", "heat_b.csv", 1, 2)]
    coff = render1(joinpath(paper, "coff.figure.toml"), C)
    con = render1(joinpath(paper, "con.figure.toml"), C, guide("cb", "colorbar", ["a", "b"], "edge = \"right\""))
    rc, rcoff = report(con), report(coff)
    gc = only(rc["guide"])
    @test gc["kind"] == "colorbar" && gc["placement"] == "right" && gc["rows"] == [1, 1]
    # (the page is a whole number of units: the extra column spreads the rounding slack differently, so the plot
    # areas keep their size but move by less than a unit; compared aligned, as the panels of phase 2)
    for i in 1:2
        b_on, b_off = rc["panel"][i]["first_axis_box"], rcoff["panel"][i]["first_axis_box"]
        @test b_on[3:4] ≈ b_off[3:4] atol = 1e-3
        @test all(abs.(b_on[1:2] .- b_off[1:2]) .< 1)
        @test area_difference(png(coff), b_off, png(con), b_on) < 0.005
        other = rc["panel"][3 - i]["first_axis_box"]                        # (the control: the other heatmap)
        @test area_difference(png(coff), b_off, png(con), other) > 0.05
        @test rc["panel"][i]["first_axis_limits"] == rcoff["panel"][i]["first_axis_limits"]
        @test rc["panel"][i]["color_range"] == rcoff["panel"][i]["color_range"] == [0.0, 1.0]
    end
    @test size(loadpng(png(con)), 1) == size(loadpng(png(coff)), 1)         # (the bar spans the row: no taller page)
    @test gc["box"][1] >= maximum(p["first_axis_box"][1] + p["first_axis_box"][3] for p in rc["panel"])
    @test length(gc["removed_boxes"]) == 2
    @test all(b -> blank(png(con), b), gc["removed_boxes"]) && !blank(png(con), gc["box"])
    @test all(b -> !blank(png(coff), b), gc["removed_boxes"])                # (the control: there they are drawn)
    cell = render1(joinpath(paper, "cell.figure.toml"), C, guide("cb", "colorbar", ["a", "b"], "row = 1\ncol = 3"))
    @test only(report(cell)["guide"])["placement"] == "cell" && only(report(cell)["guide"])["cols"] == [3, 3]

    # 4. Refused in the manifest (before anything is drawn): an ArgumentError naming the guide
    prior = read(png(con))
    bad_manifest = [
        ("an unknown member",       guide("g", "legend", ["a", "zz"], "edge = \"right\""),            "member \"zz\" is no panel id"),
        ("one member",              guide("g", "legend", ["a"], "edge = \"right\""),                  "at least two member panels"),
        ("a member twice",          guide("g", "legend", ["a", "a"], "edge = \"right\""),             "listed 2 times"),
        ("two legends of a panel",  guide("g", "legend", ["a", "b"], "edge = \"right\"") * guide("h", "legend", ["b", "a"], "edge = \"left\""),
                                                                                                   "panel \"a\" is a member of 2 legends"),
        ("an unknown kind",         guide("g", "axis", ["a", "b"], "edge = \"right\""),               "kind = \"axis\""),
        ("no placement",            guide("g", "legend", ["a", "b"], ""),                             "say where it is drawn"),
        ("edge and cell",           guide("g", "legend", ["a", "b"], "edge = \"right\"\nrow = 1\ncol = 3"), "either `edge` or a cell"),
        ("an unknown edge",         guide("g", "legend", ["a", "b"], "edge = \"middle\""),            "edge = \"middle\""),
        ("a cell on a panel",       guide("g", "legend", ["a", "b"], "row = 1\ncol = 2"),             "panel \"b\" and guide \"g\" overlap"),
        ("an unknown key",          guide("g", "legend", ["a", "b"], "edge = \"right\"\ncolormap = \"jet\""), "unknown key `colormap`"),
        ("a guide table",           "\n[guide]\nid = \"g\"\n",                                        "array of tables ([[guide]])"),
    ]
    for (what, gtext, needle) in bad_manifest
        f = manifest(joinpath(paper, "con.figure.toml"), C, gtext)
        err = try render_figure(f; formats = [:png]); "" catch e; e isa ArgumentError ? sprint(showerror, e) : "not an ArgumentError: $e" end
        @test occursin(needle, err) || (@info "manifest case" what err; false)
    end
    @test read(joinpath(paper, "con.png")) == prior

    # 5. Refused after drawing, before writing: the guides disagree, or a member can't share
    disagree = [
        ("different colour ranges", [("a", "heat_a.csv", 1, 1), ("b", "heat_range.csv", 1, 2)], "colorbar", "colour range: [0.0, 1.0] vs [0.0, 2.0]"),
        ("automatic range of other data", [("a", "heat_a.csv", 1, 1), ("b", "heat_auto.csv", 1, 2)], "colorbar", "colour range"),
        ("different colour maps",   [("a", "heat_a.csv", 1, 1), ("b", "heat_plasma.csv", 1, 2)], "colorbar", "colour map: :viridis vs :plasma"),
        ("different labels (units)", [("a", "heat_a.csv", 1, 1), ("b", "heat_label.csv", 1, 2)], "colorbar", "disagree in label"),
        ("no colourbar",            [("a", "heat_a.csv", 1, 1), ("b", "lines_a.csv", 1, 2)], "colorbar", "panel \"b\" has no colourbar"),
        ("different method sets",   [("a", "lines_a.csv", 1, 1), ("b", "advection.csv", 1, 2)], "legend", "disagree in entries"),
        ("fewer methods",           [("a", "lines_a.csv", 1, 1), ("b", "lines_two.csv", 1, 2)], "legend", "disagree in entries"),
        ("different glyphs",        [("a", "lines_a.csv", 1, 1), ("b", "lines_thin.csv", 1, 2)], "legend", "disagree in glyph of entry 1"),
        ("different titles",        [("a", "lines_a.csv", 1, 1), ("b", "lines_title.csv", 1, 2)], "legend", "disagree in title"),
        ("a comparison grid",       [("a", "lines_a.csv", 1, 1), ("b", "lines_grid.csv", 1, 2)], "legend", "panel \"b\" is a comparison grid"),
        ("no legend",               [("a", "lines_a.csv", 1, 1), ("b", "heat_a.csv", 1, 2)], "legend", "panel \"b\" has no legend"),
    ]
    for (what, panels, kind, needle) in disagree
        f = manifest(joinpath(paper, "con.figure.toml"), panels, guide("g", kind, ["a", "b"], "edge = \"right\""))
        err = try render_figure(f; formats = [:png]); "" catch e; sprint(showerror, e) end
        @test (occursin("shared guides refused (nothing was written)", err) && occursin(needle, err) &&
               occursin("guide \"g\"", err) && occursin("repair:", err)) || (@info "guide case" what err; false)
    end
    @test read(joinpath(paper, "con.png")) == prior
    @test !any(startswith(".render_figure_"), readdir(paper)) && !P.manager.is_open

    # 6. An edit of one panel's CSV that breaks the agreement makes the render fail (it doesn't silently unshare)
    f = manifest(joinpath(paper, "edit.figure.toml"), C, guide("cb", "colorbar", ["a", "b"], "edge = \"right\""))
    first_render = read(png(render_figure(f; formats = [:png])))
    fresh!(); launch_plotter(); set_sim_config!(joinpath(paper, "heat_b.csv")); studio_press!(:run)
    studio_option!(:plot_style, :color_map, :plasma)
    studio_export(joinpath(paper, "heat_b"); formats = [:png])
    fresh!()
    err = try render_figure(f; formats = [:png]); "" catch e; sprint(showerror, e) end
    @test occursin("colour map: :viridis vs :plasma", err)
    @test read(joinpath(paper, "edit.png")) == first_render

    # 7. The rules that real fixtures can't break (one field and component, no categories here): the guides of two
    # drawn panels with the shown quantity, the legend entries' identities (labels equal) or categories changed
    function drawn_guides(csv)
        fresh!(); launch_plotter()
        fig = Figure(); gl = fig[1, 1] = GridLayout()
        P._render_panel_csv!(fig, gl, joinpath(paper, csv))
        info = P._panel_guides(gl)
        fresh!()
        return info
    end
    ha, ha2, la, la2 = drawn_guides("heat_a.csv"), drawn_guides("heat_a.csv"), drawn_guides("lines_a.csv"), drawn_guides("lines_a.csv")
    gcb = P._FigureGuide("q", :colorbar, ["a", "b"], :right, 1:1, 0:0)
    gleg = P._FigureGuide("q", :legend, ["a", "b"], :right, 1:1, 0:0)
    @test isempty(P._guide_problems(gcb, Dict("a" => ha, "b" => ha2)))
    @test isempty(P._guide_problems(gleg, Dict("a" => la, "b" => la2)))
    other_field = merge(ha2, (quantity = ("Error", 1),))
    @test occursin("shown quantity", only(P._guide_problems(gcb, Dict("a" => ha, "b" => other_field))))
    other_ids = merge(la2, (legend_ids = reverse(la2.legend_ids),))           # (the same labels, other methods)
    @test occursin("disagree in entries", only(P._guide_problems(gleg, Dict("a" => la, "b" => other_ids))))
    categorical = merge(ha2, (categorical = true,))
    @test occursin("shows categories", only(P._guide_problems(gcb, Dict("a" => ha, "b" => categorical))))
    fresh_studio!()
end

ingroup("figures-1") && @testset "Shared guides with font files: fonts compared by family, style and bytes (B1, headless)" begin
    # A font read from a file is read again for each panel (`_forget_font_files!`), and `FTFont` is mutable (`isequal`
    # is identity): the guides of two panels with the same font file disagreed in "glyph of entry 1", with both glyphs
    # cut before the attribute that differed. A font is now compared by family, style and the SHA-256 of its bytes, and
    # a refusal names the attribute and both fonts with their files.
    P = PDEStudio
    FT = P.Makie.FreeTypeAbstraction
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!(); set_compute!(true))
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); fonts = joinpath(paper, "fonts"); mkpath(fonts)
    set_save_path!(store); set_figure_path!(mktempdir())
    fa, fa_copy, fb = joinpath(fonts, "a.ttf"), joinpath(fonts, "a-copy.ttf"), joinpath(fonts, "b.ttf")
    cp(P.Makie.assetpath("fonts", "DejaVuSans.ttf"), fa); cp(fa, fa_copy)
    cp(P.Makie.assetpath("fonts", "NotoSans-Regular.ttf"), fb)

    # the identity of a font: two loads of one file agree, a copy of it agrees, another file doesn't
    id(f) = P._guide_value(:labelfont, FT.FTFont(f))
    @test id(fa) isa P._FontId && P._same_value(id(fa), id(fa)) && P._same_value(id(fa), id(fa_copy))
    @test !P._same_value(id(fa), id(fb))
    @test P._guide_value(:x, Any[FT.FTFont(fa), 1]) == Any[id(fa), 1]

    launch_plotter(test_heat_1d(); style = :lines)
    for (name, font) in (("pa", fa), ("pa2", fa), ("pcopy", fa_copy), ("pb", fb))
        studio_option!(:axis_general, :font, font)
        studio_export(joinpath(paper, name); formats = [:png])
    end
    studio_option!(:axis_general, :font, "default")
    fresh!()
    function manifest(name, csv_a, csv_b)
        file = joinpath(paper, "$name.figure.toml")
        write(file, """
        [figure]
        version = 1
        width = 12
        [[panel]]
        id = "a"
        csv = "$csv_a"
        row = 1
        col = 1
        [[panel]]
        id = "b"
        csv = "$csv_b"
        row = 1
        col = 2
        [[guide]]
        id = "legend"
        kind = "legend"
        members = ["a", "b"]
        edge = "bottom"
        """)
        return file
    end
    shared(files) = only(P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))["guide"])["members"] == ["a", "b"]

    # 1. the same font file in both panels (read for each panel): one shared legend
    @test shared(render_figure(manifest("same", "pa.csv", "pa2.csv"); formats = [:png]))
    # 2. a copy of the file in another place (the same bytes): shared too
    @test shared(render_figure(manifest("copy", "pa.csv", "pcopy.csv"); formats = [:png]))
    # 3. another font file: refused, the message names the attribute and both fonts with their files
    err = try
        render_figure(manifest("other", "pa.csv", "pb.csv"); formats = [:png]); ""
    catch e
        sprint(showerror, e)
    end
    @test occursin("disagree in glyph of entry 1", err) && occursin("attribute `labelfont`", err)
    @test occursin(repr(normpath(abspath(fa))), err) && occursin(repr(normpath(abspath(fb))), err)
    @test occursin("DejaVu Sans", err) && occursin("Noto Sans", err) && !occursin("…\" vs", err)
    @test !isfile(joinpath(paper, "other.png"))
    fresh_studio!()
end

ingroup("figures-1") && @testset "Figure panels with an equal aspect (R5, headless)" begin
    # a panel drawn with `axis_general.aspect = :equal` is laid out with its true height before the page is fitted:
    # its plot area has the ratio of its limits, the report says `aspect = "equal"`; a panel without it is as before
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    @eval Main aspect_page(p) = (xs = collect(range(0.0, 2.0, length = 41)); ys = collect(range(0.0, 1.0, length = 21));
                                 create_sim_data((xs, ys), [sin(3x) * cos(2y) for x in xs, y in ys], p))
    launch_plotter(SimulationConfig(create_param_dict(:sim_func_name => :aspect_page)); style = :heatmap)
    studio_export(joinpath(paper, "auto"); formats = [:png])
    studio_option!(:axis_general, :aspect, :equal)
    studio_export(joinpath(paper, "equal"); formats = [:png])
    reset_plotter!(); reset_manager!()
    file = joinpath(paper, "aspect.figure.toml")
    write(file, """
    [figure]
    version = 1
    width = 16
    [[panel]]
    id = "a"
    csv = "equal.csv"
    row = 1
    col = 1
    [[panel]]
    id = "b"
    csv = "auto.csv"
    row = 1
    col = 2
    """)
    files = render_figure(file; formats = [:png])
    report = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    a, b = report["panel"]
    box_ratio(e) = e["first_axis_box"][4] / e["first_axis_box"][3]
    lims_ratio(e) = (l = e["first_axis_limits"]; (l[4] - l[2]) / (l[3] - l[1]))
    @test a["aspect"] == "equal" && isapprox(box_ratio(a), lims_ratio(a); rtol = 1e-3) && isapprox(box_ratio(a), 0.5; rtol = 1e-3)
    @test !haskey(b, "aspect") && !isapprox(box_ratio(b), lims_ratio(b); rtol = 0.05)
    # the same width on the page: the axis width is kept, only the height follows
    @test isapprox(a["first_axis_box"][3], b["first_axis_box"][3]; rtol = 1e-3)
    fresh_studio!()
end

ingroup("figures-1") && @testset "Particle styles in render_figure: clouds, 1D particles and tables (headless)" begin
    # Task T64 (plans/2026-12-26-handover-096-triage.md §4 "Particle tables in render_figure", decision 10): the panel
    # renderer draws :scatter_1d, :scatter_2d and :scatter_lines (2D clouds, 1D particles, tables of points) as the
    # export draws them; a colour-mapped cloud shares a colourbar, a categorical legend is still not shared.
    P = PDEStudio
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!(); set_compute!(true))
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    data_dir = joinpath(store, "data")
    sums() = Dict(f => bytes2hex(open(PDEStudioCore.sha256, joinpath(data_dir, f))) for f in readdir(data_dir))
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    png(files) = only(filter(endswith(".png"), files))
    # a K×K lattice in the unit square (`amp` scales the values; tags 1 bottom, 2 top, 3 sides, 0 inside), a line of
    # `n` particles stored out of order, a table of points
    @eval Main function pfs_cloud(p)
        K = p[:K]; g = range(0.5 / K, 1 - 0.5 / K, length = K)
        x0 = vec([SVector(a, b) for a in g, b in g])
        tag(q) = q[2] < 1 / K ? 1.0 : q[2] > 1 - 1 / K ? 2.0 : (q[1] < 1 / K || q[1] > 1 - 1 / K) ? 3.0 : 0.0
        d = create_sim_data([x0, x0], [[SVector(p[:amp] * sin(2π * q[1]) * cos(2π * q[2])) for q in x0] for _ in 1:2],
                            [0.0, 1.0], p)
        add_stat!(d, :tags, [[tag(q) for q in x0] for _ in 1:2], :all)
        return d
    end
    @eval Main function pfs_line(p)
        n = p[:n]; x0 = collect(range(0.0, 1.0, length = n)); perm = [mod1(7i, n) for i in 1:n]
        return create_sim_data([[SVector(x0[i] + 0.1 * tn) for i in perm] for tn in (0.0, 1.0)],
                               [[SVector(p[:amp] * sin(2π * x0[i])) for i in perm] for _ in 1:2], [0.0, 1.0], p)
    end
    @eval Main pfs_table(p) = create_sim_data(collect(Float64, p[:xs]), p[:k] .* collect(Float64, p[:ys]), p)
    cloud = SimulationConfig(create_param_dict(:K => 12, :amp => 1.0, :sim_func_name => :pfs_cloud),
                             create_method_dict(:a => create_param_dict()), [:a];
                             varied = create_varied_dict(:amp => [1.0, 2.0]))
    line = SimulationConfig(create_param_dict(:n => 15, :amp => 1.0, :sim_func_name => :pfs_line),
                            create_method_dict(:a => create_param_dict(), :b => create_param_dict(:amp => 0.5)), [:a, :b])
    table = SimulationConfig(create_param_dict(:sim_func_name => :pfs_table, :k => 1.0, :xs => [0.0, 0.1, 0.3, 0.6, 1.0],
                                               :ys => [1.0, 0.8, 0.5, 0.2, 0.1]),
                             create_method_dict(:a => create_param_dict(), :b => create_param_dict(:ys => [0.9, 0.7, 0.45, 0.3, 0.2])),
                             [:a, :b]; varied = create_varied_dict(:k => [1.0, 0.5]))
    export_state(name; kw...) = (f = studio_export(joinpath(paper, name); formats = [:png], kw...); (png = f[1], file = f[end]))

    # --- the fixtures: panel state files of each style, exported by the studio ---------------------------------
    launch_plotter(cloud; style = :particles_2d)
    studio_set!(:amp => 1.0)
    cloud_px = export_state("cloud_px")                                    # (markers in pixels)
    studio_option!(:plot_style, :marker_unit, :spacing); studio_option!(:plot_style, :marker_size, 1.0)
    cloud_sp = export_state("cloud_sp")                                    # (markers in spacings: data units)
    cloud_raster = export_state("cloud_raster"; rasterize = 2)             # (the cloud as an image in a PDF)
    studio_set!(:amp => 2.0)
    cloud_amp2 = export_state("cloud_amp2")                                # (another colour range)
    studio_set!(:amp => 1.0, :u_axis => :tags); studio_option!(:plot_style, :categorical, true)
    cloud_cat = export_state("cloud_cat")
    @test !isempty(studio_categories(1))
    fresh!(); launch_plotter(SimulationConfig(create_param_dict(:K => 6, :amp => NaN, :sim_func_name => :pfs_cloud),
                                              create_method_dict(:a => create_param_dict()), [:a]); style = :particles_2d)
    cloud_nan = export_state("cloud_nan")                                  # (no value: only axes)
    fresh!(); launch_plotter(line; style = :particles_1d)
    particles = export_state("particles_1d")
    studio_set!(:plot_style => :scatter_lines)
    particle_lines = export_state("particle_lines")
    fresh!(); launch_plotter(table; style = :scatter_lines)
    studio_set!(:k => 1.0)
    table_a = export_state("table_a")
    studio_set!(:k => 0.5)
    table_b = export_state("table_b")                                      # (the same methods: the same legend)
    studio_set!(:plot_style => :lines_1d)
    table_lines = export_state("table_lines")                              # (lines without markers: another glyph)
    styles = [("2D cloud, markers in pixels", cloud_px, "scatter_2d"), ("2D cloud, markers in spacings", cloud_sp, "scatter_2d"),
              ("2D cloud, categorical", cloud_cat, "scatter_2d"), ("1D particles", particles, "scatter_1d"),
              ("particle lines", particle_lines, "scatter_lines"), ("table", table_a, "scatter_lines")]

    # what a panel draws: per axis its limits and every plot's data, colours, marker size and marker space
    attr(p, k) = haskey(p.attributes, k) ? to_value(getproperty(p, k)) : nothing
    describe(axes) = [(round.(vcat(collect(ax.finallimits[].origin), collect(ax.finallimits[].widths)); sigdigits = 7),
                       [(string(Makie.plotfunc(p)), hash(p.args[]), hash(attr(p, :color)), attr(p, :markersize),
                         attr(p, :markerspace), attr(p, :colorrange)) for p in ax.scene.plots]) for ax in axes]

    # 1. Alone, a panel is the export of its state file: the same PNG byte for byte; the studio afterwards shows the
    #    same; the panel is frozen when the studio moves on; nothing is written into the store (cache on)
    #    (the conversion cache is on for the panels only: the studio's own loads would write conversions)
    fresh!(); launch_plotter(test_burgers_1d(); style = :lines); launch_plotter(test_heat_2d(); style = :heatmap)
    files_before, sums_before = readdir(data_dir), sums()
    @testset "alone: $name" for (name, st, style) in styles
        fresh!(); launch_plotter(test_burgers_1d(); style = :lines)
        fig = Figure(); gl = fig[1, 1] = GridLayout()
        enable_cache!(true)
        axes = try P._render_panel_csv!(fig, gl, st.file) finally enable_cache!(false) end
        @test string(P.manager.widgets[:plot_style].selection[]) == style
        resize_to_layout!(fig)
        file = joinpath(mktempdir(), "alone.png")
        save(file, fig; backend = P.CairoMakie, px_per_unit = get(P.manager.ui[:export], :dpi, 300) / 96)
        @test read(file) == read(st.png)
        drawn = describe(axes)
        @test any(d -> any(q -> q[1] in ("scatter", "scatterlines"), d[2]), drawn)
        launch_plotter(test_heat_2d(); style = :heatmap)                   # (the studio moves on)
        @test describe(axes) == drawn
    end
    @test readdir(data_dir) == files_before && sums() == sums_before
    # the drawn markers: pixels, or data units of one spacing (size 1: the circle's drawn extent, B10; the spacing is the
    # nearest-neighbour distance 1/12 of the drawn particles, N2)
    fresh!(); launch_plotter()
    fig = Figure(); gl = fig[1, 1] = GridLayout()
    sc = only(p for p in first(P._render_panel_csv!(fig, gl, cloud_sp.file)).scene.plots if p isa Scatter)
    ms = to_value(sc.markersize)
    @test to_value(sc.markerspace) === :data && (ms isa Real ? ms : first(ms)) ≈ 1 / 12 / P._marker_extent(:circle)
    @test P._colour_plot(first(P._plot_axes_of(gl))) === sc                 # (it carries the colour map)
    fig = Figure(); gl = fig[1, 1] = GridLayout()
    ax = first(P._render_panel_csv!(fig, gl, cloud_cat.file))
    @test isnothing(P._colour_plot(ax))                                     # (categorical: colours of its own)

    # 2. Not drawn: a cloud with no value (only axes) and the styles still without fidelity tests
    reset_plotter!()
    m = joinpath(paper, "nan.figure.toml")
    write(m, "[figure]\nversion = 1\nwidth = 10\n\n[[panel]]\nid = \"a\"\ncsv = \"cloud_nan.$(split(cloud_nan.file, '.')[end])\"\nrow = 1\ncol = 1\n")
    err = try render_figure(m; formats = [:png]); "" catch e; sprint(showerror, e) end
    @test occursin("panel \"a\"", err) && occursin("nothing is plotted", err)
    @test !isfile(joinpath(paper, "nan.png"))
    fresh!(); launch_plotter(cloud; style = :particles_2d)
    for style in (:scatter_surface, :scatter_3d)
        studio_set!(:plot_style => style)
        fig = Figure(); gl = fig[1, 1] = GridLayout()
        err = try P._render_panel!(fig, gl); nothing catch e; e end
        @test err isa ArgumentError && occursin("doesn't support the plot style :$style", err.msg) && isempty(gl.content)
    end
    # the finite check of a scatter: a marker at a finite place with a colour that shows
    f = Figure(); a = Axis(f[1, 1])
    shows(args...; kw...) = P._scatter_shows_values(scatter!(a, args...; kw...))
    @test !shows(Point2f[]) && !shows([NaN], [NaN]) && shows([1.0, NaN], [1.0, NaN])
    @test !shows([1.0, 2.0], [1.0, 2.0]; color = [NaN, NaN])                # (values all missing: transparent)
    @test shows([1.0, 2.0], [1.0, 2.0]; color = [NaN, NaN], nan_color = :red)
    @test shows([1.0, 2.0], [1.0, 2.0]; color = [NaN, 0.5]) && !shows([NaN, 2.0], [1.0, 2.0]; color = [1.0, NaN])
    @test !shows([1.0], [1.0]; color = [Makie.RGBAf(0, 0, 0, 0)]) && !shows([1.0], [1.0]; color = :transparent)
    @test shows([1.0], [1.0]; color = [Makie.RGBAf(1, 0, 0, 1)]) && shows([1.0], [1.0]; color = :blue)

    # 3. Pages: clouds share a colourbar (same range); a table beside a table shares the legend
    reset_plotter!()
    ext(st) = basename(st.file)
    function manifest(name, panels, guides = "")
        body = "[figure]\nversion = 1\nunit = \"cm\"\nwidth = 17\ncolgap = 0.4\n"
        for (id, st, r, c) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$(ext(st))\"\nrow = $r\ncol = $c\ntag = \"($id)\"\n"
        end
        file = joinpath(paper, name * ".figure.toml")
        write(file, body * guides)
        return file
    end
    guide(kind, members, place) = "\n[[guide]]\nid = \"g\"\nkind = \"$kind\"\nmembers = [$(join(repr.(members), ", "))]\n$place\n"
    files = render_figure(manifest("clouds", [("a", cloud_px, 1, 1), ("b", cloud_sp, 1, 2)],
                                   guide("colorbar", ["a", "b"], "edge = \"right\"")); digests = true)
    r = report(files)
    @test [e["style"] for e in r["panel"]] == ["scatter_2d", "scatter_2d"]
    @test all(e -> length(e["color_range"]) == 2 && e["color_range"] == r["panel"][1]["color_range"], r["panel"])
    @test only(r["guide"])["kind"] == "colorbar" && only(r["guide"])["members"] == ["a", "b"]
    @test all(e -> e["rasterize"] == 0 && !haskey(e, "raster_dpi"), r["panel"])
    # (the digests list the run files the clouds resolved)
    runs = [d for d in r["digests"]["file"] if d["role"] == "run"]
    @test !isempty(runs) && all(d -> isfile(joinpath(data_dir, d["path"])) && d["panels"] == ["a", "b"], runs)
    @test Set(d["path"] for d in runs) == Set(rf["name"] for e in r["panel"] for rf in e["run_files"])
    # (the page is the panels as drawn alone: the shared bar is a copy, the clouds' own bars hidden)
    @test P._blank_png(png(files)) == false
    # a colour range of other values, a categorical legend: refused, nothing written
    for (name, panels, kind, needle) in (
            ("other range", [("a", cloud_px, 1, 1), ("b", cloud_amp2, 1, 2)], "colorbar", "colour range"),
            ("categorical", [("a", cloud_cat, 1, 1), ("b", cloud_cat, 1, 2)], "legend", "a categorical guide is not shared"),
            ("glyphs of other styles", [("a", table_a, 1, 1), ("b", table_lines, 1, 2)], "legend", "disagree in glyph of entry 1"))
        f = manifest("refused", panels, guide(kind, ["a", "b"], "edge = \"bottom\""))
        err = try render_figure(f; formats = [:png]); "" catch e; sprint(showerror, e) end
        @test (occursin("shared guides refused (nothing was written)", err) && occursin(needle, err)) ||
              (@info "particle guide case" name err; false)
        @test !isfile(joinpath(paper, "refused.png"))
    end
    files = render_figure(manifest("tables", [("a", table_a, 1, 1), ("b", table_b, 1, 2), ("c", particles, 2, 1),
                                              ("d", particle_lines, 2, 2)],
                                   guide("legend", ["a", "b"], "edge = \"bottom\"")); formats = [:png, :pdf])
    r = report(files)
    @test [e["style"] for e in r["panel"]] == ["scatter_lines", "scatter_lines", "scatter_1d", "scatter_lines"]
    @test only(r["guide"])["kind"] == "legend" && haskey(r["panel"][3], "color_range") && !haskey(r["panel"][1], "color_range")
    @test r["panel"][1]["first_axis_limits"] != r["panel"][2]["first_axis_limits"]   # (k = 1 and k = 0.5)

    # 4. A rasterised cloud: the report gives its resolution on the page (pixels per panel unit over the page scale)
    files = render_figure(manifest("raster", [("a", cloud_raster, 1, 1), ("b", cloud_px, 1, 2)]); formats = [:png, :pdf])
    r = report(files)
    s = r["page"]["scale"]
    @test r["panel"][1]["rasterize"] == 2 && r["panel"][1]["raster_dpi"] ≈ 96 * 2 / s
    @test r["panel"][2]["rasterize"] == 0 && !haskey(r["panel"][2], "raster_dpi")
    fresh_studio!()
end

ingroup("figures-1") && @testset "Panels with all data outside the axis limits, reset_plotter! message (N4, N5, N1, headless)" begin
    # Task T80 (plans/2026-12-29-handover-098-triage.md §3.1, §3.2): the view test covers every data plot of a 2D axis,
    # the refusal names the limits, a single export warns; reset_plotter! says it keeps the look
    P = PDEStudio
    M = P.CairoMakie
    fresh_studio!()
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end

    # 1. The view of each kind of data plot, in a drawn axis
    function viewof(build; kind = M.Axis, kw...)
        f = M.Figure(); ax = kind(f[1, 1]; kw...)
        build(ax)
        P.Makie.update_state_before_display!(f)
        return P._axis_data_view(ax)
    end
    lim(ax) = M.limits!(ax, 5, 6, 5, 6)
    xs = collect(0.0:0.1:1.0)
    @test viewof(ax -> (M.lines!(ax, xs, sin.(xs)); lim(ax))) === :outside
    @test viewof(ax -> (M.lines!(ax, xs, 5.5 .+ 0 .* xs); M.limits!(ax, 0, 1, 5, 6))) === :shown
    @test viewof(ax -> (M.lines!(ax, [0.0, 10.0], [0.0, 10.0]); lim(ax))) === :shown       # (crosses the view, ends outside)
    @test viewof(ax -> (M.lines!(ax, [0.0, 10.0], [10.0, 0.0]); M.limits!(ax, 8, 9, 8, 9))) === :outside  # (passes it by)
    @test viewof(ax -> (M.lines!(ax, [5.5, NaN, 0.0], [5.5, NaN, 0.0]); lim(ax))) === :shown  # (a single point inside)
    @test viewof(ax -> (M.scatterlines!(ax, xs, xs); lim(ax))) === :outside
    @test viewof(ax -> (M.stairs!(ax, xs, xs); lim(ax))) === :outside
    @test viewof(ax -> (M.band!(ax, xs, 0 .* xs, 1 .+ 0 .* xs); lim(ax))) === :outside
    @test viewof(ax -> (M.band!(ax, xs, 0 .* xs, 10 .+ 0 .* xs); M.limits!(ax, 0, 1, 5, 6))) === :shown  # (the view inside the band)
    @test viewof(ax -> (M.heatmap!(ax, 0:0.5:1, 0:0.5:1, rand(3, 3)); lim(ax))) === :outside
    @test viewof(ax -> (M.heatmap!(ax, 0:1:10, 0:1:10, rand(11, 11)); lim(ax))) === :shown
    z = fill(NaN, 11, 11); z[1, 1] = 1.0   # (the only finite cell at (0, 0))
    @test viewof(ax -> (M.heatmap!(ax, 0:1:10, 0:1:10, z); lim(ax))) === :outside
    @test viewof(ax -> (M.image!(ax, P.Makie.:(..)(0, 1), P.Makie.:(..)(0, 1), rand(3, 3)); lim(ax))) === :outside
    @test viewof(ax -> (M.contourf!(ax, 0:0.5:1, 0:0.5:1, rand(3, 3)); lim(ax))) === :outside
    @test viewof(ax -> (M.scatter!(ax, xs, xs); lim(ax))) === :outside_particles
    @test viewof(ax -> (M.scatter!(ax, xs, xs; label = "External Series"); lim(ax))) === :outside
    @test viewof(ax -> (M.scatter!(ax, xs, xs); M.lines!(ax, xs, xs); lim(ax))) === :outside
    @test viewof(ax -> (M.lines!(ax, xs, sin.(xs)); M.lines!(ax, [5.5, 5.6], [5.5, 5.6]); lim(ax))) === :shown  # (one curve in view)
    @test viewof(ax -> M.lines!(ax, [1.0, 2.0], [NaN, NaN])) === :empty
    # (log scale: the projection handles it; a value it can't show counts as seen)
    @test viewof(ax -> (M.lines!(ax, xs, 1 .+ xs); M.limits!(ax, 0, 1, 10, 1000)); yscale = log10) === :outside
    @test viewof(ax -> (M.lines!(ax, xs, 1 .+ 100 .* xs); M.limits!(ax, 0, 1, 10, 1000)); yscale = log10) === :shown
    @test viewof(ax -> (M.lines!(ax, xs, xs .- 0.5); M.limits!(ax, 0, 1, 10, 1000)); yscale = log10) === :shown
    # (3D axes: only clouds are tested)
    @test viewof(ax -> (M.lines!(ax, xs, xs, xs); M.limits!(ax, 5, 6, 5, 6, 5, 6)); kind = M.Axis3) === :shown
    @test P._axis_shows_values(begin
        f = M.Figure(); ax = M.Axis(f[1, 1]); M.lines!(ax, [1.0, 2.0], [NaN, 1.0]); ax
    end)

    # 2. Panels: a line plot with limits beyond its curves is refused with the limits; a zoom into one is drawn. The
    # single export writes it, with a warning.
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store)
    studio_headless!()
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_option!(:y_axis_1d, :lims, [5.0, 6.0])
    @test_logs (:warn, r"Export: nothing is plotted in plot 1 of 1 \(all values lie outside the axis limits \(x: .*y: 5\.0…6\.0\)") match_mode = :any studio_export(joinpath(paper, "lines_out"); formats = [:png])
    @test isfile(joinpath(paper, "lines_out.png"))
    studio_option!(:y_axis_1d, :lims, [0.5, 0.6])
    studio_export(joinpath(paper, "lines_zoom"); formats = [:png])
    # (a cloud whose particles all lie outside)
    @eval Main t80_lattice(p) = (g = range(0.05, 0.95, length = 10);
        x0 = vec([SVector(a, b) for a in g, b in g]); create_sim_data(x0, [sin(2π * q[1]) for q in x0], p))
    reset_manager!(); set_save_path!(store)
    launch_plotter(SimulationConfig(Dict{Symbol, Any}(:sim_func_name => :t80_lattice)); style = :particles_2d)
    studio_option!(:x_axis_nd, :lims, [2.0, 3.0])
    @test_logs (:warn, r"Export: nothing is plotted in plot 1 of 1 \(all particles lie outside the axis limits \(x: 2\.0…3\.0") match_mode = :any studio_export(joinpath(paper, "cloud_out"); formats = [:png])
    reset_manager!(); set_save_path!(store)
    function manifest(name, csv)
        file = joinpath(paper, name * ".figure.toml")
        write(file, "[figure]\nversion = 1\nwidth = 8\n[[panel]]\nid = \"a\"\ncsv = \"$csv\"\nrow = 1\ncol = 1\n")
        return file
    end
    state(name) = only(filter(f -> startswith(f, name * ".") && (endswith(f, ".csv") || endswith(f, ".toml")) &&
                                   !endswith(f, ".figure.toml"), readdir(paper)))
    err = errtext(() -> render_figure(manifest("fig_out", state("lines_out")); formats = [:png]))
    @test occursin("panel \"a\"", err) && occursin("nothing is plotted in plot 1 of 1", err)
    @test occursin("all values lie outside the axis limits (x: ", err) && occursin("y: 5.0…6.0", err)
    @test !occursin("the studio says", err)
    @test !isfile(joinpath(paper, "fig_out.png"))
    err = errtext(() -> render_figure(manifest("fig_cloud", state("cloud_out")); formats = [:png]))
    @test occursin("all particles lie outside the axis limits (x: 2.0…3.0", err) && !isfile(joinpath(paper, "fig_cloud.png"))
    @test isfile(first(render_figure(manifest("fig_zoom", state("lines_zoom")); formats = [:png])))
    # (a zoom inset is no plot of its own: its copied curves aren't the studio's data plots; such panels were refused)
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_inset!((0.1, 0.3), (0.0, 1.0); position = :lt, size = 0.3)
    logs, _ = Test.collect_test_logs(() -> studio_export(joinpath(paper, "inset"); formats = [:png]))
    @test !any(r -> occursin("nothing is plotted", string(r.message)), logs)
    reset_manager!(); set_save_path!(store)
    @test isfile(first(render_figure(manifest("fig_inset", state("inset")); formats = [:png])))

    # 3. reset_plotter! only closes the window, and says so
    launch_plotter(test_heat_1d(); style = :lines_1d)
    studio_option!(:y_axis_1d, :lims, [5.0, 6.0])
    @test_logs (:info, r"Studio window closed \(options, labels and External Series are kept: reset_manager!\(\) clears them\)") reset_plotter!()
    @test !occursin("completely cleared", string(@doc reset_plotter!)) && occursin("reset_manager!", string(@doc reset_plotter!))
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure digests, verification and batches: verify_figure, render_figures (headless)" begin
    # Phase 4 of the publication figures (plans/2026-12-25-review-publication-plan.md §1, §3, §5): opt-in SHA-256
    # file-change fingerprints in the render report, explicit verification against a report without rendering, a
    # render that fails on drift (before drawing) or on a file changing while it draws, and a serial batch.
    P = PDEStudio
    fresh!() = (studio_headless!(); reset_plotter!(); reset_manager!(); studio_clear_series!(); set_compute!(true))
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    sha(f) = bytes2hex(open(P.SHA.sha256, f))
    data(name) = joinpath(store, "data", name)
    # every file below `dir` with its checksum and time stamp (and the folders)
    function tree(dir)
        out = Dict{String, Any}()
        for (d, dirs, files) in walkdir(dir)
            for x in dirs; out[relpath(joinpath(d, x), dir)] = "dir"; end
            for f in files; out[relpath(joinpath(d, f), dir)] = (sha(joinpath(d, f)), mtime(joinpath(d, f))); end
        end
        return out
    end
    function manifest(file, panels; figure = "width = 17\ncolgap = 0.5")
        body = "[figure]\nversion = 1\n$figure\n"
        for (id, csv, r, c) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n"
        end
        write(file, body)
        return file
    end
    # a file changed for a moment: `f` runs with the file's bytes changed (one appended), then the bytes are put back
    function changed(f, file; bytes = UInt8[0x20])
        old = read(file); t = mtime(file)
        try
            write(file, [old; bytes])
            return f()
        finally
            write(file, old)
        end
    end
    shown(v) = sprint(show, MIME"text/plain"(), v)

    # --- the fixtures: panel CSVs exported by the studio (lines, heatmap, a blueprint) ---------------------------
    # (the run files each fixture's simulations added to the store: the expected run inputs of its panels, found
    # independently of the renderer)
    stored() = Set(readdir(joinpath(store, "data")))
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    runs_lines = stored()
    studio_export(joinpath(paper, "lines"); formats = [:png])
    launch_plotter(test_heat_2d(); style = :heatmap)
    runs_heat = setdiff(stored(), runs_lines)
    studio_export(joinpath(paper, "heat"); formats = [:png])
    bpdir = joinpath(paper, "cfg"); mkpath(bpdir)
    write(joinpath(bpdir, "panel_cfg.jl"), "c = test_advection_1d(); c.shared[:N] = 30; c\n")
    reset_plotter!(); reset_manager!(); launch_plotter(test_heat_1d(); style = :lines)
    before_bp = stored()
    set_sim_config!(joinpath(bpdir, "panel_cfg.jl")); studio_press!(:run)
    runs_bp = setdiff(stored(), before_bp)
    studio_export(joinpath(paper, "blueprint"); formats = [:png])
    fresh!()
    @test length(runs_lines) == 12 && !isempty(runs_heat) && !isempty(runs_bp)   # (test_heat_1d: 4 methods × 3 r)
    @test isempty(intersect(runs_lines, runs_heat)) && isempty(intersect(runs_bp, runs_lines ∪ runs_heat))
    bp_folder = joinpath(paper, P._read_csv(joinpath(paper, "blueprint.csv"))[2]["Metadata"]["General"]["blueprint"])
    @test isdir(bp_folder)
    # "a" and "d" show the same CSV (and the same runs): their files are fingerprinted once
    fig = manifest(joinpath(paper, "fig.figure.toml"),
                   [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2), ("c", "blueprint.csv", 2, 1), ("d", "lines.csv", 2, 2)])

    # 1. Without digests (the default): no digests in the report, which has a version; verifying against it is refused
    files0 = render_figure(fig; formats = [:png])
    rep0 = report(files0)
    @test !haskey(rep0, "digests") && rep0["render"]["digests"] == false && rep0["render"]["report_version"] == 3
    @test all(p -> !haskey(p, "csv_sha256") && all(f -> !haskey(f, "sha256"), p["run_files"]), rep0["panel"])
    @test_throws "has no digests" verify_figure(fig; save_path = store)
    @test_throws "has no digests" render_figure(fig; formats = [:png], verify = true)

    # 2. With digests: each input file once, with its role, relative path, SHA-256, size and panels
    files1 = render_figure(fig; formats = [:png, :pdf], digests = true)
    rep1 = report(files1)
    @test rep1["render"]["digests"] == true && rep1["digests"]["algorithm"] == "sha256"
    @test occursin("file-change fingerprints", rep1["digests"]["note"]) && occursin("conversion", rep1["digests"]["note"])
    entries = rep1["digests"]["file"]
    # (coverage and count first, against the fixtures' own files: a shortened list can't pass the checks below)
    runs = filter(e -> e["role"] == "run", entries)
    @test Set(e["path"] for e in runs) == runs_lines ∪ runs_heat ∪ runs_bp
    @test length(runs) == length(runs_lines) + length(runs_heat) + length(runs_bp)
    @test count(e -> e["role"] == "csv", entries) == 3 && count(e -> e["role"] == "manifest", entries) == 1
    by_id(rep, id) = only(filter(p -> p["id"] == id, rep["panel"]))
    for (id, expected) in (("a", runs_lines), ("b", runs_heat), ("c", runs_bp), ("d", runs_lines))
        names = [f["name"] for f in by_id(rep1, id)["run_files"]]
        @test Set(names) == expected && length(names) == length(expected)
    end
    @test allunique([(e["base"], e["path"]) for e in entries])
    @test Set(e["role"] for e in entries) == Set(["manifest", "csv", "blueprint", "run"])
    for e in entries
        file = e["base"] == "store" ? data(e["path"]) : joinpath(paper, e["path"])
        @test e["sha256"] == sha(file) && e["bytes"] == filesize(file)
    end
    byrole(r, path) = only(filter(e -> e["role"] == r && e["path"] == path, entries))
    @test byrole("manifest", "fig.figure.toml")["panels"] == String[]
    @test byrole("csv", "lines.csv")["panels"] == ["a", "d"] && byrole("csv", "heat.csv")["panels"] == ["b"]
    bp_entries = filter(e -> e["role"] == "blueprint", entries)
    @test any(e -> e["path"] == joinpath(basename(bp_folder), "blueprint.csv"), bp_entries) &&
          all(e -> e["panels"] == ["c"], bp_entries) && length(bp_entries) >= 2
    @test Set(e["path"] for e in runs) == Set(f["name"] for p in rep1["panel"] for f in p["run_files"])
    @test all(e -> e["base"] == "store", runs) && length(runs) == length(unique(e["path"] for e in runs))
    @test all(e -> e["panels"] == ["a", "d"], filter(e -> e["path"] in [f["name"] for f in by_id(rep1, "a")["run_files"]], runs))
    @test by_id(rep1, "a")["csv_sha256"] == sha(joinpath(paper, "lines.csv"))
    @test all(f -> f["sha256"] == sha(data(f["name"])), by_id(rep1, "b")["run_files"])
    @test by_id(rep1, "c")["blueprint"]["files"] == [e["path"] for e in bp_entries]

    # 3. The same inputs give the same digests
    rep1b = report(render_figure(fig; formats = [:png], digests = true))
    @test rep1b["digests"]["file"] == entries

    # 4. Verification without rendering: matches, and writes nothing (nor opens or closes a studio)
    before = (tree(root), P.manager.is_open)
    v = verify_figure(fig; save_path = store)
    @test v isa P.FigureVerification && v.ok && isempty(v.drift) && v.files == length(entries) && isempty(v.notes)
    @test occursin("matches its render report", shown(v))
    @test (tree(root), P.manager.is_open) == before

    # 5. Drift, found by verify with the path and the expected and observed fingerprints; `verify` refuses to draw
    png_before = read(joinpath(paper, "fig.png")); rep_before = read(joinpath(paper, "fig.render.toml"))
    for (role, file, path) in (("csv", joinpath(paper, "heat.csv"), "heat.csv"),
                               ("run", data(first(by_id(rep1, "b")["run_files"])["name"]), first(by_id(rep1, "b")["run_files"])["name"]),
                               ("blueprint", joinpath(bp_folder, "panel_cfg.jl"), joinpath(basename(bp_folder), "panel_cfg.jl")))
        old = sha(file)
        changed(file) do
            new = sha(file)
            v = verify_figure(fig; save_path = store)
            @test !v.ok && length(v.drift) == 1
            d = only(v.drift)
            @test d.role == role && d.path == path && d.file == file
            @test occursin(old, d.expected) && occursin(new, d.observed)
            msg = shown(v)
            @test occursin(path, msg) && occursin("expected sha256 $old", msg) && occursin("observed sha256 $new", msg)
            t = tree(root)
            err = try render_figure(fig; formats = [:png], verify = true); nothing catch e; sprint(showerror, e) end
            @test !isnothing(err) && occursin("nothing was drawn or written", err) && occursin(new, err) && occursin(old, err)
            @test tree(root) == t   # (no staging folder, nothing written)
        end
    end
    @test read(joinpath(paper, "fig.png")) == png_before && read(joinpath(paper, "fig.render.toml")) == rep_before
    # a missing run file, a changed manifest
    run_b = data(first(by_id(rep1, "b")["run_files"])["name"])
    mv(run_b, run_b * ".away")
    v = verify_figure(fig; save_path = store)
    @test !v.ok && only(v.drift).observed == "missing" && occursin("observed missing", shown(v))
    mv(run_b * ".away", run_b)
    changed(fig; bytes = Vector{UInt8}("\n# a comment\n")) do
        @test only(verify_figure(fig; save_path = store).drift).role == "manifest"
    end
    @test verify_figure(fig; save_path = store).ok
    # another store (empty): its run files are missing; an unknown report version; a report given explicitly
    empty_store = mktempdir(); mkpath(joinpath(empty_store, "data"))
    v = verify_figure(fig; save_path = empty_store)
    @test !v.ok && all(d -> d.role == "run" && d.observed == "missing", v.drift) && length(v.drift) == length(runs)
    @test any(occursin("used the store", n) for n in v.notes)
    newer = joinpath(mktempdir(), "newer.render.toml")
    write(newer, replace(read(joinpath(paper, "fig.render.toml"), String), r"report_version = \d+" => "report_version = 99"))
    @test_throws "report_version = 99" verify_figure(fig; report = newer, save_path = store)
    kept = joinpath(mktempdir(), "kept.render.toml"); cp(joinpath(paper, "fig.render.toml"), kept)
    @test verify_figure(fig; report = kept, save_path = store).ok

    # 6. A file changing while the render draws fails it (the test seam runs after each panel is drawn)
    # (a deliberately distinct time stamp, 100 s back, not `touch`: a coarse file system may keep the old one)
    # (`touch -d @seconds` is GNU touch: the time stamp case is left out where it isn't there, e.g. BSD or Windows)
    gnu_touch = !isnothing(Sys.which("touch")) && success(pipeline(ignorestatus(`touch --version`); stdout = devnull, stderr = devnull))
    function retime(f)
        t = mtime(f)
        run(`touch -m -d @$(floor(Int, t) - 100) $f`)
        @test mtime(f) <= t - 99                                 # (the precondition: the time stamp did change)
    end
    # (the CSV of b after b was drawn; a run file of a after a read it; a run file of b only touched before b reads it)
    gnu_touch || @test_skip "a run file's time stamp changed during the render (needs GNU touch)"
    for (file, when, change) in ((joinpath(paper, "heat.csv"), "b", f -> write(f, [read(f); 0x20])),
                                 (data(first(by_id(rep1, "a")["run_files"])["name"]), "a", f -> write(f, [read(f); 0x20])),
                                 (gnu_touch ? [(run_b, "a", retime)] : [])...)
        old = read(file)
        P._FIGURE_PANEL_HOOK[] = id -> id == when && change(file)
        err = try
            render_figure(fig; formats = [:png], digests = true); nothing
        catch e
            sprint(showerror, e)
        finally
            P._FIGURE_PANEL_HOOK[] = nothing
            write(file, old)
        end
        @test !isnothing(err) && occursin("changed during the render", err) && occursin(file, err)
        @test read(joinpath(paper, "fig.png")) == png_before && read(joinpath(paper, "fig.render.toml")) == rep_before
        @test isempty(filter(startswith(".render_figure_"), readdir(paper)))
    end
    @test read(joinpath(paper, "fig.png")) == png_before

    # 7. A legitimate edit: the panel exported again; verify fails; a render with digests accepts it, the new report
    # replaces the old one, and the next verified render passes
    fresh!(); launch_plotter(); set_sim_config!(joinpath(paper, "lines.csv")); studio_press!(:run)
    studio_option!(:plot_style, :line_width, 6)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    fresh!()
    @test only(verify_figure(fig; save_path = store).drift).path == "lines.csv"
    @test_throws "differs from its render report" render_figure(fig; formats = [:png], verify = true)
    files2 = render_figure(fig; formats = [:png], digests = true)
    @test report(files2)["digests"]["file"] != entries && verify_figure(fig; save_path = store).ok
    files3 = render_figure(fig; formats = [:png], verify = true)
    @test report(files3)["render"]["digests"] == true && verify_figure(fig; save_path = store).ok

    # 8. The tree moved to another folder: verified by content (paths relative), the move noted; a change there named
    moved = joinpath(root, "moved"); cp(paper, moved)
    mfig = joinpath(moved, "fig.figure.toml")
    v = verify_figure(mfig; save_path = store)
    @test v.ok && any(n -> occursin("now it is in $moved", n), v.notes)
    mbp = joinpath(moved, basename(bp_folder), "panel_cfg.jl")
    changed(mbp) do
        d = only(verify_figure(mfig; save_path = store).drift)
        @test d.role == "blueprint" && d.file == mbp
    end
    @test render_figure(mfig; formats = [:png], verify = true, save_path = store) isa Vector{String}

    # 9. A batch: three manifests in a folder, one fails; the others are rendered, its earlier output stays
    bdir = joinpath(paper, "batch"); mkpath(joinpath(bdir, "sub"))
    m1 = manifest(joinpath(bdir, "one.figure.toml"), [("a", "../lines.csv", 1, 1)])
    m2 = manifest(joinpath(bdir, "sub", "two.figure.toml"), [("a", "../../lines.csv", 1, 1), ("b", "../../heat.csv", 1, 2)])
    m3 = manifest(joinpath(bdir, "three.figure.toml"), [("a", "../heat.csv", 1, 1)]; figure = "width = 8")
    @test_throws "needs digests = true" render_figures(bdir; save_path = store, only_stale = true, io = devnull)
    io = IOBuffer()
    r = render_figures(bdir; save_path = store, formats = [:png], digests = true, io = io)
    @test [x.manifest for x in r.rows] == [m1, m2, m3] && all(x -> x.status === :rendered, r.rows)
    @test r.failed == 0 && r.outcome == 0 && all(x -> x.seconds >= 0, r.rows)
    @test all(m -> isfile(replace(m, ".figure.toml" => ".png")), (m1, m2, m3))
    out = String(take!(io))
    @test occursin("3 manifests: 3 rendered, 0 skipped, 0 failed", out) && occursin(joinpath("sub", "two.figure.toml"), out)
    png3 = read(joinpath(bdir, "three.png")); rep3 = read(joinpath(bdir, "three.render.toml"))
    # only_stale: everything up to date is skipped
    r = render_figures(bdir; save_path = store, formats = [:png], digests = true, only_stale = true, io = io)
    @test all(x -> x.status === :skipped && occursin("up to date", x.note), r.rows) && r.outcome == 0
    @test occursin("3 manifests: 0 rendered, 3 skipped, 0 failed", String(take!(io)))
    # m2 edited (re-rendered), m3 made to fail (min_scale), m1 unchanged (skipped)
    manifest(m2, [("a", "../../lines.csv", 1, 1), ("b", "../../heat.csv", 1, 2)]; figure = "width = 16")
    manifest(m3, [("a", "../heat.csv", 1, 1)]; figure = "width = 2\nmin_scale = 1")
    r = render_figures([m1, m2, m3]; save_path = store, formats = [:png], digests = true, only_stale = true, io = io)
    @test [x.status for x in r.rows] == [:skipped, :rendered, :failed] && r.failed == 1 && r.outcome == 1
    @test occursin("min_scale", r.rows[3].error) && isempty(r.rows[1].error)
    out = String(take!(io))
    @test occursin("3 manifests: 1 rendered, 1 skipped, 1 failed", out) && occursin("below min_scale", out)
    @test read(joinpath(bdir, "three.png")) == png3 && read(joinpath(bdir, "three.render.toml")) == rep3
    @test isempty(filter(startswith(".render_figure_"), readdir(bdir)))
    # m3 back as it was: its report (kept from the first batch) matches again; m1's output removed: rendered again
    manifest(m3, [("a", "../heat.csv", 1, 1)]; figure = "width = 8")
    rm(joinpath(bdir, "one.png"))
    r = render_figures(bdir; save_path = store, formats = [:png], digests = true, only_stale = true, io = devnull)
    @test [x.status for x in r.rows] == [:rendered, :skipped, :skipped] && isfile(joinpath(bdir, "one.png"))
    # a PDF not rendered before: stale
    r = render_figures(m1; save_path = store, formats = [:png, :pdf], digests = true, only_stale = true, io = devnull)
    @test only(r.rows).status === :rendered && isfile(joinpath(bdir, "one.pdf"))
    @test_throws "no figure manifests" render_figures(mktempdir(); io = devnull)
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure hardening 1: publish safety and verification integrity (headless)" begin
    # Fixes of the figure bug hunt (plans/2026-12-26-bughunt-A.md, -B.md; task T41): output destinations checked and
    # never removed recursively, a failed move put back, output names and batch collisions, outputs in the report for
    # only_stale, the manifest's bytes read once and the verification baseline read once, report schema and path
    # checks, inodes of run files, font files in the digests, manifest bounds. The expected values are written out
    # here (file bytes, names, pixel sizes), not taken from the code under test.
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    sha(f) = bytes2hex(open(P.SHA.sha256, f))
    data(name) = joinpath(store, "data", name)
    stages(dir) = filter(startswith(".render_figure_"), readdir(dir))
    errtext(f) = try f(); "" catch e; sprint(showerror, e) end
    function manifest(file, panels; figure = "width = 17")
        body = "[figure]\nversion = 1\n$figure\n"
        for (id, csv, r, c) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n"
        end
        write(file, body)
        return file
    end
    pngsize(f) = size(P.Makie.FileIO.load(f))   # (rows, columns)
    # panels exported by the studio: a lines panel, a heatmap, a lines panel with a font file
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    fonts = joinpath(paper, "fonts"); mkpath(fonts)
    font = joinpath(fonts, "panel-font.ttf")
    cp(P.Makie.assetpath("fonts", "DejaVuSans.ttf"), font)
    studio_option!(:axis_general, :font, font)
    studio_export(joinpath(paper, "fonted"); formats = [:png])
    studio_option!(:axis_general, :font, "default")
    launch_plotter(test_heat_2d(); style = :heatmap)
    studio_export(joinpath(paper, "heat"); formats = [:png])
    reset_plotter!(); reset_manager!(); set_compute!(true)
    fig = manifest(joinpath(paper, "fig.figure.toml"), [("a", "lines.csv", 1, 1)])

    # 1. Destinations: a folder, a link, a special file, an input, a parent that is a file are refused before anything
    #    is drawn; nothing is removed
    gone = joinpath(paper, "gone.png"); mkpath(gone); write(joinpath(gone, "sentinel"), "keep")
    err = errtext(() -> render_figure(fig; out = joinpath(paper, "gone"), formats = [:png]))
    @test occursin("is a folder", err) && occursin("nothing was written", err)
    @test read(joinpath(gone, "sentinel"), String) == "keep" && !isfile(joinpath(paper, "gone.render.toml"))
    # (also when only the report's name is a folder: then no image is replaced either)
    write(joinpath(paper, "rep.png"), "old png"); mkpath(joinpath(paper, "rep.render.toml"))
    @test occursin("rep.render.toml is a folder", errtext(() -> render_figure(fig; out = joinpath(paper, "rep"), formats = [:png])))
    @test read(joinpath(paper, "rep.png"), String) == "old png" && isdir(joinpath(paper, "rep.render.toml"))
    linked = joinpath(root, "elsewhere.png"); write(linked, "the link's target")
    symlink(linked, joinpath(paper, "linked.png"))
    @test occursin("symbolic link", errtext(() -> render_figure(fig; out = joinpath(paper, "linked"), formats = [:png])))
    @test islink(joinpath(paper, "linked.png")) && read(linked, String) == "the link's target"
    if Sys.isunix() && !isnothing(Sys.which("mkfifo"))
        run(`mkfifo $(joinpath(paper, "pipe.png"))`)
        @test occursin("no regular file", errtext(() -> render_figure(fig; out = joinpath(paper, "pipe"), formats = [:png])))
    end
    hardlink(joinpath(paper, "lines.csv"), joinpath(paper, "alias.png"))   # (the same file as the panel's CSV)
    csv_before = read(joinpath(paper, "lines.csv"))
    @test occursin("is an input of the figure", errtext(() -> render_figure(fig; out = joinpath(paper, "alias"), formats = [:png])))
    @test read(joinpath(paper, "lines.csv")) == csv_before
    @test occursin("is no folder", errtext(() -> render_figure(fig; out = joinpath(paper, "lines.csv", "x"), formats = [:png])))
    @test isempty(stages(paper)) && !P.manager.is_open

    # 2. A move that fails puts back what was there: old PNG and PDF, and a folder appearing at the report's name just
    #    before it is moved (after the checks)
    write(joinpath(paper, "fig.png"), "old png"); write(joinpath(paper, "fig.pdf"), "old pdf")
    report_target = joinpath(paper, "fig.render.toml")
    P._FIGURE_PUBLISH_HOOK[] = t -> t == report_target && (mkpath(t); write(joinpath(t, "inside"), "x"))
    err = try
        errtext(() -> render_figure(fig; formats = [:png, :pdf]))
    finally
        P._FIGURE_PUBLISH_HOOK[] = nothing
    end
    @test occursin("previous files were put back", err)
    @test read(joinpath(paper, "fig.png"), String) == "old png" && read(joinpath(paper, "fig.pdf"), String) == "old pdf"
    @test read(joinpath(report_target, "inside"), String) == "x" && isempty(stages(paper))
    rm(report_target; recursive = true)
    # (an error at the second file: the first one is put back; a file that didn't exist is removed again)
    rm(joinpath(paper, "fig.pdf"))
    P._FIGURE_PUBLISH_HOOK[] = t -> endswith(t, ".pdf") && error("disk full")
    err = try
        errtext(() -> render_figure(fig; formats = [:png, :pdf]))
    finally
        P._FIGURE_PUBLISH_HOOK[] = nothing
    end
    @test occursin("disk full", err) && read(joinpath(paper, "fig.png"), String) == "old png"
    @test !ispath(joinpath(paper, "fig.pdf")) && !ispath(report_target) && isempty(stages(paper))
    files = render_figure(fig; formats = [:png])   # (and a normal render replaces the old PNG)
    @test files == [joinpath(paper, "fig.png"), report_target] && read(files[1], String) != "old png"
    @test isempty(filter(f -> startswith(f, ".previous"), readdir(paper)))

    # 3. Output names: only `.figure.toml` is removed (non-ASCII names work), an empty name is refused
    @test P._figure_base("/x/α.figure.toml", nothing) == "/x/α"
    @test P._figure_base("/x/熱μ.figure.toml", nothing) == "/x/熱μ"
    @test P._figure_base("/x/same.png.figure.toml", nothing) == "/x/same.png"
    @test P._figure_base("/x/a.figure.toml", "/y/out.PNG") == "/y/out"
    @test_throws "output name" P._figure_base("/x/.figure.toml", nothing)
    @test_throws "output name" P._figure_base("/x/a.figure.toml", "/y/")
    @test_throws "output name" render_figure(fig; out = joinpath(paper, "sub") * "/", formats = [:png])
    uni = manifest(joinpath(paper, "熱μ.figure.toml"), [("a", "lines.csv", 1, 1)])
    @test render_figure(uni; formats = [:png]) == [joinpath(paper, "熱μ.png"), joinpath(paper, "熱μ.render.toml")]

    # 4. Batches: `same` and `same.png` no longer overwrite each other; outputs of one manifest reached twice (a
    #    linked folder) are refused for both, before anything is written
    bdir = joinpath(paper, "batch"); mkpath(bdir)
    m17 = manifest(joinpath(bdir, "same.figure.toml"), [("a", "../lines.csv", 1, 1)])
    m12 = manifest(joinpath(bdir, "same.png.figure.toml"), [("a", "../lines.csv", 1, 1)]; figure = "width = 12")
    r = render_figures(bdir; save_path = store, formats = [:png], digests = true, io = devnull)
    @test all(x -> x.status === :rendered, r.rows)
    # (17 cm and 12 cm at 300 dpi: 2008 and 1417 pixels wide)
    @test pngsize(joinpath(bdir, "same.png"))[2] == 2008 && pngsize(joinpath(bdir, "same.png.png"))[2] == 1417
    @test verify_figure(m17; save_path = store).ok && verify_figure(m12; save_path = store).ok
    real = joinpath(paper, "real"); mkpath(real); symlink(real, joinpath(paper, "link"))
    mr = manifest(joinpath(real, "x.figure.toml"), [("a", "../lines.csv", 1, 1)])
    r = render_figures([mr, joinpath(paper, "link", "x.figure.toml")]; save_path = store, formats = [:png], io = devnull)
    @test [x.status for x in r.rows] == [:failed, :failed] && all(x -> occursin("also an output", x.error), r.rows)
    @test !ispath(joinpath(real, "x.png")) && r.outcome == 1
    r = render_figures([mr, mr]; save_path = store, formats = [:png], io = devnull)   # (the same path twice: once)
    @test length(r.rows) == 1 && only(r.rows).status === :rendered

    # 5. only_stale checks the requested outputs (their size and SHA-256 in the report), not only their existence
    st = manifest(joinpath(paper, "st.figure.toml"), [("a", "lines.csv", 1, 1)])
    stale(fmts) = only(render_figures(st; save_path = store, formats = fmts, digests = true, only_stale = true, io = devnull).rows).status
    render_figure(st; formats = [:png, :pdf], digests = true)
    old_pdf = sha(joinpath(paper, "st.pdf"))
    @test stale([:png, :pdf]) === :skipped
    manifest(st, [("a", "lines.csv", 1, 1)]; figure = "width = 12")
    render_figure(st; formats = [:png], digests = true)       # (the report now lists the PNG only)
    rep = P.TOML.parsefile(joinpath(paper, "st.render.toml"))
    @test rep["render"]["report_version"] == 3 && [o["format"] for o in rep["render"]["outputs"]] == ["png"]
    @test only(rep["render"]["outputs"])["sha256"] == sha(joinpath(paper, "st.png"))
    @test only(rep["render"]["outputs"])["path"] == "st.png"
    @test stale([:png, :pdf]) === :rendered && sha(joinpath(paper, "st.pdf")) != old_pdf
    @test stale([:png, :pdf]) === :skipped
    write(joinpath(paper, "st.pdf"), UInt8[])                   # (an emptied PDF)
    @test stale([:png, :pdf]) === :rendered && filesize(joinpath(paper, "st.pdf")) > 0
    cp(joinpath(paper, "lines.png"), joinpath(paper, "st.png"); force = true)   # (another image under its name)
    @test stale([:png]) === :rendered && stale([:png]) === :skipped
    # (a report of version 2 has no output digests: rendered, not an error)
    rtext = read(joinpath(paper, "st.render.toml"), String)
    write(joinpath(paper, "st.render.toml"), replace(rtext, "report_version = 3" => "report_version = 2"))
    @test stale([:png]) === :rendered

    # 6. The manifest is read once: what is parsed is what is fingerprinted. (B's reproducer: the file is changed
    #    while the formats are read; the render now fails instead of reporting bytes it didn't draw.)
    m = manifest(joinpath(paper, "once.figure.toml"), [("a", "lines.csv", 1, 1)])
    render_figure(m; formats = [:png], digests = true)
    saved = read(m, String)
    write(m, replace(saved, "width = 17" => "width = 12"))
    fmts = ((write(m, saved); f) for f in [:png])
    @test_throws "differs from its render report" render_figure(m; formats = fmts, verify = true)
    @test verify_figure(m; save_path = store).ok && read(m, String) == saved
    write(m, replace(saved, "width = 17" => "width = 12"))
    fmts = ((write(m, saved); f) for f in [:png])
    err = errtext(() -> render_figure(m; formats = fmts, digests = true))
    @test occursin("changed during the render", err) && occursin("once.figure.toml", err)
    @test verify_figure(m; save_path = store).ok
    # the verification baseline is read once: a report edited during the render doesn't change the check after drawing
    kept = joinpath(mktempdir(), "kept.render.toml"); cp(joinpath(paper, "once.render.toml"), kept)
    P._FIGURE_PANEL_HOOK[] = id -> write(kept, replace(read(kept, String), r"report_version = \d+" => "report_version = 99"))
    files = try
        render_figure(m; formats = [:png], verify = kept)
    finally
        P._FIGURE_PANEL_HOOK[] = nothing
    end
    @test files[end] == joinpath(paper, "once.render.toml")

    # 7. Reports are checked before use: schema, types, paths, uniqueness and coverage are clean ArgumentErrors
    two = manifest(joinpath(paper, "two.figure.toml"), [("a", "lines.csv", 1, 1), ("b", "heat.csv", 1, 2)])
    render_figure(two; formats = [:png], digests = true)
    good = P.TOML.parsefile(joinpath(paper, "two.render.toml"))
    @test verify_figure(two; save_path = store).ok
    function edited(f)
        r = deepcopy(good); f(r)
        file = joinpath(mktempdir(), "edited.render.toml")
        open(io -> P.TOML.print(io, r), file, "w")
        return file
    end
    entries(r) = r["digests"]["file"]
    first_of(r, role) = entries(r)[findfirst(e -> e["role"] == role, entries(r))]
    sentinel = joinpath(root, "sentinel.txt"); write(sentinel, "secret")
    cases = [
        ("only the manifest entry", r -> filter!(e -> e["role"] == "manifest", entries(r)), "has no digest entry"),
        ("report_version = true", r -> (r["render"]["report_version"] = true), "report_version = true"),
        ("render is a text", r -> (r["render"] = "x"), "no [render] table"),
        ("digests.file is a text", r -> (r["digests"]["file"] = "x"), "list of tables"),
        ("algorithm", r -> (r["digests"]["algorithm"] = "md5"), "algorithm"),
        ("an absolute path", r -> (first_of(r, "csv")["path"] = sentinel), "no valid path"),
        ("a run outside the store", r -> (first_of(r, "run")["path"] = "../sentinel.txt"), "no valid path"),
        ("a role with another base", r -> (first_of(r, "run")["base"] = "manifest"), "base = \"store\""),
        ("an unknown role", r -> (first_of(r, "csv")["role"] = "other"), "role = \"other\""),
        ("bytes = true", r -> (first_of(r, "csv")["bytes"] = true), "bytes = true"),
        ("a sha256 of the wrong form", r -> (first_of(r, "csv")["sha256"] = "abc"), "sha256 = \"abc\""),
        ("an entry twice", r -> push!(entries(r), deepcopy(first_of(r, "run"))), "listed twice"),
        ("an entry of no panel", r -> push!(entries(r), merge(first_of(r, "csv"), Dict("path" => "other.csv"))),
         "belongs to no panel"),
        ("two manifest entries", r -> push!(entries(r), merge(first_of(r, "manifest"), Dict("path" => "x.figure.toml"))),
         "2 manifest entries"),
        ("no panels", r -> delete!(r, "panel"), "no [[panel]]"),
        ("outputs of the wrong form", r -> (r["render"]["outputs"] = ["two.png"]), "render.outputs"),
        # (renamed consistently, its digest entries too: else the entries' panels already disagree)
        ("a panel renamed", r -> (old = r["panel"][1]["id"]; r["panel"][1]["id"] = "z";
                                  foreach(e -> (e["panels"] = replace(e["panels"], old => "z")), r["digests"]["file"])),
         "not those of the manifest"),
    ]
    @testset "report refused: $name" for (name, change, fragment) in cases
        bad = edited(change)
        err = try verify_figure(two; report = bad, save_path = store); nothing catch e; e end
        @test err isa ArgumentError && occursin(fragment, sprint(showerror, err))
        @test !occursin("secret", sprint(showerror, err))
        @test_throws ArgumentError render_figure(two; formats = [:png], verify = bad)
    end
    @test verify_figure(two; save_path = store).ok   # (the good report still verifies)

    # 8. Run files: one replaced by an identical copy (another inode, same size and time stamp) during the render is
    #    found; the same file left alone passes
    run_b = data(first(only(filter(p -> p["id"] == "b", good["panel"]))["run_files"])["name"])
    if Sys.isunix() && !isnothing(Sys.which("touch"))   # (`touch -r`: POSIX, not on Windows)
        P._FIGURE_PANEL_HOOK[] = id -> if id == "a"
            tmp = run_b * ".copy"; cp(run_b, tmp)
            run(`touch -r $run_b $tmp`)
            mv(tmp, run_b; force = true)
        end
        err = try
            errtext(() -> render_figure(two; formats = [:png], digests = true))
        finally
            P._FIGURE_PANEL_HOOK[] = nothing
        end
        @test occursin("changed after the render started", err) && occursin(run_b, err)
    else
        @test_skip "a run file replaced by an identical copy (needs POSIX touch)"
    end
    @test render_figure(two; formats = [:png], digests = true) isa Vector{String}

    # 9. Font files the panels name are fingerprinted (role "font", absolute path) and read again for each render
    fm = manifest(joinpath(paper, "font.figure.toml"), [("a", "fonted.csv", 1, 1)])
    files = render_figure(fm; formats = [:png], digests = true)
    rep = P.TOML.parsefile(files[end])
    fe = only(filter(e -> e["role"] == "font", rep["digests"]["file"]))
    @test fe["base"] == "file" && fe["path"] == font && fe["sha256"] == sha(font) && fe["panels"] == ["a"]
    @test only(rep["panel"])["font_files"] == [font]
    png_dejavu = read(files[1])
    @test verify_figure(fm; save_path = store).ok
    cp(P.Makie.assetpath("fonts", "NotoSans-Bold.ttf"), font; force = true)
    v = verify_figure(fm; save_path = store)
    @test !v.ok && only(v.drift).role == "font" && only(v.drift).file == font
    r = render_figures(fm; save_path = store, formats = [:png], digests = true, only_stale = true, io = devnull)
    @test only(r.rows).status === :rendered && read(joinpath(paper, "font.png")) != png_dejavu
    @test verify_figure(fm; save_path = store).ok

    # 10. Manifest bounds: version = true, grid positions and spans (no overflow), capped diagnostics, page sizes
    refused(text) = (f = joinpath(paper, "bad.figure.toml"); write(f, text); errtext(() -> P._read_figure(f)))
    panel(extra = "") = "[[panel]]\nid = \"a\"\ncsv = \"lines.csv\"\n$extra"
    @test occursin("version = true is not supported", refused("[figure]\nversion = true\nwidth = 17\n" * panel("row = 1\ncol = 1\n")))
    err = refused("[figure]\nversion = 1\nwidth = 17\n" * panel("row = 2\ncol = 1\nrowspan = 9223372036854775807\n"))
    @test occursin("rowspan = 9223372036854775807 must be a whole number from 1 to 100", err)
    err = refused("[figure]\nversion = 1\nwidth = 17\n" * panel("row = 5000\ncol = 1\n"))
    @test occursin("row = 5000 must be a whole number from 1 to 100", err) && length(err) < 1000
    @test occursin("ends at 103", refused("[figure]\nversion = 1\nwidth = 17\n" * panel("row = 99\ncol = 1\nrowspan = 5\n")))
    err = refused("[figure]\nversion = 1\nwidth = 17\n" * panel("row = 1\ncol = 1\n") *
                  "[[guide]]\nid = \"g\"\nkind = \"legend\"\nmembers = [\"a\", \"a\"]\nrow = 1\ncol = 2\ncolspan = 9223372036854775807\n")
    @test occursin("colspan = 9223372036854775807 must be a whole number from 1 to 100", err)
    many = "[figure]\nversion = 1\nwidth = 17\n" * join(["[[panel]]\nid = \"p$i\"\ncsv = \"lines.csv\"\nrow = 1\ncol = $i\nbad$i = 1\n" for i in 1:30], "\n")
    err = refused(many)
    @test occursin("… and 10 more problems", err) && count("unknown key", err) == 20
    @test occursin("a page is 1 to 14400 pt", refused("[figure]\nversion = 1\nwidth = 0.01\n" * panel("row = 1\ncol = 1\n")))
    @test occursin("a page is 1 to 14400 pt", refused("[figure]\nversion = 1\nwidth = 600\n" * panel("row = 1\ncol = 1\n")))
    @test occursin("dpi = 1 must be between 10 and 10000", refused("[figure]\nversion = 1\nwidth = 17\ndpi = 1\n" * panel("row = 1\ncol = 1\n")))
    big = manifest(joinpath(paper, "big.figure.toml"), [("a", "lines.csv", 1, 1)]; figure = "width = 100\ndpi = 1000")
    err = errtext(() -> render_figure(big; formats = [:png]))
    @test occursin("the PNG would be 39370 × ", err) && !isfile(joinpath(paper, "big.png")) && isempty(stages(paper))
    @test render_figure(big; formats = [:pdf]) == [joinpath(paper, "big.pdf"), joinpath(paper, "big.render.toml")]
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure hardening 2: correctness gates and state isolation (headless)" begin
    # Fixes of the figure bug hunt (plans/2026-12-26-bughunt-A.md, -B.md; task T42): a panel shows the field its CSV
    # chose or fails, stored runs and run files are all there or the panel fails, a verified render uses the report's
    # inputs, a panel showing only axes (or logging an error) fails, a page without room for its panels fails, and a
    # render gives the caller's settings back (also after a failing or interrupted panel). Expected values are written
    # out here or come from the fixtures (the CSV text, the files in the store), not from the code under test.
    P = PDEStudio
    here = @__MODULE__
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    function manifest(name, csv; figure = "width = 17")
        file = joinpath(paper, "f_" * name * ".figure.toml")   # (f_: not the stem of an exported panel's PNG)
        write(file, "[figure]\nversion = 1\n$figure\n\n[[panel]]\nid = \"a\"\ncsv = \"$csv\"\nrow = 1\ncol = 1\n")
        return file
    end
    edit_csv(from, to, pair) = (write(joinpath(paper, to), replace(read(joinpath(paper, from), String), pair)); to)
    datafiles() = Set(readdir(joinpath(store, "data")))
    written(name) = filter(isfile, [joinpath(paper, "f_" * name * x) for x in (".png", ".pdf", ".render.toml")])
    stages() = filter(startswith(".render_figure_"), readdir(paper))

    # --- fixtures: panels exported by the studio ---
    before = datafiles()
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    heat_runs = sort!(collect(setdiff(datafiles(), before)))
    @test length(heat_runs) == 12   # (test_heat_1d: 12 runs)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    studio_option!(:y_axis_1d, :transform, :relative_change)   # (the heat curves start at 0: u / u₀ − 1 is all NaN)
    studio_export(joinpath(paper, "nan"); formats = [:png])
    studio_option!(:y_axis_1d, :transform, :none)
    set_error_field!(true)
    adv = test_advection_1d(); adv.shared[:N] = 24
    launch_plotter(adv; style = :lines); studio_press!(:run)
    studio_set!(:u_axis => :reference_error)
    studio_export(joinpath(paper, "err"); formats = [:png])
    set_error_field!(false)
    stored_runs = String[]
    if P._HAS_CONFIG_FROM_FILES
        s = run_all_simulations(adv)
        stored_runs = String[f for f in s.files if f !== nothing][1:2]
        launch_plotter(stored_runs; labels = ["a", "b"], style = :lines)
        studio_export(joinpath(paper, "stored"); formats = [:png])
    end
    reset_plotter!(); reset_manager!(); set_compute!(true)
    @test "Scene,Plot,u_axis,:reference_error" in readlines(joinpath(paper, "err.csv"))

    # 1. The field the CSV chose: u − u_ref is drawn although the session's error field is off (the renderer turns it
    #    on for the panel and off again); a choice the data doesn't offer fails instead of drawing another field
    shown = Ref{Any}(nothing)
    P._FIGURE_PANEL_HOOK[] = id -> (shown[] = P.manager.widgets[:u_axis].selection[])
    try
        @test !P._ERROR_FIELD[]
        render_figure(manifest("err", "err.csv"); formats = [:png])
        @test shown[] === :reference_error && !P._ERROR_FIELD[]
        render_figure(manifest("sol", edit_csv("err.csv", "sol.csv", "u_axis,:reference_error" => "u_axis,:Solution"));
                      formats = [:png])
        @test shown[] === :Solution
    finally
        P._FIGURE_PANEL_HOOK[] = nothing
    end
    @test read(joinpath(paper, "f_err.png")) != read(joinpath(paper, "f_sol.png"))   # (the error is not the solution)
    err = errtext(() -> render_figure(manifest("miss", edit_csv("lines.csv", "miss.csv",
                                                                "u_axis,:Solution" => "u_axis,:t42missing")); formats = [:png]))
    @test occursin("u_axis = :t42missing is not offered by the data", err) && occursin("panel \"a\"", err)
    @test isempty(written("miss")) && isempty(stages())

    # 2. Runs: a stored run that is gone, or a run file that can't be read, fails the panel (nothing written); with all
    #    of them back the report lists exactly the runs of the fixture
    if P._HAS_CONFIG_FROM_FILES
        sfig = manifest("stored", "stored.csv")
        mv(stored_runs[2], stored_runs[2] * ".aside")
        err = errtext(() -> render_figure(sfig; formats = [:png], digests = true))
        mv(stored_runs[2] * ".aside", stored_runs[2])
        @test occursin("1 of the 2 stored runs it shows are not in the store", err) && occursin(basename(stored_runs[2]), err)
        @test isempty(written("stored"))
        render_figure(sfig; formats = [:png], digests = true)
        rep = P.TOML.parsefile(joinpath(paper, "f_stored.render.toml"))
        @test sort!([f["name"] for f in only(rep["panel"])["run_files"]]) == sort!(basename.(stored_runs))
    else
        @test_skip "stored runs in a figure (needs PDEStudioCore with config_from_files)"
    end
    lfig = manifest("lines", "lines.csv")
    for victim in (first(heat_runs), last(heat_runs))
        file = joinpath(store, "data", victim)
        bytes = read(file)
        write(file, "broken")
        err = try
            errtext(() -> render_figure(lfig; formats = [:png], digests = true))
        finally
            write(file, bytes)
        end
        @test occursin("1 run(s) of the configuration can't be shown", err) && isempty(written("lines"))
    end
    render_figure(lfig; formats = [:png], digests = true)
    rep = P.TOML.parsefile(joinpath(paper, "f_lines.render.toml"))
    @test sort!([f["name"] for f in only(rep["panel"])["run_files"]]) == heat_runs
    @test sort!([f["path"] for f in rep["digests"]["file"] if f["role"] == "run"]) == heat_runs

    # 3. A verified render compares the inputs it used with the report's: a report that lists one more (unchanged) run
    #    file verifies, but the render doesn't use it and fails before writing
    rfile = joinpath(paper, "f_lines.render.toml")
    extra = first(sort!(collect(setdiff(datafiles(), Set(heat_runs)))))   # (a run of the advection configuration)
    sha = bytes2hex(open(P.SHA.sha256, joinpath(store, "data", extra)))
    push!(only(rep["panel"])["run_files"], Dict{String, Any}("name" => extra, "sha256" => sha,
                                                              "bytes" => filesize(joinpath(store, "data", extra))))
    push!(rep["digests"]["file"], Dict{String, Any}("role" => "run", "base" => "store", "path" => extra, "panels" => ["a"],
                                                    "sha256" => sha, "bytes" => filesize(joinpath(store, "data", extra))))
    open(io -> P.TOML.print(io, rep; sorted = true), rfile, "w")
    @test verify_figure(lfig).ok
    png_before = read(joinpath(paper, "f_lines.png"))
    err = errtext(() -> render_figure(lfig; formats = [:png], verify = true))
    @test occursin("input files are not those of the report", err) && occursin("in the report, not used now: run $extra", err)
    @test read(joinpath(paper, "f_lines.png")) == png_before && occursin(extra, read(rfile, String))

    # 4. A panel showing only axes (all values NaN after its transform) fails, naming the studio's reason
    err = errtext(() -> render_figure(manifest("nan", "nan.csv"); formats = [:png, :pdf]))
    @test occursin("nothing is plotted in plot 1 of 1", err) && occursin("relative change is not defined", err)
    @test isempty(written("nan"))
    # (the check per axis: a value that can be drawn in a data plot; reference lines and text don't count)
    @test P._axis_shows_values(begin
        f = P.CairoMakie.Figure(); ax = P.CairoMakie.Axis(f[1, 1]); P.CairoMakie.lines!(ax, [1.0, 2.0], [NaN, 1.0]); ax
    end)
    @test !P._axis_shows_values(begin
        f = P.CairoMakie.Figure(); ax = P.CairoMakie.Axis(f[1, 1]); P.CairoMakie.lines!(ax, [1.0, 2.0], [NaN, NaN])
        P.CairoMakie.hlines!(ax, [0.5]); P.CairoMakie.text!(ax, 1, 1; text = "note"); ax
    end)
    @test !P._axis_shows_values(begin
        f = P.CairoMakie.Figure(); ax = P.CairoMakie.Axis(f[1, 1]); P.CairoMakie.heatmap!(ax, 1:2, 1:2, fill(NaN, 2, 2)); ax
    end)

    # (an error logged while a panel is drawn, e.g. a legend or colourbar that can't be built, fails the panel: the
    # collector keeps the records of level Error apart from the warnings)
    collector = P._WarnCollector(Base.CoreLogging.NullLogger())
    Base.CoreLogging.with_logger(collector) do
        @warn "t42 warning"
        @error "Failed to create legend"
    end
    @test collector.errors == ["Failed to create legend"] && collector.warnings == ["t42 warning", "Failed to create legend"]
    @test occursin("open the CSV in the studio to see the error", P._panel_repair_hint("errors were logged while it was drawn: x", store))

    # 5. A page whose margins (or gaps, or tags) leave no room for the panels fails with a repair hint (no output)
    for (name, fig, fragment) in (
            ("margins", "width = 300\nunit = \"pt\"\nmargin = [151, 151, 0, 0]", "margins (151.0 + 151.0)"),
            ("huge margins", "width = 300\nunit = \"pt\"\nmargin = [1000, 1000, 0, 0]", "take 2000.0 pt"))
        err = errtext(() -> render_figure(manifest("room", "lines.csv"; figure = fig); formats = [:png]))
        @test occursin("leaves no room for the panels", err) && occursin(fragment, err) && occursin("repair:", err)
        @test isempty(written("room"))
    end
    tagged = joinpath(paper, "f_tagged.figure.toml")
    write(tagged, "[figure]\nversion = 1\nwidth = 40\nunit = \"pt\"\ntag_fontsize = 30\n\n[[panel]]\nid = \"a\"\n" *
                  "csv = \"lines.csv\"\nrow = 1\ncol = 1\ntag = \"$(repeat("W", 40))\"\n")
    err = errtext(() -> render_figure(tagged; formats = [:png]))
    @test occursin("leaves no room for the panels", err) && isempty(written("tagged"))
    # (a page with room is still exactly its width)
    render_figure(manifest("room", "lines.csv"; figure = "width = 300\nunit = \"pt\"\nmargin = [20, 20, 0, 0]"); formats = [:pdf])
    @test P.TOML.parsefile(joinpath(paper, "f_room.render.toml"))["page"]["width_pt"] ≈ 300 rtol = 1e-6

    # 6. The caller's settings come back: the window's dimensions, the presets of the caller's store, the target
    #    module, the statistic registry, the conversion cache, the confirmed blueprints, the error field, computing;
    #    also after a panel whose code fails or is interrupted (the interrupt reaches the caller)
    bpdir = mktempdir()
    write(joinpath(bpdir, "leaky_cfg.jl"), """
        PDEStudioCore.register_stat!(:t42leak, :all)
        PDEStudioCore.enable_cache!(true)
        PDEStudioCore.set_target_module!(PDEStudio)
        set_error_field!(true)
        get(ENV, "T42_PANEL", "") == "fail" && error("t42 panel code failed")
        get(ENV, "T42_PANEL", "") == "interrupt" && throw(InterruptException())
        c = test_advection_1d(); c.shared[:N] = 20; c
        """)
    launch_plotter(test_heat_1d(); style = :lines)
    set_sim_config!(joinpath(bpdir, "leaky_cfg.jl")); studio_press!(:run)
    studio_export(joinpath(paper, "leaky"); formats = [:png])
    reset_plotter!(); fresh_studio!()
    # (the caller: another store with a look preset of its own, two dimensions, the defaults of the fresh studio)
    caller = mktempdir(); set_save_path!(caller); save_plot_preset("t42_caller_look"); reset_manager!()
    mkpath(joinpath(store, "Presets")); cp(joinpath(caller, "Presets"), joinpath(store, "Presets"); force = true)
    mv(joinpath(store, "Presets", only(filter(contains("t42_caller_look"), readdir(joinpath(store, "Presets"))))),
       joinpath(store, "Presets", "t42_store_look.csv"))
    set_allowed_dims!((:x, :t)); reset_manager!()
    @test haskey(P.manager.presets, :t42_caller_look) && !haskey(P.manager.presets, :t42_store_look)
    snapshot() = (dims = P.manager.allowed_dims, mode = P.manager.mode[], max_params = P.manager.max_params,
                  target = PDEStudioCore.get_target_module(), stats = sort!(collect(keys(PDEStudioCore.get_stat_registry()))),
                  cache = P._conversion_cache_on(), confirmed = copy(P._CONFIRMED_CODE), error_field = P._ERROR_FIELD[],
                  compute = P._compute_setting(), save_path = get_save_path(),
                  presets = sort!(collect(keys(P.manager.presets))), open = P.manager.is_open)
    expected = (dims = (:x, :t), mode = :eulerian, max_params = 2, target = here,
                stats = sort!(collect(keys(BASE_STAT_REGISTRY))), cache = false, confirmed = Set{String}(),
                error_field = false, compute = true, save_path = caller, open = false)
    check(st) = all(getfield(st, k) == getfield(expected, k) for k in keys(expected)) &&
                :t42_caller_look in st.presets && !(:t42_store_look in st.presets)
    empty!(P._CONFIRMED_CODE)
    @test check(snapshot())
    both = joinpath(paper, "both.figure.toml")   # (the leaky panel, then a plain one: it must not see the leak)
    write(both, "[figure]\nversion = 1\nwidth = 17\n\n[[panel]]\nid = \"leaky\"\ncsv = \"leaky.csv\"\nrow = 1\ncol = 1\n" *
                "\n[[panel]]\nid = \"plain\"\ncsv = \"lines.csv\"\nrow = 1\ncol = 2\n")
    seen = Dict{String, Any}()
    P._FIGURE_PANEL_HOOK[] = id -> (seen[id] = (target = PDEStudioCore.get_target_module(),
                                              leak = haskey(PDEStudioCore.get_stat_registry(), :t42leak),
                                              cache = P._conversion_cache_on(), error_field = P._ERROR_FIELD[],
                                              dims = P.manager.allowed_dims))
    try
        render_figure(both; save_path = store, formats = [:png])
    finally
        P._FIGURE_PANEL_HOOK[] = nothing
    end
    @test check(snapshot())
    @test seen["plain"].target === here && !seen["plain"].leak && !seen["plain"].cache && !seen["plain"].error_field
    @test !seen["leaky"].leak && seen["leaky"].target === here   # (given back right after the panel)
    for (mode, fragment) in (("fail", "t42 panel code failed"), ("interrupt", nothing))
        ENV["T42_PANEL"] = mode
        thrown = try
            render_figure(both; save_path = store, formats = [:png]); nothing
        catch e
            e
        finally
            delete!(ENV, "T42_PANEL")
        end
        if isnothing(fragment)
            @test thrown isa InterruptException
        else
            @test thrown isa ErrorException && occursin(fragment, sprint(showerror, thrown))
        end
        @test check(snapshot()) && isempty(stages())
    end
    # (an interrupt inside a drawing step of the studio is no drawing failure: it reaches the caller)
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    failures = P.manager.render_failures
    # (the layout step notifies the data inside its error handler: a listener there is interrupted)
    stop = on(_ -> throw(InterruptException()), P.manager.plot_data)
    thrown = try
        studio_press!(:apply_layout); nothing
    catch e
        e
    finally
        off(stop)
    end
    @test thrown isa InterruptException && P.manager.render_failures == failures
    reset_plotter!()
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure hardening 3: layout of shared legends and tags, batches, moved stores (headless)" begin
    # Fixes of the figure bug hunt (plans/2026-12-26-bughunt-A.md, -B.md; task T43): a shared legend at an edge of the
    # page fits the cells it spans (wrapped into more rows or columns of entries) or the render fails; a tag never
    # lies on a title that reaches into its corner; a batch goes on after a failing manifest; a verification against a
    # copied store compares the run files by content. Expected values come from the fixtures (the files the studio's
    # simulations wrote, the PNG's pixels, the manifest's page width), not from the code under test.
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    loadpng(f) = P.Makie.FileIO.load(f)
    sha(f) = bytes2hex(open(P.SHA.sha256, f))
    rgb(c) = (Float64(P.Makie.red(c)), Float64(P.Makie.green(c)), Float64(P.Makie.blue(c)))
    white(c) = all(>=(0.98), rgb(c))
    magenta(c) = (x = rgb(c); x[1] > 0.8 && x[2] < 0.3 && x[3] > 0.8)
    dark(c) = all(<(0.3), rgb(c))
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    function manifest(file, panels, extra = ""; figure = "unit = \"pt\"\nwidth = 534")
        body = "[figure]\nversion = 1\n$figure\n"
        for (id, csv, r, c, tag) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n" *
                    (isempty(tag) ? "" : "tag = $(repr(tag))\n")
        end
        write(file, body * extra)
        return file
    end
    guide(edge) = "\n[[guide]]\nid = \"leg\"\nkind = \"legend\"\nmembers = [\"a\", \"b\"]\nedge = \"$edge\"\n"

    # --- fixtures: lines panels exported by the studio (the run files their simulations wrote recorded) ---
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    runs = Set(readdir(joinpath(store, "data")))
    @test length(runs) == 12                                     # (test_heat_1d: 4 methods × 3 values of r)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    for i in 1:8                                                 # (a legend far wider than one panel when in a row)
        studio_add_series!("very long legend label $i", [0.0, 0.5, 1.0], [0.1i, 0.2, 0.1])
    end
    studio_export(joinpath(paper, "long"); formats = [:png])
    for i in 9:24                                                # (and far taller than one panel when in a column)
        studio_add_series!("label $i", [0.0, 1.0], [0.04i, 0.5])
    end
    studio_export(joinpath(paper, "many"); formats = [:png])
    studio_clear_series!()
    # (one entry wider than the page's column, the panel's own legend inside its axis: no room kept for it)
    studio_add_series!(repeat("W", 120), [0.0, 1.0], [0.0, 1.0])
    studio_set!(:legend_add => :top)
    studio_export(joinpath(paper, "wide"); formats = [:png])
    studio_set!(:legend_add => :detached)
    studio_clear_series!()
    studio_option!(:labels, :title, repeat("W", 45))             # (a title much wider than the plot area)
    studio_export(joinpath(paper, "title"); formats = [:png])
    reset_plotter!()
    @test Set(readdir(joinpath(store, "data"))) == runs          # (the exports added no run)

    # 1. A shared legend at the bottom edge, much wider than its column: wrapped into rows of entries, inside the
    # page; nothing of it cut at the page's left or right edge (A, finding 2)
    fig = manifest(joinpath(paper, "leg.figure.toml"), [("a", "long.csv", 1, 1, ""), ("b", "long.csv", 2, 1, "")],
                   guide("bottom"))
    files = render_figure(fig; formats = [:png])
    rep = report(files)
    g = only(rep["guide"])
    W, H = rep["page"]["panel_units"]
    @test g["box"][1] >= -0.5 && g["box"][1] + g["box"][3] <= W + 0.5         # (inside the page's width)
    @test any(o -> occursin(r"shared legend \"leg\" wrapped into \d+ rows", o), rep["render"]["operations"])
    @test abs(size(loadpng(files[1]), 2) - 534 / 72 * 300) <= 1              # (the page width contract holds)
    img = loadpng(files[1]); h = size(img, 1); ppu = size(img, 2) / W
    legend_rows = max(1, h - ceil(Int, (g["box"][2] + g["box"][4]) * ppu)):min(h, h - floor(Int, g["box"][2] * ppu))
    @test length(legend_rows) > 20
    @test all(white, img[legend_rows, 1:2]) && all(white, img[legend_rows, end-1:end])   # (nothing cut at the edges)
    # (every entry drawn: the legend's dark text pixels are spread over its rows, more than in one row of entries)
    @test count(dark, img[legend_rows, :]) > 500
    # 2. The same at the right edge, taller than the row it spans: wrapped into columns, inside the page's height
    fig = manifest(joinpath(paper, "side.figure.toml"), [("a", "many.csv", 1, 1, ""), ("b", "many.csv", 1, 2, "")],
                   guide("right"); figure = "unit = \"pt\"\nwidth = 800")
    rep = report(render_figure(fig; formats = [:png]))
    g = only(rep["guide"]); W, H = rep["page"]["panel_units"]
    @test g["box"][2] >= -0.5 && g["box"][2] + g["box"][4] <= H + 0.5
    @test any(o -> occursin(r"shared legend \"leg\" wrapped into \d+ columns", o), rep["render"]["operations"])
    # 3. A legend whose single entry is wider than the columns: refused, naming the guide, nothing written
    fig = manifest(joinpath(paper, "wide.figure.toml"), [("a", "wide.csv", 1, 1, ""), ("b", "wide.csv", 2, 1, "")],
                   guide("bottom"))
    build = joinpath(root, "build"); mkpath(build)
    msg = errtext(() -> render_figure(fig; out = joinpath(build, "wide"), formats = [:png]))
    @test occursin("shared legend \"leg\" doesn't fit", msg) && occursin("one entry per row", msg) &&
          occursin("repair:", msg)
    @test isempty(readdir(build))                                # (nothing written, no temporary folder left)

    # 4. A two-line tag beside a title wider than its plot area: the tag is lifted above the title; in the box of the
    # tag's magenta pixels there is no dark title pixel (A, finding 6)
    fig = manifest(joinpath(paper, "tag.figure.toml"), [("a", "title.csv", 1, 1, "MMMMMMMMMMMM\nSecond line")];
                   figure = "unit = \"pt\"\nwidth = 525\ntag_color = \"#ff00ff\"")
    files = render_figure(fig; formats = [:png])
    img = loadpng(files[1])
    idx = findall(magenta, img)
    @test length(idx) > 200
    rows, cols = extrema(i[1] for i in idx), extrema(i[2] for i in idx)
    @test count(dark, img[rows[1]:rows[2], cols[1]:cols[2]]) == 0
    @test count(dark, img[rows[2]:end, cols[1]:cols[2]]) > 50   # (the title is there, below the tag)
    @test any(o -> occursin("tag of panel \"a\" lifted above its title", o), report(files)["render"]["operations"])
    # (the control: a tag beside the ordinary title isn't moved)
    fig = manifest(joinpath(paper, "tag2.figure.toml"), [("a", "lines.csv", 1, 1, "(a)")];
                   figure = "unit = \"pt\"\nwidth = 525\ntag_color = \"#ff00ff\"")
    @test !any(o -> occursin("lifted", o), report(render_figure(fig; formats = [:png]))["render"]["operations"])

    # 5. A batch goes on after a failing manifest: the one after it is rendered, with the fixture's runs and bytes
    bdir = joinpath(paper, "batch"); mkpath(bdir)
    m1 = manifest(joinpath(bdir, "m1.figure.toml"), [("a", "../lines.csv", 1, 1, "")])
    m2 = manifest(joinpath(bdir, "m2.figure.toml"), [("a", "../lines.csv", 1, 1, "")];
                  figure = "unit = \"pt\"\nwidth = 50\nmin_scale = 1")
    m3 = manifest(joinpath(bdir, "m3.figure.toml"), [("a", "../lines.csv", 1, 1, "")])
    r = render_figures([m1, m2, m3]; save_path = store, formats = [:png], digests = true, io = devnull)
    @test [x.status for x in r.rows] == [:rendered, :failed, :rendered] && r.failed == 1 && r.outcome == 1
    @test !isfile(joinpath(bdir, "m2.png")) && !isfile(joinpath(bdir, "m2.render.toml"))
    rep3 = P.TOML.parsefile(joinpath(bdir, "m3.render.toml"))
    @test Set(f["name"] for f in only(rep3["panel"])["run_files"]) == runs
    @test length(only(rep3["panel"])["run_files"]) == length(runs)
    out = only(rep3["render"]["outputs"])
    @test out["sha256"] == sha(joinpath(bdir, "m3.png")) && out["bytes"] == filesize(joinpath(bdir, "m3.png"))
    @test only(rep3["panel"])["csv_sha256"] == sha(joinpath(paper, "lines.csv"))

    # 6. The store copied elsewhere: verified by content (noted), a changed run file there is named as drift
    store2 = joinpath(root, "store_copy"); cp(store, store2)
    v = verify_figure(m3; save_path = store2)
    @test v.ok && any(n -> occursin("used the store", n) && occursin(store2, n), v.notes)
    f = joinpath(store2, "data", first(sort(collect(runs))))
    write(f, [read(f); 0x20])
    v = verify_figure(m3; save_path = store2)
    @test !v.ok && only(v.drift).file == f
    @test verify_figure(m3; save_path = store).ok              # (the original store is untouched)
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure hardening 4: comparisons, references, rollback, fonts, report checks (headless)" begin
    # Fixes of the re-check of the figure hardening (plans/2026-12-26-recheck.md, R1–R8; task T45): a comparison shows
    # the fields its CSV chose (also u − u_ref and all fields) or the panel fails; an interrupt while a reference is
    # evaluated stops the render, and a reference that fails fails the panel; a failed rollback keeps the previous files;
    # a reference slope is no data; a font file that is gone isn't drawn from the cache; a CSV path through `..`
    # verifies; reports with inconsistent records are refused; a batch with an unreadable folder goes on; the statistic
    # registry is restored with its values. Expected values are written out here or come from the fixtures (the files
    # the simulations wrote, the CSV text, the fields offered at export), not from the code under test.
    P = PDEStudio
    here = @__MODULE__
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    sha(f) = bytes2hex(open(P.SHA.sha256, f))
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    function manifest(name, csv; figure = "width = 17", dir = paper, extra = "")
        file = joinpath(dir, "f_" * name * ".figure.toml")   # (f_: not the stem of an exported panel's PNG)
        write(file, "[figure]\nversion = 1\n$figure\n\n[[panel]]\nid = \"a\"\ncsv = \"$csv\"\nrow = 1\ncol = 1\n" * extra)
        return file
    end
    edit_csv(from, to, f) = (write(joinpath(paper, to), f(read(joinpath(paper, from), String))); to)
    written(name; dir = paper) = filter(isfile, [joinpath(dir, "f_" * name * x) for x in (".png", ".pdf", ".render.toml")])
    stages(dir = paper) = filter(startswith(".render_figure_"), readdir(dir))
    # (permissions are enforced for this user: not as root, not on Windows)
    perms = Sys.isunix() && ccall(:geteuid, Cuint, ()) != 0

    # the heat fixture's reference with a switch: an interrupt, an error or an Error-level log record while the
    # studio evaluates the reference for display (only there: the solver and the export are left alone)
    Core.eval(here, quote
        const T45_REF_MODE = Ref(:ok)
        function t45_ref(params)
            mode = T45_REF_MODE[]
            if mode !== :ok && any(f -> f.func === :_make_reference, stacktrace())
                mode === :interrupt && throw(InterruptException())
                mode === :error && error("t45 reference broken")
                mode === :log && @error "t45 reference logged an error"
            end
            return PDEStudioCore.Examples.exact_heat_1d(params)
        end
    end)

    # --- fixtures: panels exported by the studio ---
    cfg = test_heat_1d(); cfg.reference = :t45_ref
    set_error_field!(true)
    launch_plotter(cfg; style = :lines); studio_press!(:run)
    runs = Set(readdir(joinpath(store, "data")))
    @test length(runs) == 12                                     # (test_heat_1d: 4 methods × 3 values of r)
    studio_export(joinpath(paper, "lines"); formats = [:png])
    # (compared fields, chosen by name: the solution and u − u_ref; and all fields the export offered)
    studio_set!(:compare_target => :fields, :compare_values => [:Solution, :reference_error])
    studio_export(joinpath(paper, "cmp"); formats = [:png])
    studio_set!(:compare_values => :all)
    studio_export(joinpath(paper, "all"); formats = [:png])
    studio_set!(:compare_target => :none)
    set_error_field!(false); studio_press!(:run)
    # (a reference slope over curves that are all NaN: u / u₀ − 1 of curves starting at 0)
    studio_option!(:y_axis_1d, :transform, :relative_change)
    studio_option!(:plot_style, :reference, [1])
    studio_export(joinpath(paper, "slope"); formats = [:png])
    studio_option!(:plot_style, :reference, Any[])
    studio_option!(:y_axis_1d, :transform, :none)
    fonts = joinpath(root, "fonts"); mkpath(fonts)
    font = joinpath(fonts, "t45-font.ttf")
    cp(P.Makie.assetpath("fonts", "DejaVuSans.ttf"), font)
    studio_option!(:axis_general, :font, font)
    studio_export(joinpath(paper, "fonted"); formats = [:png])
    studio_option!(:axis_general, :font, "default")
    long_labels = ["very long legend label $i" for i in 1:8]
    for (i, l) in enumerate(long_labels)                         # (a legend far wider than one panel when in a row)
        studio_add_series!(l, [0.0, 0.5, 1.0], [0.1i, 0.2, 0.1])
    end
    studio_export(joinpath(paper, "long"); formats = [:png])
    studio_clear_series!()
    reset_plotter!(); reset_manager!(); set_compute!(true)
    @test Set(readdir(joinpath(store, "data"))) == runs          # (the exports added no run)
    cmp_rows = readlines(joinpath(paper, "cmp.csv"))
    @test "Scene,Layout,compare_values,\"Solution, reference_error\"" in cmp_rows
    @test "Metadata,General,error_field,true" in readlines(joinpath(paper, "all.csv"))

    # 1. Compared fields (R1). Named: u − u_ref is compared although the caller's error field is off (the panel turns
    # it on for its load), two subplots, no warning; the caller's setting stays off
    @test !P._ERROR_FIELD[]
    rep = report(render_figure(manifest("cmp", "cmp.csv"); formats = [:png], digests = true))
    p = only(rep["panel"])
    @test p["axes"] == 2 && p["compare_target"] == "fields" && p["compare"] == ["Solution", "reference_error"]
    @test isempty(p["warnings"]) && !P._ERROR_FIELD[]
    # all fields: those the export offered (the statistic :pointwise_diff of the test setup, the solution, u − u_ref)
    rep = report(render_figure(manifest("all", "all.csv"); formats = [:png]))
    @test only(rep["panel"])["compare"] == ["pointwise_diff", "Solution", "reference_error"]
    @test only(rep["panel"])["axes"] == 3 && !P._ERROR_FIELD[]
    # a name the data doesn't offer fails (the studio leaves it out with a warning)
    nm = edit_csv("cmp.csv", "nomatch.csv", t -> replace(t, "Solution, reference_error" => "Solution, t45missing"))
    err = errtext(() -> render_figure(manifest("nomatch", nm); formats = [:png]))
    @test occursin("no match for \"t45missing\"", err) && isempty(written("nomatch"))
    # fewer fields than the export showed (here: the error field recorded as off, as in a CSV edited by hand) are refused
    off = edit_csv("all.csv", "alloff.csv", t -> replace(t, "Metadata,General,error_field,true" => "Metadata,General,error_field,false"))
    err = errtext(() -> render_figure(manifest("alloff", off); formats = [:png]))
    @test occursin("the comparison shows pointwise_diff, Solution, its export showed pointwise_diff, Solution, reference_error", err)
    @test isempty(written("alloff"))
    # a CSV written before the export recorded its comparison: all fields without u − u_ref (whatever the caller's
    # setting), and a verified render shows the comparison its report recorded
    old = edit_csv("all.csv", "old.csv", t -> join(filter(l -> !occursin(r"^Metadata,General,(compare_resolved|error_field),", l),
                                                           split(t, '\n')), '\n'))
    set_error_field!(true)
    files = render_figure(manifest("old", old); formats = [:png], digests = true)
    set_error_field!(false)
    @test only(report(files)["panel"])["compare"] == ["pointwise_diff", "Solution"]
    @test render_figure(manifest("old", old); formats = [:png], verify = true) == files
    png_before = read(files[1])
    rec = P.TOML.parsefile(files[end]); rec["panel"][1]["compare"] = ["pointwise_diff", "Solution", "reference_error"]
    open(io -> P.TOML.print(io, rec; sorted = true), files[end], "w"); rep_before = read(files[end])
    err = errtext(() -> render_figure(manifest("old", old); formats = [:png], verify = true))
    @test occursin("it shows a comparison of :fields over pointwise_diff, Solution, its report", err)
    @test occursin("recorded a comparison of :fields over pointwise_diff, Solution, reference_error", err)
    @test read(files[1]) == png_before && read(files[end]) == rep_before

    # 2. References (R1a): an interrupt while the reference is evaluated for display stops the render (nothing
    # written, the studio closed, the caller's settings back); a reference that fails, or logs an error, fails the panel
    lfig = manifest("lines", "lines.csv")
    files = render_figure(lfig; formats = [:png], digests = true)
    png_before, rep_before = read(files[1]), read(files[end])
    for (mode, check) in ((:interrupt, e -> e isa InterruptException),
                          (:error, e -> occursin("the reference solution could not be evaluated", sprint(showerror, e)) &&
                                        occursin("t45 reference broken", sprint(showerror, e))),
                          (:log, e -> occursin("errors were logged while it was drawn", sprint(showerror, e)) &&
                                      occursin("t45 reference logged an error", sprint(showerror, e))))
        here.T45_REF_MODE[] = mode
        e = try
            render_figure(lfig; formats = [:png], verify = true); nothing
        catch x
            x
        finally
            here.T45_REF_MODE[] = :ok
        end
        @test !isnothing(e) && check(e)
        @test read(files[1]) == png_before && read(files[end]) == rep_before
        @test isempty(stages()) && !P.manager.is_open && !P._ERROR_FIELD[]
    end
    @test render_figure(lfig; formats = [:png], verify = true) == files   # (the reference works again)

    # 3. Publishing (R2). A failed move after a newly installed file: that file is removed again, the old one put back
    pub = joinpath(root, "pub"); mkpath(pub)
    write(joinpath(pub, "t.png"), "old png")
    P._FIGURE_PUBLISH_HOOK[] = t -> endswith(t, ".toml") && error("disk full")
    err = try
        errtext(() -> render_figure(lfig; out = joinpath(pub, "t"), formats = [:png, :pdf]))
    finally
        P._FIGURE_PUBLISH_HOOK[] = nothing
    end
    @test occursin("disk full", err) && occursin("previous files were put back", err)
    @test read(joinpath(pub, "t.png"), String) == "old png" && readdir(pub) == ["t.png"]
    # a file another writer puts at a new name while the render moves its own there is not removed
    P._FIGURE_PUBLISH_HOOK[] = t -> endswith(t, ".pdf") && (write(t, "another writer"); error("raced"))
    err = try
        errtext(() -> render_figure(lfig; out = joinpath(pub, "t"), formats = [:png, :pdf]))
    finally
        P._FIGURE_PUBLISH_HOOK[] = nothing
    end
    @test occursin("raced", err) && read(joinpath(pub, "t.png"), String) == "old png"
    @test read(joinpath(pub, "t.pdf"), String) == "another writer" && isempty(stages(pub))
    rm(joinpath(pub, "t.pdf"); force = true)
    # putting back fails (the folder became read-only after the PNG was moved): the previous PNG is kept in the
    # temporary folder, which is left, and the error names it and both errors
    if perms
        P._FIGURE_PUBLISH_HOOK[] = t -> endswith(t, ".toml") && chmod(pub, 0o555)
        err = try
            errtext(() -> render_figure(lfig; out = joinpath(pub, "t"), formats = [:png]))
        finally
            chmod(pub, 0o755)
            P._FIGURE_PUBLISH_HOOK[] = nothing
        end
        kept = stages(pub)
        @test length(kept) == 1
        backup = joinpath(pub, only(kept), ".previous_1")
        @test isfile(backup) && read(backup, String) == "old png"
        @test occursin("putting back the previous files failed too", err) && occursin(backup, err)
        @test count("permission denied", lowercase(err)) >= 2 && !occursin("were put back", err)
        @test read(joinpath(pub, "t.png"), String) != "old png"   # (the new PNG stayed: it is named, not hidden)
        rm(joinpath(pub, only(kept)); recursive = true)
    else
        @test_skip "rollback failure (needs file permissions that apply to this user)"
    end

    # 4. A reference slope is decoration: over curves that are all NaN the panel shows nothing and fails (R3)
    err = errtext(() -> render_figure(manifest("slope", "slope.csv"); formats = [:png], digests = true))
    @test occursin("nothing is plotted in plot 1 of 1", err) && isempty(written("slope"))

    # 5. A font file that is gone since it was drawn is neither drawn from the cache nor left out of the report (R4)
    ffig = manifest("fonted", "fonted.csv")
    rep = report(render_figure(ffig; formats = [:png], digests = true))
    @test only(rep["panel"])["font_files"] == [font]
    mv(font, font * ".aside")
    try
        err = errtext(() -> render_figure(ffig; formats = [:png], digests = true))
        @test occursin("font file $(repr(font))", err) && occursin("is not there", err)
        @test !haskey(P._FONT_CACHE, font)                      # (evicted although the file is gone)
    finally
        mv(font * ".aside", font)
    end
    @test only(report(render_figure(ffig; formats = [:png], digests = true))["panel"])["font_files"] == [font]

    # 6. A CSV named through `..` (beside the manifest) verifies, and a batch skips it as up to date (R5)
    rfig = manifest("rel", "../paper/lines.csv")
    files = render_figure(rfig; formats = [:png], digests = true)
    @test verify_figure(rfig; save_path = store).ok
    r = render_figures([rfig]; save_path = store, formats = [:png], digests = true, only_stale = true, io = devnull)
    @test only(r.rows).status === :skipped

    # 7. Reports with inconsistent records are refused before any file they name is read (R6)
    good = P.TOML.parsefile(files[end])
    function edited(change)
        r = deepcopy(good); change(r)
        file = joinpath(mktempdir(), "edited.render.toml")
        open(io -> P.TOML.print(io, r; sorted = true), file, "w")
        return file
    end
    entries(r, role) = filter(e -> e["role"] == role, r["digests"]["file"])
    cases = [
        ("no run files", r -> (r["panel"][1]["run_files"] = Any[]; filter!(e -> e["role"] != "run", r["digests"]["file"])),
         "lists no run files"),
        ("a CSV given another role", r -> (only(entries(r, "csv"))["role"] = "blueprint"), "has role \"blueprint\""),
        ("another csv_sha256", r -> (r["panel"][1]["csv_sha256"] = repeat("0", 64)), "csv_sha256"),
        ("a run file's sha256", r -> (r["panel"][1]["run_files"][1]["sha256"] = repeat("0", 64)), "sha256 of its run file"),
        ("a run of no panel", r -> (first(entries(r, "run"))["panels"] = ["zz"]), "lists the panels"),
        ("render.digests = false", r -> (r["render"]["digests"] = false), "render.digests = false"),
        ("version 1 with digests", r -> (r["render"]["report_version"] = 1), "report_version = 1 has no digests"),
        ("no outputs", r -> (r["render"]["outputs"] = Any[]), "render.outputs"),
        ("no manifest folder", r -> delete!(r["digests"], "manifest_folder"), "manifest_folder")]
    @testset "report refused: $name" for (name, change, fragment) in cases
        e = try verify_figure(rfig; report = edited(change), save_path = store); nothing catch x; x end
        @test e isa ArgumentError && occursin(fragment, sprint(showerror, e))
    end
    # (version 2 reports, without outputs, still verify)
    @test verify_figure(rfig; report = edited(r -> (r["render"]["report_version"] = 2; delete!(r["render"], "outputs"))),
                        save_path = store).ok
    # the manifest's entry is checked first: a report of other panels (here: another panel id, its manifest entry
    # listed last) is refused before any run file is read
    other = edited(function (r)
        r["panel"][1]["id"] = "b"
        foreach(e -> (e["panels"] = replace(e["panels"], "a" => "b")), r["digests"]["file"])
        sort!(r["digests"]["file"]; by = e -> e["role"] == "manifest")
    end)
    opened = String[]
    e = try
        P._verify(rfig, P._load_report(other), store, f -> (push!(opened, f); P._fingerprint(f)), read(rfig)); nothing
    catch x
        x
    end
    @test e isa ArgumentError && occursin("are not those of the manifest", sprint(showerror, e)) && isempty(opened)

    # 8. A batch whose manifest lies in a folder that can't be read: that one fails, the other is rendered (R7)
    if perms
        locked = joinpath(root, "locked"); mkpath(joinpath(locked, "sub"))
        bad = manifest("locked", "../../paper/lines.csv"; dir = joinpath(locked, "sub"))
        okfig = manifest("batchok", "lines.csv")
        chmod(locked, 0o000)
        r = try
            render_figures([bad, okfig]; save_path = store, formats = [:png], io = devnull)
        finally
            chmod(locked, 0o755)
        end
        @test [x.status for x in r.rows] == [:failed, :rendered] && r.failed == 1
        @test occursin(r"permission denied"i, r.rows[1].error) && isfile(joinpath(paper, "f_batchok.png"))
    else
        @test_skip "batch with an unreadable folder (needs file permissions that apply to this user)"
    end

    # 9. The statistic registry comes back with its values: a list changed in place during a panel (R8)
    register_stat!(:t45reg, [:x])
    want = copy(PDEStudioCore.get_stat_registry()[:t45reg])
    P._FIGURE_PANEL_HOOK[] = id -> push!(PDEStudioCore.get_stat_registry()[:t45reg], :t)
    try
        render_figure(lfig; formats = [:png])
    finally
        P._FIGURE_PANEL_HOOK[] = nothing
    end
    @test PDEStudioCore.get_stat_registry()[:t45reg] == want == [:x]
    PDEStudioCore.set_stat_registry!(BASE_STAT_REGISTRY)

    # 10. A shared legend wrapped into rows: exactly the entries of the panels (8 series and the 4 methods), each one
    # inside the page; one that still doesn't fit when the fitting stops fails instead of being written
    lgfig = manifest("leg", "long.csv"; figure = "unit = \"pt\"\nwidth = 534",
                     extra = "\n[[panel]]\nid = \"b\"\ncsv = \"long.csv\"\nrow = 2\ncol = 1\n" *
                             "\n[[guide]]\nid = \"leg\"\nkind = \"legend\"\nmembers = [\"a\", \"b\"]\nedge = \"bottom\"\n")
    shown = Ref{Any}(nothing)
    P._FIGURE_PAGE_HOOK[] = fig -> begin
        leg = only(b for b in fig.content if b isa P.Makie.Legend && b.blockscene.visible[])
        labels = [string(P.Makie.to_value(e.label)) for (_, es) in leg.entrygroups[] for e in es]
        shown[] = (labels = labels, boxes = P._text_boxes([leg]), width = Float64(size(fig.scene)[1]),
                   banks = Int(leg.nbanks[]))
    end
    try
        render_figure(lgfig; formats = [:png])
    finally
        P._FIGURE_PAGE_HOOK[] = nothing
    end
    methods = ["crank_nicolson", "explicit", "implicit", "Exact"]   # (test_heat_1d's methods, as named in its legend)
    @test sort(shown[].labels) == sort([long_labels; methods])
    @test shown[].banks > 1 && all(b -> b[1] >= -0.5 && b[3] <= shown[].width + 0.5, shown[].boxes)
    P._FIT_STEPS[] = 1
    build = joinpath(root, "build"); mkpath(build)
    try
        err = errtext(() -> render_figure(lgfig; out = joinpath(build, "leg"), formats = [:png]))
        @test occursin("shared legend \"leg\" doesn't fit", err) && occursin("in a cell of its own", err)
        @test !occursin("`cols`", err) && isempty(readdir(build))
    finally
        P._FIT_STEPS[] = 1000
    end
    fresh_studio!()
end

ingroup("figures-2") && @testset "Collapsed shared guides and text at the page edge (B2, B12, headless)" begin
    # B2: `[[guide]] collapse = true` gives the hidden guides' space in the panels back (default: kept, as before).
    # B12: text reaching over the page's edge (the half of an end tick label that overhangs the plot area sideways,
    # with the manifest's default margin 0) widens the margin on that side; the page keeps its width, and the report
    # lists the operation. Expected values come from the fixtures and the PNGs' pixels.
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    store = joinpath(root, "store"); paper = joinpath(root, "paper"); mkpath(paper)
    set_save_path!(store); set_figure_path!(mktempdir())
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    png(files) = only(filter(endswith(".png"), files))
    loadpng(f) = P.Makie.FileIO.load(f)
    white(c) = P.Makie.red(c) >= 0.98 && P.Makie.green(c) >= 0.98 && P.Makie.blue(c) >= 0.98
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    function manifest(file, panels, extra = ""; figure = "unit = \"pt\"\nwidth = 534")
        body = "[figure]\nversion = 1\n$figure\n"
        for (id, csv, r, c) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n"
        end
        write(file, body * extra)
        return file
    end
    guide(kind, edge, collapse = "") = "\n[[guide]]\nid = \"g\"\nkind = \"$kind\"\nmembers = [\"a\", \"b\"]\n" *
                                       "edge = \"$edge\"\n$collapse"
    from_top(r, b) = [b[1], r["page"]["panel_units"][2] - b[2] - b[4], b[3], b[4]]
    # (the first image row that isn't white: the empty band at the top of a page)
    top_band(file) = (img = loadpng(file); something(findfirst(i -> !all(white, img[i, :]), 1:size(img, 1)), 0))

    # --- fixtures: lines with a detached legend at the top, lines with the legend inside, heatmaps (fixed range) ---
    launch_plotter(test_heat_1d(); style = :lines)
    studio_set!(:legend_base => :top, :legend_add => :detached)
    studio_export(joinpath(paper, "top"); formats = [:png])
    studio_set!(:legend_add => :top)                                         # (inside the plot area: no space)
    studio_export(joinpath(paper, "inside"); formats = [:png])
    launch_plotter(test_heat_2d(); style = :heatmap)
    studio_option!(:plot_style, :color_range, [0.0, 1.0])
    studio_export(joinpath(paper, "heat_a"); formats = [:png])
    studio_set!(:t => 0.05)
    studio_export(joinpath(paper, "heat_b"); formats = [:png])
    reset_plotter!()
    L = [("a", "top.csv", 1, 1), ("b", "top.csv", 1, 2)]

    # 1. A shared legend: kept space by default (no `collapse` in the report), given back with `collapse = true`
    kept = render_figure(manifest(joinpath(paper, "kept.figure.toml"), L, guide("legend", "bottom")); formats = [:png])
    col = render_figure(manifest(joinpath(paper, "col.figure.toml"), L, guide("legend", "bottom", "collapse = true\n"));
                        formats = [:png])
    rk, rc = report(kept), report(col)
    gk, gc = only(rk["guide"]), only(rc["guide"])
    @test !haskey(gk, "collapse") && length(gk["removed_boxes"]) == 2 && all(contains("space in the panel kept"), gk["removed"])
    @test gc["collapse"] == true && isempty(gc["removed_boxes"]) && length(gc["removed"]) == 2 &&
          all(contains("space in the panel given back"), gc["removed"])
    @test any(contains("own legends hidden (space given back)"), rc["render"]["operations"])
    @test any(contains("own legends hidden (space kept)"), rk["render"]["operations"])
    # (the legend row was above the plot areas: the page is shorter by it, as wide, at the same scale; the plot areas
    # keep their size and limits and start higher)
    @test rc["page"]["scale"] ≈ rk["page"]["scale"] rtol = 1e-9
    @test rc["page"]["panel_units"][1] ≈ rk["page"]["panel_units"][1] && rc["page"]["panel_units"][2] < rk["page"]["panel_units"][2] - 10
    for i in 1:2
        bk, bc = from_top(rk, rk["panel"][i]["first_axis_box"]), from_top(rc, rc["panel"][i]["first_axis_box"])
        @test bc[3:4] ≈ bk[3:4] atol = 1e-3
        @test bc[2] < bk[2] - 10
        @test rc["panel"][i]["first_axis_limits"] == rk["panel"][i]["first_axis_limits"]
    end
    @test top_band(png(col)) < top_band(png(kept)) - 10                       # (the empty band at the top is gone)
    @test size(loadpng(png(col)), 2) == size(loadpng(png(kept)), 2)
    # (`collapse = false` is the default: the same image)
    off = render_figure(manifest(joinpath(paper, "off.figure.toml"), L, guide("legend", "bottom", "collapse = false\n"));
                        formats = [:png])
    @test read(png(off)) == read(png(kept)) && !haskey(only(report(off)["guide"]), "collapse")
    # (a legend inside the plot area took no space: collapsing it changes nothing of the image)
    I = [("a", "inside.csv", 1, 1), ("b", "inside.csv", 1, 2)]
    ik = render_figure(manifest(joinpath(paper, "ik.figure.toml"), I, guide("legend", "bottom")); formats = [:png])
    ic = render_figure(manifest(joinpath(paper, "ic.figure.toml"), I, guide("legend", "bottom", "collapse = true\n"));
                       formats = [:png])
    @test read(png(ic)) == read(png(ik))

    # 2. A shared colourbar at the right edge: the members' colourbar columns go, the panels come closer, the page
    # (same width) is scaled up; plot areas keep their size (in the panels' units), limits and colour range
    C = [("a", "heat_a.csv", 1, 1), ("b", "heat_b.csv", 1, 2)]
    ck = render_figure(manifest(joinpath(paper, "ck.figure.toml"), C, guide("colorbar", "right")); formats = [:png])
    cc = render_figure(manifest(joinpath(paper, "cc.figure.toml"), C, guide("colorbar", "right", "collapse = true\n"));
                       formats = [:png])
    rk, rc = report(ck), report(cc)
    @test rc["page"]["scale"] > rk["page"]["scale"] * 1.05
    gap(r) = r["panel"][2]["first_axis_box"][1] - (r["panel"][1]["first_axis_box"][1] + r["panel"][1]["first_axis_box"][3])
    @test gap(rc) < gap(rk) - 20
    for i in 1:2
        @test rc["panel"][i]["first_axis_box"][3:4] ≈ rk["panel"][i]["first_axis_box"][3:4] atol = 1e-3
        @test rc["panel"][i]["first_axis_limits"] == rk["panel"][i]["first_axis_limits"]
        @test rc["panel"][i]["color_range"] == rk["panel"][i]["color_range"] == [0.0, 1.0]
    end
    @test only(rc["guide"])["collapse"] == true
    # (the copy keeps the gap the members' colourbars had to their plot areas: it doesn't touch panel b's)
    b = rc["panel"][2]["first_axis_box"]
    @test only(rc["guide"])["box"][1] >= b[1] + b[3] + 5
    @test size(loadpng(png(cc)), 2) == size(loadpng(png(ck)), 2)             # (the page width contract holds)

    # 3. A `collapse` that isn't true or false: refused in the manifest
    bad = manifest(joinpath(paper, "bad.figure.toml"), L, guide("legend", "bottom", "collapse = \"yes\"\n"))
    msg = errtext(() -> render_figure(bad; formats = [:png]))
    @test occursin("guide \"g\": collapse = \"yes\" must be true or false", msg) && !isfile(joinpath(paper, "bad.png"))

    # 4. Text at the page edge: a lines panel with margin 0 has its last x tick label half over the plot area's right
    # end; the margin is widened, the page keeps its width, the label is drawn whole (no text over any edge of the
    # fitted page, every image column at the right edge white)
    overhang = Ref([NaN])
    P._FIGURE_PAGE_HOOK[] = fig -> (overhang[] = P._text_overhang(fig))
    try
        files = render_figure(manifest(joinpath(paper, "edge.figure.toml"), [("a", "inside.csv", 1, 1)]); formats = [:png])
        r = report(files)
        @test all(<=(P._EDGE_SLACK), overhang[])
        op = only(filter(contains("page margin widened"), r["render"]["operations"]))
        @test occursin(r"right \+\d+(\.\d+)? pt", op)
        img = loadpng(png(files))
        @test abs(size(img, 2) - 534 / 72 * 300) <= 1
        @test all(white, img[:, end-1:end])
        # (with a margin that holds the texts, nothing is widened and the report lists no such operation)
        files = render_figure(manifest(joinpath(paper, "margin.figure.toml"), [("a", "inside.csv", 1, 1)];
                                       figure = "unit = \"pt\"\nwidth = 534\nmargin = 24"); formats = [:png])
        @test !any(contains("page margin widened"), report(files)["render"]["operations"])
        @test all(<=(P._EDGE_SLACK), overhang[])
    finally
        P._FIGURE_PAGE_HOOK[] = nothing
    end
    # (a layout that can't be fitted in the steps allowed: text still over the edge is an error, nothing written)
    build = joinpath(root, "build"); mkpath(build)
    P._FIT_STEPS[] = 0
    try
        msg = errtext(() -> render_figure(joinpath(paper, "edge.figure.toml"); out = joinpath(build, "edge"), formats = [:png]))
        @test occursin("reaches over its edge", msg) && occursin("repair: set `margin`", msg) && isempty(readdir(build))
    finally
        P._FIT_STEPS[] = 1000
    end
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure panels with a store of their own: [[panel]] save_path (headless)" begin
    # Decision 12 of the 0.9.6 handover triage: a panel may name its own store in the manifest (`save_path`, relative to
    # the manifest's folder like `csv`), overriding render_figure's save_path for that panel. The report records each
    # panel's store; digests and verification cover the run files of such a store (relative to the manifest's folder,
    # so a moved tree verifies). Expected run files come from the fixtures (the files the studio's simulations wrote).
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    store1 = joinpath(root, "store1"); store2 = joinpath(root, "store2"); paper = joinpath(root, "paper"); mkpath(paper)
    set_figure_path!(mktempdir())
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    function manifest(file, panels)
        body = "[figure]\nversion = 1\nunit = \"pt\"\nwidth = 534\n"
        for (id, csv, r, c, sp) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n" * (isnothing(sp) ? "" : "save_path = $(repr(sp))\n")
        end
        write(file, body)
        return file
    end
    by_id(rep, id) = only(filter(p -> p["id"] == id, rep["panel"]))

    # --- fixtures: lines whose runs are in store1, a heatmap whose runs are in store2 ---
    set_save_path!(store1)
    launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
    runs1 = Set(readdir(joinpath(store1, "data")))
    studio_export(joinpath(paper, "lines"); formats = [:png])
    reset_plotter!(); reset_manager!()
    set_save_path!(store2)
    launch_plotter(test_heat_2d(); style = :heatmap)
    runs2 = Set(readdir(joinpath(store2, "data")))
    studio_export(joinpath(paper, "heat"); formats = [:png])
    reset_plotter!(); reset_manager!(); set_compute!(true)
    @test length(runs1) == 12 && !isempty(runs2) && isempty(intersect(runs1, runs2))

    # 1. Without the key (a manifest as written before): the heatmap's runs aren't in render_figure's store; the
    #    error's repair names both ways. A figure of store1 only is rendered as before (report version 3, no key).
    old = manifest(joinpath(paper, "old.figure.toml"), [("a", "lines.csv", 1, 1, nothing), ("b", "lines.csv", 1, 2, nothing)])
    rep0 = report(render_figure(old; save_path = store1, formats = [:png], digests = true))
    @test rep0["render"]["report_version"] == 3 && all(p -> p["store"] == store1, rep0["panel"])
    @test all(p -> !haskey(p, "save_path_in_manifest"), rep0["panel"])
    @test all(e -> e["base"] == "store", filter(e -> e["role"] == "run", rep0["digests"]["file"]))
    @test verify_figure(old; save_path = store1).ok
    mixed_old = manifest(joinpath(paper, "mixed_old.figure.toml"), [("a", "lines.csv", 1, 1, nothing), ("b", "heat.csv", 1, 2, nothing)])
    err = errtext(() -> render_figure(mixed_old; save_path = store1, formats = [:png]))
    @test occursin("panel \"b\"", err) && occursin("the panel's `save_path` in the manifest", err)

    # 2. With the key: b's runs from store2, a's from render_figure's store1; the report names the stores, the digests
    #    the run files of b relative to the manifest's folder
    fig = manifest(joinpath(paper, "fig.figure.toml"), [("a", "lines.csv", 1, 1, nothing), ("b", "heat.csv", 1, 2, "../store2/")])
    files = render_figure(fig; save_path = store1, formats = [:png], digests = true)
    @test isfile(joinpath(paper, "fig.png"))
    rep = report(files)
    @test rep["render"]["report_version"] == 4 && rep["render"]["store"] == store1
    a, b = by_id(rep, "a"), by_id(rep, "b")
    @test a["store"] == store1 && !haskey(a, "save_path_in_manifest")
    @test b["store"] == store2 && b["save_path_in_manifest"] == "../store2/"
    @test Set(f["name"] for f in a["run_files"]) == runs1 && Set(f["name"] for f in b["run_files"]) == runs2
    runs = filter(e -> e["role"] == "run", rep["digests"]["file"])
    @test Set(e["path"] for e in runs if e["base"] == "store") == runs1
    @test Set(e["path"] for e in runs if e["base"] == "manifest") == Set(joinpath("..", "store2", "data", n) for n in runs2)
    @test all(e -> e["sha256"] == bytes2hex(open(P.SHA.sha256, normpath(joinpath(e["base"] == "store" ? joinpath(store1, "data") : paper, e["path"])))), runs)
    @test verify_figure(fig; save_path = store1).ok
    @test render_figure(fig; save_path = store1, formats = [:png], verify = true) == files

    # 3. Drift in a panel's own store: verify names the file by its path from the manifest; render with verify refuses
    one = first(sort!(collect(runs2)))
    f2 = joinpath(store2, "data", one)
    bytes = read(f2)
    write(f2, [bytes; 0x20])
    v = verify_figure(fig; save_path = store1)
    @test !v.ok && only(v.drift).role == "run" && only(v.drift).path == joinpath("..", "store2", "data", one) &&
          only(v.drift).file == f2
    @test occursin("nothing was drawn or written", errtext(() -> render_figure(fig; save_path = store1, formats = [:png], verify = true)))
    write(f2, bytes)
    @test verify_figure(fig; save_path = store1).ok

    # 4. Moved tree (manifest, CSVs and store2 together): verified by content, with a note; a panel store left behind is
    #    missing. The render's store given at verification time as always.
    moved = joinpath(mktempdir(), "moved"); cp(root, moved)
    mfig = joinpath(moved, "paper", "fig.figure.toml")
    v = verify_figure(mfig; save_path = joinpath(moved, "store1"))
    @test v.ok && any(occursin("now it is in", n) for n in v.notes)
    rm(joinpath(moved, "store2"); recursive = true)
    v = verify_figure(mfig; save_path = joinpath(moved, "store1"))
    @test !v.ok && length(v.drift) == length(runs2) && all(d -> d.observed == "missing", v.drift)
    # (and rendering it now fails when the manifest is read: the panel's store is gone)
    @test occursin("no such folder", errtext(() -> render_figure(mfig; save_path = joinpath(moved, "store1"), formats = [:png])))

    # 5. Every panel with its own store: render_figure's save_path needn't be a store; a panel store that is also the
    #    render's store gives each panel its own digest entries (one per base), and verifies
    nostore = mktempdir()
    own = manifest(joinpath(paper, "own.figure.toml"), [("a", "lines.csv", 1, 1, "../store1"), ("b", "heat.csv", 1, 2, "../store2")])
    repo = report(render_figure(own; save_path = nostore, formats = [:png], digests = true))
    @test by_id(repo, "a")["store"] == store1 && by_id(repo, "b")["store"] == store2
    @test all(e -> e["base"] == "manifest", filter(e -> e["role"] == "run", repo["digests"]["file"]))
    @test verify_figure(own; save_path = nostore).ok
    @test occursin("is no store", errtext(() -> render_figure(fig; save_path = nostore, formats = [:png])))
    both = manifest(joinpath(paper, "both.figure.toml"), [("a", "lines.csv", 1, 1, "../store1"), ("c", "lines.csv", 1, 2, nothing)])
    repb = report(render_figure(both; save_path = store1, formats = [:png], digests = true))
    rb = filter(e -> e["role"] == "run", repb["digests"]["file"])
    @test length(rb) == 2 * length(runs1) && Set(e["panels"] for e in rb) == Set([["a"], ["c"]])
    @test verify_figure(both; save_path = store1).ok

    # 6. The key is checked when the manifest is read (all problems in one error, nothing drawn)
    mkpath(joinpath(root, "nodata"))                             # (a folder, but no store)
    bad = manifest(joinpath(paper, "bad.figure.toml"),
                   [("a", "lines.csv", 1, 1, store2), ("b", "heat.csv", 1, 2, "../missing"), ("c", "lines.csv", 2, 1, "../nodata"),
                    ("d", "lines.csv", 2, 2, "")])
    err = errtext(() -> render_figure(bad; save_path = store1, formats = [:png]))
    @test occursin("invalid figure manifest", err)
    @test occursin("panel \"a\": save_path = $(repr(store2)) must be relative", err)
    @test occursin("panel \"b\": save_path = \"../missing\"", err) && occursin("no such folder", err)
    @test occursin("panel \"c\": save_path = \"../nodata\"", err) && occursin("it has no data folder", err)
    @test occursin("panel \"d\": save_path = \"\" must be a non-empty text", err)
    write(bad, replace(read(old, String), "row = 1\ncol = 1\n" => "row = 1\ncol = 1\nsave_path = 3\n"; count = 1))
    @test occursin("save_path = 3 must be a non-empty text", errtext(() -> render_figure(bad; save_path = store1, formats = [:png])))
    @test !isfile(joinpath(paper, "bad.png"))

    # 7. Reports: a run file with base "manifest" only from version 4 on, and a panel's own store only there
    rtext = read(joinpath(paper, "fig.render.toml"), String)
    r3 = joinpath(mktempdir(), "r3.render.toml"); write(r3, replace(rtext, "report_version = 4" => "report_version = 3"))
    @test_throws "has base = \"store\", not \"manifest\"" verify_figure(fig; report = r3, save_path = store1)
    rabs = joinpath(mktempdir(), "rabs.render.toml"); write(rabs, replace(rtext, "save_path_in_manifest = \"../store2/\"" => "save_path_in_manifest = \"/x\""))
    @test_throws "save_path_in_manifest = \"/x\"" verify_figure(fig; report = rabs, save_path = store1)
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure handover fixes B: store binding, read-only panels, v4 checks, visibility (headless)" begin
    # Fix round of review B of the 0.9.6 handover (plans/2026-12-27-hunt-B.md, findings 1 to 11). The fixtures are two
    # stores holding runs of the same name (the same parameters) with different data: a panel that read the other store
    # would show other values under the same file name. Expected files and digests come from the fixtures (the files
    # the simulations wrote), not from the renderer.
    P = PDEStudio
    fresh_studio!()
    root = mktempdir()
    paper = joinpath(root, "paper"); storeA = joinpath(paper, "runsA"); storeB = joinpath(paper, "runsB")
    mkpath(paper)
    set_figure_path!(mktempdir())
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    report(files) = P.TOML.parsefile(only(filter(endswith(".render.toml"), files)))
    sha(f) = bytes2hex(open(P.SHA.sha256, f))
    snapshot(dir) = Dict(f => read(joinpath(dir, f)) for f in readdir(dir))
    function manifest(name, panels; extra = "", guides = "", width = 534)
        body = "[figure]\nversion = 1\nunit = \"pt\"\nwidth = $width\n$extra\n"
        for (id, csv, r, c, sp) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = $r\ncol = $c\n" * (isnothing(sp) ? "" : "save_path = $(repr(sp))\n")
        end
        file = joinpath(paper, name * ".figure.toml")
        write(file, body * guides)
        return file
    end
    @eval t73_amp = Ref(1.0)
    @eval function t73_cloud(p)
        g = range(0.0, 1.0, length = p[:k])
        x = vec([SVector(a, b) for a in g, b in g])
        u = [SVector(t73_amp[] * (q[1] + q[2])) for q in x]
        return create_sim_data([x, x], [u, u], [0.0, 1.0], p)
    end
    @eval t73_cfg(k = 6) = SimulationConfig(create_param_dict(:k => k, :sim_func_name => :t73_cloud),
                                            create_method_dict(:a => create_param_dict()), [:a])
    @eval t73_target = Ref("")

    # --- fixtures: the same run in store A (values in [0, 2]) and store B (values in [0, 6]) ---
    set_save_path!(storeA)
    launch_plotter(t73_cfg(); style = :particles_2d)
    studio_export(joinpath(paper, "px"); formats = [:png])
    reset_plotter!(); reset_manager!(); set_compute!(true)
    t73_amp[] = 3.0
    set_save_path!(storeB)
    launch_plotter(t73_cfg(); style = :particles_2d)
    reset_plotter!(); reset_manager!(); set_compute!(true)
    t73_amp[] = 1.0
    run = only(readdir(joinpath(storeA, "data")))
    fileA, fileB = joinpath(storeA, "data", run), joinpath(storeB, "data", run)
    @test readdir(joinpath(storeB, "data")) == [run] && sha(fileA) != sha(fileB)
    # a blueprint whose code points the save path at the store `t73_target[]` names (exported with store A)
    set_save_path!(storeA)
    src = joinpath(mktempdir(), "settings.jl")
    write(src, "set_save_path!(t73_target[])\nt73_cfg()\n")
    t73_target[] = storeA
    launch_plotter(t73_cfg(); style = :particles_2d)
    set_sim_config!(src); studio_press!(:run)
    studio_export(joinpath(paper, "bp"); formats = [:png])
    reset_plotter!(); reset_manager!(); set_compute!(true)
    set_save_path!(mktempdir())
    caller = get_save_path()

    @testset "1: a blueprint can't switch the store a panel reads" begin
        # the blueprint sets the panel's own store: accepted; Core read the file of store A, the report says so
        m = manifest("bp", [("a", "bp.csv", 1, 1, "runsA")])
        seen = String[]
        P._FIGURE_PANEL_HOOK[] = id -> append!(seen, something(P.manager.run_file_list, String[]))
        t73_target[] = storeA
        files = render_figure(m; formats = [:png], digests = true)
        P._FIGURE_PANEL_HOOK[] = nothing
        rep = report(files)
        @test normpath.(seen) == [normpath(fileA)]
        e = only(filter(x -> x["role"] == "run", rep["digests"]["file"]))
        @test e["path"] == joinpath("runsA", "data", run) && e["sha256"] == sha(fileA) && e["bytes"] == filesize(fileA)
        @test only(rep["panel"])["store"] == storeA && get_save_path() == caller
        png = read(joinpath(paper, "bp.png")); rbytes = read(joinpath(paper, "bp.render.toml"))
        # the same blueprint now points at store B (another folder with a run of the same name): refused, with digests,
        # without them and in a verified redraw; nothing was read from B, the earlier output stays
        t73_target[] = storeB
        for kw in ((; digests = true), (; digests = false), (; verify = true))
            err = errtext(() -> render_figure(m; formats = [:png], kw...))
            @test occursin("panel \"a\"", err) && occursin("set the save path to $(normpath(storeB))", err) &&
                  occursin("remove `set_save_path!`", err)
        end
        @test read(joinpath(paper, "bp.png")) == png && read(joinpath(paper, "bp.render.toml")) == rbytes
        @test get_save_path() == caller
        # (the panel without a store of its own: the same with render_figure's store)
        m2 = manifest("bp2", [("a", "bp.csv", 1, 1, nothing)])
        @test occursin("set the save path to $(normpath(storeB))", errtext(() -> render_figure(m2; save_path = storeA, formats = [:png])))
        t73_target[] = storeA
        @test isfile(first(render_figure(m2; save_path = storeA, formats = [:png])))
        # a run file resolved outside the panel's store's data folder is refused before only its name is kept
        P.manager.run_file_list = [fileB]
        @test occursin("resolved outside its store's data folder", errtext(() -> P._panel_run_files(storeA)))
        P.manager.run_file_list = nothing
    end

    @testset "2: panel loads are read-only, also when the blueprint switches computing or the cache on" begin
        # (a) computing switched on by the blueprint, against an empty store: a dry run, the panel fails, the store stays
        # empty, the earlier output stays
        set_save_path!(storeB)
        src2 = joinpath(mktempdir(), "compute.jl")
        write(src2, "set_compute!(true)\nt73_cfg()\n")
        launch_plotter(t73_cfg(); style = :particles_2d)
        set_sim_config!(src2); studio_press!(:run)
        studio_export(joinpath(paper, "compute"); formats = [:png])
        reset_plotter!(); reset_manager!(); set_compute!(true)
        empty = joinpath(paper, "empty"); mkpath(joinpath(empty, "data"))
        m = manifest("compute", [("a", "compute.csv", 1, 1, "runsA")])
        files = render_figure(m; formats = [:png], digests = true)   # (store A has the run: drawn)
        before = Dict(f => read(f) for f in files)
        write(m, replace(read(m, String), "\"runsA\"" => "\"empty\""))
        for dig in (false, true)
            err = errtext(() -> render_figure(m; formats = [:png], digests = dig))
            @test occursin("not in the store", err)
            @test isempty(readdir(joinpath(empty, "data")))
            @test all(read(f) == b for (f, b) in before)
            @test P._COMPUTE[] && !P._panel_read_only()
        end
        # (b) the conversion cache switched on by the blueprint, at a resolution that needs a conversion: the run files
        # keep their bytes, with digests off and on; the cache is off again afterwards
        plain = joinpath(paper, "plain")
        set_save_path!(plain)
        launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
        reset_plotter!(); reset_manager!(); set_compute!(true)
        src3 = joinpath(mktempdir(), "cache.jl")
        write(src3, "enable_cache!(true)\ntest_heat_1d()\n")
        launch_plotter(test_heat_1d(); style = :lines)
        set_sim_config!(src3); studio_press!(:run)
        set_resolution!(:t, 10_000); set_resolution!(:x, 37); studio_press!(:run)
        studio_export(joinpath(paper, "cache"); formats = [:png])
        reset_plotter!(); reset_manager!(); set_compute!(true); enable_cache!(false)
        # (the store as the ordinary runs left it: the export above may have cached conversions in it)
        rm(plain; recursive = true)
        set_save_path!(plain)
        launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
        reset_plotter!(); reset_manager!(); set_compute!(true)
        set_save_path!(caller)
        runs0 = snapshot(joinpath(plain, "data"))
        @test length(runs0) == 12
        mc = manifest("cache", [("a", "cache.csv", 1, 1, "plain")])
        for dig in (false, true)
            @test isfile(first(render_figure(mc; formats = [:png], digests = dig)))
            @test snapshot(joinpath(plain, "data")) == runs0
            @test !P._conversion_cache_on()
        end
    end

    @testset "3, 4: v4 verification follows the manifest's stores; reports must agree with them" begin
        set_save_path!(caller)
        TOML = P.TOML
        # 3. a moved tree whose panel store is named with a redundant `../old/` (unchanged report): the recorded path
        #    reads runs/… beside the moved manifest, a render reads ../old/runs: the binding changed, verification fails
        tree = joinpath(root, "t3"); old = joinpath(tree, "old"); mkpath(old)
        cp(joinpath(paper, "px.csv"), joinpath(old, "px.csv")); cp(storeA, joinpath(old, "runs"))
        write(joinpath(old, "move.figure.toml"), "[figure]\nversion = 1\nunit = \"pt\"\nwidth = 300\n\n[[panel]]\nid = \"a\"\n" *
                                                  "csv = \"px.csv\"\nrow = 1\ncol = 1\nsave_path = \"../old/runs\"\n")
        r3 = report(render_figure(joinpath(old, "move.figure.toml"); formats = [:png], digests = true))
        @test only(filter(e -> e["role"] == "run", r3["digests"]["file"]))["path"] == joinpath("runs", "data", run)
        new = joinpath(tree, "new"); cp(old, new)
        m3 = joinpath(new, "move.figure.toml")
        v = verify_figure(m3)
        @test !v.ok && only(v.drift).role == "run" && occursin("now leads to $(joinpath(old, "runs", "data", run))", only(v.drift).observed)
        mv(joinpath(old, "runs"), joinpath(tree, "runs.away"))
        @test !verify_figure(m3).ok
        res = render_figures([m3]; formats = [:png], digests = true, only_stale = true, io = devnull)
        @test only(res.rows).status === :failed && occursin("no such folder", only(res.rows).error)
        mv(joinpath(tree, "runs.away"), joinpath(old, "runs"))
        @test verify_figure(joinpath(old, "move.figure.toml")).ok   # (the original tree still verifies)
        # (the ordinary moved tree, the store inside it named without `..`: verified by content, with a note)
        write(joinpath(old, "plain.figure.toml"), replace(read(joinpath(old, "move.figure.toml"), String), "../old/runs" => "runs"))
        render_figure(joinpath(old, "plain.figure.toml"); formats = [:png], digests = true)
        new2 = joinpath(tree, "new2"); cp(old, new2)
        v = verify_figure(joinpath(new2, "plain.figure.toml"))
        @test v.ok && any(occursin("now it is in", n) for n in v.notes)

        # 4. the report's stores are checked against the manifest's: a report redirected to a copy of the store
        m = manifest("one", [("a", "px.csv", 1, 1, "runsA")])
        render_figure(m; formats = [:png], digests = true)
        rfile = joinpath(paper, "one.render.toml")
        good = TOML.parsefile(rfile)
        edited(f) = (r = deepcopy(good); f(r); out = joinpath(mktempdir(), "one.render.toml"); open(io -> TOML.print(io, r), out, "w"); out)
        cp(storeA, joinpath(paper, "copyA"))
        red = edited() do r
            p = only(r["panel"]); p["save_path_in_manifest"] = "copyA"; p["store"] = joinpath(paper, "copyA")
            for e in r["digests"]["file"]; e["path"] = replace(e["path"], "runsA" => "copyA"); end
        end
        @test_throws "are not those of the manifest it fingerprints" verify_figure(m; report = red)
        mv(storeA, storeA * ".away")
        @test_throws "are not those of the manifest" verify_figure(m; report = red)
        mv(storeA * ".away", storeA)
        # an omitted override (the panel then reads the render's store, not the one recorded), a missing store, a run
        # file listed twice
        om = edited(r -> delete!(only(r["panel"]), "save_path_in_manifest"))
        @test_throws "is not the render's store" verify_figure(m; report = om)
        nostore = edited(r -> delete!(only(r["panel"]), "store"))
        @test_throws "has no absolute `store`" verify_figure(m; report = nostore)
        twice = edited(r -> (p = only(r["panel"]); push!(p["run_files"], copy(first(p["run_files"])))))
        @test_throws "lists a run file twice" verify_figure(m; report = twice)
        wrongstore = edited(r -> (only(r["panel"])["store"] = joinpath(paper, "copyA")))
        @test_throws "its save_path_in_manifest from the manifest's folder" verify_figure(m; report = wrongstore)
        # a panel reading the render's store, given an override in its report (made consistent within the report)
        m0 = manifest("fallback", [("a", "px.csv", 1, 1, nothing)])
        r0 = report(render_figure(m0; save_path = storeA, formats = [:png], digests = true))
        @test r0["render"]["report_version"] == 3
        fb = deepcopy(r0)
        fb["render"]["report_version"] = 4
        only(fb["panel"])["save_path_in_manifest"] = "runsA"
        for e in fb["digests"]["file"]
            e["role"] == "run" && (e["base"] = "manifest"; e["path"] = joinpath("runsA", "data", e["path"]))
        end
        fbf = joinpath(mktempdir(), "fallback.render.toml"); open(io -> TOML.print(io, fb), fbf, "w")
        @test_throws "are not those of the manifest it fingerprints" verify_figure(m0; report = fbf, save_path = storeA)
        # version 3 reports keep their own schema: no store needed
        v3 = deepcopy(r0); delete!(only(v3["panel"]), "store")
        v3f = joinpath(mktempdir(), "v3.render.toml"); open(io -> TOML.print(io, v3), v3f, "w")
        @test verify_figure(m0; report = v3f, save_path = storeA).ok
        @test verify_figure(m; report = rfile).ok
    end

    @testset "6, 8, 11: only the stores used are read; ambiguous and malformed store paths" begin
        set_save_path!(caller)
        # 6. every panel has its own store: an unreadable render store isn't read, also with digests
        unused = mktempdir(); chmod(mkdir(joinpath(unused, "data")), 0o000)
        m = manifest("unused", [("a", "px.csv", 1, 1, "runsA"), ("b", "px.csv", 1, 2, "runsA")])
        try
            for dig in (false, true)
                @test isfile(first(render_figure(m; save_path = unused, formats = [:png], digests = dig)))
            end
        finally
            chmod(joinpath(unused, "data"), 0o755)
        end
        # 8. `sym/../runsA` with sym -> runsB/data: the file system reads runsB/runsA, the path says runsA: refused when
        #    the manifest is read; an ordinary link is fine, and so is `../`
        cp(storeA, joinpath(storeB, "runsA")); write(joinpath(storeB, "runsA", "data", run), read(fileB))
        symlink(joinpath(storeB, "data"), joinpath(paper, "sym"))
        symlink(storeA, joinpath(paper, "link"))
        amb = manifest("amb", [("a", "px.csv", 1, 1, "sym/../runsA")])
        err = errtext(() -> render_figure(amb; formats = [:png]))
        @test occursin("invalid figure manifest", err) && occursin("save_path = \"sym/../runsA\" is ambiguous", err) &&
              occursin(joinpath(storeB, "runsA"), err)
        @test !isfile(joinpath(paper, "amb.png"))
        okm = manifest("linked", [("a", "px.csv", 1, 1, "link"), ("b", "px.csv", 1, 2, "../paper/runsA")])
        rep = report(render_figure(okm; formats = [:png], digests = true))
        @test all(e -> e["sha256"] == sha(fileA), filter(e -> e["role"] == "run", rep["digests"]["file"]))
        @test verify_figure(okm).ok
        # (and verification uses the same rule: a report whose manifest names the ambiguous path, made consistent)
        r1 = P.TOML.parsefile(joinpath(paper, "one.render.toml"))
        write(amb, replace(read(joinpath(paper, "one.figure.toml"), String), "\"runsA\"" => "\"sym/../runsA\""))
        only(r1["panel"])["save_path_in_manifest"] = "sym/../runsA"
        me = only(filter(e -> e["role"] == "manifest", r1["digests"]["file"]))
        me["path"] = "amb.figure.toml"; me["sha256"] = sha(amb); me["bytes"] = filesize(amb)
        r1["render"]["manifest"] = amb
        ra = joinpath(mktempdir(), "amb.render.toml"); open(io -> P.TOML.print(io, r1), ra, "w")
        v = verify_figure(amb; report = ra)
        @test !v.ok && occursin("is ambiguous", only(v.drift).observed)
        # 11. a NUL in a panel's save_path: one manifest error with the other problems, no raw C-string error
        bad = manifest("nul", [("a", "px.csv", 1, 1, "runsA"), ("b", "missing.csv", 1, 2, nothing)])
        write(bad, replace(read(bad, String), "\"runsA\"" => "\"runsA\\u0000\""))
        @test P.TOML.parsefile(bad)["panel"][1]["save_path"] == "runsA\0"
        err = errtext(() -> render_figure(bad; formats = [:png]))
        @test occursin("invalid figure manifest", err) && occursin("contains a NUL character", err) &&
              occursin("panel \"b\"", err) && !occursin("embedded NUL", err)
    end

    @testset "5, 9: invisible clouds and a particle style the data doesn't offer are refused" begin
        set_save_path!(storeA)
        launch_plotter(t73_cfg(); style = :particles_2d)
        studio_option!(:plot_style, :marker_size, 0.0); studio_export(joinpath(paper, "zero"); formats = [:png])
        studio_option!(:plot_style, :marker_size, 8.0)
        studio_option!(:plot_style, :color_map, [:transparent, :transparent]); studio_export(joinpath(paper, "trans"); formats = [:png])
        # (a mixed cloud: the lowest values transparent, the others drawn)
        studio_option!(:plot_style, :color_map, [:transparent, :red]); studio_export(joinpath(paper, "half"); formats = [:png])
        reset_plotter!(); reset_manager!(); set_compute!(true)
        set_save_path!(caller)
        for name in ("zero", "trans")
            err = errtext(() -> render_figure(manifest(name * "fig", [("a", "$name.csv", 1, 1, "runsA")]); formats = [:png]))
            @test occursin("panel \"a\"", err) && occursin("nothing is plotted", err)
            @test !isfile(joinpath(paper, "$(name)fig.png"))
        end
        @test isfile(first(render_figure(manifest("half", [("a", "half.csv", 1, 1, "runsA")]); formats = [:png])))
        # 9. the 2D cloud's CSV edited to ask for a 3D particle style: the studio falls back to :particles_2d, a panel
        #    fails; the CSV as exported draws
        text = read(joinpath(paper, "px.csv"), String)
        @test occursin("plot_style,:particles_2d", text)
        write(joinpath(paper, "wrong.csv"), replace(text, "plot_style,:particles_2d" => "plot_style,:particles_3d"))
        err = errtext(() -> render_figure(manifest("wrong", [("a", "wrong.csv", 1, 1, "runsA")]); formats = [:png]))
        @test occursin("asks for the plot style :particles_3d", err) && occursin("would draw :particles_2d", err) &&
              occursin("supported plot styles", err)
        @test !isfile(joinpath(paper, "wrong.png"))
        # (a CSV without the row: drawn as before, with the style the data gives)
        write(joinpath(paper, "nostyle.csv"), join(filter(l -> !occursin("plot_style,", l), split(text, '\n')), '\n'))
        @test isfile(first(render_figure(manifest("nostyle", [("a", "nostyle.csv", 1, 1, "runsA")]); formats = [:png])))
    end

    @testset "7: facing tick labels of panels after a collapsed guide are refused with a colgap hint" begin
        set_save_path!(storeA)
        launch_plotter(t73_cfg(); style = :particles_2d)
        studio_option!(:axis_general, :aspect, :equal)
        studio_option!(:x_axis_nd, :ticks, [0.0, 0.5, 1.0])
        studio_option!(:x_axis_nd, :tick_labels, Dict(1.0 => "END OF INTERVAL"))
        studio_export(joinpath(paper, "ticks"); formats = [:png])
        reset_plotter!(); reset_manager!(); set_compute!(true)
        set_save_path!(caller)
        guide(collapse) = "\n[[guide]]\nid = \"bar\"\nkind = \"colorbar\"\nmembers = [\"a\", \"b\"]\nedge = \"right\"\ncollapse = $collapse\n"
        panels = [("a", "ticks.csv", 1, 1, "runsA"), ("b", "ticks.csv", 1, 2, "runsA")]
        # the glyphs, not their boxes (T77): a long last tick label whose T touches the next panel's ordinary 0.0, and a
        # right panel's long y label (rotated) crossing the left panel's last tick label, are refused; a label padded
        # with blanks whose ink is far from the next panel's passes, and so do the ordinary labels
        text = read(joinpath(paper, "ticks.csv"), String)
        variant(name, tick; ylabel = nothing) =
            (t = replace(text, "END OF INTERVAL" => tick);
             isnothing(ylabel) || (t = replace(t, "UI,labels,y_label,default" => "UI,labels,y_label,$ylabel"));
             write(joinpath(paper, name * ".csv"), t); name * ".csv")
        @test occursin("UI,labels,y_label,default", text)
        plain = variant("t77plain", "1.0")
        vertical = variant("t77vertical", "1.0"; ylabel = "Pressure measured along the vertical coordinate (Pascal)")
        cm = 72 / 2.54
        for (name, tick, b, width, extra, refused) in
                (("t77pad", "END OF TEST", plain, 19cm, "", true),
                 ("t77spaces", "1.0" * repeat(" ", 20), plain, 19cm, "", false),
                 ("t77ordinary", "1.0", plain, 19cm, "", false),
                 ("t77rotated", "LAST STEP", vertical, 24cm, "colgap = 0", true))
            mm = manifest(name, [("a", variant(name, tick), 1, 1, "runsA"), ("b", b, 1, 2, "runsA")];
                          guides = guide(true), width = width, extra = extra)
            err = errtext(() -> render_figure(mm; formats = [:png]))
            @test occursin("texts of panels \"a\" and \"b\" overlap", err) == refused
            @test isfile(joinpath(paper, name * ".png")) == !refused
            refused && @test occursin(r"colgap = [0-9.]+", err)
        end
        m = manifest("ends", panels; guides = guide(true))
        err = errtext(() -> render_figure(m; formats = [:png]))
        @test occursin("texts of panels \"a\" and \"b\" overlap", err) && occursin("collapsed guide", err)
        @test !isfile(joinpath(paper, "ends.png"))
        hm = match(r"colgap = ([0-9.e+-]+)", err)
        @test !isnothing(hm)
        hint = isnothing(hm) ? 1.0 : parse(Float64, hm.captures[1])   # (no hint: the tests below still run)
        @test hint > 0
        # the hint's gap, and keeping the guide's space, both separate the labels: no x tick label of a meets one of b
        # (the ink of each label's glyphs on the page, as the check measures it), a's last ends left of b's first
        tickboxes(ax) = [(minimum(x[1] for x in g), minimum(x[2] for x in g), maximum(x[3] for x in g), maximum(x[4] for x in g))
                         for g in P._glyph_ink_boxes(ax.xaxis.elements[:ticklabels]) if !isempty(g)]
        meets(a, b) = min(a[3], b[3]) > max(a[1], b[1]) && min(a[4], b[4]) > max(a[2], b[2])
        gaps = Float64[]
        P._FIGURE_PAGE_HOOK[] = fig -> begin
            axs = [b for b in P._layout_blocks(fig.layout) if b isa Axis]
            ta, tb = tickboxes(axs[1]), tickboxes(axs[2])
            push!(gaps, any(a -> any(b -> meets(a, b), tb), ta) ? -1.0 :
                        minimum(b[1] for b in tb) < maximum(a[3] for a in ta) ? 0.5 : 1.0)
        end
        for (extra, g) in (("colgap = $hint", guide(true)), ("", guide(false)))
            mm = manifest("ends", panels; extra = extra, guides = g)
            @test isfile(first(render_figure(mm; formats = [:png])))
            cp(joinpath(paper, "ends.png"), joinpath(paper, isempty(extra) ? "ends_kept.png" : "ends_gap.png"); force = true)
        end
        P._FIGURE_PAGE_HOOK[] = nothing
        @test length(gaps) == 2 && all(>(0), gaps)
        P._FIGURE_PAGE_HOOK[] = nothing
    end

    @testset "font identity: same family and style, other bytes, compare unequal" begin
        FT = P.Makie.FreeTypeAbstraction
        dir = mktempdir()
        fa, fcopy, fz = joinpath(dir, "a.ttf"), joinpath(dir, "copy.ttf"), joinpath(dir, "z.ttf")
        cp(P.Makie.assetpath("fonts", "DejaVuSans.ttf"), fa); cp(fa, fcopy)
        write(fz, [read(fa); 0x00])                        # (one byte more: the same font to FreeType)
        id(f) = P._guide_value(:labelfont, FT.FTFont(f))
        @test FT.FTFont(fa).family_name == FT.FTFont(fz).family_name && FT.FTFont(fa).style_name == FT.FTFont(fz).style_name
        @test P._same_value(id(fa), id(fcopy))
        @test !P._same_value(id(fa), id(fz))
    end
    fresh_studio!()
end

ingroup("figures-2") && @testset "Figure handover fixes 2: compute permission, report spelling, clipped clouds, v4 copies (T77, headless)" begin
    # Fix round 2 after the re-check of PR #92 (plans/2026-12-28-recheck-1.md): the click that may not compute, a report
    # whose store is spelled without the link of the manifest, clouds outside the view, the copies of a v4 report, and
    # stores written with a trailing separator. (The glyph overlap cases are in the gap test of "fixes B".)
    P = PDEStudio
    TOML = P.TOML
    fresh_studio!()
    set_figure_path!(mktempdir())
    errtext(f) = try f(); "" catch e; e isa InterruptException && rethrow(); sprint(showerror, e) end
    @eval function t77_cloud(p)
        g = range(0.0, 1.0, length = p[:k])
        x = vec([SVector(a, b) for a in g, b in g])
        u = [SVector(q[1] + q[2]) for q in x]
        return create_sim_data([x, x], [u, u], [0.0, 1.0], p)
    end
    @eval t77_cfg(k = 6) = SimulationConfig(create_param_dict(:k => k, :sim_func_name => :t77_cloud),
                                            create_method_dict(:a => create_param_dict()), [:a])
    datafiles(store) = isdir(joinpath(store, "data")) ? filter(endswith(".jld2"), readdir(joinpath(store, "data"))) : String[]

    @testset "1: a source that calls set_compute!(true) doesn't make the click that ran it compute" begin
        store = mktempdir(); set_save_path!(store)
        launch_plotter()
        c = t77_cfg()
        src = joinpath(mktempdir(), "session.jl"); write(src, "set_compute!(true)\n")
        c.sources = [src]
        set_sim_config!(c)
        set_compute!(false)
        studio_press!(:run)
        @test isempty(datafiles(store))                    # (nothing computed, nothing written)
        @test length(P.manager.missing_runs) == 1          # (the run is listed as missing)
        @test P._COMPUTE[]                                 # (the source's setting is what later clicks get)
        studio_press!(:run)
        @test length(datafiles(store)) == 1 && isempty(P.manager.missing_runs)
        reset_plotter!(); reset_manager!(); set_compute!(true)
    end

    # fixtures: a store with a run, a panel CSV, a second store of the same name in another folder
    root = mktempdir()
    paper = joinpath(root, "paper"); store = joinpath(paper, "runs"); mkpath(paper)
    set_save_path!(store)
    launch_plotter(t77_cfg(); style = :particles_2d)
    studio_export(joinpath(paper, "px"); formats = [:png])
    # (4: the same cloud with the x axis limits beyond its particles, and with one column of them in view)
    studio_option!(:x_axis_nd, :lims, [2.0, 3.0]); studio_export(joinpath(paper, "outside"); formats = [:png])
    studio_option!(:x_axis_nd, :lims, [-0.1, 0.01]); studio_export(joinpath(paper, "sliver"); formats = [:png])
    reset_plotter!(); reset_manager!(); set_compute!(true)
    set_save_path!(mktempdir())
    function manifest(name, panels)
        body = "[figure]\nversion = 1\nunit = \"pt\"\nwidth = 400\n"
        for (id, csv, c, sp) in panels
            body *= "\n[[panel]]\nid = \"$id\"\ncsv = \"$csv\"\nrow = 1\ncol = $c\n" * (isnothing(sp) ? "" : "save_path = $(repr(sp))\n")
        end
        file = joinpath(paper, name * ".figure.toml")
        write(file, body)
        return file
    end
    rewrite(f, file) = (r = TOML.parsefile(file); f(r); open(io -> TOML.print(io, r), file, "w"); file)

    @testset "2: the link before `..` is judged on the manifest's spelling, not on the report's" begin
        mkpath(joinpath(paper, "via"))
        m = manifest("via", [("a", "px.csv", 1, "via/../runs")])
        render_figure(m; formats = [:png], digests = true)
        rfile = joinpath(paper, "via.render.toml")
        @test verify_figure(m).ok
        # `via` becomes a link to other/data, beside which is another store `runs`: `via/../runs` now reads other/runs
        mkpath(joinpath(paper, "other", "data")); cp(store, joinpath(paper, "other", "runs"))
        rm(joinpath(paper, "via")); symlink(joinpath(paper, "other", "data"), joinpath(paper, "via"))
        v = verify_figure(m)
        @test !v.ok && any(d -> occursin("is ambiguous", d.observed), v.drift)
        # the report edited to spell the store `runs` (the same folder lexically), manifest and digests untouched
        rewrite(r -> (only(r["panel"])["save_path_in_manifest"] = "runs"), rfile)
        v = verify_figure(m)
        @test !v.ok && any(d -> occursin("its save_path \"via/../runs\" is ambiguous", d.observed), v.drift)
        res = render_figures([m]; formats = [:png], digests = true, only_stale = true, io = devnull)
        @test only(res.rows).status === :failed && occursin("is ambiguous", only(res.rows).error)
        rm(joinpath(paper, "via")); mkpath(joinpath(paper, "via"))
    end

    @testset "4: a cloud whose particles all lie outside the view is refused; one column in view is drawn" begin
        err = errtext(() -> render_figure(manifest("outsidefig", [("a", "outside.csv", 1, "runs")]); formats = [:png]))
        @test occursin("panel \"a\"", err) && occursin("nothing is plotted", err)
        @test !isfile(joinpath(paper, "outsidefig.png"))
        @test isfile(first(render_figure(manifest("sliverfig", [("a", "sliver.csv", 1, "runs")]); formats = [:png])))
    end

    @testset "5: the copies of a v4 report agree: render and digests store, inherited panels, manifest, run files" begin
        m = manifest("both", [("a", "px.csv", 1, "runs"), ("b", "px.csv", 2, nothing)])
        render_figure(m; save_path = store, formats = [:png], digests = true)
        rfile = joinpath(paper, "both.render.toml")
        good = TOML.parsefile(rfile)
        @test good["render"]["report_version"] == 4
        @test verify_figure(m; save_path = store).ok
        other = joinpath(paper, "other", "runs")
        cases = [(r -> (r["render"]["store"] = other), "render.store ="),
                 (r -> (r["panel"][2]["store"] = r["digests"]["store"] = other), "render.store ="),
                 (r -> (r["render"]["manifest"] = joinpath(other, "both.figure.toml")), "render.manifest ="),
                 (r -> delete!(first(r["panel"][1]["run_files"]), "sha256"), "repeats sha256 = nothing"),
                 (r -> (first(r["panel"][1]["run_files"])["bytes"] = 0), "bytes = 0"),
                 (r -> delete!(first(r["panel"][2]["run_files"]), "bytes"), "bytes = nothing")]
        for (edit, fragment) in cases
            r = deepcopy(good); edit(r)
            f = joinpath(mktempdir(), "both.render.toml"); open(io -> TOML.print(io, r), f, "w")
            @test occursin(fragment, errtext(() -> verify_figure(m; report = f, save_path = store)))
        end
        # (version 3 keeps its own rules: no store copies compared)
        m3 = manifest("three", [("a", "px.csv", 1, nothing)])
        r3 = TOML.parsefile(last(render_figure(m3; save_path = store, formats = [:png], digests = true)))
        @test r3["render"]["report_version"] == 3
        r3["render"]["store"] = other
        f3 = joinpath(mktempdir(), "three.render.toml"); open(io -> TOML.print(io, r3), f3, "w")
        @test verify_figure(m3; report = f3, save_path = store).ok
    end

    @testset "6: one directory form for stores, with the platform's separators" begin
        @test P._norm_dir("/a/b/") == "/a/b" && P._norm_dir("/") == "/" && P._norm_dir("a/./b//") == "a/b"
        # (Windows' separators, given to the helper: a trailing `\` goes, a drive's root stays)
        win = ('/', '\\')
        @test P._norm_dir("runs\\"; seps = win) == "runs" && P._norm_dir("runs/\\"; seps = win) == "runs"
        @test P._norm_dir("C:\\"; seps = win) == "C:\\" && P._norm_dir("runs\\"; seps = ('/',)) == "runs\\"
        @test P._PATH_SEPS == (Sys.iswindows() ? win : ('/',))
        # a store given with a trailing separator, in the manifest and to render_figure: recorded without it, verified
        m = manifest("slash", [("a", "px.csv", 1, "runs/"), ("b", "px.csv", 2, nothing)])
        r = TOML.parsefile(last(render_figure(m; save_path = store * "/", formats = [:png], digests = true)))
        @test all(p -> p["store"] == store, r["panel"]) && r["render"]["store"] == store == r["digests"]["store"]
        @test verify_figure(m; save_path = store * "/").ok && verify_figure(m; save_path = store).ok
    end
    fresh_studio!()
end

ingroup("agent") && @testset "Binding another configuration after a loaded blueprint export (headless)" begin
    fresh_studio!()
    # an export of a configuration with its own sources: loading it binds its blueprint
    srcdir = mktempdir()
    write(joinpath(srcdir, "cfg.jl"), """
        SimulationConfig(create_param_dict(:N => 20, :cfl => 0.5, :scheme => "upwind",
                                           :T => 0.2, :c => 1.0,
                                           :sim_func_name => :solve_advection_1d),
                         create_method_dict(:m => create_param_dict()), [:m])
        """)
    PDEStudio.load_config_file!(joinpath(srcdir, "cfg.jl"))
    out = mktempdir()
    @test PDEStudio.save_params_to_csv("bp_export", out, Dict("Save Type" => "test"))
    csv = joinpath(out, "bp_export.csv")
    bp_dir = joinpath(out, PDEStudio._read_csv(csv)[2]["Metadata"]["General"]["blueprint"])
    cfg() = PDEStudio.manager.active_config
    bp() = PDEStudio.manager.blueprint
    function load_export!()
        PDEStudio.load_and_apply_csv!(csv)
        @test bp().dir == bp_dir && PDEStudio._blueprint_dir(cfg()) == bp_dir
    end

    # 1. launch_plotter(config): the new configuration runs on its own sources (it isn't the blueprint's), and the
    #    blueprint is dropped with the old configuration
    launch_plotter(; style = :lines)
    load_export!()
    launch_plotter(test_advection_1d(); style = :lines)
    @test isnothing(bp()) && isempty(cfg().sources) && haskey(cfg().varied, :cfl)
    @test all(r -> r !== nothing, values(studio_state().plots[1].value_ranges))
    plain = studio_export("after_bp"; formats = [:png])[end]
    @test !any(l -> startswith(l, "Metadata,General,blueprint"), readlines(plain))

    # 2. a launch that fails (its sources are missing) leaves the studio's binding as it was: the export's
    #    configuration with its blueprint, which still runs
    load_export!()
    broken = test_advection_1d(); broken.sources = [joinpath(mktempdir(), "missing.jl")]
    @test_throws Exception launch_plotter(broken; style = :lines)
    @test bp().dir == bp_dir && PDEStudio._blueprint_dir(cfg()) == bp_dir && cfg().shared[:N] == 20
    studio_press!(:run)
    @test !(studio_state().status.level in (:warn, :error)) && does_sim_data_exist(only(generate_tasks(cfg())))

    # 3. set_sim_config!(config) in the open window, then Run Simulation
    load_export!()
    set_sim_config!(test_advection_1d()); studio_press!(:run)
    @test isnothing(bp()) && haskey(cfg().varied, :cfl) && !(studio_state().status.level in (:warn, :error))

    # 4. launch_plotter(builder): the function's blueprint replaces the export's
    load_export!()
    launch_plotter(test_advection_1d; style = :lines)
    @test bp().builds === :function && bp().func === :test_advection_1d && isempty(bp().dir)

    # 5. stored runs (launch_plotter(files), set_sim_config!(files)) replace it as well
    if PDEStudio._HAS_CONFIG_FROM_FILES
        files = String[f for f in run_all_simulations(test_advection_1d()).files if f !== nothing][1:2]
        load_export!()
        launch_plotter(files; style = :lines)
        @test isnothing(bp()) && studio_state().opened_files == abspath.(files)
        load_export!()
        set_sim_config!(files); studio_press!(:run)
        @test isnothing(bp()) && studio_state().opened_files == abspath.(files)
        set_compute!(true)
    end

    # 6. the export loads again afterwards, with its blueprint
    load_export!()
    @test cfg().sources == [joinpath(bp_dir, "cfg.jl")]
    reset_plotter!(); reset_manager!()
end

# Helpers of the four TOML testsets below (state files as TOML, PR #73, plans/2026-12-26-toml-*.md)
const TOML_META = "[meta]\nformat = \"pdestudio-state\"\nversion = 1\n"
toml_quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
# the message of the error `f()` throws (an ArgumentError's text), or "no error"
toml_msg(f) = try toml_quiet(f); "no error" catch e; e isa ArgumentError ? e.msg : sprint(showerror, e) end
toml_file(dir, name, text) = (f = joinpath(dir, name); write(f, TOML_META * text); f)
toml_shared(f) = first(PDEStudio._read_state(f))["Simulation"]["Shared"]
# true, or the message naming the first row that differs: the same rows, every value with its type (the codec's one
# recursive comparison, `_same_typed`, checked on its own in "TOML review fixes" 3) and the texts of the text rows
toml_same_state(a, b) = try PDEStudio._check_same_state(a, b); true catch e; e isa ArgumentError ? e.msg : rethrow() end
# `f` converted to the other format, back and again: the same state each time, and converted twice = once (bytes)
function toml_round_trip(f)
    other(p) = PDEStudio._is_toml_path(p) ? ".csv" : ".toml"
    d = mktempdir()
    once = toml_quiet(() -> convert_state_file(f; dest = joinpath(d, "once" * other(f))))
    back = toml_quiet(() -> convert_state_file(once; dest = joinpath(d, "back" * other(once))))
    twice = toml_quiet(() -> convert_state_file(back; dest = joinpath(d, "twice" * other(back))))
    for g in (once, back)
        r = toml_same_state(f, g)
        r === true || return (basename(f), r)
    end
    return read(twice) == read(once) || (basename(f), "converted twice differs from once")
end
# every option of the UI set to a non-default value of its type (a new option type needs a method of `toml_other`);
# returns the values set
toml_other(v::Bool, k) = !v
toml_other(v::Int64, k) = v + 2
toml_other(v::Float64, k) = v == 0 ? 1e-12 : -2.5 * v
toml_other(v::String, k) = isempty(v) ? "1e3" : v * " (edited, \"quoted\")\n2nd line"
toml_other(v::Symbol, k) = Symbol(v, :_alt)
toml_other(v::Vector{Symbol}, k) = [reverse(v); :star5]
toml_other(v::Vector{String}, k) = [v; "pdf"]
toml_other(v::Vector{Any}, k) = isempty(v) ? (occursin(r"lims|range", string(k)) ? Any[0.5, 2.0] : Any[(:red, 0.25), "x y", 1]) :
                                             Any[reverse(v); (:red, 0.25)]
toml_other(v::Dict{Float64, String}, k) = Dict{Float64, String}(1000.0 => "∞", 0.5 => raw"$\frac{1}{2}$")
toml_other(v::Dict{String, Any}, k) = Dict{String, Any}("series 1" => Dict{String, Any}("x" => [1.0, 2.0], "label" => "s"),
                                                        "b" => Any[1, :dot])
function toml_set_every_ui_option!()
    mutated = Dict{Tuple{Symbol, Symbol}, Any}()
    for (scope, opts) in PDEStudio.MASTER_UI_DICT, (k, v) in opts
        hasmethod(toml_other, Tuple{typeof(v), Symbol}) || error("no toml_other value for $scope.$k ($(typeof(v)))")
        mutated[(scope, k)] = toml_other(v, k)
        PDEStudio.set_ui_opt!(scope, k, mutated[(scope, k)])
    end
    return mutated
end

ingroup("rendering") && @testset "State files as TOML: round trips, CSV equivalence, converter, presets, figures (headless)" begin
    fresh_studio!()
    P = PDEStudio
    P.DEFAULT_STATE_FORMAT[] = :toml
    tmp = mktempdir()
    figs = mktempdir(); set_figure_path!(figs)
    mkconfig() = SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                                  create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                     :lf => create_param_dict(:scheme => "lax_friedrichs")), [:upwind, :lf];
                                  reference = :exact_advection_factory)
    notime(f) = replace(read(f, String), r"Timestamp = \"[^\"]*\"" => "Timestamp")
    # what a loaded file leaves in the studio
    studio_of() = (ui = deepcopy(P.manager.ui), layout = deepcopy(P.manager.layout_cache), plot = deepcopy(P.manager.plot_cache),
                   camera = deepcopy(P.manager.camera_cache), exploration = deepcopy(P.manager.exploration_cache),
                   labels = deepcopy(P.manager.labels), value_labels = deepcopy(P.manager.value_labels),
                   config = isnothing(P.manager.active_config) ? nothing :
                            (deepcopy(P.manager.active_config.shared), deepcopy(P.manager.active_config.methods),
                             copy(P.manager.active_config.defaults), deepcopy(P.manager.active_config.varied)),
                   dims = P.manager.allowed_dims, max_params = P.manager.max_params,
                   resolution = (copy(P.manager.resolution_base), copy(P.manager.resolution_ref)))
    function loaded(f; window = false)
        # (from the same structure: the dimensions and slider count are kept by reset_manager!)
        P.manager.allowed_dims == (:x, :y, :z, :t) || set_allowed_dims!((:x, :y, :z, :t))
        P.manager.max_params == 2 || set_max_params!(2)
        reset_plotter!(); reset_manager!(); studio_clear_series!()
        window && launch_plotter()
        toml_quiet(() -> set_sim_config!(f))
        window && studio_press!(:run)
        return studio_of()
    end

    @testset "export -> reset -> load -> export: the same TOML and the same studio" begin
        launch_plotter(mkconfig()); studio_press!(:run)
        set_label!(:x, "space 1e3")
        set_label!(:component_1, " ")
        studio_set!(:plot_style => :lines)
        files = studio_export("rt"; formats = [:png])
        @test basename.(files) == ["rt.png", "rt.toml"]
        t1 = files[2]
        text = read(t1, String)
        @test startswith(text, "# PDEStudio state file (TOML)")
        toml = P.TOML.parsefile(t1)
        @test toml["meta"] == Dict("format" => "pdestudio-state", "version" => 1)
        @test toml["scene"]["Layout"]["plot_style"] == "lines_1d" && toml["simulation"]["Shared"]["N"] == 24
        @test toml["scene"]["Labels"]["x"] == "space 1e3" && toml["scene"]["Labels"]["component_1"] == " "
        @test toml["simulation"]["Config"]["defaults"] == ["upwind", "lf"] && toml["config"]["Dimensions"]["allowed_dims"] == ["x", "y", "z", "t"]
        @test toml["ui"]["plot_style"]["colors"][1] == ["black", 0.8]
        @test haskey(toml["provenance"], "julia") && haskey(toml["metadata"]["General"], "run_files")
        @test !occursin("julia =", text)            # (an export: every value in TOML's own terms)
        before = studio_of()
        # the CSV of the same state: the same rows
        P.DEFAULT_STATE_FORMAT[] = :csv
        c1 = studio_export("rt3"; formats = [:png])[2]
        P.DEFAULT_STATE_FORMAT[] = :toml
        @test endswith(c1, "rt3.csv")
        strip_time(e) = filter(r -> r[3] != "Timestamp", e)
        @test strip_time(P._state_entries(c1)) == strip_time(P._state_entries(t1))
        # loaded into a new studio: the state as exported (the camera is the exported one, locked), as from the CSV
        from_csv = loaded(c1; window = true)
        from_toml = loaded(t1; window = true)
        @test from_toml == from_csv
        for k in (:ui, :layout, :plot, :exploration, :labels, :value_labels, :config, :dims, :max_params, :resolution)
            @test isequal(getfield(from_toml, k), getfield(before, k))
        end
        @test from_toml.camera == Dict(Symbol(k) => v for (k, v) in P._read_state(t1)[1]["Scene"]["Camera"])
        again = studio_export("rt2"; formats = [:png])
        @test notime(again[2]) == notime(t1)        # (byte for byte, but for the export time)
        reset_plotter!()
    end

    @testset "every UI option: a non-default value reads back with its type, as from the CSV; loads alike" begin
        reset_plotter!(); reset_manager!(); set_sim_config!(mkconfig())
        mutated = toml_set_every_ui_option!()
        @test all(((s, k),) -> !isequal(mutated[(s, k)], P.MASTER_UI_DICT[s][k]) &&
                               typeof(mutated[(s, k)]) === typeof(P.MASTER_UI_DICT[s][k]), keys(mutated))
        @test P.save_params_to_csv("all", tmp, Dict("Save Type" => "test"); format = :toml)
        @test P.save_params_to_csv("all", tmp, Dict("Save Type" => "test"); format = :csv)
        t, c = joinpath(tmp, "all.toml"), joinpath(tmp, "all.csv")
        @test P._read_state(t) == P._read_state(c)  # (parsed values and cell texts)
        @test toml_same_state(t, c) === true        # (and every value with its type)
        @test P._state_entries(t) == P._state_entries(c)
        # every option: the value read from the TOML is the value set, with its type (as val2str writes it)
        pt = first(P._read_state(t))
        @test isempty([(s, k) for ((s, k), v) in mutated
                       if !P._same_typed(pt["UI"][string(s)][string(k)], P._parse_csv_value(val2str(v)))])
        toml = P.TOML.parsefile(t)
        @test toml["ui"]["labels"]["title"] isa String   # (text in TOML's own terms)
        # Vector{Any} of numbers (the axis limits, colour ranges): a native array, the type from the default
        lims = [(s, k) for ((s, k), v) in mutated if v == Any[0.5, 2.0]]
        @test !isempty(lims) && all(((s, k),) -> toml["ui"][string(s)][string(k)] == [0.5, 2.0], lims)
        @test occursin("lims = [0.5, 2.0]", read(t, String))
        @test !haskey(toml, "types")                 # (the defaults give every UI option's type)
        lit = sort!([string(s, ".", k) for (s, d) in toml["ui"] for (k, x) in d if x isa AbstractDict && keys(x) == Set(["julia"])])
        @info "TOML inventory, every UI option set to a non-default value: literals: $(join(lit, ", "))"
        from_toml = loaded(t)
        @test from_toml == loaded(c)
        # the options the loader takes (it refuses values a plot can't be drawn with, in both formats) are as set
        @test isempty([(s, k) for ((s, k), v) in mutated
                       if isnothing(P._invalid_ui_reason(k, v)) && !isequal(from_toml.ui[s][k], v)])
        # exported again from the studio each loaded: the same file (the refused values are the defaults in both)
        @test P.save_params_to_csv("all_t", tmp, Dict("Save Type" => "test"); format = :toml)
        loaded(c)
        @test P.save_params_to_csv("all_c", tmp, Dict("Save Type" => "test"); format = :toml)
        @test read(joinpath(tmp, "all_t.toml")) == read(joinpath(tmp, "all_c.toml"))
    end

    # A hand-written CSV of the format before TOML (spaces after the commas, quoted texts, old scope names, Float32,
    # a dictionary of value names): loads as before, converts losslessly both ways
    old_csv = joinpath(tmp, "hand.csv")
    write(old_csv, """
        Category, Scope, Parameter, Value
        Metadata, Preset, description, "  Hand, written  "
        Scene, Layout, plot_style, :lines_1d
        Scene, Labels, x, " "
        Scene, Labels, upwind, 1e3
        Scene, Value_Labels, N, "Dict{Any, String}(24 => ""coarse"")"
        UI, x_axis, log_scale, true
        UI, labels, title, 1e3
        UI, series, csv_x, <empty>
        UI, plot_style, markers, "[:circle, :rect]"
        Simulation, Shared, cfl, 0.5f0
        Simulation, Shared, N, 24
        Simulation, Shared, sim_func_name, :advection_solver_1d
        Simulation, upwind, scheme, upwind
        Simulation, Config, defaults, Symbol[:upwind]
        Simulation, Config, methods, Symbol[:upwind]
        Config, Dimensions, allowed_dims, "(:x, :t)"
        """)

    @testset "convert_state_file: lossless both ways, old CSVs load unchanged" begin
        # the same values, and the same texts in the rows the loader takes as text (a hand-written cell that isn't the
        # studio's text, `[:circle, :rect]`, is converted as its value)
        t = convert_state_file(old_csv)
        @test t == joinpath(tmp, "hand.toml") && isfile(t)
        @test toml_same_state(old_csv, t) === true
        text = read(t, String)
        @test occursin("cfl = 0.5\n", text) && occursin("cfl = \"Float32\"", text) && occursin("x = \" \"", text)
        @test occursin("log_scale = true", text) && occursin("[ui.x_axis]", text)
        back = convert_state_file(t; dest = joinpath(tmp, "hand_back.csv"))
        @test toml_same_state(back, old_csv) === true
        @test read(convert_state_file(back; dest = joinpath(tmp, "hand2.toml"))) == read(t)   # (back to the same bytes)
        old = loaded(old_csv)
        @test old.labels[:x] == " " && old.labels[:upwind] == "1e3" && old.config[1][:cfl] === 0.5f0
        @test old.ui[:labels][:title] == "1e3" && old.value_labels[:N] == Dict{Any, String}(24 => "coarse")
        new = loaded(t)
        @test isempty([k for k in keys(old) if !isequal(getfield(new, k), getfield(old, k))])
        # every state file the tests above wrote converts both ways without loss
        for f in filter(f -> P._is_state_path(f), readdir(tmp; join = true))
            @test toml_round_trip(f) === true
        end
        # what it refuses
        @test occursin("exists", toml_msg(() -> convert_state_file(old_csv)))
        @test convert_state_file(old_csv; force = true) == t
        @test occursin("is the source", toml_msg(() -> convert_state_file(t; dest = t)))
        @test occursin("no state file", toml_msg(() -> convert_state_file(joinpath(tmp, "a.figure.toml"))))
        @test occursin("must end in .csv or .toml", toml_msg(() -> convert_state_file(t; dest = joinpath(tmp, "x.txt"))))
        @test occursin("not found", toml_msg(() -> convert_state_file(joinpath(tmp, "none.csv"))))
    end

    @testset "malformed files: clear errors, unknown scopes warned about" begin
        reset_plotter!(); reset_manager!()
        load(name, text) = (f = joinpath(tmp, name); write(f, text); toml_msg(() -> P.load_and_apply_csv!(f)))
        @test occursin("no valid TOML", load("bad.toml", "[meta\nformat = "))
        @test occursin("no [meta] table", load("nometa.toml", "[ui.labels]\ntitle = \"x\"\n"))
        @test occursin("format = \"pdestudio-figure\"", load("fmt.toml", "[meta]\nformat = \"pdestudio-figure\"\nversion = 1\n"))
        @test occursin("newer than this PDEStudio", load("v2.toml", "[meta]\nformat = \"pdestudio-state\"\nversion = 2\n"))
        @test occursin("dates", load("date.toml", TOML_META * "[ui.labels]\ntitle = 1979-05-27\n"))
        fig_text = "[figure]\nversion = 1\nwidth = 10\n\n[[panel]]\nid = \"a\"\ncsv = \"a.toml\"\nrow = 1\ncol = 1\n"
        for name in ("page.figure.toml", "page.toml")
            f = joinpath(tmp, name); write(f, fig_text)
            @test_throws ArgumentError toml_quiet(() -> set_sim_config!(f))
            @test occursin("is a figure manifest", toml_msg(() -> set_sim_config!(f))) &&
                  occursin("render_figure", toml_msg(() -> set_sim_config!(f)))
        end
        @test P._is_figure_manifest(joinpath(tmp, "page.toml"))
        @test !P._is_figure_manifest(joinpath(tmp, "hand.toml")) && !P._is_figure_manifest(old_csv)
        w = toml_file(tmp, "warn.toml", "[scene.plot]\nx_axis = \"x\"\n\n[foo.bar]\nk = 1\n\n[ui]\ntitle = \"x\"\n\n[ui.labels]\ntitle = \"ok\"\n")
        @test_logs (:warn, r"outside a scope table") (:warn, r"Unknown scope 'plot'") (:warn, r"Unknown CSV category 'foo'") match_mode = :any P.load_and_apply_csv!(w)
        @test P.manager.ui[:labels][:title] == "ok"
        # a value for a Symbol option given as text is a Symbol; a [types] entry where TOML and the default can't tell
        f = toml_file(tmp, "typed.toml", "[ui.plot_style]\ncolor_map = \"magma\"\nmarkers = [\"rect\", \"circle\"]\n" *
                                         "[scene.Camera]\nlims = [1, 2.5]\n[simulation.Shared]\ns = { julia = \"1//2\" }\n" *
                                         "limiter = \"minmod\"\n[types.scene.Camera]\nlims = \"Tuple{Int64, Float64}\"\n" *
                                         "[types.simulation.Shared]\nlimiter = \"Symbol\"\n")
        parsed = P.parse_csv_to_dict(f)
        @test parsed["UI"]["plot_style"]["color_map"] === :magma && parsed["UI"]["plot_style"]["markers"] == [:rect, :circle]
        @test parsed["Scene"]["Camera"]["lims"] === (1, 2.5) && parsed["Simulation"]["Shared"]["limiter"] === :minmod
        @test parsed["Simulation"]["Shared"]["s"] === 1//2
    end

    @testset "the default format and the extension decide" begin
        fresh_studio!(); P.DEFAULT_STATE_FORMAT[] = :toml
        set_figure_path!(figs)
        launch_plotter(mkconfig()); studio_press!(:run)
        P.DEFAULT_STATE_FORMAT[] = :csv
        @test basename.(studio_export("sel"; formats = [:png])) == ["sel.png", "sel.csv"]
        P.DEFAULT_STATE_FORMAT[] = :toml
        @test basename.(studio_export("sel"; formats = [:png])) == ["sel.png", "sel.toml"]
        @test basename.(studio_export("tab.csv")) == ["tab_data.csv"]    # (a .csv name: the plotted numbers, as before)
        # a name without extension: the default format's file first, the other one if it is the only one
        @test P.find_config_csv("sel") == joinpath(figs, "figures", "sel.toml")
        P.DEFAULT_STATE_FORMAT[] = :csv
        @test P.find_config_csv("sel") == joinpath(figs, "figures", "sel.csv")
        P.DEFAULT_STATE_FORMAT[] = :toml
        mv(joinpath(figs, "figures", "sel.toml"), joinpath(figs, "figures", "sel_moved.toml"))
        @test P.find_config_csv("sel") == joinpath(figs, "figures", "sel.csv")
        @test P.find_config_csv("sel_moved") == joinpath(figs, "figures", "sel_moved.toml")
        @test P.find_config_csv("sel_moved.toml") == joinpath(figs, "figures", "sel_moved.toml")
        P.DEFAULT_STATE_FORMAT[] = :xml
        @test_throws ArgumentError P._default_state_format()
        P.DEFAULT_STATE_FORMAT[] = :toml
        reset_plotter!()
    end

    @testset "presets as TOML: saved, listed with CSV presets, applied, edited" begin
        fresh_studio!(); P.DEFAULT_STATE_FORMAT[] = :toml
        set_sim_config!(mkconfig())
        P.set_ui_opt!(:export, :animation_FPS, 12)
        set_label!(:component_1, "Density")
        @test save_plot_preset("Toml Look"; description = "a look in TOML")
        @test isfile(joinpath(preset_dir(), "toml_look.toml")) && !isfile(joinpath(preset_dir(), "toml_look.csv"))
        P.DEFAULT_STATE_FORMAT[] = :csv
        @test save_plot_preset("Old Look"; description = "a look in CSV")
        P.DEFAULT_STATE_FORMAT[] = :toml
        @test isfile(joinpath(preset_dir(), "old_look.csv"))
        reset_manager!()                                   # (scans the preset folder)
        @test P.manager.presets[:toml_look] == "a look in TOML" && P.manager.presets[:old_look] == "a look in CSV"
        @test P.manager.ui[:export][:animation_FPS] != 12
        @test set_plot_preset!(:toml_look)
        @test P.manager.ui[:export][:animation_FPS] == 12 && P.frontend_key(:component_1) == "Density"
        # a CSV preset saved again stays CSV (no second file of the other format)
        @test save_plot_preset("Old Look"; description = "still CSV")
        @test isfile(joinpath(preset_dir(), "old_look.csv")) && !isfile(joinpath(preset_dir(), "old_look.toml"))
        # the rows of a TOML preset (the preset editor) are the CSV's cells, and are written back as TOML
        rows = P._preset_rows(:visual, :toml_look)
        @test ["UI", "export", "animation_FPS", "12"] in rows
        rows[findfirst(r -> r[3] == "description", rows)][4] = "edited, in TOML"
        rows[findfirst(r -> r[3] == "animation_FPS", rows)][4] = "15"
        @test P._write_preset_rows!(:visual, :toml_look, rows)
        @test P.manager.presets[:toml_look] == "edited, in TOML"
        tt = P.TOML.parsefile(joinpath(preset_dir(), "toml_look.toml"))
        @test tt["ui"]["export"]["animation_FPS"] == 15 && tt["metadata"]["Preset"]["description"] == "edited, in TOML"
        @test filter(startswith("."), readdir(preset_dir())) == String[]   # (no scratch file left)
        # a name with files of both formats means the default format's file
        cp(joinpath(preset_dir(), "old_look.csv"), joinpath(preset_dir(), "toml_look.csv"))
        @test P._preset_file(preset_dir(), :toml_look) == joinpath(preset_dir(), "toml_look.toml")
        # simulation presets
        set_sim_config!(mkconfig())
        @test save_sim_preset("Toml Sim"; description = "physics in TOML")
        @test isfile(joinpath(sim_preset_dir(), "toml_sim.toml"))
        @test P.TOML.parsefile(joinpath(sim_preset_dir(), "toml_sim.toml"))["simulation"]["Shared"]["N"] == 24
        P.manager.active_config.shared[:N] = 99
        set_sim_preset!(:toml_sim)
        @test P.manager.active_config.shared[:N] == 24 && P.manager.sim_presets[:toml_sim] == "physics in TOML"
    end

    @testset "render_figure draws a panel from a state TOML as from its CSV" begin
        fresh_studio!(); P.DEFAULT_STATE_FORMAT[] = :toml
        paper = mktempdir()
        launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
        @test basename(studio_export(joinpath(paper, "lines"); formats = [:png])[2]) == "lines.toml"
        P.DEFAULT_STATE_FORMAT[] = :csv
        @test basename(studio_export(joinpath(paper, "lines_csv"); formats = [:png])[2]) == "lines_csv.csv"
        P.DEFAULT_STATE_FORMAT[] = :toml
        reset_plotter!(); reset_manager!()
        page(name, panel) = (f = joinpath(paper, name * ".figure.toml");
                             write(f, "[figure]\nversion = 1\nunit = \"cm\"\nwidth = 9\n\n[[panel]]\nid = \"a\"\n" *
                                      "csv = \"$panel\"\nrow = 1\ncol = 1\n"); f)
        ft = render_figure(page("from_toml", "lines.toml"); formats = [:png])
        fc = render_figure(page("from_csv", "lines_csv.csv"); formats = [:png])
        @test read(ft[1]) == read(fc[1])
        rep = P.TOML.parsefile(ft[2])
        @test endswith(only(rep["panel"])["csv"], "lines.toml")
        @test_throws ArgumentError P._read_figure(page("bad", "from_csv.figure.toml"))
        @test occursin("no such state CSV (a figure manifest is no panel)", toml_msg(() -> P._read_figure(page("bad", "from_csv.figure.toml"))))
        # the digests read a TOML panel as a CSV one: the font file it names is fingerprinted and verified
        launch_plotter(test_heat_1d(); style = :lines); studio_press!(:run)
        font = joinpath(paper, "panel-font.ttf"); cp(P.Makie.assetpath("fonts", "DejaVuSans.ttf"), font)
        studio_option!(:axis_general, :font, font)
        @test basename(studio_export(joinpath(paper, "fonted"); formats = [:png])[2]) == "fonted.toml"
        reset_plotter!(); reset_manager!()
        @test P._csv_font_files(joinpath(paper, "fonted.toml")) == [font]
        fm = page("font", "fonted.toml")
        rep = P.TOML.parsefile(render_figure(fm; formats = [:png], digests = true)[end])
        @test only(filter(e -> e["role"] == "font", rep["digests"]["file"]))["path"] == font
        @test verify_figure(fm).ok
        cp(P.Makie.assetpath("fonts", "NotoSans-Bold.ttf"), font; force = true)
        @test only(verify_figure(fm).drift).role == "font"
    end
    fresh_studio!()
end

# The TOML codec value by value (plan 2026-12-26 §4/§5): every type the studio writes reads back with its type, as
# from the CSV of the same rows: native values, a `[types]` table where TOML's own type and the default don't say it,
# literals only for values without a native form. (Every UI option: "State files as TOML" above.)
ingroup("rendering") && @testset "TOML values: every type, typed table (headless)" begin
    fresh_studio!()
    P = PDEStudio
    tmp = mktempdir()
    same = P._same_typed
    # a table the codec wrote for a value TOML can't hold; tags of the development version (never written)
    isliteral(x) = x isa AbstractDict && length(x) == 1 && only(keys(x)) == "julia"
    istag(x) = x isa AbstractDict && length(x) == 1 && only(keys(x)) in ("symbol", "tuple")
    anytag(x) = istag(x) || (x isa AbstractDict && any(anytag, values(x))) || (x isa AbstractVector && any(anytag, x))
    typetable(toml, cat, scope) = get(get(get(toml, "types", Dict()), cat, Dict()), scope, Dict{String, Any}())
    # the rows of parameter values as the studio writes them (objects as `Object` rows) in a TOML and a CSV
    category(v) = P._csv_object(v) ? "Object" : "Simulation"
    function write_both(name, rows_of)
        rows = P._CSVRows()
        rows_of(rows)
        t, c = joinpath(tmp, name * ".toml"), joinpath(tmp, name * ".csv")
        P._write_rows(c, rows)
        P._write_rows(t, rows)
        return t, c
    end
    # Forms in a file: native values, [types] entries, literals and tags (for the inventory lines)
    function inventory(file)
        toml = P.TOML.parsefile(file)
        n = Dict(:native => 0, :types => 0, :julia => 0, :tags => 0)
        walk(x) = isliteral(x) ? (n[:julia] += 1) : istag(x) ? (n[:tags] += 1) : (n[:native] += 1)
        for (top, t) in toml, (k, sub) in t
            top == "meta" && continue
            top == "types" && (n[:types] += sum(s -> s isa AbstractDict ? length(s) : 1, values(sub); init = 0); continue)
            top == "provenance" ? foreach(s -> foreach(walk, values(s)), values(sub)) :
                                  sub isa AbstractDict && foreach(walk, values(sub))
        end
        return n
    end

    # §1.2: one parameter value of every kind (the list of plans/2026-12-26-t47-probes/probe.jl)
    vals = Any[1, 1.5, -0.0, NaN, Inf, -Inf, 1f0, 1.5f0, Float16(0.5), 1//2, big"1.5", big(2)^70, Int32(3), UInt8(3),
               UInt64(2)^63, Int128(2)^70, 2^53 + 1, 1e22, 0.1, 1 + 2im, true, :abs, "text", "1e3", "", " pad ",
               "Float64", "nothing", "true", ":sym", "[1, 2]", nothing, missing, (1, 2.5), (:a, 1), (1,), (), [1, 2],
               [1.0, 2.0], Float32[1, 2], Any[1, 2.0], Any[], Float64[], Symbol[], String[], Int[], [:a, :b], ["a", "b"],
               [(1, 2), (3, 4)], [[1, 2], [3]], [1 2; 3 4], 1:10, 0:0.1:1, Dict("a" => 1), Dict(:a => 1), Dict(1 => "x"),
               Dict{Any, String}(24 => "coarse"), Dict{String, Any}("a" => Any[1, :dot]), (a = 1, b = 2.0), 'c', Float64,
               Val(:x), :a => 1, [nothing, 1], (nothing, 1.0), π, 1.0e-12, 3.0f-5, UInt(7)]
    # (typemax(Int64) is below)
    scopes = ("Shared", "upwind", "Sweep")
    key(i) = "p" * lpad(i, 2, '0')
    keyof(v) = key(findfirst(w -> isequal(w, v) && typeof(w) === typeof(v), vals))

    @testset "text rows are strings: labels, text options, metadata" begin
        reset_manager!()
        set_label!(:x, "24"); set_label!(:y, "true"); set_label!(:t, "1e3")
        P.set_ui_opt!(:labels, :title, "24")
        @test P.save_params_to_csv("texts", tmp, Dict("Save Type" => "test", "note" => "1.5"); format = :toml)
        toml = P.TOML.parsefile(joinpath(tmp, "texts.toml"))
        @test toml["scene"]["Labels"]["t"] == "1e3" && toml["scene"]["Labels"]["x"] == "24" && toml["scene"]["Labels"]["y"] == "true"
        @test toml["ui"]["labels"]["title"] == "24" && toml["metadata"]["General"]["note"] == "1.5"
        reset_manager!(); toml_quiet(() -> P.load_and_apply_csv!(joinpath(tmp, "texts.toml")))
        @test P.manager.labels[:x] == "24" && P.manager.labels[:y] == "true" && P.manager.ui[:labels][:title] == "24"
    end

    @testset "every kind of parameter value in Shared, a method and Sweep: as given, as from the CSV where its cell keeps it" begin
        t, c = write_both("params", rows -> for s in scopes, (i, v) in enumerate(vals)
                                               P._add_param_row!(rows, category(v), s, key(i), v)
                                           end)
        pt, pc = first(P._read_state(t)), first(P._read_state(c))
        @test keys(pt) == keys(pc) && all(c -> keys(pt[c]) == keys(pc[c]), keys(pt))
        # (the CSV cell loses the type of narrower integers, UInt64, ranges, BigInt and BigFloat; TOML keeps the value
        # itself where it can, review finding 5: all but BigInt, an Int128 then, and BigFloat, a Float64 as in the CSV)
        lossy_csv(v) = v isa Union{Int8, Int16, Int32, UInt8, UInt16, UInt32, UInt64, BigInt, BigFloat, AbstractRange,
                                   NamedTuple}
        lossy_toml(v) = v isa Union{BigInt, BigFloat}
        function as_expected(s, v, a, b)
            (lossy_csv(v) && !lossy_toml(v) && category(v) == "Simulation") || return same(a, b)
            return same(a, v) && !same(b, v)
        end
        @test isempty([(s, v, pt[category(v)][s][key(i)], pc[category(v)][s][key(i)]) for s in scopes for (i, v) in enumerate(vals)
                       if !as_expected(s, v, pt[category(v)][s][key(i)], pc[category(v)][s][key(i)])])
        # and as given, where TOML keeps the type (not: BigInt, BigFloat, Object texts)
        @test isempty([(v, pt["Simulation"]["Shared"][key(i)]) for (i, v) in enumerate(vals)
                       if !lossy_toml(v) && category(v) != "Object" && !same(pt["Simulation"]["Shared"][key(i)], v)])
        toml = P.TOML.parsefile(t)
        # §1.2/§4, column "Proposed": native values; the type in [types.simulation.<scope>] where TOML's own isn't it
        expect = Any[:abs => ("abs", "Symbol"), (1, 2.5) => ([1, 2.5], "Tuple{Int64, Float64}"),
                     [:a, :b] => (["a", "b"], "Vector{Symbol}"), Float64[] => ([], "Vector{Float64}"),
                     1.5f0 => (1.5, "Float32"), Float16(0.5) => (0.5, "Float16"), 3.0f-5 => (3.0e-5, "Float32"),
                     Float32[1, 2] => ([1.0, 2.0], "Vector{Float32}"), Symbol[] => ([], "Vector{Symbol}"),
                     Dict{Any, String}(24 => "coarse") => ([[24, "coarse"]], "Dict{Any, String}"),
                     Dict(1 => "x") => ([[1, "x"]], "Dict{Int64, String}"),
                     Dict(:a => 1) => (Dict("a" => 1), "Dict{Symbol, Int64}")]
        @test isempty([(s, v) for s in scopes for (v, (x, ty)) in expect
                       if !(isequal(toml["simulation"][s][keyof(v)], x) && get(typetable(toml, "simulation", s), keyof(v), nothing) == ty)])
        # what TOML holds as it is: no entry, no literal
        @test isempty([v for v in Any[1, 1.5, -0.0, true, "text", "1e3", "", [1, 2], [1.0, 2.0], ["a", "b"], [[1, 2], [3]]]
                       if haskey(typetable(toml, "simulation", "Shared"), keyof(v)) || isliteral(toml["simulation"]["Shared"][keyof(v)])])
        # no native form: one literal, which carries its own type (a range too: its CSV cell is a vector, the literal
        # keeps the range)
        @test isempty([v for v in Any[1//2, 1 + 2im, π, 'c', Float64, Val(:x), :a => 1, [1 2; 3 4], nothing, missing,
                                      big(2)^70, Int128(2)^70, UInt64(2)^63, 1:10]
                       if !isliteral(toml[category(v) == "Object" ? "object" : "simulation"]["Shared"][keyof(v)])])
        @test !anytag(toml["simulation"])     # (no { symbol = … } and { tuple = … } any more)
        @info "TOML inventory, the parameter table ($(length(vals)) values × $(length(scopes)) scopes): $(inventory(t))"
    end

    @testset "integers at the edges of Int64, by hand in hex; NaN, ±Inf, -0.0" begin
        for v in (typemax(Int64), typemin(Int64), 2^53 + 1)
            t, _ = write_both("int_$v", rows -> P._add_param_row!(rows, "Simulation", "Shared", "n", v))
            @test same(toml_shared(t)["n"], v) && P.TOML.parsefile(t)["simulation"]["Shared"]["n"] == v
        end
        # Julia's TOML reads typemax(Int64) as an Int128 and hex integers as UInt64: TOML integers, Int64 values
        f = toml_file(tmp, "hand_ints.toml", "[simulation.Shared]\nmask = 0xff\nbig = 9223372036854775807\nsmall = -9223372036854775808\n")
        @test toml_shared(f)["mask"] === 255 && toml_shared(f)["big"] === typemax(Int64) && toml_shared(f)["small"] === typemin(Int64)
        # an integer TOML can't take as Int64 names its type
        m = toml_msg(() -> P._read_state(toml_file(tmp, "hand_ints.toml", "[simulation.Shared]\nhuge = 9223372036854775808\n")))
        @test occursin("huge", m) && occursin("Int128", m) && !occursin("dates", m)
        # floats TOML has (nan, inf, -0.0) are written natively and read back identically
        specials = (NaN, Inf, -Inf, -0.0, 0.0, 5e-324, floatmax(Float64), 1.0e-12)
        t, c = write_both("specials", rows -> for (i, v) in enumerate(specials)
                                                P._add_param_row!(rows, "Simulation", "Shared", key(i), v)
                                            end)
        toml, pt = P.TOML.parsefile(t), toml_shared(t)
        @test all(i -> toml["simulation"]["Shared"][key(i)] === specials[i] && pt[key(i)] === specials[i], eachindex(specials))
        @test occursin("p01 = nan", read(t, String)) && occursin("p03 = -inf", read(t, String))
    end

    @testset "10^4 random Float32 and every Float16: the shortest decimal in the file, the value back ===" begin
        # (deterministic bit patterns, every exponent and sign; no Random in the test environment)
        f32 = filter(isfinite, [reinterpret(Float32, UInt32(hash(i, UInt(49)) & 0xffffffff)) for i in 1:11_000])[1:10^4]
        f16 = filter(isfinite, reinterpret.(Float16, 0x0000:0xffff))
        for (name, xs) in ("f32" => f32, "f16" => f16)
            t, _ = write_both(name, rows -> for (i, x) in enumerate(xs)
                                              P._add_param_row!(rows, "Simulation", "Shared", "x$i", x)
                                          end)
            sh = toml_shared(t)
            @test all(i -> sh["x$i"] === xs[i], eachindex(xs))
            file = P.TOML.parsefile(t)["simulation"]["Shared"]
            # (the shortest decimal of the Float32/Float16, read as Float64: narrowed, the same number)
            @test all(i -> file["x$i"] === parse(Float64, string(xs[i])), eachindex(xs))
            types = typetable(P.TOML.parsefile(t), "simulation", "Shared")
            @test length(types) == length(xs) && all(==(string(eltype(xs))), values(types))
        end
    end

    @testset "an export of the advection example: native values; [types] only for what TOML can't say" begin
        P.DEFAULT_STATE_FORMAT[] = :toml
        set_figure_path!(mktempdir())
        cfg(extra...) = SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :sim_func_name => :advection_solver_1d, extra...),
                                         create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                            :lf => create_param_dict(:scheme => "lax_friedrichs")),
                                         [:upwind, :lf]; reference = :exact_advection_factory)
        launch_plotter(cfg()); studio_press!(:run)
        t = studio_export("adv"; formats = [:png])[2]
        @test !occursin("{ julia", read(t, String)) && !haskey(P.TOML.parsefile(t), "types")
        @info "TOML inventory, an export of the advection example: $(inventory(t))"
        reset_plotter!()
        launch_plotter(cfg(:cfl => 0.5f0, :limiter => :minmod)); studio_press!(:run)
        t = studio_export("adv32"; formats = [:png])[2]
        text, toml = read(t, String), P.TOML.parsefile(t)
        @test !occursin("{ julia = \"0.5f0\" }", text)
        @test toml["simulation"]["Shared"]["cfl"] === 0.5 && toml["simulation"]["Shared"]["limiter"] == "minmod"
        @test get(toml, "types", nothing) == Dict("simulation" => Dict("Shared" => Dict("cfl" => "Float32", "limiter" => "Symbol")))
        @test toml_shared(t)["cfl"] === 0.5f0 && toml_shared(t)["limiter"] === :minmod
        @info "TOML inventory, the same with cfl = 0.5f0, limiter = :minmod: $(inventory(t))"
        reset_plotter!()
    end

    @testset "CSV <-> TOML: every file of the testset, values and types both ways, converted twice = once" begin
        # (not the hand-written integers: one of them doesn't fit an Int64; not the TOML of every parameter value: it
        # holds values a CSV cell can't hold with their type, which the converter refuses)
        @test occursin(r"reads back from params\.csv as .*; nothing was written",
                       toml_msg(() -> convert_state_file(joinpath(tmp, "params.toml"); dest = joinpath(mktempdir(), "params.csv"))))
        files = filter(f -> P._is_state_path(f) && !occursin("hand_ints", f) && basename(f) != "params.toml",
                       readdir(tmp; join = true))
        @test length(files) >= 10
        for f in files
            @test toml_round_trip(f) === true
        end
    end
    fresh_studio!()
end

# Hand-edited state TOML files (plan 2026-12-26 §4 "Strictness", §5 W3): what a hand edit gets, with the exact message
# where it is refused, and the converter's check of the file it writes.
ingroup("rendering") && @testset "TOML hand-edited files: exact messages, converter check (headless)" begin
    fresh_studio!()
    P = PDEStudio
    tmp = mktempdir()
    file(name, text) = toml_file(tmp, name, text)
    read_msg(name, text) = toml_msg(() -> P._read_state(file(name, text)))

    @testset "the example of the docs (File Operations, Values) reads as its comments say" begin
        doc = read(joinpath(pkgdir(PDEStudio), "docs", "src", "file_ops.md"), String)
        i = findfirst("**Values.**", doc)
        example = match(r"```toml\n(.*?)```"s, doc, last(i)).captures[1]
        @test occursin("[types.simulation.Shared]", example)
        p = first(P._read_state(file("doc.toml", example)))
        @test p["Scene"]["Labels"]["N"] == 24 && last(P._read_state(joinpath(tmp, "doc.toml")))["Scene"]["Labels"]["N"] == "24"
        @test p["Scene"]["Value_Labels"]["N"] == Dict{Any, String}(24 => "coarse", 48 => "fine")
        @test p["UI"]["plot_style"]["color_map"] === :viridis && p["UI"]["plot_style"]["colors"] == Any[(:black, 0.8), :blue]
        @test p["UI"]["y_axis_1d"]["lims"] == Any[0.5, 2.0] && p["UI"]["y_axis_1d"]["lims"] isa Vector{Any}
        sh = p["Simulation"]["Shared"]
        @test sh["N"] === 24 && sh["cfl"] === 0.1f0 && sh["limiter"] === :minmod && sh["stencil"] === (1, 2.5)
        @test sh["tags"] == Symbol[] && sh["tags"] isa Vector{Symbol} && sh["ratio"] === 1//2
        @test p["Simulation"]["Sweep"]["scheme"] == [:upwind, :lf] && p["Simulation"]["Sweep"]["scheme"] isa Vector{Symbol}
        # (and the studio writes it back as it is, but for the header and the order of the tables)
        rows = P._entries_to_rows(P._state_entries(joinpath(tmp, "doc.toml")))
        again = P.TOML.parsefile(P._write_rows(joinpath(tmp, "doc_again.toml"), rows))
        @test delete!(again, "meta") == delete!(P.TOML.parsefile(joinpath(tmp, "doc.toml")), "meta")
    end

    @testset "[types]: dangling, renamed, unknown, misplaced entries and values that don't fit" begin
        f = file("dangling.toml", "[simulation.Shared]\ncfl = 0.5\n[types.simulation.Shared]\nCFL = \"Float32\"\n")
        @test toml_msg(() -> P._read_state(f)) == "dangling.toml: [types.simulation.Shared] CFL names no value (there is no " *
                                                  "CFL in [simulation.Shared]): remove the entry, or rename it with its value"
        @test toml_msg(() -> set_sim_config!(f)) == toml_msg(() -> P._read_state(f))   # (the loader's message is the same)
        hint = "(e.g. \"Float32\", \"Symbol\", \"Vector{Symbol}\", \"Tuple{Int64, Float64}\")"
        # (file name, contents, the exact message)
        cases = [("fast.toml", "[simulation.Shared]\ncfl = \"fast\"\n[types.simulation.Shared]\ncfl = \"Float32\"\n",
                  "[simulation.Shared] cfl: \"fast\" doesn't fit the type Float32"),
                 ("half.toml", "[simulation.Shared]\nN = 1.5\n[types.simulation.Shared]\nN = \"Int64\"\n",
                  "[simulation.Shared] N: 1.5 doesn't fit the type Int64"),
                 ("pairs.toml", "[scene.Value_Labels]\nN = [[24, \"coarse\"], [48]]\n",
                  "[scene.Value_Labels] N: Any[Any[24, \"coarse\"], [48]] doesn't fit the type Dict{Any, String}"),
                 ("f33.toml", "[simulation.Shared]\ncfl = 0.5\n[types.simulation.Shared]\ncfl = \"Float33\"\n",
                  "[simulation.Shared] cfl: its [types] entry \"Float33\" is no type name this reads $hint"),
                 ("num.toml", "[simulation.Shared]\ncfl = 0.5\n[types.simulation.Shared]\ncfl = 32\n",
                  "[simulation.Shared] cfl: its [types] entry must be a type name in quotes, e.g. \"Float32\""),
                 ("textrow.toml", "[scene.Labels]\nN = \"24\"\n[types.scene.Labels]\nN = \"Int64\"\n",
                  "[scene.Labels] N: this row is text; remove its [types] entry"),
                 ("lit.toml", "[simulation.Shared]\nr = { julia = \"1//2\" }\n[types.simulation.Shared]\nr = \"Rational{Int64}\"\n",
                  "[simulation.Shared] r: a literal { julia = … } names its own type; remove its [types] entry")]
        for (name, text, expected) in cases
            @test read_msg(name, text) == "$name: $expected"
        end
        # (a type name is parsed, never run)
        victim = joinpath(tmp, "victim.txt"); write(victim, "x")
        @test startswith(read_msg("code.toml", "[simulation.Shared]\ncfl = 0.5\n[types.simulation.Shared]\n" *
                                               "cfl = 'rm($(repr(victim)))'\n"),
                         "code.toml: [simulation.Shared] cfl: its [types] entry ") && isfile(victim)
        # the commonest hand edit: an integer where the type is a float
        @test toml_shared(file("int.toml", "[simulation.Shared]\ncfl = 1\n[types.simulation.Shared]\ncfl = \"Float32\"\n"))["cfl"] === 1.0f0
        # an entry that disagrees with the option's default wins
        f = file("ui.toml", "[ui.export]\nanimation_FPS = 12\n[types.ui.export]\nanimation_FPS = \"Float64\"\n")
        @test first(P._read_state(f))["UI"]["export"]["animation_FPS"] === 12.0
    end

    @testset "an export edited by hand: a key renamed, the [types] table deleted, a type added" begin
        P.DEFAULT_STATE_FORMAT[] = :toml
        set_figure_path!(mktempdir())
        cfg = SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5f0, :limiter => :minmod,
                                                 :sim_func_name => :advection_solver_1d),
                               create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                  :lf => create_param_dict(:scheme => "lax_friedrichs")),
                               [:upwind, :lf]; reference = :exact_advection_factory)
        launch_plotter(cfg); studio_press!(:run)
        t = studio_export("hand"; formats = [:png])[2]
        reset_plotter!()
        text = read(t, String)
        @test occursin("\n[types.simulation.Shared]\ncfl = \"Float32\"\nlimiter = \"Symbol\"\n", text)
        # the key renamed in its table only: the old [types] entry is dangling
        renamed = joinpath(tmp, "renamed.toml")
        write(renamed, replace(text, "\nlimiter = \"minmod\"\n" => "\nslope_limiter = \"minmod\"\n"))
        @test toml_msg(() -> set_sim_config!(renamed)) ==
              "renamed.toml: [types.simulation.Shared] limiter names no value (there is no limiter in " *
              "[simulation.Shared]): remove the entry, or rename it with its value"
        # renamed with its entry: loads under the new name
        write(renamed, replace(text, "\nlimiter = \"minmod\"\n" => "\nslope_limiter = \"minmod\"\n",
                               "\nlimiter = \"Symbol\"\n" => "\nslope_limiter = \"Symbol\"\n"))
        @test toml_shared(renamed)["slope_limiter"] === :minmod && !haskey(toml_shared(renamed), "limiter")
        # [types] deleted: the file loads; what only the table said is TOML's own type (docs: a Symbol becomes text,
        # a Float32 a Float64)
        untyped = joinpath(tmp, "untyped.toml")
        write(untyped, first(split(text, "\n[types.")))
        @test toml_shared(untyped)["limiter"] == "minmod" && toml_shared(untyped)["cfl"] === 0.5
        toml_quiet(() -> set_sim_config!(untyped))
        @test P.manager.active_config.shared[:limiter] == "minmod" && P.manager.active_config.shared[:cfl] === 0.5
        # a hand-written simulation string without [types] stays text, also when it looks like a literal
        sh = toml_shared(file("strings.toml", "[simulation.Shared]\nlimiter = \"minmod\"\nfoo = \"1e3\"\nbar = \":sym\"\n"))
        @test sh["limiter"] === "minmod" && sh["foo"] === "1e3" && sh["bar"] === ":sym"
        # a type added by hand
        sh = toml_shared(file("typed.toml", "[simulation.Shared]\nscheme = [\"upwind\", \"lf\"]\nstencil = [1, 2.5]\n" *
                                            "[types.simulation.Shared]\nscheme = \"Vector{Symbol}\"\nstencil = \"Tuple{Int64, Float64}\"\n"))
        @test sh["scheme"] == [:upwind, :lf] && sh["scheme"] isa Vector{Symbol} && sh["stencil"] === (1, 2.5)
        reset_plotter!()
    end

    @testset "old tags { symbol }, { tuple }: re-export" begin
        dev = "is a form of a development version of this format: re-export the file, or convert it to CSV with " *
              "that version"
        # (a UI option, a parameter, a row without template, nested in an array)
        for (name, text, where_) in (("oldsym.toml", "[ui.y_axis_1d]\nlog_floor = { symbol = \"x\" }\n", "[ui.y_axis_1d] log_floor: { symbol"),
                                     ("oldsim.toml", "[simulation.Shared]\nlimiter = { symbol = \"minmod\" }\n", "[simulation.Shared] limiter: { symbol"),
                                     ("oldtuple.toml", "[scene.Camera]\nlims = { tuple = [1, 2.5] }\n", "[scene.Camera] lims: { tuple"),
                                     ("oldsweep.toml", "[simulation.Sweep]\nscheme = [{ symbol = \"a\" }, { symbol = \"b\" }]\n", "[simulation.Sweep] scheme: { symbol"))
            @test read_msg(name, text) == "$name: $where_ = … } $dev"
        end
        @test toml_msg(() -> set_sim_config!(joinpath(tmp, "oldsym.toml"))) == toml_msg(() -> P._read_state(joinpath(tmp, "oldsym.toml")))
        # a dictionary parameter that happens to have the one key `symbol` is written with its type and reads back
        rows = P._CSVRows()
        P._add_param_row!(rows, "Simulation", "Shared", "d", Dict{String, Any}("symbol" => "x"))
        t = P._write_rows(joinpath(tmp, "realdict.toml"), rows)
        @test P.TOML.parsefile(t)["types"]["simulation"]["Shared"]["d"] == "Dict{String, Any}"
        @test toml_shared(t)["d"] == Dict{String, Any}("symbol" => "x")
    end

    @testset "Value_Labels pairs and labels edited by hand" begin
        reset_manager!()
        f = file("labels.toml", "[scene.Labels]\nN = \"24\"\nupwind = 1e3\nlf = true\n" *
                                "[scene.Value_Labels]\nN = [[24, \"coarse\"], [48, \"fine\"], [96, \"finest\"]]\n")
        parsed, raw = P._read_state(f)
        @test parsed["Scene"]["Value_Labels"]["N"] == Dict{Any, String}(24 => "coarse", 48 => "fine", 96 => "finest")
        @test parsed["Scene"]["Value_Labels"]["N"] isa Dict{Any, String} && raw["Scene"]["Labels"]["N"] == "24"
        toml_quiet(() -> P.load_and_apply_csv!(f))
        @test P.manager.value_labels[:N] == Dict{Any, String}(24 => "coarse", 48 => "fine", 96 => "finest")
        @test P.manager.labels[:N] == "24" && P.manager.labels[:upwind] == "1000.0" && P.manager.labels[:lf] == "true"
        # written again: the label a string, the pairs sorted
        @test P.save_params_to_csv("labels_again", tmp, Dict("Save Type" => "test"); format = :toml)
        again = read(joinpath(tmp, "labels_again.toml"), String)
        @test occursin("\nN = \"24\"\n", again) && occursin("\nN = [[24, \"coarse\"], [48, \"fine\"], [96, \"finest\"]]\n", again)
    end

    @testset "convert_state_file checks the file it writes" begin
        # the hand-edited files above convert to CSV and back with the same values (types included) and texts
        for name in ("int.toml", "strings.toml", "typed.toml", "labels.toml", "untyped.toml", "realdict.toml")
            @test toml_round_trip(joinpath(tmp, name)) === true
        end
        # a value the CSV can't hold in that row (a UI row is written with val2str, which drops Float32's type):
        # nothing is written, the error names the row
        f = file("f32ui.toml", "[ui.y_axis_1d]\nlog_floor = 0.5\n[types.ui.y_axis_1d]\nlog_floor = \"Float32\"\n")
        dest = joinpath(tmp, "f32ui.csv")
        @test toml_msg(() -> convert_state_file(f)) ==
              "convert_state_file: the row UI, y_axis_1d, log_floor reads back from f32ui.csv as 0.5, not 0.5f0 as in " *
              "f32ui.toml; nothing was written (please report this)"
        @test !isfile(dest) && filter(startswith("."), readdir(tmp)) == String[]
        # an existing dest is kept when the check fails (force = true)
        write(dest, "old")
        @test startswith(toml_msg(() -> convert_state_file(f; force = true)), "convert_state_file: the row UI, y_axis_1d")
        @test read(dest, String) == "old"
        # the check itself: a value of another type, a text that differs, a missing row
        a = file("a.toml", "[simulation.Shared]\ncfl = 0.5\nN = 24\n[scene.Labels]\nx = \"space\"\n" *
                           "[types.simulation.Shared]\ncfl = \"Float32\"\n")
        b = joinpath(tmp, "b.csv")
        rest = " as in a.toml; nothing was written (please report this)"
        for (rows, expected) in (("cfl,0.5\nSimulation,Shared,N,24\nScene,Labels,x,space", "Simulation, Shared, cfl reads back from b.csv as 0.5, not 0.5f0"),
                                 ("cfl,0.5f0\nSimulation,Shared,N,24\nScene,Labels,x,time", "Scene, Labels, x reads back from b.csv as \"time\", not \"space\""),
                                 ("cfl,0.5f0\nScene,Labels,x,space", "Simulation, Shared, N reads back from b.csv as nothing (no such row), not 24"),
                                 ("cfl,0.5f0\nSimulation,Shared,N,24\nScene,Labels,x,space", nothing))
            write(b, "Category,Scope,Parameter,Value\nSimulation,Shared," * rows * "\n")
            @test toml_same_state(a, b) == (isnothing(expected) ? true : "convert_state_file: the row " * expected * rest)
        end
    end
    fresh_studio!()
end

# Fixes of the TOML codec review (pdestudiodev-T53, plans/2026-12-26-toml-review.md, findings 1-13 and the font
# lookup): no state writer replaces a folder, link or unrelated TOML; types survive conversion, editing and export
# recursively; ambiguous hand edits are refused. The expected values are checked independently of the codec (types
# with `typeof`/`===`; `_same_typed` itself in 3).
ingroup("rendering") && @testset "TOML review fixes: safe writes, nested types, ambiguous input (headless)" begin
    fresh_studio!()
    P = PDEStudio
    P.DEFAULT_STATE_FORMAT[] = :toml
    tmp = mktempdir()
    hdr = "Category,Scope,Parameter,Value\n"
    tfile(name, text) = toml_file(tmp, name, text)
    same = P._same_typed

    @testset "1: the converter and the preset writer never delete a folder or a link" begin
        d = mktempdir()
        csv = joinpath(d, "data.csv"); write(csv, hdr * "Simulation,Shared,v,1\n")
        target = joinpath(d, "data.toml")
        mkdir(target); write(joinpath(target, "marker"), "keep")
        for force in (false, true)
            @test occursin("is a folder or another file that isn't a regular file; a state file never replaces one",
                           toml_msg(() -> convert_state_file(csv; force)))
            @test isdir(target) && read(joinpath(target, "marker"), String) == "keep"
        end
        rm(target; recursive = true)
        other = joinpath(d, "other.txt"); write(other, "keep")
        symlink(other, target)
        for force in (false, true)
            @test occursin("is a symbolic link", toml_msg(() -> convert_state_file(csv; force)))
            @test islink(target) && read(other, String) == "keep"
        end
        rm(target)
        @test convert_state_file(csv) == target && isfile(target) && toml_shared(target)["v"] === 1
        write(csv, hdr * "Simulation,Shared,v,2\n")
        @test occursin("exists; pass force = true", toml_msg(() -> convert_state_file(csv)))
        @test toml_shared(target)["v"] === 1                       # (not replaced without force)
        @test convert_state_file(csv; force = true) == target && toml_shared(target)["v"] === 2
        @test filter(startswith("."), readdir(d)) == String[]     # (no scratch folder left)
        # the publication itself refuses an existing file without force (one that appeared after the first check)
        w = joinpath(mktempdir(d), "w.toml"); write(w, "new")
        late = joinpath(d, "late.toml"); write(late, TOML_META)
        @test occursin("exists", toml_msg(() -> P._publish_state_file!(w, late; force = false)))
        @test read(late, String) == TOML_META && isfile(w)
        # a preset file that is a link is not replaced by the preset editor
        mkpath(P.preset_dir())
        elsewhere = joinpath(d, "look_elsewhere.toml"); write(elsewhere, TOML_META * "[ui.hud]\nshow_hud = true\n")
        symlink(elsewhere, joinpath(P.preset_dir(), "linked.toml"))
        rows = P._preset_rows(:visual, :linked)
        @test occursin("is a symbolic link", toml_msg(() -> P._write_preset_rows!(:visual, :linked, rows)))
        @test islink(joinpath(P.preset_dir(), "linked.toml")) && read(elsewhere, String) == TOML_META * "[ui.hud]\nshow_hud = true\n"
        rm(joinpath(P.preset_dir(), "linked.toml"))
    end

    @testset "2: *.figure.toml and unrelated TOML files are never written over" begin
        d = mktempdir()
        manifest = joinpath(d, "paper.figure.toml")
        mtext = "[figure]\nversion = 1\n"
        write(manifest, mtext)
        rows = P._CSVRows(); P.add_row!(rows, "Scene", "Labels", "x", "space")
        @test occursin("a name ending in .figure.toml is a figure manifest's", toml_msg(() -> P._write_rows(manifest, rows)))
        @test occursin("a name ending in .figure.toml", toml_msg(() -> P._write_rows(joinpath(d, "new.figure.toml"), rows)))
        @test !ispath(joinpath(d, "new.figure.toml"))
        unrelated = joinpath(d, "Project.toml"); write(unrelated, "name = \"X\"\n")
        @test occursin("exists and is no state file of the studio", toml_msg(() -> P._write_rows(unrelated, rows)))
        manifest2 = joinpath(d, "panel.toml"); write(manifest2, mtext)   # (a manifest by its content)
        @test occursin(": a figure manifest)", toml_msg(() -> P._write_rows(manifest2, rows)))
        @test read(unrelated, String) == "name = \"X\"\n" && read(manifest2, String) == mtext
        # a state file is replaced as before
        state = joinpath(d, "state.toml"); P._write_rows(state, rows)
        P.add_row!(rows, "Scene", "Labels", "y", "height")
        @test P._write_rows(state, rows) == state && first(P._read_state(state))["Scene"]["Labels"]["y"] == "height"
        # presets of such a name are not saved
        @test toml_quiet(() -> save_plot_preset("paper.figure")) == false
        @test !ispath(joinpath(P.preset_dir(), "paper.figure.toml")) && !haskey(P.manager.presets, Symbol("paper.figure"))
        # an export: refused before any of its files is written, the manifest unchanged
        launch_plotter(SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                                        create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind];
                                        reference = :exact_advection_factory))
        studio_press!(:run)
        studio_set!(:plot_style => :lines)
        @test_throws ErrorException toml_quiet(() -> studio_export(joinpath(d, "paper.figure.png")))
        @test occursin("the state file can't be written", toml_msg(() -> studio_export(joinpath(d, "paper.figure.png"))))
        @test read(manifest, String) == mtext && !ispath(joinpath(d, "paper.figure.png"))
        @test_throws ErrorException toml_quiet(() -> studio_export(joinpath(d, "Project.png")))
        @test read(unrelated, String) == "name = \"X\"\n" && !ispath(joinpath(d, "Project.png"))
        @test basename.(toml_quiet(() -> studio_export(joinpath(d, "paper.png")))) == ["paper.png", "paper.toml"]
        @test P._is_state_toml(P.TOML.parsefile(joinpath(d, "paper.toml")))
        reset_plotter!()
    end

    @testset "3: element types under Any survive conversion; the check compares them recursively" begin
        d = mktempdir()
        csv = joinpath(d, "data.csv")
        write(csv, hdr * "Simulation,Shared,v,Any[0xff]\nSimulation,Shared,w,Any[UInt64(9007199254740993)]\n" *
                   "Simulation,Shared,t,\"Any[(Int32(1), 2.0f0)]\"\n")
        @test typeof(toml_shared(csv)["v"][1]) === UInt8   # (what the CSV holds)
        toml = convert_state_file(csv)
        v, w, t = toml_shared(toml)["v"], toml_shared(toml)["w"], toml_shared(toml)["t"]
        @test v isa Vector{Any} && typeof(v[1]) === UInt8 && v[1] == 0xff
        @test w isa Vector{Any} && w[1] === UInt64(9007199254740993)
        @test t isa Vector{Any} && t[1] === (Int32(1), 2.0f0)
        back = convert_state_file(toml; dest = joinpath(d, "back.csv"))
        @test typeof(toml_shared(back)["v"][1]) === UInt8 && toml_shared(back)["w"][1] === UInt64(9007199254740993)
        # the codec's comparison (also the tests' one) sees nested types, signed zeros and key types
        @test !same(Any[0xff], Any[255]) && !same(-0.0, 0.0) && same(NaN, NaN)
        @test !same(Dict{Any, Int}(1 => 1), Dict{Any, Int}(1.0 => 1)) && same(Dict(:a => [1]), Dict(:a => [1]))
        @test !same((1, Any[Int8(1)]), (1, Any[1])) && same((1, Any[Int8(1)]), (1, Any[Int8(1)]))
        # a converted file whose element type changed is refused, the change shown with the element types
        a = tfile("nested.toml", "[simulation.Shared]\nv = { julia = \"Any[0xff]\" }\n")
        b = joinpath(tmp, "nested.csv"); write(b, hdr * "Simulation,Shared,v,Any[255]\n")
        @test toml_same_state(a, b) ==
              "convert_state_file: the row Simulation, Shared, v reads back from nested.csv as Any[255], not Any[0xff] " *
              "as in nested.toml; nothing was written (please report this)"
    end

    @testset "4: a dictionary of the one key julia is written as its literal" begin
        for v in Any[Dict("julia" => 1), Dict("julia" => "x"), Dict{String, Any}("julia" => "x"), Dict(:julia => 1.5),
                     Any[Dict("julia" => 1)], (Dict("julia" => 1), 2)], alone in (true, false)
            rows = P._CSVRows()
            alone || P._add_param_row!(rows, "Simulation", "Shared", "a", 1)
            P._add_param_row!(rows, "Simulation", "Shared", "v", v)
            f = P._write_rows(joinpath(tmp, "julia_key.toml"), rows)
            x = P.TOML.parsefile(f)["simulation"]["Shared"]["v"]
            # (the whole value as one literal)
            @test (same(toml_shared(f)["v"], v) && x isa AbstractDict && collect(keys(x)) == ["julia"] && x["julia"] isa String) ||
                  (v, alone, toml_shared(f)["v"])
        end
        # a real configuration with such a value saves as TOML
        launch_plotter(SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :opts => Dict("julia" => 1),
                                                          :sim_func_name => :advection_solver_1d),
                                        create_method_dict(:upwind => create_param_dict(:scheme => "upwind")), [:upwind]))
        @test toml_quiet(() -> P.save_params_to_csv("julia_dict", tmp, Dict{String, Any}(); format = :toml))
        @test same(toml_shared(joinpath(tmp, "julia_dict.toml"))["opts"], Dict("julia" => 1))
        reset_plotter!()
    end

    @testset "5: the preset editor and the exporter keep the types of the values" begin
        mkpath(P.preset_dir()); mkpath(P.sim_preset_dir())
        look = joinpath(P.preset_dir(), "f32look.toml")
        write(look, TOML_META * "[ui.y_axis_1d]\nlog_floor = 0.1\n[types.ui.y_axis_1d]\nlog_floor = \"Float32\"\n" *
                    "[scene.Labels]\nx = '\"<empty>\"'\n")
        @test P._write_preset_rows!(:visual, :f32look, P._preset_rows(:visual, :f32look))
        @test first(P._read_state(look))["UI"]["y_axis_1d"]["log_floor"] === 0.1f0
        @test P._raw_value(last(P._read_state(look)), "Scene", "Labels", "x") == "\"<empty>\""
        sim = joinpath(P.sim_preset_dir(), "big.toml")
        write(sim, TOML_META * "[simulation.Shared]\nv = 9007199254740993\nN = 24\n[types.simulation.Shared]\nv = \"UInt64\"\n")
        rows = P._preset_rows(:simulation, :big)
        n = findfirst(r -> r[3] == "N", rows); rows[n][4] = "48"   # (an edited row takes its new text)
        @test P._write_preset_rows!(:simulation, :big, rows)
        @test toml_shared(sim)["v"] === UInt64(9007199254740993) && toml_shared(sim)["N"] === 48
        # a value TOML can't keep: refused before the preset is replaced
        before = read(sim, String)
        out = P._CSVRows(); P._push_row!(out, "Simulation", "Shared", "v", "1", r"x")
        @test occursin("can't be kept", toml_msg(() -> P._write_rows(sim, out; strict = true)))
        @test read(sim, String) == before
        # the exporter: a loaded Float32 option and a UInt64 parameter are written with their types
        toml_quiet(() -> set_sim_config!(look))
        @test P.manager.ui[:y_axis_1d][:log_floor] === 0.1f0
        @test toml_quiet(() -> P.save_params_to_csv("exp_f32", tmp, Dict{String, Any}(); format = :toml))
        @test first(P._read_state(joinpath(tmp, "exp_f32.toml")))["UI"]["y_axis_1d"]["log_floor"] === 0.1f0
        rows = P._CSVRows(); P._add_param_row!(rows, "Simulation", "Shared", "v", UInt64(9007199254740993))
        P._add_param_row!(rows, "Simulation", "Shared", "z", Any[0xff, :a])
        f = P._write_rows(joinpath(tmp, "exp_u64.toml"), rows)
        @test toml_shared(f)["v"] === UInt64(9007199254740993) && same(toml_shared(f)["z"], Any[0xff, :a])
        reset_manager!()
    end

    @testset "6: an option whose default is a Bool takes true or false only" begin
        f = tfile("bool.toml", "[ui.export]\nrasterization_enabled = 1\n")
        @test toml_msg(() -> P._read_state(f)) ==
              "bool.toml: [ui.export] rasterization_enabled: the option takes true or false (Bool), not 1 (Int64)"
        before = P.manager.ui[:export][:rasterization_enabled]
        @test toml_msg(() -> set_sim_config!(f)) != "no error"
        @test P.manager.ui[:export][:rasterization_enabled] === before
        tfile("bool.toml", "[ui.export]\nrasterization_enabled = 1\n[types.ui.export]\nrasterization_enabled = \"Int64\"\n")
        @test occursin("takes true or false (Bool), not 1 (Int64)", toml_msg(() -> P._read_state(f)))
        tfile("bool.toml", "[ui.export]\nrasterization_enabled = { julia = \"1\" }\n")
        @test occursin("takes true or false (Bool)", toml_msg(() -> P._read_state(f)))
        tfile("bool.toml", "[ui.export]\nrasterization_enabled = false\nanimation_FPS = 12.5\n")
        p = first(P._read_state(f))["UI"]["export"]
        @test p["rasterization_enabled"] === false && p["animation_FPS"] === 12.5   # (a fractional frame rate stays)
    end

    @testset "7, 8: the same row in two tables and a key twice in pairs are errors" begin
        m = toml_msg(() -> P._read_state(tfile("dup.toml", "[simulation.Shared]\nv = 1\n[Simulation.Shared]\nv = 2\n")))
        @test startswith(m, "dup.toml: ") && occursin("[simulation.Shared] v", m) && occursin("[Simulation.Shared] v", m) &&
              endswith(m, "are the same row (Simulation, Shared, v) spelled differently; keep one of them")
        @test occursin("are the same row (UI, hud, show_hud)",
                       toml_msg(() -> P._read_state(tfile("dup.toml", "[ui.hud]\nshow_hud = true\n[UI.hud]\nshow_hud = false\n"))))
        # (a CSV keeps its last row, as before)
        c = joinpath(tmp, "dup.csv"); write(c, hdr * "Simulation,Shared,v,1\nSimulation,Shared,v,2\n")
        @test toml_shared(c)["v"] === 2
        pairs_msg(text) = toml_msg(() -> P._read_state(tfile("pairs.toml", text)))
        @test pairs_msg("[simulation.Shared]\nv = [[1, 2], [1, 3]]\n[types.simulation.Shared]\nv = \"Dict{Int64, Int64}\"\n") ==
              "pairs.toml: [simulation.Shared] v: the key 1 appears twice in the [key, value] pairs; a dictionary holds each key once"
        @test occursin("the key 1.0 appears twice in the [key, value] pairs (as 1 and 1.0)",
                       pairs_msg("[simulation.Shared]\nv = [[1, 2], [1.0, 3]]\n[types.simulation.Shared]\nv = \"Dict{Any, Any}\"\n"))
        @test occursin("[scene.Value_Labels] N: the key 24 appears twice", pairs_msg("[scene.Value_Labels]\nN = [[24, \"coarse\"], [24, \"fine\"]]\n"))
        f = tfile("pairs.toml", "[scene.Value_Labels]\nN = [[24, \"coarse\"], [48, \"fine\"]]\n")
        @test first(P._read_state(f))["Scene"]["Value_Labels"]["N"] == Dict{Any, String}(24 => "coarse", 48 => "fine")
    end

    @testset "9: rows are compared as key sets, independently of their values" begin
        a = tfile("absent.toml", "[simulation.Shared]\nv = \"__absent\"\n[types.simulation.Shared]\nv = \"Symbol\"\n")
        b = joinpath(tmp, "header.csv"); write(b, hdr)
        @test toml_same_state(a, b) ==
              "convert_state_file: the row Simulation, Shared, v reads back from header.csv as nothing (no such row), " *
              "not :__absent as in absent.toml; nothing was written (please report this)"
        @test occursin("as :__absent, not nothing (no such row)", toml_same_state(b, a))
        tfile("empty_key.toml", "[simulation.Shared]\n\"\" = \"__absent\"\n[types.simulation.Shared]\n\"\" = \"Symbol\"\n")
        dest = joinpath(tmp, "empty_key.csv")
        @test occursin("reads back from empty_key.csv as nothing (no such row)",
                       toml_msg(() -> convert_state_file(joinpath(tmp, "empty_key.toml"); dest)))
        @test !ispath(dest)
    end

    @testset "10: the preset list describes the file a preset applies" begin
        dir = P.preset_dir(); mkpath(dir)
        write(joinpath(dir, "twin.csv"), hdr * "Metadata,Preset,description,from CSV\nUI,hud,show_hud,true\n")
        write(joinpath(dir, "twin.toml"), TOML_META * "[metadata.Preset]\ndescription = \"from TOML\"\n[ui.hud]\nshow_hud = false\n")
        delete!(P.manager.presets, :twin)
        P.refresh_preset_registries!()
        @test P.manager.presets[:twin] == "from TOML" && P._preset_file(dir, :twin) == joinpath(dir, "twin.toml")
        @test any(r -> r[3] == "description" && r[4] == "from TOML", P._preset_rows(:visual, :twin))
        P.DEFAULT_STATE_FORMAT[] = :csv
        P.refresh_preset_registries!()
        @test P.manager.presets[:twin] == "from CSV" && P._preset_file(dir, :twin) == joinpath(dir, "twin.csv")
        P.DEFAULT_STATE_FORMAT[] = :toml
        P.refresh_preset_registries!()
        @test P.manager.presets[:twin] == "from TOML"
    end

    @testset "11, 12: [meta] version and the shape of [types]; type changes are named" begin
        f = joinpath(tmp, "shape.toml")
        write(f, replace(TOML_META, "version = 1" => "version = true"))
        @test toml_msg(() -> P._read_state(f)) == "shape.toml: [meta] version = true is not supported (supported: 1)"
        write(f, replace(TOML_META, "version = 1" => "version = 1.0"))
        @test occursin("version = 1.0 is not supported", toml_msg(() -> P._read_state(f)))
        shape_msg(text) = toml_msg(() -> P._read_state(tfile("shape.toml", text)))
        @test shape_msg("[simulation.Shared]\nv = 1\n[types.simulation.Shared]\nmissing = {}\n") ==
              "shape.toml: [types.simulation.Shared] missing must be a type name in quotes, e.g. \"Float32\", not a table"
        @test occursin("[types.simulation] Shared must be a table", shape_msg("[simulation.Shared]\nv = 1\n[types.simulation]\nShared = \"Int64\"\n"))
        @test occursin("[types.provenance.git] repo must be a table",
                       shape_msg("[provenance.git.repo]\ncommit = \"abc\"\n[types.provenance.git]\nrepo = \"String\"\n"))
        @test occursin("types.simulation must be a table", shape_msg("[simulation.Shared]\nv = 1\n[types]\nsimulation = 1\n"))
        a = tfile("u64.toml", "[simulation.Shared]\nv = 9007199254740993\n[types.simulation.Shared]\nv = \"UInt64\"\n")
        @test toml_msg(() -> convert_state_file(a; dest = joinpath(tmp, "u64.csv"))) ==
              "convert_state_file: the row Simulation, Shared, v reads back from u64.csv as 9007199254740993 (Int64), not " *
              "9007199254740993 (UInt64) as in u64.toml; nothing was written (please report this)"
        a = tfile("bigf.toml", "[simulation.Shared]\nv = 1.0\n[types.simulation.Shared]\nv = \"BigFloat\"\n")
        @test occursin("(Float64), not 1.0 (BigFloat)", toml_msg(() -> convert_state_file(a; dest = joinpath(tmp, "bigf.csv"))))
    end

    @testset "13: a text with quotes around <empty> keeps them; the font lookup reads the text" begin
        f = tfile("quoted.toml", "[scene.Labels]\nx = '\"<empty>\"'\ny = \"<empty>\"\nz = \"\"\n[ui.labels]\ntitle = '\"<empty>\"'\n")
        raw = last(P._read_state(f))
        @test P._raw_value(raw, "Scene", "Labels", "x") == "\"<empty>\"" && P._raw_value(raw, "UI", "labels", "title") == "\"<empty>\""
        @test P._raw_value(raw, "Scene", "Labels", "y") == "<empty>" && P._raw_value(raw, "Scene", "Labels", "z") == ""
        toml_quiet(() -> set_sim_config!(f))
        @test P.manager.labels[:x] == "\"<empty>\"" && P.manager.ui[:labels][:title] == "\"<empty>\""
        # (written again as TOML, the text stays; CSV can't tell it from <empty>: the converter refuses)
        rows = P._state_rows(f)
        @test P._raw_value(last(P._read_state(P._write_rows(joinpath(tmp, "quoted2.toml"), rows))), "Scene", "Labels", "x") ==
              "\"<empty>\""
        @test occursin("reads back from quoted.csv as", toml_msg(() -> convert_state_file(f)))
        reset_manager!()
        # a font file named like a number: the raw text, as the loader takes it
        d = mktempdir()
        cd(d) do
            write("1e3", "not really a font")
            tfile("font.toml", "[ui.axis_general]\nfont = '1e3'\n")
            write(joinpath(tmp, "font.csv"), hdr * "UI,axis_general,font,1e3\n")
            @test P._csv_font_files(joinpath(tmp, "font.toml")) == [normpath(joinpath(pwd(), "1e3"))]
            @test P._csv_font_files(joinpath(tmp, "font.csv")) == [normpath(joinpath(pwd(), "1e3"))]
        end
    end
    fresh_studio!()
end

# The studio in a real browser (needs node, playwright-core and Chromium; skipped otherwise, see the file)
# ==============================================================================
# --- SMOKE (headless): a quick consistency check of the whole stack ---
# ==============================================================================
# CI runs the full groups on the lowest supported Julia (1.12) and only this group on the latest release
# (.github/workflows/julia-ci-latest.yml): a few minutes that catch a Julia, Makie or PDEStudioCore release breaking
# the package. One pass through each layer, no detailed assertions (those are in the other groups).
ingroup("smoke") && @testset "Smoke: load, agent round trip, figure, Makie plots (headless)" begin
    P = PDEStudio
    fresh_studio!()
    paper = mktempdir()
    # drawn, not blank: coloured pixels (the curves, a colour map; axes and text are grey), and for a colour map
    # many colours
    function drawn(f; colours = 1)
        img = P.Makie.FileIO.load(f)
        hue(c) = (c = P.Makie.RGB(c); max(c.r, c.g, c.b) - min(c.r, c.g, c.b) > 0.2)
        return count(hue, img) > length(img) ÷ 500 && length(unique(filter(hue, img))) >= colours
    end

    # 1. the package loaded, and with it the check of the PDEStudioCore API it needs (src/PDEStudio.jl)
    @test isdefined(PDEStudioCore, :StatsView) && hasfield(SimulationConfig, :varied) && isdefined(PDEStudioCore, :bundle_digest)
    @test pkgversion(PDEStudio) isa VersionNumber && pkgversion(PDEStudioCore) isa VersionNumber

    # 2. agent API: launch a tiny sweep, set options, export the state as CSV and TOML, reload both: the same state
    config = SimulationConfig(create_param_dict(:N => 24, :cfl => 0.5, :sim_func_name => :advection_solver_1d),
                              create_method_dict(:upwind => create_param_dict(:scheme => "upwind"),
                                                 :lf => create_param_dict(:scheme => "lax_friedrichs")), [:upwind, :lf];
                              varied = create_varied_dict(:cfl => [0.25, 0.5]), reference = :exact_advection_factory)
    launch_plotter(config)
    s = studio_state()
    @test s.backend === :CairoMakie && s.status.level === :ok && s.style === :lines_1d
    @test studio_set!(:cfl => 0.25).values[:cfl] == 0.25
    set_label!(:x, "smoke x")
    state() = (s = studio_state(); (cfl = only(c for c in studio_controls() if c.name === :cfl).value, style = s.style,
                                    methods = s.config.active_methods, xlabel = P.manager.labels[:x]))
    before = state()
    files = Dict(fmt => (P.DEFAULT_STATE_FORMAT[] = fmt; studio_export(joinpath(paper, "smoke_$fmt"); formats = [:png]))
                 for fmt in (:csv, :toml))
    P.DEFAULT_STATE_FORMAT[] = TEST_STATE_FORMAT
    @test basename.(files[:csv]) == ["smoke_csv.png", "smoke_csv.csv"] && basename.(files[:toml]) == ["smoke_toml.png", "smoke_toml.toml"]
    @test drawn(files[:csv][1])
    for fmt in (:csv, :toml)
        reset_plotter!(); reset_manager!()
        launch_plotter(); set_sim_config!(files[fmt][2]); studio_press!(:run)
        @test state() == before
    end

    reset_plotter!()   # (render_figure draws in a studio of its own)

    # 3. the figure layer: a one-panel manifest rendered to PNG with digests, then verified against its report
    fig = joinpath(paper, "smoke.figure.toml")
    write(fig, "[figure]\nversion = 1\nwidth = 9\n\n[[panel]]\nid = \"a\"\ncsv = \"smoke_csv.csv\"\nrow = 1\ncol = 1\n")
    out = render_figure(fig; formats = [:png], digests = true)
    png = only(filter(endswith(".png"), out))
    @test isfile(png) && drawn(png) && any(endswith(".render.toml"), out)
    v = verify_figure(fig)
    @test v.ok && isempty(v.drift) && v.files >= 2

    # 4. Makie: a heatmap and a lines panel drawn headless (CairoMakie), not blank
    reset_plotter!(); reset_manager!()
    for (cfg, style) in ((test_heat_2d(), :heatmap), (test_heat_1d(), :lines))
        launch_plotter(cfg; style); studio_press!(:run)
        @test studio_state().status.level === :ok
        @test drawn(studio_snapshot(joinpath(paper, "smoke_$style.png")); colours = style === :heatmap ? 50 : 3)
    end
    reset_plotter!()
end

ingroup("browser") && include("browser/browser_tests.jl")
