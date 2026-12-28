# PDEStudioCore's `load_sim_data`, after the guard of a read-only panel load (`_panel_guard!`: the conversion cache
# off, the panel's store bound)
_load_run_data(args...) = (_panel_guard!(); load_sim_data(args...))

"""
    _template_data(sim_config::SimulationConfig)

Loads the first dataset on disk that belongs to a non-reference method of the configuration (`:raw`, as stored).
Returns `nothing` if nothing has been simulated yet.
"""
function _template_data(sim_config::SimulationConfig)
    active_keys, active_values = analyze_configuration(sim_config)
    for m_name in sim_config.defaults
        is_reference_method(m_name) && continue
        base_params = assemble_params(sim_config.shared, sim_config.methods, m_name)
        ik = get_ignore_keys(sim_config.methods, m_name)
        tasks, _ = generate_method_tasks(base_params, active_keys, active_values; ignore_keys = ik)
        for params in tasks
            does_sim_data_exist(params) || continue
            try
                # Load via :raw to bypass any resolution requirements
                return _load_run_data(params, Val(:raw))
            catch e
                _is_interrupt(e) && rethrow()
                @warn "Failed to load template domain for $m_name." exception = (e, catch_backtrace())
                break
            end
        end
    end
    return nothing
end

"""
    _get_template_domain(sim_config::SimulationConfig)

The domain of `_template_data`: used to lay out reference solutions and to pick the display resolution of
Eulerian data. Returns `nothing` if nothing has been simulated yet.
"""
function _get_template_domain(sim_config::SimulationConfig)
    data = _template_data(sim_config)
    return isnothing(data) ? nothing : data.domain
end

"""
    _dims_for_data(domain) -> Union{Tuple, Nothing}

The dimensions the studio needs to show data of `domain`: `nothing` if the allowed dimensions
([`set_allowed_dims!`](@ref)) already contain its axes, otherwise the allowed dimensions plus the missing ones (the
time axis last, e.g. `(:x, :y, :z, :t, :iteration)` for data with the axes `(:x, :y, :iteration)`).
"""
function _dims_for_data(domain)
    (isnothing(domain) || issubset(domain.dim_keys, manager.allowed_dims)) && return nothing
    t = domain.time_dim
    allowed = collect(manager.allowed_dims)
    dims = Symbol[filter(!=(t), allowed); filter(d -> !(d in allowed) && d != t, collect(domain.dim_keys))]
    isnothing(t) || push!(dims, t)
    return Tuple(dims)
end

# Allows the dimensions of `domain` (see `_dims_for_data`); a time axis with another name than `:t` gets the
# display resolution of a time axis. Resets the plotter (like `set_allowed_dims!`) if the dimensions change.
function _allow_dims_of!(domain)
    dims = _dims_for_data(domain)
    isnothing(dims) && return false
    t = domain.time_dim
    if !isnothing(t)
        get!(manager.resolution_base, t, 50)
        get!(manager.resolution_ref, t, 100)
    end
    set_allowed_dims!(dims)
    return true
end

"""
    analyze_configuration(sim_config::SimulationConfig)

Extracts the swept parameter keys (sorted by name, the order the sliders use) and their values from the configuration.
Returns a tuple of `(active_keys, active_values)` used to map the Cartesian sweep grid.
"""
function analyze_configuration(sim_config::SimulationConfig)
    active_keys = sort!(collect(keys(sim_config.varied)))
    active_values = Vector{Any}[collect(Any, sim_config.varied[k]) for k in active_keys]
    return active_keys, active_values
end

"""
    validate_plot_dimensions(sim_data::AbstractSimData)

Validates that the spatial and temporal dimensions of the loaded simulation data natively fit within the allowed UI dimensions.
Returns `false` and drops the data if the dimensional structures are incompatible.
"""
function validate_plot_dimensions(sim_data::AbstractSimData)
    allowed = manager.allowed_dims
    actual = sim_data.domain.dim_keys

    if !issubset(actual, allowed)
        @warn "Incompatible data loaded. Data dimensions $actual are not a subset of the configured UI dimensions $allowed. Dropping data."
        return false
    end
    return true
end

"""
    _get_first_valid(pd::PlotSweepData)

Safely extracts the first non-`nothing` simulation object from a multi-dimensional sweep data array.
"""
function _get_first_valid(pd)
    isnothing(pd) && return nothing
    for d in pd.data
        isnothing(d) || return d
    end
    return nothing
end

# The sweep data that stands for the plotted data: the first non-reference method's. A reference dataset carries no
# error statistics, so with a reference first in the dictionary the menus (and `studio_set!`) lost every statistic.
function _primary_sweep(data::AbstractDict)
    for (m, pd) in data
        is_reference_method(m) || return pd
    end
    return first(values(data))
end

# ==============================================================================
# --- SWEEP VALUES (numeric and non-numeric parameters) ---
# ==============================================================================

# The values a sweep is shown with (sliders, axes, titles): a joint sweep of several parameters (`joint_sweep`: a key
# joining them with `&`, with tuples of values) over its first parameter if that has distinct numbers, e.g. the grid
# size of `joint_sweep(:Grid_Ns__1 => Ns, :IC_cell => 6 ./ Ns)`; other sweeps as they are.
function _shown_sweep_values(key::Symbol, vals::AbstractVector)
    occursin('&', String(key)) || return vals
    all(v -> v isa Tuple && !isempty(v) && first(v) isa Real, vals) || return vals
    firsts = Any[first(v) for v in vals]
    return allunique(firsts) ? firsts : vals
end

"""
    _is_numeric_sweep(vals)

`true` if every swept value is a real number. Non-numeric sweeps (strings, symbols, tuples, …) are driven by
index sliders (`1:length(vals)`).
"""
_is_numeric_sweep(vals) = all(v -> v isa Real, vals)

"""
    _param_index(vals, sel)

Index of the swept value selected by the slider position `sel`: the nearest value for numeric sweeps, the
(rounded, clamped) index for non-numeric sweeps.
"""
function _param_index(vals::AbstractVector, sel)
    isempty(vals) && return 1
    sel isa Real || return 1
    if _is_numeric_sweep(vals)
        return findmin(v -> abs(v - sel), vals)[2]
    end
    return clamp(round(Int, sel), 1, length(vals))
end

# The swept value shown for slider position `sel` of the `i`-th parameter.
function _param_display_value(i::Int, sel)
    data = manager.plot_data[]
    isempty(data) && return sel
    pd = _primary_sweep(data)
    i <= length(pd.active_param_values) || return sel
    vals = pd.active_param_values[i]
    (isempty(vals) || _is_numeric_sweep(vals)) && return sel
    return vals[_param_index(vals, sel)]
end

