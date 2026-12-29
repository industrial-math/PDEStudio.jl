# =============================
# --- PLOT MODE DISPATCHES ---
# =============================
"""
    _cache_type(::Val{Mode})

A dispatch helper that returns the appropriate `AbstractPlotCache` type based on the active visualization mode (e.g., `EulerianPlotCache` or `LagrangianPlotCache`).
"""
_cache_type(::Val{:eulerian}) = EulerianPlotCache
_cache_type(::Val{:lagrangian}) = LagrangianPlotCache

"""
    _get_component_num_plots(::Val{Mode}, target_tensor)

Dynamically analyzes a multi-component mathematical tensor and returns the number of sub-components required for plotting. 
Safely handles empty arrays and deeply nested vector-of-vector structures inherent to Lagrangian particle tracks.
"""
function _get_component_num_plots(::Val{:eulerian}, target_tensor)
    target_tensor isa SVector && return length(target_tensor)  # scalar statistic
    isempty(target_tensor) && return 1
    first_elem = first(target_tensor)
    return (first_elem isa AbstractArray || first_elem isa Tuple) ? length(first_elem) : 1
end

function _get_component_num_plots(::Val{:lagrangian}, target_tensor)
    if target_tensor isa SVector
        return length(target_tensor)
    elseif target_tensor isa AbstractVector && eltype(target_tensor) <: AbstractVector && !(eltype(target_tensor) <: SVector)
        # Drill down: Timestep 1 -> Particle 1 -> SVector length
        return (isempty(target_tensor) || isempty(target_tensor[1])) ? 1 : length(target_tensor[1][1])
    elseif target_tensor isa AbstractVector
        return isempty(target_tensor) ? 1 : length(target_tensor[1])
    else
        return length(target_tensor)
    end
end

"""
    _get_active_title_indices(::Val{Mode}, x_sel, y_sel, z_sel, sim_data)

Parses the active plot axis observables and returns a vector of indices corresponding to their physical dimensions in the `sim_data`. 
Used to generate dynamic plot titles and axis labels.
"""
function _get_active_title_indices(::Val{:eulerian}, x_sel, y_sel, z_sel, sim_data)
    active_plot_axes_syms = filter(s -> !isnothing(s) && s != :none, [x_sel[], y_sel[], z_sel[]])
    return [findfirst(isequal(occursin("|", string(ax)) ? Symbol(split(string(ax), "|")[2]) : ax), manager.plot_vars) for ax in active_plot_axes_syms]
end
function _get_active_title_indices(::Val{:lagrangian}, x_sel, y_sel, z_sel, sim_data)
    spatial_axes = isnothing(sim_data) ? Symbol[] : filter(k -> k != sim_data.domain.time_dim, sim_data.domain.dim_keys)
    return filter(!isnothing, [findfirst(isequal(ax), manager.plot_vars) for ax in spatial_axes])
end

_get_time_vals(::Val{:eulerian}, sim_data, t_dim) = isnothing(t_dim) ? [0.0] : sim_data.axes[t_dim]
_get_time_vals(::Val{:lagrangian}, sim_data, t_dim) = sim_data.t

"""
    _is_spatial_dim(::Val{Mode}, dim_sym, sim_data, kept_syms)

Evaluates whether a given dimension symbol represents a strict spatial coordinate based on the underlying `DomainInfo` and active visualization mode.
Returns a tuple `(is_spatial, is_disabled)`.
"""
_is_spatial_dim(::Val{:eulerian}, dim_sym, sim_data, kept_syms) = (false, !(dim_sym in kept_syms))
function _is_spatial_dim(::Val{:lagrangian}, dim_sym, sim_data, kept_syms)
    is_spatial = dim_sym != sim_data.domain.time_dim
    is_disabled = !is_spatial && !(dim_sym in kept_syms)
    return (is_spatial, is_disabled)
end

function _get_dim_vals(::Val{:eulerian}, s_data, dim_sym)
    idx = findfirst(==(dim_sym), s_data.domain.dim_keys)
    return isnothing(idx) ? nothing : s_data.axes[idx]
end
function _get_dim_vals(::Val{:lagrangian}, s_data, dim_sym)
    return dim_sym == s_data.domain.time_dim ? s_data.t : nothing
end

# ==============================================================================
# --- GENERAL HELPER FUNCTIONS ---
# ==============================================================================

"""
    set_sim_config!(config::SimulationConfig; snapshot = true, copy_config = true)

The primary injection point for connecting a `PDEStudioCore` physics configuration to the `PDEStudio` interactive UI.

This function unpacks the `SimulationConfig`, maps the dynamic parameter sweeps to the available UI sliders, builds the backend-to-frontend symbolic translation dictionaries, and flags the simulation for a (re)run.
With `snapshot = true` (the default) a copy of `config` is kept as the baseline that *Reset Simulation* (see [`reset_sim_config!`](@ref)) returns to.
The studio works on a copy of `config` (returned; `copy_config = false` binds the object itself, for configurations the
studio already owns): what is edited in the window (methods, parameters, the sweep) does not change the
configuration passed in. A configuration without `methods` runs its shared parameters alone, shown
as the single method `:default`.

The studio binds exactly one configuration at a time, by design: binding another replaces the first. Results of
several configurations are shown by combining them into one (methods, a swept parameter), as External Series
([`studio_add_series!`](@ref)) or in separate studios.
"""
function set_sim_config!(config::SimulationConfig; snapshot::Bool = true, copy_config::Bool = true,
                         keep_blueprint::Bool = false)
    # stored runs (the configuration built from their files) are shown with computing off; any other configuration
    # from outside gets the compute setting from before back (the studio's own configuration, `copy_config = false`,
    # stays what it is)
    opened = _opened_match(config)
    isnothing(opened) ? (copy_config && _leave_opened!()) : _enter_opened!(opened)
    copy_config && (config = deepcopy(config))   # the studio edits its own copy: the caller's configuration stays as it was
    # (a configuration from outside isn't a realization of the loaded blueprint; the loaders and presets keep it)
    keep_blueprint || (manager.blueprint = nothing)
    # another setup (swept parameters, solvers) in an open window: the view of the old one doesn't fit (a CSV file
    # applies its own view after this)
    setup = _view_setup(config)
    if !isnothing(manager.bound_setup) && setup != manager.bound_setup
        _reset_config_view!()
        manager.is_open && _reset_open_view!()
    end
    _sweep_changed(config) && _reset_compare_values!()
    manager.bound_setup = setup
    manager.active_config = config
    manager.csv_cache = nothing  # a staged (structural) CSV is superseded by this configuration
    haskey(manager.flags, :Simulation) && (manager.flags[:Simulation][] = true)

    for m_sym in keys(config.methods)
        startswith(string(m_sym), '#') &&
            @warn "Method '$m_sym' starts with #, like the editor's own pages (#order, #methods); rename it to edit it in the Methods tab."
        if m_sym !== :shared && !haskey(manager.labels, m_sym)
            set_label!(m_sym, is_reference_method(m_sym) ? frontend_key(m_sym) : string(m_sym))
        end
    end

    # Explicit `defaults` keep their order: it is the order of the legends and of the "compare methods" subplots
    # (edit it under Simulation → Config → defaults). Without defaults every method is active, references first.
    active_m = isempty(config.defaults) ? sort_methods_robust(collect(keys(config.methods))) :
               Symbol[Symbol(m) for m in unique(config.defaults)]
    filter!(k -> k !== :shared, active_m)
    if isempty(active_m) && isempty(config.methods)
        # a configuration without methods runs the shared parameters alone (`generate_tasks`): one pseudo-method,
        # which runs with the shared parameters as well (`assemble_params` of a method that has no overrides)
        active_m = [DEFAULT_METHOD]
        haskey(manager.labels, DEFAULT_METHOD) || set_label!(DEFAULT_METHOD, "Default")
    end
    config.defaults = active_m
    snapshot && (manager.base_config = deepcopy(config))
    manager.methods[] = copy(active_m)

    # Build UI mappings immediately so CSV loading and layout triggers can use them
    _map_parameters_to_sliders!(config)

    _render_editor!()

    return config
