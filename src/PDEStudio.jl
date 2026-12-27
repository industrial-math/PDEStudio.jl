module PDEStudio

# --- 1. Global Dependencies ---
using Makie, CairoMakie, Reexport
using Observables: ObserverFunction, onany
using Dates, CSV, DataFrames, Pkg, LibGit2, Printf, Statistics, StaticArrays, TOML
import SHA
using PrecompileTools: @setup_workload, @compile_workload

@reexport using PDEStudioCore

# PDEStudio needs the refactored backend (cleaned SimulationConfig fields, StatsView, safe str2val).
# ... and its configuration files and source bundles (`load_config_file`, `bundle_sources`, `bundle_digest`, `param_literal`, …).
if !(isdefined(PDEStudioCore, :StatsView) && hasfield(SimulationConfig, :varied) && isdefined(PDEStudioCore, :bundle_digest))
    error("PDEStudio requires a newer PDEStudioCore (configuration files and source bundles: `load_config_file`, " *
          "`bundle_sources`, …), but an older version is loaded from $(pathof(PDEStudioCore)). Use the new version, " *
          "e.g. `pkg> dev /path/to/PDEStudioCore.jl`.")
end
# Opening stored runs (`launch_plotter(files)`, `set_sim_config!(files)`, Load of `.jld2` files) needs PDEStudioCore's
# `config_from_files` (the release after 0.12.3). Everything else works without it, so a PDEStudioCore without it is
# accepted here, and those functions say that a newer PDEStudioCore is needed (`_require_config_from_files`) instead of
# failing late. (Move it into the check above once PDEStudio's [compat] requires that release.)
const _HAS_CONFIG_FROM_FILES = isdefined(PDEStudioCore, :config_from_files)

export launch_plotter, @launch, set_sim_config!, reset_plotter!, reset_manager!, set_mode!, set_allowed_dims!, set_max_params!, set_plot_preset!, force_simulation, set_resolution!
export set_figure_path!, get_figure_path, set_label!, set_value_label!
export set_sim_preset!, save_sim_preset, save_plot_preset, reset_sim_config!
# scripting and agents: the studio as functions (src/AgentAPI.jl)
export set_compute!, set_error_field!
export studio_headless!, describe_studio, studio_state, studio_snapshot, studio_export, studio_rates, studio_export_data, studio_add_series!, studio_clear_series!, studio_inset!, studio_clear_insets!, studio_data, studio_controls, studio_set!,
       studio_press!, studio_options, studio_option!, studio_clip!, studio_clear_clip!, studio_categories, studio_view!, studio_zoom!, studio_pan!, studio_rotate!,
       studio_reset_view!
# publication figures: a page of panel state CSVs (src/Figures.jl)
export render_figure, verify_figure, render_figures, convert_state_file


# ==============================================================================
# --- GLOBAL LOCK HIERARCHY ---
# ==============================================================================
const LOCK_HIERARCHY = [:Simulation, :Data, :Layout, :Plot, :Slider, :PlotData, :UI]

# ==============================================================================
# --- MAKIE RENDERING CACHES ---
# ==============================================================================
"""
    AbstractPlotCache

The abstract base type for managing Makie rendering buffers.
"""
abstract type AbstractPlotCache end

"""
    EulerianPlotCache <: AbstractPlotCache

Stores the active `Observable` memory buffers and instantiated Makie primitives for a specific Eulerian rendering method. 
Holds strongly typed coordinate limits (`obs_x`, `obs_y`, `obs_z`) and the scalar field data (`obs_u`) alongside a dictionary tracking the drawn primitives (e.g., `:lines_2d`, `:contour_f`).
"""
mutable struct EulerianPlotCache <: AbstractPlotCache
    obs_x::Observable{Any}
    obs_y::Observable{Any}
    obs_z::Observable{Any}
    obs_u::Observable{Any}
    primitives::Dict{Symbol, Any}
end
EulerianPlotCache() = EulerianPlotCache(Observable{Any}(Float64[]), Observable{Any}(Float64[]), Observable{Any}(Float64[]), Observable{Any}(Float64[]), Dict{Symbol, Any}())