# Whether an error is (or wraps) an interrupt: a loader catching it must rethrow it (also one raised in a task of
# `Threads.@threads`, which arrives wrapped)
_is_interrupt(e) = e isa InterruptException ||
                   (e isa TaskFailedException && _is_interrupt(e.task.exception)) ||
                   (e isa CompositeException && any(_is_interrupt, e.exceptions)) ||
                   (e isa LoadError && _is_interrupt(e.error))

# ==============================================================================
# --- MAIN TENSOR CREATION ROUTINE (Unified) ---
# ==============================================================================

function _load_for_display(params::ParamDict, domain, mode::Val)
    try
        _panel_guard!()   # (before the run's file is looked up)
        mode === Val(:eulerian) || return _load_run_data(params, mode)
        dim_keys, time_dim = Tuple(domain.dim_keys), domain.time_dim
        info = isdefined(PDEStudioCore, :get_sim_data_info) ? (try get_sim_data_info(params) catch; nothing end) : nothing
        # (the run's own axes and time axis, from its metadata: a dataset with other axes than the template's, e.g.
        # static data among transient data, or static data whose second axis is the template's time, is resampled
        # over its own)
        known = !isnothing(info) && hasproperty(info, :dim_keys) && hasproperty(info, :time_dim)
        own_axes = known && Tuple(info.dim_keys) != dim_keys
        known && ((dim_keys, time_dim) = (Tuple(info.dim_keys), info.time_dim))
        res = build_res_tuple(dim_keys; is_ref = false)
        raw = Ref{Any}(nothing)   # (the stored data, once read: shared by the warning and the snapshots)
        if known && hasproperty(info, :kind) && info.kind === :eulerian
            # (a grid: at most its own points where the resolution wasn't set, with the uneven-axis warning)
            res = _grid_display_res(params, info, res, dim_keys, time_dim; raw)
        elseif own_axes && hasproperty(info, :shape) && length(info.shape) == length(res)
            # (particle data over other axes: at most its own number of points, as before)
            res = Tuple(min(r, Int(n)) for (r, n) in zip(res, info.shape))
        end
        isnothing(time_dim) && return _load_run_data(params, mode, res)
        return _load_snapshots(params, res, findfirst(==(time_dim), dim_keys); raw, info)
    catch e
        _is_interrupt(e) && rethrow()
        # A missing file is normal (the simulation has not run yet); anything else is worth a warning.
        if !(e isa SimFileNotFoundError)
            @warn "Could not load the data of $(params)" exception = (e, catch_backtrace())
            # (reported in the status line once the data is collected, see `update_plot_data_collection!`)
            msg = first(split(sprint(showerror, e isa LoadError ? e.error : e), '\n'))
            msg in manager.load_failures || push!(manager.load_failures, msg)
        end
        return nothing
    end
end

"""
    _grid_display_res(params, info, res, dim_keys, time_dim)

The resolution a stored grid is loaded at for display: the display resolution `res`, but on every space axis whose
resolution wasn't set (`manager.resolution_set`) at most the grid's own number of points, so a coarse grid (a table of
a few values, a 31×31 field) is shown at its own points and never interpolated to more (PDEStudioCore keeps an axis
whose length doesn't change, also an uneven one). A finer axis is still resampled onto even points; if its stored
points are uneven, a note for the one warning of the load is kept (`_note_uneven_resampling!`). Particle data drawn
on a grid and time axes (see `_load_snapshots`) keep `res`.
"""
function _grid_display_res(params::ParamDict, info, res::Tuple, dim_keys::Tuple, time_dim; raw = Ref{Any}(nothing))
    (hasproperty(info, :kind) && info.kind === :eulerian && hasproperty(info, :shape) &&
     length(info.shape) == length(res)) || return res
    own(d) = dim_keys[d] !== time_dim && !(dim_keys[d] in manager.resolution_set)
    new_res = ntuple(d -> own(d) ? min(res[d], Int(info.shape[d])) : res[d], length(res))
    finer = [d for d in eachindex(res) if own(d) && new_res[d] < info.shape[d]]
    isempty(finer) || _note_uneven_resampling!(params, info, new_res, dim_keys, finer; raw)
    return new_res
end

# An axis is uneven when its points are further from the even points between its ends than rounding explains.
function _is_uneven_axis(ax::AbstractVector)
    n = length(ax)
    n <= 2 && return false
    a, b = Float64(first(ax)), Float64(last(ax))
    tol = 1e-6 * max(abs(b - a), eps())
    return any(i -> abs(Float64(ax[i]) - (a + (b - a) * (i - 1) / (n - 1))) > tol, 1:n)
end

# Keeps a note for the space axes `finer` of the stored grid that are resampled to fewer even points although their
# stored points are uneven (they move). Whether the axes are uneven is read from the stored grid once per file.
function _note_uneven_resampling!(params::ParamDict, info, res::Tuple, dim_keys::Tuple, finer::Vector{Int};
                                  raw = Ref{Any}(nothing))
    path = info.path
    key = string(path, '#', mtime(path))
    uneven = get!(manager.stored_uneven_axes, key) do
        # (only for the warning: data that can't be read here is loaded, or reported, as before; read data is kept in
        # `raw` for the snapshots of the same load)
        data = try _stored_raw!(raw, params) catch e; _is_interrupt(e) && rethrow(); nothing end
        data isa ESimData ? Bool[_is_uneven_axis(ax) for ax in data.axes] : Bool[]
    end
    for d in finer
        d <= length(uneven) && uneven[d] || continue
        note = "$(dim_keys[d]): $(info.shape[d]) uneven points → $(res[d]) even ones"
        note in manager.resample_notes || push!(manager.resample_notes, note)
    end
    return nothing
end

# The one warning of a load whose grids had uneven axes resampled to even points (`_note_uneven_resampling!`).
function _warn_uneven_resampling!()
    isempty(manager.resample_notes) && return nothing
    dims = unique(first.(split.(manager.resample_notes, ':')))
    msg = "Grid data on uneven axes is resampled onto even points for display, so its points move (" *
          join(manager.resample_notes, "; ") * "). To draw the stored points, set the resolution to their number " *
          "(set_resolution!(:$(first(dims)), n) or Files → Resolution ›)."
    empty!(manager.resample_notes)
    isempty(manager.load_failures) ? _report(:warn, msg) : @warn(msg)
    return nothing
end