end

"""
    _map_parameters_to_sliders!(config::SimulationConfig)

Binds the swept parameters of `config` (sorted by name) to the parameter sliders `param_1, param_2, …`,
updates the slider labels and rebuilds `manager.plot_vars`. Parameters without a free slider keep
their first value (a warning suggests `set_max_params!`).
"""
function _map_parameters_to_sliders!(config::SimulationConfig)
    real_params = sort!(collect(keys(config.varied)))
    if length(real_params) > manager.max_params
        @warn "The configuration sweeps $(length(real_params)) parameters, but the studio has only $(manager.max_params) parameter sliders. " *
              "Call `set_max_params!($(length(real_params)))` before `launch_plotter()`; parameters without a slider stay at their first value."
    end

    param_map = Dict{Symbol, Symbol}()
    reverse_map = Dict{Symbol, Symbol}()
    for i in 1:manager.max_params
        p_key = Symbol("param_$i")
        lbl_obs = get(manager.widgets, Symbol("param_$(i)_label"), nothing)
        if i <= length(real_params)
            param_map[p_key] = real_params[i]
            reverse_map[real_params[i]] = p_key
            isnothing(lbl_obs) || (lbl_obs[] = frontend_key(real_params[i]) * ":")
        else
            isnothing(lbl_obs) || (lbl_obs[] = "Unused:")
            # (a parameter that takes this slider later starts at its first value)
            delete!(manager.slider_cache, p_key)
            delete!(manager.pending_sliders, p_key)
            haskey(manager.widgets, p_key) && (manager.widgets[p_key].range[] = [0.0])
        end
    end

    for base_sym in get_base_variables()
        base_lbl_key = Symbol("$(base_sym)_label")
        haskey(manager.widgets, base_lbl_key) && (manager.widgets[base_lbl_key][] = frontend_key(base_sym) * ":")
    end

    # a slider that shows another parameter now (e.g. a parameter added to the sweep): its position doesn't fit it
    for (slot, param) in param_map
        get(manager.param_map, slot, param) === param && continue
        delete!(manager.slider_cache, slot)
        delete!(manager.pending_sliders, slot)
        haskey(manager.widgets, slot) && manager.widgets[slot].range[] != [0.0] && (manager.widgets[slot].range[] = [0.0])
    end
    manager.param_map = param_map
    manager.reverse_map = reverse_map
    manager.plot_vars = Symbol[real_params; get_base_variables()]
    _sync_slider_rows!()
    return nothing
end

const _FIGURE_PATH = Ref{Union{Nothing, String}}(nothing)

"""
    set_figure_path!(path = nothing) -> String

Sets the folder the studio saves its figures in: exports go to `<figure path>/figures` (static frames) and
`<figure path>/animations`, and [`studio_snapshot`](@ref) writes to `<figure path>/snapshots`. `nothing` (the
default) uses the save path of the data (`get_save_path()`). With data on a server, e.g. a mounted drive given to
`set_save_path!`, this keeps the figures on your own computer:

```julia
set_save_path!("/mnt/cluster/results")    # the data (cached runs) stays on the server
set_figure_path!("~/Pictures/study")      # figures and animations are saved locally
```

The folder is created (`~` is expanded). Presets and browser uploads stay under the save path. Returns the figure
path (see [`get_figure_path`](@ref)).
"""
function set_figure_path!(path::Union{Nothing, AbstractString} = nothing)
    if isnothing(path)
        _FIGURE_PATH[] = nothing
    else
        dir = abspath(expanduser(String(path)))
        mkpath(dir)
        _FIGURE_PATH[] = dir
    end
    return get_figure_path()
end

"""
    get_figure_path() -> String

The folder the studio saves figures, animations and snapshots in: the one set with [`set_figure_path!`](@ref), or the
save path of the data (`get_save_path()`).
"""
get_figure_path() = something(_FIGURE_PATH[], get_save_path())

"""
    find_config_csv(name::AbstractString)

Locates a configuration file (a state file, `.toml` or `.csv`, or a Julia file given with its `.jl` extension) by file
name: an existing path is returned as is; otherwise the working directory,
the export folders `figures` and `animations` of the figure path (see [`set_figure_path!`](@ref)) and of the save path, the preset folders and `./Experiments` (one level of subfolders each) are searched.
A name without one of these extensions means a state file: `<name>.toml` and `<name>.csv` are looked for (the format of
`PDEStudio.DEFAULT_STATE_FORMAT` first, in each folder). Returns the path or `nothing`.
"""
function find_config_csv(name::AbstractString)
    candidate = strip(name)
    isfile(candidate) && return String(candidate)
    has_ext = any(ext -> endswith(lowercase(candidate), ext), (".csv", ".toml", ".jl"))
    filenames = has_ext ? [String(candidate)] : [candidate * ext for ext in _state_exts()]
    for filename in filenames
        isfile(filename) && return filename
    end

    search_dirs = [
        pwd(),
        (joinpath(root, sub) for root in unique([get_figure_path(), get_save_path()]) for sub in ("figures", "animations"))...,
        preset_dir(),
        sim_preset_dir(),
        joinpath(pwd(), "Experiments"),
    ]
    for dir in search_dirs
        isdir(dir) || continue
        for filename in filenames
            test_path = joinpath(dir, filename)
            isfile(test_path) && return test_path
        end
        for subdir in readdir(dir; join = true), filename in filenames
            isdir(subdir) || continue
            test_path = joinpath(subdir, filename)
            isfile(test_path) && return test_path
        end
    end
    return nothing