"""
    LagrangianPlotCache <: AbstractPlotCache

Stores the active `Observable` memory buffers for Lagrangian particle tracking. 
Bypasses rigid grid dimensions in favor of raw coordinate point clouds (`obs_pts`) and their associated scalar values (`obs_u`).
"""
mutable struct LagrangianPlotCache <: AbstractPlotCache
    obs_pts::Observable{Any} 
    obs_u::Observable{Any}
    primitives::Dict{Symbol, Any}
end
LagrangianPlotCache() = LagrangianPlotCache(Observable{Any}([]), Observable{Any}(Float64[]), Dict{Symbol, Any}())

# ==============================================================================
# --- UNIFIED PLOT DATA STRUCTURE ---
# ==============================================================================
abstract type AbstractPlotData end

"""
    PlotSweepData{N} <: AbstractPlotData

A wrapper mapping an N-dimensional parameter sweep to its corresponding `PDEStudioCore` simulation data.
Stores the actual Cartesian tensor of `AbstractSimData` objects alongside the exact keys and values of the active parameter grid.
"""
struct PlotSweepData{N} <: AbstractPlotData
    data::Array{Union{Nothing, AbstractSimData}, N} 
    active_param_keys::Vector{Symbol}
    active_param_values::Vector{Vector{Any}}
end

"""
    PlotManager

The central reactive state of the `PDEStudio` interface: the widgets of the open window, the bound
`SimulationConfig`, the loaded sweep data, the persistent option caches and the trigger / lock
hierarchy that keeps the headless backend and the Makie frontend from racing each other.

A single instance exists (`PDEStudio.manager`); [`reset_manager!`](@ref) returns it to its pristine
state and [`reset_plotter!`](@ref) closes the window. The `locks` are re-entrancy guards for the
synchronous observable cascades (see [`@with_lock`](@ref)), not thread locks.
"""
# The blueprint of the bound configuration: the code that builds it, which a loaded export (a realization of it) runs.
# A folder of source files that runs on its own (`dir`, with its `digest`, `sources` and the `extras` they include; ""
# and empty for a configuration that isn't loaded from one), and what builds the configuration (`builds`): `:file`
# (the last source returns it), `:function` (the function `func` of the target module) or `:none` (nothing: the
# sources are code only, and a file of values holds the whole configuration).
struct _Blueprint
    dir::String
    digest::String
    sources::Vector{String}
    extras::Vector{String}
    builds::Symbol
    func::Symbol
end

# The code that was confirmed in this session (blueprint digests, `function:<name>`): loading another file with the
# same code doesn't ask again (`_request_load`).
const _CONFIRMED_CODE = Set{String}()