"""
    _load_snapshots(params, res, D)

Eulerian display data with a time axis (dimension `D`): the space axes at the display resolution `res`, the time axis
not interpolated but made of stored snapshots, so every time value drawn (and printed in the title) is the time of the
snapshot shown. With at most `res[D]` stored snapshots all of them are shown (PDEStudioCore keeps a time axis whose
length doesn't change, and caches the conversion); with more, `res[D]` of them, evenly spread over the stored ones.
This holds for grid data and for particle data drawn on a grid (scattered to the grid by `convert_to_eulerian`).
"""
function _load_snapshots(params::ParamDict, res::Tuple, D::Int; raw = Ref{Any}(nothing), info = nothing)
    path = get_file_name(params)
    key = string(path, '#', mtime(path))
    nt = get(manager.stored_time_counts, key, nothing)
    if isnothing(nt)
        # (the number of snapshots from the run's metadata where it says it for the time axis `D`, the last one;
        # else counted in the stored data)
        nt = _info_steps(info, D)
        isnothing(nt) && (nt = _stored_steps(_stored_raw!(raw, params), D))
        manager.stored_time_counts[key] = nt
    end
    nt == 0 && return _load_run_data(params, Val(:eulerian), res)
    # (PDEStudioCore keeps the stored times when the time resolution is their number, for grids and particles)
    nt <= res[D] && return _load_run_data(params, Val(:eulerian), Base.setindex(res, nt, D))
    idx = _spread_indices(nt, res[D])
    sub = _select_snapshots(_stored_raw!(raw, params), idx)
    sub_res = Base.setindex(res, length(idx), D)
    return sub isa LSimData ? convert_to_eulerian(sub, sub_res) : resample_eulerian(sub, sub_res)
end

# The stored data of `params` (`load_sim_data(params, Val(:raw))`), read once per load into `raw`
function _stored_raw!(raw::Ref{Any}, params)
    isnothing(raw[]) && (raw[] = _load_run_data(params, Val(:raw)))
    return raw[]
end

# The number of stored snapshots from the run's metadata (`get_sim_data_info`), or `nothing` if it doesn't say it for
# the time axis `D` (as `_stored_steps` counts them: the time axis the last of the run's axes)
function _info_steps(info, D::Int)
    (!isnothing(info) && hasproperty(info, :n_steps) && hasproperty(info, :time_dim) && hasproperty(info, :dim_keys) &&
     hasproperty(info, :kind) && info.kind in (:eulerian, :lagrangian)) || return nothing
    isnothing(info.time_dim) && return 0
    (length(info.dim_keys) == D && info.dim_keys[D] == info.time_dim) || return nothing
    info.kind === :eulerian && length(info.shape) != D && return nothing
    return Int(info.n_steps)
end

# The number of stored snapshots of data with the time axis `D` (grid or particles), 0 for anything else.
_stored_steps(raw::ESimData, D::Int) = ndims(raw.u) == D && !isnothing(raw.domain.time_dim) ? length(raw.axes[D]) : 0
_stored_steps(raw::LSimData, D::Int) = length(raw.domain.dim_keys) == D && !isnothing(raw.domain.time_dim) ? length(raw.t) : 0
_stored_steps(raw, D::Int) = 0

# The snapshots `idx` of particle data: positions, values and the statistics stored per snapshot.
function _select_snapshots(data::LSimData{D, DS, M, T}, idx::AbstractVector{Int}) where {D, DS, M, T}
    nt = length(data.t)
    stats = Dict{Symbol, Any}()
    for k in keys(data.stats)
        k === :Solution && continue
        v = data.stats[k]
        keeps_time = data.domain.time_dim in get_kept_dims(k, data.domain)
        stats[k] = keeps_time && v isa AbstractVector && !(v isa SVector) && length(v) == nt ? v[idx] : v
    end
    return LSimData{D, DS, M, T}(data.params, data.domain, data.t[idx], data.x[idx], data.u[idx], stats)
end

# The snapshots `idx` of Eulerian data (time is the last dimension): the solution and every statistic that keeps time.
function _select_snapshots(data::ESimData{D, DS, M, T}, idx::AbstractVector{Int}) where {D, DS, M, T}
    nt = length(data.axes[D])
    axes = ntuple(d -> d == D ? data.axes[d][idx] : data.axes[d], Val(D))
    u = data.u[ntuple(d -> d == D ? idx : Colon(), Val(D))...]
    stats = Dict{Symbol, Any}()
    for k in keys(data.stats)
        k === :Solution && continue
        v = data.stats[k]
        kept = get_kept_indices(k, data.domain)
        pos = findfirst(==(D), kept)
        if v isa AbstractArray && !(v isa SVector) && !isnothing(pos) && ndims(v) == length(kept) && size(v, pos) == nt
            stats[k] = v[ntuple(i -> i == pos ? idx : Colon(), ndims(v))...]
        else
            stats[k] = v
        end
    end
    return ESimData{D, DS, M, T}(data.params, data.domain, axes, u, stats)
end

# The time axis of a dataset (`nothing` without time): the axis the studio draws its snapshots at.
function _time_axis(data::AbstractSimData)
    t = data.domain.time_dim
    isnothing(t) && return nothing
    data isa LSimData && return data.t
    return data.axes[findfirst(==(t), data.domain.dim_keys)]
end

# `domain` with the bounds of its (last, time) dimension set to `[t0, t1]`.
function _with_time_bounds(domain::DomainInfo{D, T}, t0, t1) where {D, T}
    return DomainInfo{D, T}(domain.dim_keys, Base.setindex(domain.mins, T(t0), D), Base.setindex(domain.maxs, T(t1), D),
                            domain.spacing, domain.time_dim, domain.stat_registry)
end

_uniform_axis(a, b, n::Int) = n == 1 ? [a] : collect(range(a, b, length = n))

# `domain` with the grid spacing of `axes` (the integration measure of statistics on data with these axes).
function _with_spacing(domain::DomainInfo{D, T}, axes) where {D, T}
    spacing = SVector{D, T}(ntuple(d -> length(axes[d]) > 1 ? (last(axes[d]) - first(axes[d])) / (length(axes[d]) - 1) : one(T), D))
    return DomainInfo{D, T}(domain.dim_keys, domain.mins, domain.maxs, spacing, domain.time_dim, domain.stat_registry)
end

_ref_elem(::Type{E}, v) where {E} = E(v isa Number ? (v,) : Tuple(v))

# Evaluates `ref_func` on the tensor grid `axes` (Eulerian), for time axes that are not uniform (PDEStudioCore's
# `generate_reference_simdata` lays every axis out uniformly).
function _reference_on_axes(ref_func, params::ParamDict, domain::DomainInfo{D, T}, axes::NTuple{D, Vector{T}}) where {D, T}
    point(I) = SVector{D, T}(ntuple(d -> axes[d][I[d]], Val(D)))
    grid = CartesianIndices(map(length, axes))
    E = SVector{length(ref_func(point(first(grid)))), T}
    u = Array{E, D}(undef, size(grid))
    Threads.@threads for i in eachindex(u)
        u[i] = _ref_elem(E, ref_func(point(grid[i])))
    end
    return ESimData(params, _with_spacing(domain, axes), axes, u)
end