end

"""
    set_sim_config!(builder::Function)

Binds the configuration that the function `builder` builds (a function without arguments that returns a
`SimulationConfig`, e.g. `set_sim_config!(test_advection_1d)`, without calling it yourself) and remembers the
function as the configuration's *blueprint*: exports name it (`Metadata, General, blueprint_function`), and loading
such an export calls it again (after the configuration's source files, copied into its blueprint folder, ran), so
the export gets its objects (structs such as boundary conditions) back. Several builders of the same code share one
blueprint folder; the CSV names its builder. The function must be found again by its name: one the target module
defines (`set_target_module!`; or one of PDEStudioCore's examples), or one the configuration's source files define.
Any other function (an anonymous one, a local one, one defined in the REPL) is bound like the configuration it
returns. Returns the bound configuration.
"""
function set_sim_config!(builder::Function)
    config = _builder_file_last!(to_simulation_config(builder, string(nameof(builder))), builder)
    blueprint = _function_blueprint(builder, config)
    bound = set_sim_config!(config)
    manager.blueprint = blueprint
    return bound
end

"""
    set_sim_config!(file::AbstractString)

Loads a configuration from a file: a state file (exports, presets, TOML or CSV; applied with `load_and_apply_csv!`) or a Julia file
whose last expression is the `SimulationConfig` (or a function returning it; run with `load_config_file!`, which
**executes its code**). `file` is a path or a file name searched for with `find_config_csv` (a name without
extension means a state file, `.toml` or `.csv`). Returns `true` if the file changes structural UI limits (the change is staged until *Run
Simulation*), `false` otherwise, and `nothing` if no file was found. A run file (`.jld2`) is opened as a stored run,
`set_sim_config!([file])` (see `set_sim_config!(files)`).

An export of a studio of stored runs (see `set_sim_config!(files)`) rebuilds its configuration from the run files it
names that are in the data folder of the current save path (those missing are left out, and the status line says
so), with the exported view.
"""
function set_sim_config!(file::AbstractString)
    _is_run_file(file) && return set_sim_config!([file])   # (a stored run, see `set_sim_config!(files)`)
    filepath = find_config_csv(file)
    if isnothing(filepath)
        @warn "Configuration file '$file' not found."
        return nothing
    end
    return endswith(lowercase(filepath), ".jl") ? load_config_file!(filepath) : load_and_apply_csv!(filepath)
end

# ------------------------------------------------------------------------------
# Stored runs as the configuration (PDEStudioCore's `config_from_files`)
# ------------------------------------------------------------------------------

# Throws a clear error if the loaded PDEStudioCore can't open stored runs (see `_HAS_CONFIG_FROM_FILES`)
function _require_config_from_files()
    _HAS_CONFIG_FROM_FILES && return nothing
    version = something(pkgversion(PDEStudioCore), "unknown")
    throw(ErrorException("Opening stored runs needs a newer PDEStudioCore: the loaded version $version " *
                         "($(pathof(PDEStudioCore))) has no `config_from_files` (added after 0.12.3). Update PDEStudioCore " *
                         "(`pkg> up PDEStudioCore`), or `pkg> dev` a PDEStudioCore that has it."))
end

_is_run_file(path::AbstractString) = endswith(lowercase(strip(path)), ".jld2")

# A run file given by its path, or by its name in the data folder of the save path (`<hash>.jld2`)
function _run_file_path(name::AbstractString)
    path = expanduser(String(strip(name)))
    (isfile(path) || islink(path) || dirname(path) != "") && return path
    in_store = joinpath(get_save_path(), "data", path)
    return isfile(in_store) ? in_store : path
end

"""
    _config_of_run_files(files; labels = nothing) -> SimulationConfig

The configuration of stored runs: PDEStudioCore's `config_from_files` (one method per file, named by `labels`, default
`run_1`, `run_2`, …; one file without a label: no methods), which refuses files that aren't runs of the store (e.g.
outside the data folder of the save path) with an `ArgumentError` saying what to do: nothing is copied or written. The
result is remembered (`manager.files_candidate`): binding exactly this object opens the runs (computing off).
"""
function _config_of_run_files(files::AbstractVector; labels = nothing)
    _require_config_from_files()
    paths = String[_run_file_path(f) for f in _run_file_list(files)]
    config = Base.invokelatest(PDEStudioCore.config_from_files, paths; labels = labels)
    manager.files_candidate = (config = config, files = String[abspath(p) for p in paths],
                               labels = Symbol[Symbol(m) for m in config.defaults])
    return config
end

# The run files of a list as `String`s. Any vector is taken (`run_all_simulations(…).files` is a
# `Vector{Union{Nothing, String}}`, and `filter(!isnothing, …)` keeps that type); a `nothing` entry (a run that isn't
# stored) or anything else that isn't a path is refused with a message saying what to do
function _run_file_list(files::AbstractVector)
    i = findfirst(isnothing, files)
    isnothing(i) ||
        throw(ArgumentError("run files: entry $i is `nothing`, a run that isn't stored (`run_all_simulations` leaves " *
                            "`nothing` for runs it didn't compute or load, e.g. with computing off); leave those out " *
                            "(`filter(!isnothing, s.files)`) or compute them first"))
    j = findfirst(f -> !(f isa AbstractString), files)
    isnothing(j) || throw(ArgumentError("run files: entry $j is $(repr(files[j])), not the path of a run file"))
    return String[String(f) for f in files]
end

# The stored runs `config` was built from (`_config_of_run_files`), or `nothing` for any other configuration
function _opened_match(config)
    c = manager.files_candidate
    return !isnothing(c) && c.config === config ? c : nothing
end