Base.@kwdef mutable struct PlotManager
    # --- UI dictionaries, widgets and the trigger hierarchy ---
    ui::Dict{Symbol, Dict{Symbol, Any}} = Dict{Symbol, Dict{Symbol, Any}}()     # active UI style scopes
    widgets::Dict{Symbol, Any} = Dict{Symbol, Any}()                            # Makie blocks of the open window
    panels::Dict{Symbol, GridLayout} = Dict{Symbol, GridLayout}()               # widget groups of the control tabs
    panel_park::Union{Nothing, GridLayout} = nothing                            # off-screen layout of hidden panels
    tab_area::Union{Nothing, GridLayout} = nothing                              # where the selected tab's panels go
    active_tab::Observable{Symbol} = Observable(:plot)                          # selected tab of the control panel
    park_slots::Dict{UInt, Int} = Dict{UInt, Int}()                             # objectid => column in `panel_park`
    editor_view::Dict{Symbol, Tuple{Union{Nothing, Symbol}, Int}} =             # category => (scope or `nothing`
        Dict{Symbol, Tuple{Union{Nothing, Symbol}, Int}}()                      #   for the overview, page)
    editor_row_keys::Vector{Any} = Any[]                                        # key bound to each shown editor row
    editor_page_scopes::Vector{Symbol} = Symbol[]                               # scope of each shown overview button
    triggers::Dict{Symbol, Observable{Int}} = Dict{Symbol, Observable{Int}}()   # one trigger per tier of LOCK_HIERARCHY
    flags::Dict{Symbol, Observable{Bool}} = Dict{Symbol, Observable{Bool}}()    # "pending" flags per tier (button colours)
    locks::Dict{Symbol, Bool} = Dict{Symbol, Bool}()                            # re-entrancy guards per tier / menu chain
    listeners::Dict{Symbol, Union{ObserverFunction, Vector{ObserverFunction}}} =
        Dict{Symbol, Union{ObserverFunction, Vector{ObserverFunction}}}()

    # --- display names, presets and the slider mapping ---
    labels::Dict{Symbol, String} = Dict{Symbol, String}()            # custom display names (`set_label!`)
    value_labels::Dict{Symbol, Dict{Any, String}} = Dict{Symbol, Dict{Any, String}}()   # names of swept values (`set_value_label!`)
    presets::Dict{Symbol, String} = Dict{Symbol, String}()           # visual presets: name => description
    sim_presets::Dict{Symbol, String} = Dict{Symbol, String}()       # simulation presets: name => description
    param_map::Dict{Symbol, Symbol} = Dict{Symbol, Symbol}()         # slider key (:param_i) => swept parameter
    reverse_map::Dict{Symbol, Symbol} = Dict{Symbol, Symbol}()       # swept parameter => slider key

    # --- the simulation and its data ---
    methods::Observable{Vector{Symbol}} = Observable(Symbol[])       # active methods (drawn)
    plot_vars::Vector{Symbol} = Symbol[]                             # [swept parameters; base dimensions]
    caches::Dict{Int, Dict{Symbol, AbstractPlotCache}} = Dict{Int, Dict{Symbol, AbstractPlotCache}}()
    active_config::Union{Nothing, SimulationConfig} = nothing        # `nothing` until a configuration is bound
    base_config::Union{Nothing, SimulationConfig} = nothing          # baseline that `reset_sim_config!` returns to
    plot_data::Observable{Dict{Symbol, AbstractPlotData}} = Observable(Dict{Symbol, AbstractPlotData}())
    mode::Observable{Symbol} = Observable{Symbol}(:eulerian)
    allowed_dims::Tuple{Vararg{Symbol}} = (:x, :y, :z, :t)
    max_params::Int = 2
    resolution_base::Dict{Symbol, Int} = Dict{Symbol, Int}()         # display resolution per dimension (numerical data)
    resolution_ref::Dict{Symbol, Int} = Dict{Symbol, Int}()          # display resolution per dimension (references)
    # Data dimensions whose resolution was set (`set_resolution!`, the Resolution page, a state file): kept exactly. The
    # others are a limit: a stored grid with fewer points on a space axis is shown at its own points there.
    resolution_set::Set{Symbol} = Set{Symbol}()

    # --- the window ---
    is_open::Bool = false
    master_fig::Union{Nothing, Figure} = nothing
    plot_window_initialized::Observable{Bool} = Observable(false)
    main_render_observers::Vector{ObserverFunction} = ObserverFunction[]

    # --- reactive UI state ---
    active_axes::Observable{Vector{Int}} = Observable{Vector{Int}}(Int[])    # indices into plot_vars bound to plot axes
    method_filter::Symbol = :all                                              # methods listed by the Methods tab
    allowed_styles::Vector{Symbol} = Symbol[]                                 # plot styles the data allows (empty: all)
    pending_code_load::String = ""                                            # file that runs code (path#content hash), waiting for a second Load
    source_note::String = ""                                                  # what a loaded export misses here (run files, statistics)
    blueprint::Union{Nothing, _Blueprint} = nothing                           # the code that builds the bound configuration (a loaded export, a function)
    source_extras::Vector{String} = String[]                                  # files the sources include themselves (bundled with exports) ...
    extras_of::Vector{String} = String[]                                      # ... of these sources
    preset_kind::Symbol = :simulation                                         # presets listed in the Files tab
    preset_name::Symbol = Symbol("")                                          # preset file open in the Files tab
    preset_file_rows::Vector{Vector{String}} = Vector{String}[]               # its rows [Category, Scope, Parameter, Value]
    is_animating::Observable{Bool} = Observable(false)
    animation_timer::Observable{Union{Nothing, Timer}} = Observable{Union{Nothing, Timer}}(nothing)
    layout_dict::Observable{Dict{Symbol, Any}} = Observable(Dict{Symbol, Any}())   # subplot grid of the current layout
    camera_locked::Observable{Bool} = Observable(false)

    # --- persistent caches (they outlive a closed window) ---
    camera_cache::Dict{Symbol, Any} = Dict{Symbol, Any}()
    view_context::Any = nothing                                         # what a view set by the API belongs to
    render_failures::Int = 0                                            # drawings that failed (status line)
    slider_cache::Dict{Symbol, Float64} = Dict{Symbol, Float64}()
    pending_sliders::Dict{Symbol, Tuple{Float64, Int}} =               # loaded slider positions not yet in range
        Dict{Symbol, Tuple{Float64, Int}}()                              #   (value, data_generation when loaded)
    pending_menus::Dict{Symbol, Tuple{Any, Int}} =                     # loaded menu choices the shown data doesn't offer
        Dict{Symbol, Tuple{Any, Int}}()                                  #   (value, data_generation when loaded)
    data_generation::Int = 0                                             # counts the data loads of "Run Simulation"
    stored_time_counts::Dict{String, Int} = Dict{String, Int}()       # data file#mtime => stored snapshots (0: not a grid)
    stored_uneven_axes::Dict{String, Vector{Bool}} = Dict{String, Vector{Bool}}()   # data file#mtime => uneven axes of the grid
    layout_cache::Dict{Symbol, Any} = Dict{Symbol, Any}()
    plot_cache::Dict{Symbol, Any} = Dict{Symbol, Any}()
    exploration_cache::Dict{Symbol, Any} = Dict{Symbol, Any}()
    compare_state::Tuple{Symbol, Union{Nothing, Int}, Vector{String}, Vector} = (:none, nothing, String[], Any[])
    # Lines over a swept parameter or time (Plot tab, *Lines*): (target, index into plot_vars, labels, slider values);
    # `:methods` draws one line per method only. The lines are series (one per method and value), see `_fetch_series`.
    line_state::Tuple{Symbol, Union{Nothing, Int}, Vector{String}, Vector} = (:methods, nothing, String[], Any[])
    series::Vector{Symbol} = Symbol[]                                  # the series keys in drawing order (colours, legend)
    series_labels::Dict{Symbol, String} = Dict{Symbol, String}()       # series key => legend label
    series_style::Dict{Symbol, Int} = Dict{Symbol, Int}()              # series key => colour / marker index (`_style_index`)
    # The times a comparison over time or lines over time were built from (the selected run's, `_selected_times`;
    # `nothing` when neither runs over time), whether a rebuild for another run's times is scheduled, and the times the
    # last one was for (`_check_time_axis!`)
    time_axis::Any = nothing
    time_rebuild_scheduled::Bool = false
    time_rebuild_target::Any = nothing
    inset_axes::Dict{UInt, Vector{Any}} = Dict{UInt, Vector{Any}}()    # the inset axes drawn, per plot layout
    plot_titles::Vector{String} = String[]
    launch_run::Any = nothing                                          # (RunSummary, seconds) of the run before a launch
    bound_setup::Any = nothing                                         # `_view_setup` of the bound configuration
    title_texts::Dict{UInt, String} = Dict{UInt, String}()             # objectid(axis) => its title in one line
    plot_title_parts::Vector{Vector{Tuple{String, Vector{String}}}} = Vector{Tuple{String, Vector{String}}}[]   # (see `_title_parts`)
    active_plot_type::Symbol = :none                                 # :none before the first layout
    csv_cache::Union{Nothing, NamedTuple} = nothing                  # structural CSV staged until "Run Simulation"
    pending_domain::Any = nothing                                    # data with axes the window lacks (rebuilt on "Run")
    is_exporting::Bool = false
    transform_notes::Dict{Symbol, String} = Dict{Symbol, String}()    # curves a display transform can't draw, and why
    missing_runs::Vector{ParamDict} = ParamDict[]                    # runs the last dry run (set_compute!(false)) didn't find
    failed_runs::Vector{Any} = Any[]                                 # runs the last run reported as failed (params => error)
    run_file_list::Union{Nothing, Vector{String}} = nothing              # the stored files the last run resolved (its summary)
    # Stored runs opened as the configuration (`launch_plotter(files)`, Load of `.jld2` files): their files (absolute,
    # in the order of the methods), the method names (empty: one file, no methods), the compute setting to restore when
    # another configuration is bound (computing is off while they are shown), and the configuration last built from run
    # files with its files and labels (binding exactly that object opens them; see `_config_of_run_files`)
    opened_files::Vector{String} = String[]
    opened_labels::Vector{Symbol} = Symbol[]
    compute_before::Union{Nothing, Bool} = nothing
    files_candidate::Any = nothing
    load_failures::Vector{String} = String[]                         # why stored runs couldn't be loaded for display (status line)
    resample_notes::Vector{String} = String[]                        # uneven stored axes resampled in the last load (one warning)
    reference_failures::Vector{String} = String[]                    # why a reference couldn't be evaluated in the last load (panels fail on it)
    export_request::Any = nothing                                    # (name, formats) of `studio_export`, read by the Export button
    last_export::Vector{String} = String[]                           # the files the last export wrote
    export_error::String = ""                                        # why the last export is incomplete (its CSV failed)
    export_axis_px::Union{Nothing, NTuple{2, Float64}} = nothing     # size of each axis in the export figure (`axis_size`), while it is built
    last_export_axes::Vector{NTuple{2, Float64}} = NTuple{2, Float64}[]   # width, height of the exported axes in units (1/96 inch)
    skip_next_camera_extract::Bool = false
    axis_manual_limits::WeakKeyDict{Any, NTuple{3, Bool}} =             # axis => which of its x, y, z limits `lims` set
        WeakKeyDict{Any, NTuple{3, Bool}}()                              #   (`apply_axis_limits_overrides!`)
    axis_data_extrema::WeakKeyDict{Any, NamedTuple} =                   # axis => the data extrema its automatic limits were
        WeakKeyDict{Any, NamedTuple}()                                   #   last fitted to (to go back when `lims` is reset)
    bypass_locks::Bool = false
    # Particle pictures (`plot_style`: `marker_unit`, `categorical`, `clip_*`): per subplot the particle spacing of the
    # drawn run (markers in spacings) and the values drawn as categories; the category legends drawn; the 3D axes whose
    # box a clip holds at the extent of all particles; why categories were refused (empty: they weren't)
    marker_spacing::Dict{Int, Float64} = Dict{Int, Float64}()
    categories::Dict{Int, Vector{Float64}} = Dict{Int, Vector{Float64}}()
    category_legends::Vector{Any} = Any[]
    # what each entry of the last legend drawn stands for (`"method:<key>"`, `"external:<label>"`), in its order: the
    # identities a shared guide of a figure compares (`_collect_legend_elements`)
    legend_ids::Vector{String} = String[]
    clip_boxed::WeakKeyDict{Any, Bool} = WeakKeyDict{Any, Bool}()
    category_refusal::String = ""