# Evaluates `ref_func` for particles on the uniform grid `res` (space) at the times `t_vec` (Lagrangian).
function _reference_particles_at(ref_func, params::ParamDict, domain::DomainInfo{D, T}, res::Tuple, t_vec) where {D, T}
    DS = D - 1
    s_axes = ntuple(d -> _uniform_axis(domain.mins[d], domain.maxs[d], res[d]), DS)
    points = vec([SVector{DS, T}(ntuple(d -> s_axes[d][I[d]], DS)) for I in CartesianIndices(ntuple(d -> res[d], DS))])
    tv = convert(Vector{T}, t_vec)
    E = SVector{length(ref_func(SVector{D, T}(points[1]..., tv[1]))), T}
    u = Vector{Vector{E}}(undef, length(tv))
    Threads.@threads for n in eachindex(tv)
        u[n] = [_ref_elem(E, ref_func(SVector{D, T}(p..., tv[n]))) for p in points]
    end
    return LSimData{D, DS, length(E), T}(params, _with_spacing(domain, (s_axes..., tv)), tv, fill(points, length(tv)), u)
end

"""
    _make_reference(ref_factory, params, domain, mode, t_axis = nothing)

Evaluates the reference solution for `params` on `domain` (the domain of the numerical data at the same sweep point)
at the display resolution of the references. With the time axis `t_axis` of that numerical data (its stored snapshot
times), the reference is evaluated at exactly these times, so at every time slider position the numerical and the
reference curve show the same time. At most the reference resolution in time (`resolution_ref`, default 100) of them
are used, evenly spread over `t_axis` (with more drawn times, e.g. particle styles or a reference time resolution below
the data's, the reference shows the nearest of those).
"""
function _make_reference(ref_factory, params::ParamDict, domain, mode::Val, t_axis = nothing)
    try
        ref_func = ref_factory(params)
        res = build_res_tuple(domain.dim_keys; is_ref = true)
        if !isnothing(t_axis) && !isempty(t_axis) && !isnothing(domain.time_dim)
            D = length(domain.dim_keys)
            cap = res[D]
            length(t_axis) > cap && (t_axis = t_axis[_spread_indices(length(t_axis), cap)])
            res = Base.setindex(res, length(t_axis), D)
            domain = _with_time_bounds(domain, first(t_axis), last(t_axis))
            mode === Val(:lagrangian) && return _reference_particles_at(ref_func, params, domain, res, t_axis)
            if t_axis != _uniform_axis(first(t_axis), last(t_axis), length(t_axis))
                T = eltype(domain.mins)
                axes = ntuple(d -> d == D ? convert(Vector{T}, t_axis) : _uniform_axis(domain.mins[d], domain.maxs[d], res[d]), D)
                return _reference_on_axes(ref_func, params, domain, axes)
            end
        end
        return generate_reference_simdata(ref_func, params, domain, res, mode)
    catch e
        _is_interrupt(e) && rethrow()
        @warn "Could not evaluate the reference solution for $(params)" exception = (e, catch_backtrace())
        # (the studio leaves the reference out; a publication panel fails on it, see `_render_panel!`)
        msg = "the reference for $(_short(string(params), 80)): " * _short(first(split(sprint(showerror, e isa LoadError ? e.error : e), '\n')), 160)
        msg in manager.reference_failures || push!(manager.reference_failures, msg)
        return nothing
    end
end

# The statistics of a reference dataset, so that derived fields can be drawn against the reference: the registered ones
# that need no reference (fields such as a pressure: errors need one, come out NaN and are left out) and the fields the
# configuration's post-processor adds (`add_stat!`). A post-processor that can't handle reference data (e.g. it needs
# fields only the solver stores) is reported once per session; the reference is drawn without its fields.
function _reference_stats!(ref, post_func, post_name)
    try
        calculate_all_stats!(ref, nothing; save = false)
    catch e
        e isa InterruptException && rethrow()
        @debug "Statistics of the reference failed" exception = (e, catch_backtrace())
    end
    isnothing(post_func) && return ref
    try
        Base.invokelatest(post_func, ref)
    catch e
        e isa InterruptException && rethrow()
        if !(post_name in _REFERENCE_POST_WARNED)
            push!(_REFERENCE_POST_WARNED, post_name)
            @warn "The post-processor $post_name failed on the reference data, so the reference is drawn without the " *
                  "fields it adds: $(_short(sprint(showerror, e), 200)) (said once per session)."
        end
    end
    return ref
end
const _REFERENCE_POST_WARNED = Set{Any}()

"""
    set_error_field!(on::Bool = true) -> Bool

Adds the dependent field `:reference_error` ("u − u_ref") to the numerical data the studio loads: the pointwise
difference of the data to the configuration's reference solution, evaluated at the data's own points (the grid at
the display resolution, or the particles). Choose it like a statistic (*U-Axis*, `studio_set!(:u_axis =>
:reference_error)`), per component. Off by default: it evaluates the reference at every drawn point of every
dataset. The data is the displayed one: on a grid at the display resolution (`set_resolution!` to the grid's size
for the error at the grid points). Takes effect when data is loaded next (*Run Simulation*); stays set for the
session; returns the setting.
"""
function set_error_field!(on::Bool = true)
    changed = _ERROR_FIELD[] != on
    _ERROR_FIELD[] = on
    _sync_data_buttons!()
    if changed && haskey(manager.flags, :Simulation)   # (the field is added when data is loaded)
        manager.flags[:Simulation][] = true
        haskey(manager.widgets, :status) &&
            _status!(on ? "The field u − u_ref is added when the data is loaded: Run Simulation." :
                          "The field u − u_ref is dropped when the data is loaded: Run Simulation.", :ok)
    end
    return on
end
const _ERROR_FIELD = Ref(false)

# Adds `:reference_error` (data − reference at the data's points) to a loaded dataset; a reference that fails leaves
# the dataset without it (reported once per session)
function _add_reference_error!(d::AbstractSimData{D, DS, M, T}, ref_factory, params) where {D, DS, M, T}
    try
        ref = Base.invokelatest(ref_factory, params)
        value(r) = r isa Number ? SVector{M, T}(ntuple(_ -> T(r), M)) : SVector{M, T}(Tuple(r))
        err = if d isa ESimData
            [d.u[I] - value(Base.invokelatest(ref, SVector{D, T}(ntuple(k -> d.axes[k][I[k]], D)))) for I in CartesianIndices(d.u)]
        else
            [[d.u[n][p] - value(Base.invokelatest(ref, SVector{D, T}((Tuple(d.x[n][p])..., (D > DS ? (d.t[n],) : ())...))))
              for p in eachindex(d.x[n])] for n in eachindex(d.x)]
        end
        Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do   # (add_stat! reports every field it adds)
            add_stat!(d, :reference_error, err, :all)
        end
    catch e
        _is_interrupt(e) && rethrow()
        msg = "u − u_ref (set_error_field!): " * _short(first(split(sprint(showerror, e), '\n')), 160)
        msg in manager.reference_failures || push!(manager.reference_failures, msg)
        if !(:reference_error in _REFERENCE_POST_WARNED)
            push!(_REFERENCE_POST_WARNED, :reference_error)
            @warn "The difference to the reference (set_error_field!) could not be evaluated: $(_short(sprint(showerror, e), 200)) (said once per session)."
        end
    end
    return d