# Shows stored runs: computing is off while they are shown (`_run_simulations` never computes for them), and the
# setting from before comes back with the next configuration (`_leave_opened!`)
function _enter_opened!(c)
    isempty(manager.opened_files) && (manager.compute_before = _COMPUTE[])
    manager.opened_files = copy(c.files)
    manager.opened_labels = copy(c.labels)
    set_compute!(false)
    return nothing
end

function _leave_opened!()
    isempty(manager.opened_files) && return nothing
    before = something(manager.compute_before, true)
    manager.opened_files = String[]
    manager.opened_labels = Symbol[]
    manager.compute_before = nothing
    set_compute!(before)
    return nothing
end

# The run files and the method names an exported CSV of a studio of stored runs names (`Metadata, General,
# opened_files` / `opened_labels`), or `nothing` for any other CSV
function _csv_opened_runs(parsed::Dict)
    general = get(get(parsed, "Metadata", Dict()), "General", Dict())
    as_list(v) = v isa AbstractString ? (isempty(strip(v)) ? String[] : String[v]) :
                 v isa Symbol ? String[string(v)] :
                 v isa AbstractVector ? String[string(x) for x in v] : nothing
    files = as_list(get(general, "opened_files", nothing))
    (isnothing(files) || isempty(files)) && return nothing
    labels = something(as_list(get(general, "opened_labels", String[])), String[])
    if !isempty(labels) && length(labels) != length(files)
        @warn "The CSV names $(length(files)) opened run files and $(length(labels)) labels: the runs are named run_1, run_2, …"
        labels = String[]
    end
    return (files = files, labels = labels)
end

# The configuration of an exported studio of stored runs: rebuilt from the run files it names that are in the data
# folder of the current save path (`config_from_files`; the others are left out and noted), with the active methods
# and their order as exported. An error if none of them is there.
function _csv_runs_config(opened, parsed::Dict, filepath::AbstractString)
    _require_config_from_files()
    data_dir = joinpath(get_save_path(), "data")
    found = findall(f -> isfile(joinpath(data_dir, f)), opened.files)
    general = get(get(parsed, "Metadata", Dict()), "General", Dict())
    origin = get(general, "save_path", nothing)
    where_ = isnothing(origin) ? "" : " (they were in $(origin)/data)"
    isempty(found) &&
        throw(ArgumentError("$(basename(filepath)) shows stored runs, and none of its $(length(opened.files)) run files " *
                            "is in $data_dir$where_: set the save path to their store (`set_save_path!`), or bring " *
                            "them in with `import_sim_data`"))
    if length(found) < length(opened.files)
        gone = setdiff(eachindex(opened.files), found)
        names = isempty(opened.labels) ? opened.files[gone] : ["$(opened.labels[i]) ($(opened.files[i]))" for i in gone]
        note = "$(length(gone)) of its $(length(opened.files)) runs are not in $data_dir$where_ and are left out"
        @warn "Loading $(basename(filepath)): $note: " * join(names, ", ")
        manager.source_note = join(filter(!isempty, [manager.source_note, note]), "; ")
    end
    labels = isempty(opened.labels) ? nothing : opened.labels[found]
    config = _config_of_run_files([joinpath(data_dir, f) for f in opened.files[found]]; labels = labels)
    defaults = get(get(get(parsed, "Simulation", Dict()), "Config", Dict()), "defaults", nothing)
    defaults isa Union{Symbol, AbstractString} && (defaults = [defaults])
    if defaults isa AbstractVector
        active = Symbol[Symbol(string(m)) for m in defaults if Symbol(string(m)) in config.defaults]
        isempty(active) || (config.defaults = active)   # (the labels stay in the order of the files)
    end
    return config
end

# Run files opened together with an exported CSV (a drop, `set_sim_config!([csv, files...])`): the CSV opens the runs
# it names from the store; the run files given must be runs of the store as well (checked by `config_from_files`,
# whose error says what to do; nothing is copied), and the CSV must be an export of stored runs.
function _check_runs_with_csv(csv::AbstractString, runs::AbstractVector)
    _require_config_from_files()
    opened = _csv_opened_runs(first(_read_state(csv)))
    isnothing(opened) &&
        throw(ArgumentError("$(basename(csv)) doesn't show stored runs (it names no opened_files): load it alone, or " *
                            "open the run files alone"))
    isempty(runs) || Base.invokelatest(PDEStudioCore.config_from_files, String[_run_file_path(r) for r in runs])
    return nothing
end

"""
    set_sim_config!(files::AbstractVector; labels = nothing) -> SimulationConfig

Opens stored runs: binds **one** configuration built from the run files (`<save path>/data/<hash>.jld2`, by path or by
name), one method per file, with PDEStudioCore's `config_from_files`: the methods are named by `labels` (one per
file, in their order; default `run_1`, `run_2`, …; one file without a label is the configuration without methods,
`:default`), the parameters all files share are `shared`, all others (also one that differs between them) are the
methods' parameters, so the runs have no slider of their own but are compared as methods. Only the parameters of the
files are read, without the solver or the code that made them.

**Computing is off** while the runs are shown ([`set_compute!`](@ref)`(false)`; *Run Simulation* only loads what is
stored, and nothing is written into the run files); the setting from before comes back when another configuration is
bound. Only runs of the store are opened: files outside the data folder of the save path, or not at their own name,
are refused with an `ArgumentError` that says what to do (set the save path to their store, `set_save_path!`, or
bring them in with `import_sim_data`); they are never copied. Run *Run Simulation* (`studio_press!(:run)`) to show
them in an open window (Load in the window does both); `launch_plotter(files)` opens a
window with them. An export of such a studio (CSV) names its run files: loading it again
(`set_sim_config!` with the CSV, or the CSV together with the run files)
rebuilds the configuration from those that are in the store, with the exported view.

`files` may hold one exported state file (TOML or CSV) of a studio of stored runs together with run files (as dropped together onto the
window): the run files are checked to be runs of the store and the CSV is loaded (its return value).

`files` may be any vector of paths, e.g. `filter(!isnothing, s.files)` of a `run_all_simulations` result (a
`Vector{Union{Nothing, String}}`); a `nothing` entry (a run that isn't stored) is refused with an `ArgumentError`.

Needs a PDEStudioCore with `config_from_files` (newer than 0.12.3); with an older one it throws an error saying so.

```julia
set_save_path!("results")
files = find_sim_data(Dict(:sim_func_name => :cad_solver); verbose = false)
set_sim_config!(files; labels = ["cons", "ghost", "gas"]); studio_press!(:run)
```
"""
function set_sim_config!(files::AbstractVector; labels = nothing)
    files = _run_file_list(files)
    csvs = filter(_is_state_path, files)
    others = filter(f -> !_is_run_file(f) && !_is_state_path(f), files)
    (isempty(others) && length(csvs) <= 1) ||
        throw(ArgumentError("open run files (.jld2), or one exported state file (.toml, .csv) of stored runs with its run files; got " *
                            join(basename.(files), ", ")))
    if !isempty(csvs)
        isnothing(labels) || throw(ArgumentError("labels: the CSV names the runs' labels"))
        csv = something(find_config_csv(only(csvs)), only(csvs))
        _check_runs_with_csv(csv, filter(_is_run_file, files))
        return set_sim_config!(csv)
    end
    return set_sim_config!(_config_of_run_files(files; labels = labels))