end

const manager = PlotManager()

"""
    set_max_params!(n::Int)

Globally configures the maximum number of custom `VariedDict` sweep parameters the UI will allocate sliders for. Triggers a complete UI reset.
"""
function set_max_params!(n::Int)
    reset_plotter!()
    manager.max_params = n
end

"""
    set_allowed_dims!(dims::Tuple{Vararg{Symbol}})

Defines the foundational mathematical dimensions the studio expects to render (e.g., `(:x, :y, :t)`). Adapts the base UI slider banks accordingly and completely resets the plotter to apply the new physical boundaries.
"""
function set_allowed_dims!(dims::Tuple{Vararg{Symbol}})

    reset_plotter!()
    manager.allowed_dims = dims
    _sync_resolution_dims!()
    @info "Plotter UI configured for dimensions: $dims"
end

# Makes sure every allowed dimension has a display resolution for the data (the time axis gets coarser defaults);
# references keep only the resolutions set, their defaults depend on the data (see `_default_resolution`).
function _sync_resolution_dims!()
    for d in manager.allowed_dims
        get!(manager.resolution_base, d, _default_resolution(d, false))
    end
    return nothing
end

"""
    get_base_variables()

Returns a vector of the foundational mathematical dimensions currently allowed by the studio.
"""
get_base_variables() = collect(manager.allowed_dims)