end

# The dataset of a numerical method at the sweep point `idx` (the first of `numeric` that has one), or `nothing`.
function _numeric_at(numeric, idx::Tuple)
    for pd in numeric
        checkbounds(Bool, pd.data, idx...) || continue
        d = pd.data[idx...]
        isnothing(d) || return d
    end
    return nothing
end

"""
    create_plot_data(method_name::Symbol, base_params::ParamDict, sim_config::SimulationConfig,
                     domain = _get_template_domain(sim_config); numeric = ())

The primary tensor assembly routine.
Calculates the full Cartesian sweep grid (exactly as `run_all_simulations` does), loads the Eulerian or Lagrangian
representation of every task (identical tasks share one dataset), evaluates analytical references for reference methods,
and packages the result into a `PlotSweepData` cache.

A reference is evaluated per sweep point on the domain and at the times of the numerical data of that point (the
`PlotSweepData` of the numerical methods in `numeric`), since a swept parameter may change the domain (final time,
domain length, grid); without numerical data at a point it falls back to the template `domain`.
"""
function create_plot_data(method_name::Symbol, base_params::ParamDict, sim_config::SimulationConfig,
                          domain = _get_template_domain(sim_config); numeric = ())
    active_keys, active_values = analyze_configuration(sim_config)
    ignore_keys = get_ignore_keys(sim_config.methods, method_name)

    tasks, grid_indices = generate_method_tasks(base_params, active_keys, active_values; ignore_keys = ignore_keys)
    isempty(tasks) && return nothing

    grid_dims = isempty(active_values) ? (1,) : Tuple(length.(active_values))
    data_store = Array{Union{Nothing, AbstractSimData}, length(grid_dims)}(nothing, grid_dims...)
    shown = Vector{Any}[_shown_sweep_values(k, v) for (k, v) in zip(active_keys, active_values)]
    result = PlotSweepData{length(grid_dims)}(data_store, active_keys, shown)
    isnothing(domain) && return result

    is_reference = is_reference_method(method_name)
    mode = Val(manager.mode[])
    ref_factory = is_reference ? resolve_dynamic_function(sim_config.reference) : nothing
    if is_reference && isnothing(ref_factory)
        @warn "Method :$method_name is a reference method, but the configuration has no resolvable reference function " *
              "(SimulationConfig(...; reference = :my_factory)). It is not drawn."
        return result
    end

    post_func = is_reference ? resolve_dynamic_function(sim_config.postprocess) : nothing
    err_factory = !is_reference && _ERROR_FIELD[] ? resolve_dynamic_function(sim_config.reference) : nothing   # (set_error_field!)
    # Numerical data of the same sweep grid (data of an earlier configuration is not used)
    numeric = [pd for pd in numeric if size(pd.data) == grid_dims && pd.active_param_keys == active_keys]
    loaded = Dict{Any, Union{Nothing, AbstractSimData}}()   # identical tasks (and domains) share one dataset
    for (k, params) in enumerate(tasks)
        dest_prefix = isempty(grid_indices[k]) ? (1,) : grid_indices[k]
        key = calculate_hash(get_clean_params(params))
        if is_reference
            src = _numeric_at(numeric, Tuple(dest_prefix))
            ref_domain, t_axis = isnothing(src) ? (domain, nothing) : (src.domain, _time_axis(src))
            key = (key, ref_domain.dim_keys, ref_domain.mins, ref_domain.maxs, t_axis)
        end
        sim_data = get!(loaded, key) do
            # invokelatest: the factory may come from source files included by the run that just finished
            if is_reference
                ref = Base.invokelatest(_make_reference, ref_factory, params, ref_domain, mode, t_axis)
                isnothing(ref) ? ref : _reference_stats!(ref, post_func, sim_config.postprocess)
            else
                d = _load_for_display(params, domain, mode)
                isnothing(d) || isnothing(err_factory) ? d : _add_reference_error!(d, err_factory, params)
            end
        end

        if !isnothing(sim_data) && validate_plot_dimensions(sim_data)
            data_store[dest_prefix...] = sim_data
        end
    end

    return result
end

# ==============================================================================
# --- DATA EXTRACTION (On-The-Fly Cross-Plotting) ---
# ==============================================================================

# Splits an axis selection "stat|dim" into (stat, loop dimension); plain selections map to themselves.
function _split_axis_symbol(ax_sym)
    ax_str = string(ax_sym)
    occursin("|", ax_str) || return ax_str, ax_str
    parts = split(ax_str, "|")
    return String(parts[1]), String(parts[2])
end

# Component `c` of a statistic entry as Float64 (clamped to the available components).
function _component_value(v, c)
    if v isa Union{AbstractArray, Tuple}
        isempty(v) && return NaN
        idx = c isa Integer ? clamp(c, 1, length(v)) : 1
        return Float64(v[idx])
    end
    return Float64(v)
end

# The runs a plot draws along the swept parameters on its axes (the others at the sliders' values; `nothing` for runs
# that aren't loaded); empty without a swept parameter on a plot axis (then only the selected run is drawn).
function _runs_along_axes(pd::PlotSweepData, param_indices, active_loop_dims)
    p_dims = unique!(Int[p for p in (findfirst(==(l), pd.active_param_keys) for l in active_loop_dims) if !isnothing(p)])
    runs = Any[]
    isempty(p_dims) && return runs
    for J in CartesianIndices(Tuple(length(pd.active_param_values[p]) for p in p_dims))
        idx = Any[param_indices...]
        for (k, p) in enumerate(p_dims)
            idx[p] = J[k]
        end
        push!(runs, pd.data[idx...])
    end
    return runs
end

# The axis a data dimension is drawn over for the runs `runs`: the axis of the run with the largest extent along it (the
# most points on a tie, the first run on a full tie); `nothing` if no run has the dimension.
function _shown_data_axis(runs, dim::Symbol)
    best, best_key = nothing, (-Inf, 0)
    for sim in runs
        isnothing(sim) && continue
        d_idx = findfirst(==(dim), sim.domain.dim_keys)
        (isnothing(d_idx) || d_idx > length(sim.axes) || isempty(sim.axes[d_idx])) && continue
        a = sim.axes[d_idx]
        key = (Float64(maximum(a) - minimum(a)), length(a))
        key > best_key && ((best, best_key) = (a, key))
    end
    return best
end

# The points of a run's own axis `a` at the points of the drawn axis `shown`: for each its nearest point on `a`, or
# `nothing` beyond the extent of `a` (more than half a spacing past its first or last point; with a single point, more
# than half a spacing of `shown`). `nothing` for the same axis (the indices are the same).
function _coordinate_map(a::AbstractVector, shown::AbstractVector)
    a == shown && return nothing
    isempty(a) && return fill(nothing, length(shown))
    lo, hi = extrema(a)
    if length(a) > 1
        s = sort(a)
        tol_lo, tol_hi = (s[2] - s[1]) / 2, (s[end] - s[end-1]) / 2
    else
        tol_lo = tol_hi = length(shown) > 1 ? (maximum(shown) - minimum(shown)) / (2 * (length(shown) - 1)) : Inf
    end
    return Union{Nothing, Int}[lo - tol_lo <= v <= hi + tol_hi ? findmin(x -> abs(x - v), a)[2] : nothing for v in shown]