end

"""
    reset_plotter!()

Closes the studio window: closes the active display screen, empties its `Figure`, stops a running animation and
detaches the window's reactive listeners (no ghost updates or leaks during hot reloads).

It is not a full reset: the bound configuration, the look options (axis limits, styles, ...), labels and External
Series are kept on purpose, so the next [`launch_plotter`](@ref) shows them again. For a clean studio, e.g. between
two panels of a script, use [`reset_manager!`](@ref)`()`: it closes the window too and clears all of that (the save
and figure paths, the mode, the allowed dimensions and the number of parameter sliders stay).
"""
function reset_plotter!()
    fig = manager.master_fig
    
    if !isnothing(fig)
        try
            screen = Makie.getscreen(fig.scene)
            if !isnothing(screen); close(screen); end
        catch
        end
        empty!(fig)
    end
    
    manager.is_open = false
    manager.master_fig = nothing
    manager.camera_locked[] = false
    manager.view_context = nothing
    manager.pending_domain = nothing

    # Stop a running animation (its timer would keep driving the sliders of the closed window)
    timer = manager.animation_timer[]
    isnothing(timer) || close(timer)
    manager.animation_timer[] = nothing
    manager.is_animating[] = false
    
    for (k, obs) in manager.triggers
        if k != :Simulation
            empty!(obs.listeners)
        end
    end

    for (k, listener_node) in manager.listeners
        if k != :Simulation
            if listener_node isa Vector
                for l in listener_node; off(l); end
            else
                off(listener_node)
            end
        end
    end
    
    for k in collect(keys(manager.listeners))
        k === :Simulation || delete!(manager.listeners, k)  # switched off above
    end
    empty!(manager.widgets)  # widgets of the closed window; the caches keep their state
    empty!(manager.panels)
    empty!(manager.park_slots)
    empty!(manager.editor_view)
    empty!(manager.allowed_styles)
    manager.panel_park = nothing
    manager.tab_area = nothing
    manager.plot_window_initialized[] = false

    @info "Studio window closed (options, labels and External Series are kept: reset_manager!() clears them)"
end

function launch_plotter(builder::Function; kwargs...)
    # (a function that builds the configuration: bound as `set_sim_config!(builder)` binds it, with its blueprint)
    config = _builder_file_last!(to_simulation_config(builder, string(nameof(builder))), builder)
    fig = launch_plotter(config; kwargs...)
    manager.blueprint = _function_blueprint(builder, config)
    return fig
end

"""
    launch_plotter(files::AbstractVector; labels = nothing, style = nothing) -> Figure

Opens a studio window with stored runs: one configuration built from the run files, one method per file (`labels`,
default `run_1`, `run_2`, …), with computing off, as `set_sim_config!(files)` describes (see [`set_sim_config!`](@ref)) (files outside the data folder of the save path are
refused with an error that says what to do). `style` as for `launch_plotter(config)`. `files` may be any vector of
paths, such as `filter(!isnothing, s.files)` of a `run_all_simulations` result; a `nothing` entry (a run that isn't
stored) is refused with an `ArgumentError` that says to leave it out.

```julia
set_save_path!("results")
fig = launch_plotter(find_sim_data(Dict(:N => 200); verbose = false); labels = ["cons", "gas"], style = :lines)
```
"""
function launch_plotter(files::AbstractVector; labels = nothing, style::Union{Nothing, Symbol} = nothing)
    return launch_plotter(_config_of_run_files(files; labels = labels); style = style)
end

"""
    launch_plotter(config = nothing; style = nothing, compute = nothing) -> Figure

Builds the studio window and returns its `Figure` (show it with `display`, or use [`@launch`](@ref), which does).

- `compute = false`: compute nothing, show what is stored (missing runs stay gaps and are listed); sets
  [`set_compute!`](@ref) for the session (`nothing` keeps the setting). With computing off, a configuration bound
  before (`set_sim_config!`, e.g. a loaded CSV) is shown right away, as with *Run Simulation*.
- `style`: the plot style to start with, a group (`:lines`, `:scatter`, `:contour`, `:heatmap`, `:volume`,
  `:particles`: its first style) or a style (e.g. `:heatmap_surface`, `:contour_3d`, `:particles_2d`). The axes
  follow from the data: a 2D style shows `x` and `y`, or `x` and `t` for 1D data. The particle styles draw the data
  as particles (Lagrangian), all others on a grid (Eulerian); data of the other kind is converted.
- `config`: a `SimulationConfig` to bind and run, or a function without arguments that builds one
  (`launch_plotter(test_heat_2d)`: the function is remembered as the configuration's blueprint, see
  [`set_sim_config!`](@ref)). It is run first (the results are cached), so the window starts
  with the right setup: without a `style`, particle data opens in a particle style; axes the window doesn't know
  yet (such as a time axis `:iteration`) are added (see [`set_allowed_dims!`](@ref)). A configuration with other
  swept parameters or solvers than the bound one starts with its default view (plotted axes, sliders, animation
  target, comparison, camera); launching the same setup again keeps the plotted axes, slider positions and
  comparison of the last window (a locked camera is unlocked). `set_sim_config!` does the same in an open window.

```julia
fig = launch_plotter(; style = :heatmap)              # empty window, heatmaps once data arrives
fig = launch_plotter(test_heat_2d(); style = :heatmap)
display(fig)
```
"""
function launch_plotter(config::Union{Nothing, SimulationConfig} = nothing; style::Union{Nothing, Symbol} = nothing,
                        compute::Union{Nothing, Bool} = nothing)
    if !isnothing(config)   # (stored runs: computing off before they are run; another configuration: the setting before)
        opened = _opened_match(config)
        isnothing(opened) ? _leave_opened!() : _enter_opened!(opened)
    end
    isnothing(compute) || set_compute!(compute)
    manager.launch_run = nothing
    plot_style = isnothing(style) ? nothing : _resolve_plot_style(style)   # (an unknown style throws before running)
    # (the new configuration isn't a realization of a loaded export's blueprint: it runs on its own sources, while the
    # studio keeps the old binding until `set_sim_config!(config)` below replaces it)
    launch_run = isnothing(config) ? nothing : _without_blueprint(() -> _prepare_for_config!(config, style))
    # the view of another setup doesn't fit this one (a relaunch of the same setup keeps it)
    fresh = !isnothing(config) && _view_setup(config) != manager.bound_setup
    !isnothing(config) && _sweep_changed(config) && _reset_compare_values!()

    reset_plotter!()
    if fresh   # (after `reset_plotter!`: until then the old window, e.g. its animation, can still move the sliders)
        _reset_config_view!()
        manager.bound_setup = _view_setup(config)
    end

    master_fig = Figure()
    ctrl_layout = master_fig[1, 1] = GridLayout()
    plot_layout = master_fig[1, 2] = GridLayout(alignmode = Outside())  # titles and labels inside: no extra height for the controls
    
    create_controls(ctrl_layout)
    isnothing(plot_style) || _set_public_style!(manager.widgets[:plot_style], plot_style)
    # A configuration bound before launching needs its slider labels and mapping on the new widgets.
    isnothing(manager.active_config) || _map_parameters_to_sliders!(manager.active_config)
    setup_ui_interactions!(master_fig, plot_layout, Val(manager.mode[]))

    manager.is_open = true
    manager.master_fig = master_fig

    setup_plot_window!(master_fig, plot_layout)
    _resize_to_settled_layout!(master_fig)
    if !isnothing(config)
        set_sim_config!(config)
        manager.launch_run = launch_run   # (what the status line reports after the window's first run)
        force_simulation()
    elseif !isnothing(manager.active_config) && !_COMPUTE[]
        # (a configuration bound before, e.g. a loaded CSV: with computing off, the window shows what is stored and lists
        # the missing runs, as Run Simulation does; nothing is computed or written)
        force_simulation()
    end
    return master_fig 