# ==============================================================================
# --- DIMENSIONAL RESOLUTION MANAGEMENT ---
# ==============================================================================

"""
    set_resolution!(dim::Symbol, val::Int; is_ref::Bool=false)

Dynamically sets the internal interpolation and rendering resolution for a specific spatial or temporal dimension. Can target either the numerical baseline grid or the highly-resolved analytical reference grid.
Without it a space axis of the data has the default resolution (100) as a limit: a stored grid with at most that many
points on the axis is shown at its own points (never interpolated to more), a finer one is resampled onto even points
(with a warning if its stored points were uneven). A resolution set with `set_resolution!` is used exactly, also above
the grid's points.
For a time axis it is the most snapshots shown: data is not interpolated in time, but shows its stored snapshots (all of
them up to `val`, otherwise `val` of them, evenly spread); a reference uses the times of the data it is drawn with (at
most `val` of them with `is_ref = true`).
"""
function set_resolution!(dim::Symbol, val::Int; is_ref::Bool=false)
    _valid_resolution(val) || throw(ArgumentError(
        "a resolution is a number of points from 1 to $(MAX_RESOLUTION), got $val"))
    target = is_ref ? manager.resolution_ref : manager.resolution_base
    target[dim] = val
    is_ref || push!(manager.resolution_set, dim)
    return val