end

"""
    extract_eulerian_data(...)

The core slicing engine for Eulerian grids.
Dynamically resolves axis substitutes (e.g., plotting runtime over a varied spatial resolution parameter), performs point-by-point bounds-checking, and collapses high-dimensional data into flat arrays suitable for Makie primitives.

A data axis (space, time) drawn together with a swept parameter is the axis of the drawn run with the largest extent
along it; every run is looked up by coordinate on its own axis (its nearest point), and cells beyond a run's own extent
are `NaN` (gaps), so a sweep that changes the domain or the grid (the final time, the grid size, a time step) draws
every run at its own coordinates.
"""
function extract_eulerian_data(pd::PlotSweepData, param_indices, sel_vals, plot_vars, active_plot_axes::Vector{Symbol}, u_key::Symbol, target_c)
    first_sim = _get_first_valid(pd)
    isnothing(first_sim) && return nothing
    # Coordinates of physical axes: the dataset selected by the sliders (sweeps may change the domain), or with swept
    # parameters on plot axes the widest of the drawn runs (see `_shown_data_axis`).
    ref_sim = something(pd.data[param_indices...], first_sim)
    along = _runs_along_axes(pd, param_indices, Symbol[Symbol(last(_split_axis_symbol(a))) for a in active_plot_axes])

    active_loop_dims = Symbol[]
    plot_axes_data = Any[]
    ax_lengths = Int[]
    coord_axes = Dict{Int, AbstractVector}()   # (plot axis => data axis drawn for runs looked up by coordinate)

    # 1. Parse Substitutes and Build Target Axes
    for ax_sym in active_plot_axes
        stat_name, loop_dim_str = _split_axis_symbol(ax_sym)
        loop_dim = Symbol(loop_dim_str)
        push!(active_loop_dims, loop_dim)
        p_idx = findfirst(isequal(loop_dim), pd.active_param_keys)

        if stat_name == loop_dim_str
            # Standard Parameter or Physical Dimension lookup
            if !isnothing(p_idx)
                vals = pd.active_param_values[p_idx]
                # Non-numeric sweeps are laid out at their index positions.
                push!(plot_axes_data, _is_numeric_sweep(vals) ? Float64.(vals) : collect(1.0:length(vals)))
                push!(ax_lengths, length(vals))
            else
                d_idx = findfirst(==(loop_dim), ref_sim.domain.dim_keys)
                shown = isempty(along) ? nothing : _shown_data_axis(along, loop_dim)
                if !isnothing(shown)
                    push!(plot_axes_data, shown)
                    push!(ax_lengths, length(shown))
                    coord_axes[length(plot_axes_data)] = shown
                elseif !isnothing(d_idx)
                    push!(plot_axes_data, ref_sim.axes[d_idx])
                    push!(ax_lengths, length(ref_sim.axes[d_idx]))
                else
                    push!(plot_axes_data, [0.0]); push!(ax_lengths, 1)
                end
            end
        else
            # Substitute Statistic Lookup (e.g. Runtime over N)
            stat_vec = Float64[]
            sym_stat = Symbol(stat_name)

            if !isnothing(p_idx)
                for i in 1:length(pd.active_param_values[p_idx])
                    curr_p = Any[param_indices...]
                    curr_p[p_idx] = i
                    sim = pd.data[curr_p...]
                    val = isnothing(sim) || !haskey(sim.stats, sym_stat) ? NaN : _component_value(sim.stats[sym_stat], target_c)
                    push!(stat_vec, val)
                end
            else
                sim = pd.data[param_indices...]
                if isnothing(sim) || !haskey(sim.stats, sym_stat)
                    push!(stat_vec, NaN)
                else
                    append!(stat_vec, map(v -> _component_value(v, target_c), sim.stats[sym_stat]))
                end
            end
            push!(plot_axes_data, stat_vec)
            push!(ax_lengths, length(stat_vec))
        end
    end

    u_out = fill(NaN, Tuple(ax_lengths)...)
    coord_maps = Dict{Tuple{UInt, Int}, Any}()   # (a run's own axis, plot axis) => `_coordinate_map`

    # 2. Populate Point-by-Point mapping against `active_loop_dims`
    for I in CartesianIndices(u_out)
        curr_param_idx = Any[param_indices...]
        for (dim_out, loop_dim) in enumerate(active_loop_dims)
            p_idx = findfirst(isequal(loop_dim), pd.active_param_keys)
            if !isnothing(p_idx)
                curr_param_idx[p_idx] = I[dim_out]
            end
        end

        sim_data = pd.data[curr_param_idx...]
        isnothing(sim_data) && continue

        tensor = get(sim_data.stats, u_key, nothing)
        isnothing(tensor) && continue

        # The tensor dimensions are ordered like the domain (independent of how the statistic was registered).
        domain = sim_data.domain
        tensor_dim_syms = Tuple(domain.dim_keys[i] for i in get_kept_indices(u_key, domain))

        in_bounds = true
        u_raw = nothing

        # If there are no kept dimensions, it's a pure scalar stat.
        if isempty(tensor_dim_syms)
            u_raw = tensor isa SVector ? tensor : (tensor isa AbstractArray && !isempty(tensor) ? first(tensor) : tensor)
        elseif tensor isa AbstractArray && ndims(tensor) == length(tensor_dim_syms)
            tensor_indices = ntuple(length(tensor_dim_syms)) do d
                dim_sym = tensor_dim_syms[d]
                out_idx = findfirst(isequal(dim_sym), active_loop_dims)

                if !isnothing(out_idx)
                    idx = I[out_idx]
                    if haskey(coord_axes, out_idx)
                        # (by coordinate on the run's own axis)
                        own = sim_data.axes[findfirst(==(dim_sym), domain.dim_keys)]
                        cmap = get!(() -> _coordinate_map(own, coord_axes[out_idx]), coord_maps, (objectid(own), out_idx))
                        isnothing(cmap) || (idx = cmap[idx])
                        if isnothing(idx); in_bounds = false; return 1; end
                    end
                else
                    var_idx = findfirst(isequal(dim_sym), plot_vars)
                    if isnothing(var_idx); in_bounds = false; return 1; end

                    target_val = sel_vals[var_idx]
                    axis_idx = findfirst(==(dim_sym), domain.dim_keys)
                    idx = findmin(v -> abs(v - target_val), sim_data.axes[axis_idx])[2]
                end
                if idx > size(tensor, d); in_bounds = false; return 1; end
                return idx
            end
            in_bounds && (u_raw = tensor[tensor_indices...])
        else
            in_bounds = false
        end

        if in_bounds && !isnothing(u_raw)
            u_out[I] = _component_value(u_raw, target_c)
        end
    end

    return Tuple(plot_axes_data), u_out