end

"""
    @launch [style] [config]

Opens the studio and shows it, optionally with a plot style and a configuration to run:

```julia
@launch                              # the empty studio
@launch heatmap                      # heatmaps once data arrives
@launch test_advection_1d()          # run a configuration and show it
@launch heatmap test_heat_2d()       # both
@launch contour_3d my_config         # a specific style (see `launch_plotter`) and a variable
@launch particles test_particles_2d()   # the particles at their positions
```

The same as `display(launch_plotter(config; style))` (see [`launch_plotter`](@ref)); in a browser (WGLMakie) the
returned figure is shown by whoever displays it (REPL, notebook, Bonito app) instead. Returns the `Figure`.
"""
macro launch(args...)
    style, config = nothing, nothing
    for a in args
        if a isa Symbol && _is_plot_style_name(a)
            isnothing(style) || throw(ArgumentError("@launch: two plot styles, $(style.value) and $a"))
            style = QuoteNode(a)
        elseif isnothing(config)
            config = esc(a)
        else
            bad = args[1]
            throw(ArgumentError("@launch takes a plot style and a configuration; `$bad` is not a plot style " *
                                "(groups: lines, scatter, contour, heatmap, volume, particles, or a style such as heatmap_surface)"))
        end
    end
    return :(PDEStudio._launch_and_show($config, $style))
end

function _launch_and_show(config, style)
    config isa Union{Nothing, SimulationConfig} ||
        throw(ArgumentError("@launch: expected a SimulationConfig, got a $(typeof(config)) (or an unknown plot style)"))
    fig = launch_plotter(config; style = style)
    _in_browser() || display(fig)
    return fig
end

_in_browser() = (b = Makie.current_backend(); !ismissing(b) && !isnothing(b) && nameof(b) === :WGLMakie)

# Every style name and group `launch_plotter(; style)` accepts
_is_plot_style_name(s::Symbol) = s === :particles || _is_particle_style(s) || haskey(EULERIAN_PLOT_STYLE_OPTIONS, s) ||
                                 haskey(PLOT_DIM_MAP, s)

# A style group or style name -> the user-facing style (the particle styles draw Lagrangian data)
function _resolve_plot_style(style::Symbol)
    _is_particle_style(style) && return style
    style === :particles && return :particles_1d          # the particles' dimension picks 2D / 3D
    style === :scatter_surface && return :particles_surface   # a particle-only plot type
    haskey(PLOT_DIM_MAP, style) && return style
    haskey(EULERIAN_PLOT_STYLE_OPTIONS, style) && return EULERIAN_PLOT_STYLE_OPTIONS[style][1][2]
    grid = Symbol[o[2] for opts in values(EULERIAN_PLOT_STYLE_OPTIONS) for o in opts]
    throw(ArgumentError("unknown plot style $(repr(style)): use a group (lines, scatter, contour, heatmap, volume, " *
                        "particles) or a style ($(join(sort([grid; collect(keys(PARTICLE_STYLES))]), ", ")))"))
end

# What the view of a window depends on: the swept parameters and the solvers of a configuration
function _view_setup(config::SimulationConfig)
    solvers = [get(config.shared, :sim_func_name, nothing); [get(m, :sim_func_name, nothing) for m in values(config.methods)]]
    return (sort!(string.(collect(keys(config.varied)))), sort!(unique(string.(filter(!isnothing, solvers)))))
end

# Whether `config` sweeps other values than the bound configuration (the values a comparison shows may not exist)
_sweep_changed(config::SimulationConfig) = isnothing(manager.active_config) || manager.active_config.varied != config.varied

# Back to comparing all values (Compare Values; `all` is the default of a new window)
function _reset_compare_values!()
    for key in (:compare_values, :line_values)
        manager.layout_cache[key] = "all"
        haskey(manager.widgets, key) && _set_values_text!(manager.widgets[key], "all")
    end
    return nothing
end