end

const MAX_RESOLUTION = 100_000
# Points of one displayed dataset (the product of the resolutions of its axes): the per-axis limit alone would let a
# configuration file ask for 10^10 points.
const MAX_TOTAL_POINTS = 50_000_000
# The method a configuration without `methods` is shown as (it runs the shared parameters alone)
const DEFAULT_METHOD = :default
# A display resolution: 1 point is allowed for every axis (a flat particle cloud along an axis; a time axis then
# shows its last snapshot).
_valid_resolution(n) = n isa Integer && 1 <= n <= MAX_RESOLUTION
# The default display resolution of a dimension (data / references); time axes are coarser. A reference of data with
# one space dimension (`n_space`) gets 1000 points, so shocks and steps stay sharp next to the data.
_default_resolution(dim::Symbol, is_ref::Bool, n_space::Int = 0) =
    is_ref ? (dim === :t ? 100 : n_space == 1 ? 1000 : 200) : (dim === :t ? 50 : 100)
# `k` indices evenly spread over `1:n`, the last one included (the last one alone for `k == 1`).
_spread_indices(n::Integer, k::Integer) = k == 1 ? [n] : unique(round.(Int, range(1, n, length = min(k, n))))

"""
    get_resolution(dim::Symbol; is_ref::Bool=false)

Retrieves the active UI resolution for a given dimension, automatically falling back to the defaults (100 for the data, 200 for references; 50 and 100 for `:t`) if the dimension was dynamically generated during a sweep. References of
data with one space dimension are drawn at 1000 points in space unless a resolution was set.
"""
get_resolution(dim::Symbol; is_ref::Bool=false) = _resolution(dim, is_ref)

# The resolution of a dimension; `n_space`: the space dimensions of the data (for the defaults of references)
function _resolution(dim::Symbol, is_ref::Bool, n_space::Int = 0)
    target = is_ref ? manager.resolution_ref : manager.resolution_base
    # Fallback default if a completely new dimension is requested dynamically
    return get(target, dim, _default_resolution(dim, is_ref, n_space))
end

"""
    build_res_tuple(dim_keys::AbstractVector{Symbol}; is_ref::Bool=false)

Dynamically generates the `NTuple{D, Int}` required by the backend, ensuring the spatial and temporal resolutions are ordered exactly according to the backend's expected `dim_keys` tuple.
"""
function build_res_tuple(dim_keys::Union{AbstractVector{Symbol},Tuple{Vararg{Symbol}}}; is_ref::Bool=false)
    n_space = count(!=(:t), dim_keys)
    res = Tuple(_resolution(d, is_ref, n_space) for d in dim_keys)
    total = prod(Int128.(res); init = Int128(1))
    total <= MAX_TOTAL_POINTS || throw(ArgumentError(
        "the display resolution $(join(res, " × ")) would need $total points (at most $MAX_TOTAL_POINTS): lower it " *
        "(Files → Settings › resolution, or `set_resolution!`)"))
    return res
end