end

"""
    extract_lagrangian_data(...)

Extracts Lagrangian particle fields by locating the closest requested UI time step and mapping raw coordinates into native Makie `Point` types.
"""
function extract_lagrangian_data(pd::PlotSweepData, param_indices, sel_vals, plot_vars, u_key::Symbol, target_c)
    sim_data = pd.data[param_indices...]
    isnothing(sim_data) && return nothing

    tensor = get(sim_data.stats, u_key, nothing)
    isnothing(tensor) && return nothing

    time_dim = sim_data.domain.time_dim
    ui_time_idx = isnothing(time_dim) ? nothing : findfirst(isequal(time_dim), plot_vars)

    if !isnothing(ui_time_idx) && !isempty(sim_data.t)
        target_t = sel_vals[ui_time_idx]
        t_idx = findmin(v -> abs(v - target_t), sim_data.t)[2]
    else
        t_idx = 1
    end

    # Per-particle fields are stored per time step; everything else is not a particle field.
    is_particle_field = tensor isa AbstractVector && eltype(tensor) <: AbstractVector && !(eltype(tensor) <: SVector)
    is_particle_field || return nothing
    u_raw = tensor[t_idx]
    x_step = sim_data.x[t_idx]
    (isempty(x_step) || length(u_raw) != length(x_step)) && return nothing

    u_flat = Float64[_component_value(v, target_c) for v in u_raw]
    DS = length(x_step[1])

    if DS == 1
        pts = Float64[Float64(p[1]) for p in x_step]
    elseif DS == 2
        pts = Point2f[Point2f(p[1], p[2]) for p in x_step]
    else
        pts = Point3f[Point3f(p[1], p[2], p[3]) for p in x_step]
    end

    return pts, u_flat
end

"""
    update_plot_data_collection!(plot_data_dict, sim_config, active_methods; force_reload=false)

Synchronizes the global plot data dictionary against the currently active simulation methods.
Assembles missing tensors into `PlotSweepData` caches and prunes inactive ones from memory.
"""
function update_plot_data_collection!(plot_data_dict, sim_config, active_methods; force_reload=false)
    force_reload && empty!(plot_data_dict)
    missing_methods = filter(m -> !haskey(plot_data_dict, m), active_methods)
    # (what couldn't be loaded is reported until the data is loaded again)
    (force_reload || !isempty(missing_methods)) &&
        (empty!(manager.load_failures); empty!(manager.reference_failures); empty!(manager.resample_notes))
    if !isempty(missing_methods)
        domain = _get_template_domain(sim_config)  # loaded once for all methods
        # The numerical methods first: the references are laid out on their domains and times (per sweep point).
        for m_name in sort(missing_methods, by = is_reference_method)
            base_params = assemble_params(sim_config.shared, sim_config.methods, m_name)
            numeric = [plot_data_dict[m] for m in active_methods if !is_reference_method(m) && haskey(plot_data_dict, m)]
            new_data = create_plot_data(m_name, base_params, sim_config, domain; numeric = numeric)
            isnothing(new_data) || (plot_data_dict[m_name] = new_data)
        end
    end
    # Collect first: deleting while iterating a Dict skips entries.
    for k in collect(keys(plot_data_dict))
        Symbol(k) in active_methods || delete!(plot_data_dict, k)
    end
    # Stored runs that can't be shown (e.g. a display resolution above the limit) are not drawn: the status line says
    # why, instead of the run's "finished", so an empty plot or a blank export isn't taken for a result
    if !isempty(manager.load_failures)
        _status!("Some stored runs can't be shown and are left out of the plots: " *
                 _short(join(manager.load_failures, "; "), 160), :error)
    end
    _warn_uneven_resampling!()
    return plot_data_dict
end

"""
    fetch_pipeline_tuples(::Val{:eulerian}, ...)

Consolidates extracted Eulerian axes and scalar fields across all active methods into a unified tuple structure `(ax_cols..., u_col)` for the rendering pipeline.
"""
function fetch_pipeline_tuples(::Val{:eulerian}, data, local_methods, _build_param_indices, mutated_sel_vals, x_sel, y_sel, z_sel, u_sel, target_c_int)
    active_plot_axes_syms = Symbol[s for s in (x_sel[], y_sel[], z_sel[]) if !isnothing(s) && s !== :none]
    ax_cols = [Any[] for _ in 1:length(active_plot_axes_syms)]
    u_col = Any[]

    valid_methods = Symbol[]

    for m_name in local_methods
        !haskey(data, m_name) && continue
        pd = data[m_name]
        p_idx = _build_param_indices(pd, mutated_sel_vals)

        res = extract_eulerian_data(pd, p_idx, mutated_sel_vals, manager.plot_vars, active_plot_axes_syms, u_sel[], target_c_int)
        if !isnothing(res)
            p_axes, u_flat = res
            for d in 1:length(active_plot_axes_syms)
                push!(ax_cols[d], p_axes[d])
            end
            push!(u_col, u_flat)
            push!(valid_methods, m_name)
        end
    end
    return Tuple([ax_cols..., u_col]), valid_methods
end

"""
    fetch_pipeline_tuples(::Val{:lagrangian}, ...)

Consolidates extracted Lagrangian point clouds and values across all active methods into a standardized `(pts_col, u_col)` tuple for the rendering pipeline.
"""
function fetch_pipeline_tuples(::Val{:lagrangian}, data, local_methods, _build_param_indices, mutated_sel_vals, x_sel, y_sel, z_sel, u_sel, target_c_int)

    pts_col = Any[]
    u_col = Any[]
    valid_methods = Symbol[]

    for m_name in local_methods
        !haskey(data, m_name) && continue
        pd = data[m_name]
        p_idx = _build_param_indices(pd, mutated_sel_vals)

        res = extract_lagrangian_data(pd, p_idx, mutated_sel_vals, manager.plot_vars, u_sel[], target_c_int)
        if !isnothing(res)
            pts, u_flat = res
            push!(pts_col, pts)
            push!(u_col, u_flat)
            push!(valid_methods, m_name)
        end
    end
    # Lagrangian is ALWAYS length 2: (Points, U)
    return (pts_col, u_col), valid_methods
end

# ==============================================================================
# --- Display transforms of the 1D curves (`y_axis_1d.transform`) ---
# ==============================================================================
# A transform changes what a 1D grid plot draws of the dependent field (lines, scatter lines, …), like a log scale: the
# curves are transformed after the data is taken from the runs and before the masks, limits and caches, so the
# drawing, the axis limits, the log axis, the legend, `studio_data`, `studio_rates` and `studio_export_data` all see
# the transformed values. Nothing is written into the data: the transform is an option of the look (state CSV, look
# presets). The "first value" is the value at the smallest x of the curve as plotted (its first finite one).