# Forgets the view of the last configuration (the windows keep it in caches that outlive them): plotted axes,
# component, slider positions, animation target, comparison and camera. The plot style, layout and look are kept.
function _reset_config_view!()
    empty!(manager.plot_cache)
    empty!(manager.slider_cache)
    empty!(manager.pending_sliders)
    empty!(manager.pending_menus)
    manager.exploration_cache = Dict{Symbol, Any}(:anim_target => :none, :component => 1)
    manager.layout_cache[:compare_target] = :none
    manager.compare_state = (:none, nothing, String[], Any[])
    manager.layout_cache[:line_target] = :methods
    manager.line_state = (:methods, nothing, String[], Any[])
    empty!(manager.series)
    empty!(manager.series_labels)
    empty!(manager.series_style)
    manager.camera_cache = Dict{Symbol, Any}()
    manager.view_context = nothing
    manager.methods.val = Symbol[]   # (the first layout of the window would look for data of the old methods)
    return nothing
end

# The view of an open window as a new window has it: no animation, comparison or locked camera, axis menus and
# sliders without choices (the next data chooses the axes and the slider positions again)
function _reset_open_view!()
    w = manager.widgets
    timer = manager.animation_timer[]   # (its timer would keep driving a slider of the new setup)
    isnothing(timer) || close(timer)
    manager.animation_timer[] = nothing
    manager.is_animating[] = false
    manager.camera_locked[] && (manager.camera_locked[] = false)
    if haskey(w, :compare_target)
        i = findfirst(o -> o[2] === :none, w[:compare_target].options[])
        isnothing(i) || w[:compare_target].i_selected[] == i || (w[:compare_target].i_selected[] = i)
    end
    if haskey(w, :line_target)
        i = findfirst(o -> o[2] === :methods, w[:line_target].options[])
        isnothing(i) || w[:line_target].i_selected[] == i || (w[:line_target].i_selected[] = i)
    end
    for k in [[Symbol("param_", i) for i in 1:manager.max_params]; get_base_variables()]
        haskey(w, k) && w[k].range[] != [0.0] && (w[k].range[] = [0.0])
    end
    # (under the lock of Chain A: it would refill the menus from the old data when their options change, and the
    # first entry of the refilled menu, e.g. a swept parameter, would be chosen)
    held = manager.locks[:Menu_A]
    manager.locks[:Menu_A] = true
    try
        for k in (:x_axis, :y_axis, :z_axis, :u_axis, :anim_target)
            haskey(w, k) || continue
            w[k].options[] = Any[menu_opt(:none)]
            w[k].i_selected[] = 1
        end
    finally
        manager.locks[:Menu_A] = held
    end
    if haskey(w, :component)
        w[:component].options[] = Any[(frontend_key(:component_1), 1)]
        w[:component].i_selected[] = 1
    end
    return nothing
end

# `f()` with no blueprint bound (`_blueprint_dir`: the sources of a loaded export are its blueprint's), for a
# configuration from outside that runs before it is bound; the blueprint before is bound again afterwards, also when
# `f` fails, so a launch that fails doesn't take it from the configuration the studio still holds
function _without_blueprint(f)
    bp = manager.blueprint
    manager.blueprint = nothing
    try
        return f()
    finally
        manager.blueprint = bp
    end
end

# Runs `config` (cached) and sets the data kind and the dimensions its data needs before the window is built.
function _prepare_for_config!(config::SimulationConfig, style)
    @info "Running the configuration before opening the studio (the results are cached)..."
    summary = nothing
    elapsed = @elapsed (summary = _run_simulations(config; calculate_stats = true, force_overwrite = false))
    data = _template_data(config)
    isnothing(data) && return (summary, elapsed)
    # the style decides the data (particles or grid); without one, particle data opens in a particle style
    mode = isnothing(style) ? (data isa LSimData ? :lagrangian : :eulerian) : _style_mode(_resolve_plot_style(style))
    if mode !== manager.mode[]
        reset_plotter!()                  # the window is rebuilt anyway
        set_mode!(mode)
    end
    _allow_dims_of!(data.domain)
    return (summary, elapsed)   # (the summary of the run and its seconds)
end

# =================================
# --- LAYOUT & RENDER HANDLERS ---
# =================================
"""
    setup_plot_window!(master_fig::Figure, plot_layout::GridLayout)

Bootstraps the top-level trigger listeners responsible for layout management. 

This function establishes the core reactive loop that detects when structural changes are needed (e.g., adding comparison columns or changing the plot styles). It handles safely destroying the old sub-layout, preserving the user's camera angles, and injecting the new plot primitives.
"""
function setup_plot_window!(master_fig::Figure, plot_layout::GridLayout)
    if manager.plot_window_initialized[]; return; end
    manager.plot_window_initialized[] = true

    # Store observers globally
    manager.main_render_observers = ObserverFunction[]

    function rebuild_plot_layout!()
        if manager.camera_locked[]
            if manager.skip_next_camera_extract
                manager.skip_next_camera_extract = false
            else
                extract_and_store_camera_state!(plot_layout)
            end
        end

        ptype_sym = manager.widgets[:plot_style].selection[]
        
        sim_data = nothing
        if !isempty(manager.plot_data[])
            sim_data = _get_first_valid(_primary_sweep(manager.plot_data[]))
        end

        # Safely clear old observers
        for obs in manager.main_render_observers; off(obs); end
        empty!(manager.main_render_observers)
        empty!(manager.caches)
        
        for c in copy(plot_layout.content)
            if c.content isa Makie.Block; delete!(c.content); end
        end
        trim!(plot_layout)
        
        switch_ui_plot_type!(ptype_sym)
        
        new_obs = setup_render_lift!(master_fig, plot_layout, Val(ptype_sym))
        if !isnothing(new_obs); append!(manager.main_render_observers, new_obs); end
    end

    manager.listeners[:Data] = on(manager.triggers[:Data]) do _
        @with_lock :Data begin
            _handle_data_fetch_trigger!()
        end
        manager.flags[:Layout][] = false
        manager.triggers[:Layout][] += 1
    end

    manager.listeners[:Layout] = on(manager.triggers[:Layout]) do _
        @with_lock :Layout begin
            try
                _handle_layout_trigger!(rebuild_plot_layout!)
            catch e
                e isa InterruptException && rethrow()   # (an interrupt is no drawing failure: it stops the caller)
                # (like the plot step: e.g. a configuration PDEStudioCore refuses; the studio stays usable)
                @error "Rebuilding the layout failed." exception = (e, catch_backtrace())
                manager.render_failures += 1
                _status!("Layout failed: $(_short(rstrip(first(split(sprint(showerror, e), '\n')), '.'), 90))", :error)
            end
        end
        manager.flags[:Plot][] = false
        manager.triggers[:Plot][] += 1
    end
    
    manager.listeners[:Plot_Click_Sync] = on(manager.widgets[:plot_button].clicks) do _
        if manager.flags[:Simulation][] || manager.flags[:Layout][]
            return 
        end
        manager.flags[:Plot][] = false
        manager.triggers[:Plot][] += 1
    end

    manager.listeners[:Layout_Apply_Sync] = on(manager.widgets[:layout_apply].clicks) do _
        if manager.flags[:Simulation][]
            return 
        end
        manager.flags[:Layout][] = false
        manager.triggers[:Layout][] += 1
    end

    prev_leg_struct = Ref((false, :none, :none))
    manager.listeners[:Legend_Sync] = onany(manager.widgets[:legend_base].selection, manager.widgets[:legend_add].selection) do _...
        curr = _parse_legend_position()
        p = prev_leg_struct[]
        
        if (!curr[1] && !p[1])
            manager.triggers[:UI][] += 1
        else
            prev_leg_struct[] = curr
            manager.flags[:Layout][] = true
        end
    end

    manager.triggers[:Layout][] += 1