"""
    @with_lock(lock_name, expr)

A critical concurrency macro that safely evaluates an expression while respecting the global `LOCK_HIERARCHY` (`:Simulation -> :Data -> :Layout -> :Plot -> :Slider -> :PlotData -> :UI`). 

It prevents reactive race conditions by blocking lower-tier UI triggers from firing while heavy upstream numeric fetches or layout rebuilds are actively executing. Contains a bypass explicitly designed for pristine headless figure exports.
"""
macro with_lock(lock_name, expr)
    return quote
        local lname = $(esc(lock_name))
        local locks = manager.locks
        
        if manager.bypass_locks
            $(esc(expr))
        elseif !locks[lname]
            local lock_idx = findfirst(isequal(lname), LOCK_HIERARCHY)
            local blocked = false
            if !isnothing(lock_idx)
                for higher_tier in LOCK_HIERARCHY[1:(lock_idx - 1)]
                    if locks[higher_tier]
                        blocked = true
                        break
                    end
                end
            end
            
            if !blocked
                locks[lname] = true
                try
                    $(esc(expr))
                finally
                    locks[lname] = false
                end
            end
        end
    end
end
       
include("DataHandler.jl")
include("PlottingLogic.jl")
include("MakiePlotting.jl")
include("UIStyles.jl")
include("PlottingUtils.jl")
include("Controls.jl")
include("UILogic.jl")
include("Render.jl")
include("ConfigIO.jl")
include("StateFiles.jl")
include("Presets.jl")
include("AgentAPI.jl")
include("Figures.jl")
include("FigureVerify.jl")

"""
    get_base_layout_options()

Returns the default structural layout dictionary. Dynamically switches between continuous Eulerian line plots and Lagrangian scatter plots depending on the active `manager.mode`.
"""
function get_base_layout_options()

    is_lag = manager.mode[] == :lagrangian
    
    return Dict{Symbol, Any}(
        :plot_style      => is_lag ? :particles_1d : :lines_1d,   # user-facing style names (see PARTICLE_STYLES)
        :compare_target  => :none, 
        :compare_columns => 2,     
        :compare_link    => :fully_coupled,
        :legend_base     => :right,
        :legend_add      => :detached,
        :plot_width      => 500,
        :plot_height     => 400,
    )
end

"""
    set_mode!(mode::Symbol)

The data behind the plot styles: `:eulerian` (grids, every grid style) or `:lagrangian` (particles, the particle
styles `particles_*`). Usually there is no need to call it: choosing a plot style sets it (the style page, presets,
CSV files, `launch_plotter(; style)` / `@launch`). Data of the other kind is converted (PDEStudioCore's
`convert_to_eulerian` / `convert_to_lagrangian`), so every style shows every dataset; statistics over time or swept
parameters are plotted with the grid styles.

The switch is live: the open window, the bound configuration, the look and the editors are kept; the data is
reloaded (the results are cached) and a plot style of the other kind is replaced by the default of the new one
(`lines_1d` / `particles_1d`).
"""
function set_mode!(mode::Symbol)
    mode in (:eulerian, :lagrangian) || throw(ArgumentError("mode must be :eulerian or :lagrangian, got :$mode"))
    mode === manager.mode[] && return nothing
    manager.mode[] = mode
    return nothing
end

"""
    force_simulation()

Manually pushes an asynchronous trigger to the `:Simulation` observable, forcing the backend to re-evaluate the active `SimulationConfig`.
"""
force_simulation() = notify(manager.triggers[:Simulation])