"""
    CURVE_TRANSFORMS

The display transforms of the curves of 1D plots, the values of `studio_option!(:y_axis_1d, :transform, …)`
(`u₀` is the curve's first finite value, at its smallest x):

| name | drawn |
|:-----|:------|
| `:none` | the values (default) |
| `:abs` | `abs(u)` |
| `:change` | `u − u₀` |
| `:relative_change` | `u / u₀ − 1` |
| `:abs_relative_change` | `abs(u / u₀ − 1)` (e.g. the drift of a conserved mass) |
| `:diff` | `u[i] − u[i−1]`, the change from the previous point (none at the first) |
| `:ratio_to` | `u / u_ref`, `u_ref` the curve of the method `y_axis_1d.transform_reference` at the same x values |
"""
const CURVE_TRANSFORMS = (:none, :abs, :change, :relative_change, :abs_relative_change, :diff, :ratio_to)

# The active transform of the curves of a plot of style `style` (`(kind, reference method)`), or `nothing`: only grid
# data in a 1D style
function _curve_transform(style::Symbol)
    manager.mode[] === :eulerian || return nothing
    (get(PLOT_DIM_MAP, style, 0) == 1 && !is_surface(style)) || return nothing
    ui = get(manager.ui, :y_axis_1d, nothing)
    isnothing(ui) && return nothing
    kind = get(ui, :transform, :none)
    (kind isa Symbol && kind !== :none && kind in CURVE_TRANSFORMS) || return nothing
    ref = get(ui, :transform_reference, :none)
    return (kind, ref isa Symbol ? ref : Symbol(ref))
end

# The label of the vertical axis of a transformed curve of the field named `u` (`kind`, `ref`: `_curve_transform`)
function _transform_label(u::AbstractString, kind::Symbol, ref::Symbol)
    kind === :abs && return "|$u|"
    kind === :change && return "$u − $(u)₀"
    kind === :relative_change && return "$u / $(u)₀ − 1"
    kind === :abs_relative_change && return "|$u / $(u)₀ − 1|"
    kind === :diff && return "Δ$u"
    kind === :ratio_to && return "$u / $u ($(ref === :none ? "?" : frontend_key(ref)))"
    return String(u)
end
_transform_label(u::AbstractString, ::Nothing) = String(u)
_transform_label(u::AbstractString, tf::Tuple) = _transform_label(u, tf...)

# The transformed values of a curve `(x, u)` (a new vector; `ref_u`: the reference curve at the same points, for
# `:ratio_to`), and what went wrong (`nothing` if nothing did)
function _transform_values(kind::Symbol, x::AbstractVector, u::AbstractVector, ref_u = nothing)
    v = Float64[w isa Real ? Float64(w) : NaN for w in u]
    kind === :abs && return abs.(v), nothing
    order = sortperm(Float64[w isa Real ? Float64(w) : NaN for w in x])   # (NaN last)
    if kind in (:change, :relative_change, :abs_relative_change)
        k0 = findfirst(i -> isfinite(v[i]) && x[i] isa Real && isfinite(x[i]), order)
        isnothing(k0) && return fill(NaN, length(v)), nothing   # (nothing drawn anyway)
        u0 = v[order[k0]]
        kind === :change && return v .- u0, nothing
        u0 == 0 && return fill(NaN, length(v)),
                          "the first value is 0, so the relative change is not defined (not drawn)"
        r = v ./ u0 .- 1
        return kind === :abs_relative_change ? abs.(r) : r, nothing
    elseif kind === :diff
        out = fill(NaN, length(v))
        for k in 2:length(order)
            out[order[k]] = v[order[k]] - v[order[k - 1]]
        end
        return out, nothing
    elseif kind === :ratio_to
        isnothing(ref_u) && return fill(NaN, length(v)), nothing
        return v ./ ref_u, nothing
    end
    return v, nothing
end

# The reference curve `ref = (x, u)` at the points `x` of another curve, or `nothing` if the curves don't share their x
# values
function _reference_at(x::AbstractVector, ref)
    rx, ru = ref
    out = fill(NaN, length(x))
    for (i, xi) in enumerate(x)
        (xi isa Real && isfinite(xi)) || continue
        j = findfirst(==(xi), rx)
        isnothing(j) && return nothing
        out[i] = ru[j] isa Real ? Float64(ru[j]) : NaN
    end
    return out
end

# Transforms the curves of the 1D tuples `(x_col, u_col)` of the curve keys `keys` (`tf`: `_curve_transform`);
# `fetch_ref()` returns the reference method's tuples and keys at the same slider positions (for `:ratio_to`). What went
# wrong is kept per curve in `manager.transform_notes` and reported in the status line.
function _transform_tuples(tuples, keys, tf, fetch_ref)
    (isnothing(tf) || length(tuples) != 2) && return tuples
    kind, ref = tf
    xs, us = tuples
    ref_curve, ref_note = nothing, nothing
    if kind === :ratio_to
        if ref === :none
            ref_note = "ratio_to needs a method: studio_option!(:y_axis_1d, :transform_reference, :method)"
        else
            rt, rk = fetch_ref()
            i = findfirst(k -> _series_method(k) === ref, rk)
            if isnothing(i) || length(rt) != 2
                ref_note = "ratio_to: the method $(frontend_key(ref)) has no data here"
            else
                ref_curve = (rt[1][i], rt[2][i])
            end
        end
    end
    new_us = Any[]
    for (k, (x, u)) in enumerate(zip(xs, us))
        if !(x isa AbstractVector && u isa AbstractVector && length(x) == length(u))
            push!(new_us, u)
            continue
        end
        note = ref_note
        ref_u = nothing
        if kind === :ratio_to && !isnothing(ref_curve)
            ref_u = _reference_at(x, ref_curve)
            isnothing(ref_u) && (note = "ratio_to: its x values differ from those of $(frontend_key(ref)) (not drawn)")
        end
        vals, problem = _transform_values(kind, x, u, ref_u)
        note = something(problem, Some(note))
        key = keys[k]
        isnothing(note) ? delete!(manager.transform_notes, key) : (manager.transform_notes[key] = note)
        push!(new_us, vals)
    end
    notes = [string(frontend_key(keys[k]), ": ", manager.transform_notes[keys[k]]) for k in eachindex(keys)
             if haskey(manager.transform_notes, keys[k])]
    isempty(notes) || _status!("Transform $(repr(kind)): " * _short(join(unique!(notes), "; "), 200), :warn)
    return (xs, new_us)
end

# The method of a curve key (`method` or `Symbol("method##k")` of *Lines*)
_series_method(k::Symbol) = (s = String(k); i = findfirst("##", s); isnothing(i) ? k : Symbol(s[1:first(i) - 1]))