end

# ==============================================================================
# --- MAIN TOP-LEVEL RENDER LIFT ---
# ==============================================================================

"""
    setup_render_lift!(master_fig::Figure, plot_layout::GridLayout, ::Val{T}) where T

The highly orchestrated reactive pipeline that binds UI slider movements directly to the Makie rendering primitives.

# Pipeline Architecture
1. **Initialize Layout:** Constructs the specific axes, sub-plots, and colorbars required by the active plot style `T`.
2. **The Waterfall:** Establishes a strict cascade of hierarchical locks (`:Plot` -> `:Slider` -> `:PlotData` -> `:UI`) to ensure that heavy data-fetching routines only execute once per frame, preventing race conditions and UI stuttering during rapid user interaction.
3. **Cache Synchronization:** Ensures that any manual adjustments made by the user are persistently synced to the global state cache for robust serialization.
"""
function setup_render_lift!(master_fig::Figure, plot_layout::GridLayout, ::Val{T}) where T
    
    # 1. Initialize complete layout structure and unpack necessary state handles
    axes, num_plots, compare_labels, x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs, has_colorbar = _initialize_render_layout!(plot_layout, Val(T))

    # 2. Wire up the top-level trigger pipelines
    manager.listeners[:Plot] = on(manager.triggers[:Plot]) do _
        local success = false
        @with_lock :Plot begin
            try
                success = _handle_plot_trigger!(Val(T), plot_layout, axes, num_plots, compare_labels, x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs, _build_param_indices, _mutate_compare_vals)
            catch e
                e isa InterruptException && rethrow()   # (an interrupt is no drawing failure: it stops the caller)
                # Keep the studio usable: the user can change the style or option that failed and update again.
                @error "Updating the plot failed; the current plot style or options could not be drawn for this data. " *
                       "Change them (e.g. the plot style, colours or levels) and click 'Update Plot' again." exception = (e, catch_backtrace())
                manager.render_failures += 1
                _status!("Drawing failed: $(_short(rstrip(first(split(sprint(showerror, e), '\n')), '.'), 60)). " *
                         "Change the style or options.", :error)
                success = false
            end
        end
        if success
            manager.triggers[:Slider][] += 1
        end
    end

    manager.listeners[:Slider] = on(manager.triggers[:Slider]) do _
        local success = false
        @with_lock :Slider begin
            success = _handle_slider_trigger!(u_sel)
        end
        if success
            manager.triggers[:PlotData][] += 1
        end
    end

    manager.listeners[:PlotData_Sync_Widget] = onany(c_sel, selector_obs...) do _...
        
        # Sync manual slider drags into the persistent caches
        rev_map = manager.reverse_map
        for k in manager.plot_vars
            w_key = haskey(rev_map, k) ? rev_map[k] : k 
            if haskey(manager.widgets, w_key)
                widget = manager.widgets[w_key]
                # Disabled sliders (range [0.0]: axis or compare target) keep their last real position
                if widget isa Makie.Slider && length(widget.range[]) > 1
                    val = widget.value[]
                    pending = get(manager.pending_sliders, w_key, nothing)
                    if !isnothing(pending)
                        rng = widget.range[]
                        # moved away from the clamped loaded position: the user's choice replaces the loaded one
                        val == rng[findmin(x -> abs(x - first(pending)), rng)[2]] && continue
                        delete!(manager.pending_sliders, w_key)
                    end
                    manager.slider_cache[w_key] = Float64(val)
                    manager.plot_cache[k] = val
                end
            end
        end

        if manager.flags[:Plot][] || manager.flags[:Layout][] || manager.flags[:Simulation][]
            return
        end
        manager.triggers[:PlotData][] += 1
    end

    manager.listeners[:PlotData] = on(manager.triggers[:PlotData]) do _
        local success = false
        @with_lock :PlotData begin
            try
                success = _handle_data_trigger!(Val(T), axes, num_plots, compare_labels, x_sel, y_sel, z_sel, u_sel, c_sel, selector_obs, _build_param_indices, _mutate_compare_vals)
            catch e
                e isa InterruptException && rethrow()   # (an interrupt is no drawing failure: it stops the caller)
                @error "Updating the plot data failed." exception = (e, catch_backtrace())
                manager.render_failures += 1
                _status!("Updating the data failed: $(_short(rstrip(first(split(sprint(showerror, e), '\n')), '.'), 90))", :error)
                success = false
            end
        end
        if success
            manager.triggers[:UI][] += 1
        end
    end

    manager.listeners[:UI] = on(manager.triggers[:UI]) do _
        @with_lock :UI begin
            try
                _handle_ui_trigger!(Val(T), master_fig, plot_layout, axes, has_colorbar, u_sel)
            catch e
                e isa InterruptException && rethrow()   # (an interrupt is no drawing failure: it stops the caller)
                # (like the plot step: an exception must not escape into the click handler or the renderloop)
                @error "Updating the plot style failed; change the options that can't be drawn (e.g. colours, colour " *
                       "range, levels) and click 'Update Plot' again." exception = (e, catch_backtrace())
                manager.render_failures += 1
                _status!("Drawing the look failed: $(_short(rstrip(first(split(sprint(showerror, e), '\n')), '.'), 60)). " *
                         "Change the options that can't be drawn.", :error)
            end
        end
    end
    
    return vcat(manager.listeners[:Plot], manager.listeners[:Slider], manager.listeners[:PlotData_Sync_Widget], manager.listeners[:PlotData], manager.listeners[:UI])
end