"""
    simulation_trigger()

The primary asynchronous worker mapped to the `:Simulation` lock. 

It safely checks the validity of the current `SimulationConfig`, executes the headless numerical loops via `PDEStudioCore.run_all_simulations`, caches the updated multi-dimensional arrays, and hands the payload over to the `:Layout` lock to begin mapping the UI.
"""
function simulation_trigger()
    ran = false
    @with_lock :Simulation begin

        launch_run, manager.launch_run = manager.launch_run, nothing   # (see below)
        curr_config = manager.active_config
        isnothing(curr_config) && return

        active_methods = curr_config.defaults

        if isempty(active_methods)
            _report(:warn, "No methods selected. Activate at least one method (Methods tab) to run.")
            return
        end

        @info "Running dynamic calculations directly from active config..."
        summary = nothing
        elapsed = try
            @elapsed (summary = _run_simulations(curr_config; calculate_stats = true, force_overwrite = false))
        catch e
            # (e.g. a source file that fails or is gone; failures of single runs are logged by PDEStudioCore)
            e isa InterruptException && rethrow()
            @error "Running the simulations failed" exception = (e, catch_backtrace())
            msg = e isa LoadError ? sprint(showerror, e.error) : sprint(showerror, e)
            _status!("Running failed: $(_short(first(split(msg, '\n')), 110))", :error)
            return
        end

        # (the run before `launch_plotter` built the window did the work: its summary)
        isnothing(launch_run) || ((summary, elapsed) = launch_run)

        # Data with axes the window doesn't have (e.g. a time axis `:iteration`) would be dropped: the next click on
        # "Run Simulation" rebuilds the window with them (like a CSV that changes the dimensions).
        domain = _get_template_domain(curr_config)
        dims = _dims_for_data(domain)
        if !isnothing(dims)
            manager.pending_domain = domain
            empty!(manager.plot_data[])   # data of an earlier configuration must not stay on the sliders of this one
            msg = "The data has the axes $(join(domain.dim_keys, ", ")), the window only $(join(manager.allowed_dims, ", "))"
            @warn "$msg. Run Simulation rebuilds the window with them (or call set_allowed_dims!($dims) before " *
                  "launch_plotter(), or use @launch, which does it)."
            _status!("$msg: Run Simulation rebuilds the window with them.", :warn)
            haskey(manager.widgets, :run_button) && (manager.widgets[:run_button].buttoncolor[] = :orange)
            return
        end
        _status!(_run_status(summary, elapsed, length(active_methods))...)

        if manager.methods[] != active_methods   # order matters: it is the legend / comparison order
            manager.methods[] = copy(active_methods)
        end

        @info "Running Simulation and Mapping UI..."

        manager.locks[:Layout] = true
        try
            update_plot_data_collection!(manager.plot_data[], curr_config, manager.methods[]; force_reload = true)
            manager.data_generation += 1
            notify(manager.plot_data)
            _drop_stale_menu_choices!()   # (the menus of the new data took the loaded choices they offer)
        finally
            manager.locks[:Layout] = false
            manager.flags[:Simulation][] = false
        end
        ran = true
    end
    # Only continue the cascade if a simulation actually ran (not when blocked or without a config).
    ran && (manager.triggers[:Data][] += 1)
    return nothing
end

"""
    reset_manager!()

Returns the `PlotManager` to its pristine state: detaches every listener, drops the UI dictionaries,
widgets, caches, labels and the bound configuration, rebuilds the trigger tree and reloads the default
styles and the presets found on disk. The mode, the allowed dimensions and the number of parameter
sliders are kept; an open window is closed first ([`reset_plotter!`](@ref)), since it would be left without
widgets, with its animation running.
"""
function reset_manager!()
    manager.is_open && reset_plotter!()
    _leave_opened!()   # (the compute setting from before stored runs were opened)
    for (_, listener_node) in manager.listeners
        if listener_node isa Vector
            for l in listener_node; off(l); end
        else
            off(listener_node)
        end
    end

    fresh = PlotManager()
    for field in fieldnames(PlotManager)
        field in (:mode, :allowed_dims, :max_params, :is_open, :master_fig, :methods, :plot_data) && continue
        setfield!(manager, field, getfield(fresh, field))
    end
    manager.methods.val = Symbol[]
    manager.plot_data.val = Dict{Symbol, AbstractPlotData}()

    for k in LOCK_HIERARCHY
        manager.triggers[k] = Observable(0)
        manager.locks[k]    = false
        manager.flags[k]    = Observable(false)
    end
    manager.listeners[:Simulation] = on(manager.triggers[:Simulation]) do _; simulation_trigger() end
    for k in (:Menu_Sync, :Menu_A, :Menu_B, :Menu_C, :Menu_D)
        manager.locks[k] = false
    end

    _sync_resolution_dims!()
    manager.layout_cache = get_base_layout_options()
    manager.presets = Dict{Symbol, String}(PRESET_DESCRIPTIONS)

    # Set plot defaults
    set_plot_preset!()

    # Register the presets found on disk
    refresh_preset_registries!()
    return nothing
end

function __init__()
    on(_switch_mode!, manager.mode)   # hot swap: the window, the bound simulation and the look are kept
    reset_manager!()
end


include("Precompile.jl")

end
