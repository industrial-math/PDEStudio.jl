"""
    sort_methods_robust(methods::AbstractVector)

Sorts method names, guaranteeing that analytical baselines or exact reference solutions are evaluated and drawn first.

Reference methods (as recognised by `PDEStudioCore.is_reference_method`, e.g. `:analytic`, `:exact_solution`) get priority rank `0`,
ensuring they appear at the bottom of Z-index stacks (behind numerical overlays) and at the top of Legends.
"""
function sort_methods_robust(methods::AbstractVector)
    syms = Symbol[Symbol(m) for m in methods]
    return sort(syms, by = m -> (is_reference_method(m) ? 0 : 1, string(m)))
end

# ------------------------------------------------------------------------------
# Value formatting & comparison helpers
# ------------------------------------------------------------------------------

# Maximum number of subplots a "compare over time / parameter" layout creates (values are subsampled evenly).
const MAX_COMPARE_PLOTS = 12

# Numbers in titles, slider labels and descriptions: 3 decimals, small and large values with 3 significant digits
# (τ = 1e-5, not 0.000; 0.0015, not 0.002; 0.0125, not 0.013). `sci = true` writes every value of a set
# scientifically (see `_sci_set`); a one-element tuple is its element, other tuples and vectors are written elementwise.
function _fmt_value(v; sci::Bool = false)
    v isa Union{Tuple, AbstractVector} && return _fmt_elements(x -> _fmt_value(x; sci), v)
    v isa AbstractFloat || return string(v)
    (iszero(v) || !isfinite(v)) && return @sprintf("%.3f", v)
    (sci || !(1e-3 <= abs(v) < 1e5)) && return _fmt_sci(v, 3)
    return abs(v) >= 0.1 ? @sprintf("%.3f", v) : @sprintf("%.3g", v)
end
# Values in compare titles: 4 significant digits, scientific outside [1e-3, 1e5) (τ = 1e-5, not 1.0e-5)
function _fmt_compare(v; sci::Bool = false)
    v isa Union{Tuple, AbstractVector} && return _fmt_elements(x -> _fmt_compare(x; sci), v)
    v isa AbstractFloat || return string(v)
    (iszero(v) || !isfinite(v)) && return string(v)
    (sci || !(1e-3 <= abs(v) < 1e5)) && return _fmt_sci(v, 4)
    return string(round(v, sigdigits = 4))
end

_fmt_elements(f, v) = length(v) == 1 ? f(only(v)) : "(" * join((f(x) for x in v), ", ") * ")"

# Scientific notation with up to `digits` significant digits and no padding: 1e-5, 2.5e6, -1.234e-7
_fmt_sci(v, digits) = _clean_exponent(replace(@sprintf("%.*e", digits - 1, v), r"\.?0+e" => "e"))

# "1e-05" -> "1e-5", "2.5e+06" -> "2.5e6"
_clean_exponent(s::AbstractString) = replace(s, r"e\+?(-?)0*(\d)" => s"e\1\2")

# Whether the values of a set (a parameter's sweep, the values of a comparison) are all written scientifically: if one
# of them needs it (1e-5, 1e-4, 1e-3 instead of 1e-5, 0.0001, 0.001)
_sci_set(vals) = any(_needs_sci, vals)
_needs_sci(v) = v isa Union{Tuple, AbstractVector} ? any(_needs_sci, v) :
                v isa AbstractFloat && isfinite(v) && !iszero(v) && !(1e-3 <= abs(v) < 1e5)

# Evenly spread indices into 1:n, at most MAX_COMPARE_PLOTS of them.
function _compare_picks(n::Int)
    n <= MAX_COMPARE_PLOTS && return collect(1:n)
    @info "Comparing $MAX_COMPARE_PLOTS of $n values (evenly spaced)."
    return unique(round.(Int, range(1, n, length = MAX_COMPARE_PLOTS)))
end

"""
    _compare_selection(text, vals, kind) -> Vector{Int}

The indices into `vals` a comparison shows for the text of *Compare Values* (`ValuesBox`): all of them for `"all"`
(evenly spread, see `_compare_picks`), otherwise the entries in the order given, each matched by `kind`: `:numbers`
the nearest value (swept values, times), `:components` a component number, `:names` a value, label or name
written as in the titles (methods, non-numeric sweeps) or its position (`2`). Entries that match nothing are reported in
the status line and left out (and kept in `_COMPARE_NO_MATCH[which]`); if none matches, all values are shown.
"""
function _compare_selection(text::AbstractString, vals::AbstractVector, kind::Symbol; which::Symbol = :compare)
    nomatch = empty!(get!(Vector{String}, _COMPARE_NO_MATCH, which))
    (text == "all" || isempty(vals)) && return _compare_picks(length(vals))
    picks, unknown = Int[], String[]
    for item in split(text, ", ")
        i = _compare_match(String(item), vals, kind)
        isnothing(i) ? push!(unknown, String(item)) : (i in picks || push!(picks, i))
    end
    append!(nomatch, unknown)
    if !isempty(unknown)
        shown = kind === :names ? join((_fmt_compare(v) for v in vals), ", ") :
                kind === :components ? "1 … $(length(vals))" : "numbers"
        _report(:warn, "Compare Values: no match for $(join(repr.(unknown), ", ")) (values: $(_short(shown, 80)))" *
                       (isempty(picks) ? "; showing all." : "."))
    end
    isempty(picks) && return _compare_picks(length(vals))
    length(picks) > MAX_COMPARE_PLOTS && @info "Comparing the first $MAX_COMPARE_PLOTS of $(length(picks)) values."
    return picks[1:min(end, MAX_COMPARE_PLOTS)]
end

# The entries the last layout's *Compare Values* (`:compare`) and *Line Values* (`:line`) matched nothing (the studio
# leaves them out; a publication panel fails on them, `_check_panel_comparison`)
const _COMPARE_NO_MATCH = Dict{Symbol, Vector{String}}()

function _compare_match(item::String, vals, kind::Symbol)
    if kind === :numbers
        x = tryparse(Float64, item)
        return isnothing(x) || !isfinite(x) ? nothing : argmin(abs.(Float64.(vals) .- x))
    elseif kind === :components
        k = tryparse(Int, item)
        return !isnothing(k) && 1 <= k <= length(vals) ? k : nothing
    end
    i = findfirst(v -> item in (string(v), _fmt_compare(v), frontend_key(v)), vals)
    isnothing(i) || return i
    k = tryparse(Int, item)
    return !isnothing(k) && 1 <= k <= length(vals) ? k : nothing
end

# Value of a selector that has no slider widget: the first swept value (or its index for non-numeric sweeps).
function _fallback_selector_value(name::Symbol)
    config = manager.active_config
    if !isnothing(config) && haskey(config.varied, name) && !isempty(config.varied[name])
        vals = _shown_sweep_values(name, config.varied[name])
        return _is_numeric_sweep(vals) ? first(vals) : 1
    end
    return 0.0
end

# ------------------------------------------------------------------------------
# Export formats
# ------------------------------------------------------------------------------

# Extensions typed into the Name / path box of the Files tab: an animation format records an animation, a static format exports exactly
# that format, anything else is part of the name.
const ANIMATION_EXPORT_FORMATS = ("mp4", "gif", "webm", "mkv")
const STATIC_EXPORT_FORMATS = ("png", "pdf", "svg", "eps", "jpg", "jpeg")
# The plotted numbers instead of a figure (`studio_export_data`): a Markdown table (.md) or CSV (.csv, .txt)
const DATA_EXPORT_FORMATS = ("md", "csv", "txt")

"""
    _export_formats(setting)

Normalises the `save_formats` export setting (a vector, tuple or single entry, with or without leading dots) to a
list of lower-case static formats. Animation formats (which must be typed into the filename instead) and unknown
formats are dropped with a warning.
"""
function _export_formats(setting)
    items = (setting isa AbstractVector || setting isa Tuple) ? collect(setting) : [setting]
    fmts = String[lowercase(lstrip(strip(string(f)), '.')) for f in items if !isnothing(f)]
    anim = filter(in(ANIMATION_EXPORT_FORMATS), fmts)
    isempty(anim) || @warn "Animation formats $anim in the export settings are ignored. To export an animation, add the extension (e.g. '.mp4') to the filename instead."
    unknown = filter(f -> !(f in STATIC_EXPORT_FORMATS) && !(f in ANIMATION_EXPORT_FORMATS) && !(f in DATA_EXPORT_FORMATS) && !isempty(f), fmts)
    isempty(unknown) || @warn "Unknown export formats $unknown are ignored. Supported: $(join(STATIC_EXPORT_FORMATS, ", ")) " *
                              "and $(join(DATA_EXPORT_FORMATS, ", ")) (the plotted numbers)."
    return unique!(filter(f -> f in STATIC_EXPORT_FORMATS || f in DATA_EXPORT_FORMATS, fmts))
end

# A joint sweep of several parameters (`joint_sweep`: their names joined by `&`)
_is_joint_key(k) = k isa Symbol && length(split(String(k), '&')) > 1

# The value of a joint sweep with every parameter (`N = 40, IC Cell = 0.15`), for the shown value `shown` (its first
# entry, or the whole tuple, see `_shown_sweep_values`); `fmt` is `_fmt_value` or `_fmt_compare`, one notation per
# parameter over the sweep
function _joint_text(key::Symbol, shown, fmt)
    config = manager.active_config
    raw = isnothing(config) ? Any[] : collect(get(config.varied, key, Any[]))
    parts = Symbol.(split(String(key), '&'))
    i = findfirst(r -> r isa Tuple && length(r) == length(parts) && (isequal(r, shown) || isequal(first(r), shown)), raw)
    isnothing(i) && return "$(frontend_key(key)) = $(fmt(shown))"
    return join(("$(frontend_key(p)) = $(fmt(raw[i][j]; sci = _sci_set([r[j] for r in raw])))" for (j, p) in enumerate(parts)), ", ")
end

# The tuple of a joint sweep shown by its first entry `shown` (or `shown` itself), or `nothing`
function _joint_raw(key::Symbol, shown)
    config = manager.active_config
    raw = isnothing(config) ? Any[] : collect(get(config.varied, key, Any[]))
    i = findfirst(r -> r isa Tuple && (isequal(r, shown) || isequal(first(r), shown)), raw)
    return isnothing(i) ? nothing : raw[i]
end

# A swept value as titles, compared subplots and lines show it: its name (`set_value_label!`), every parameter of a
# joint sweep, or `parameter = value` (`fmt`: `_fmt_value` or `_fmt_compare`; `sci`: one notation for the sweep)
function _param_text(key::Symbol, v, fmt; sci::Bool = false)
    label = _value_label(key, v)
    return isnothing(label) ? _value_text(key, v, fmt; sci) : label
end
# The built-in text of a swept value (without its name): every parameter of a joint sweep, or `parameter = value`
_value_text(key::Symbol, v, fmt = _fmt_value; sci::Bool = false) =
    _is_joint_key(key) ? _joint_text(key, v, fmt) : "$(frontend_key(key)) = $(fmt(v; sci))"

# Whether the values of the `i`-th parameter are written scientifically (all of them, see `_sci_set`)
function _param_sci(i::Int)
    data = manager.plot_data[]
    isempty(data) && return false
    pd = _primary_sweep(data)
    return i <= length(pd.active_param_values) && _sci_set(pd.active_param_values[i])
end

# Text next to a slider: the swept value for non-numeric parameters, the formatted number otherwise.
function _slider_value_text(widget_key::Symbol, v)
    param = get(manager.param_map, widget_key, nothing)
    if !isnothing(param)
        i = findfirst(isequal(param), manager.plot_vars)
        if !isnothing(i)
            shown = _param_display_value(i, v)
            return something(_value_label(param, shown), Some(_fmt_value(shown; sci = _param_sci(i))))
        end
    end
    return _fmt_value(v)
end

"""
    generate_dynamic_title(plot_dims::Tuple, dim_names::Vector{Symbol}, sel_vals, sim_data)

Dynamically constructs a plot title reflecting the exact position within a multi-dimensional parameter sweep.

Iterates through all registered UI axes. If a dimension is actively mapped to a spatial or parameter axis (found in `plot_dims`), it is left out (the axis label names it). Otherwise, it prints the fixed value (e.g., `T = 0.500 | N = 100`): for a dimension of the data, the value of the snapshot or grid line drawn (the one of `sim_data`, the drawn dataset, nearest to the slider), not the slider position.
"""
function generate_dynamic_title(
    plot_dims::Tuple, 
    dim_names::Vector{Symbol}, 
    sel_vals,
    sim_data::Union{Nothing, AbstractSimData} = nothing
)
    return join(first.(_title_parts(plot_dims, dim_names, sel_vals, sim_data)), " | ")
end

# The parts of a title (see `generate_dynamic_title`), each with the other texts it can show (its other values: the
# swept values, or the ends of the axis), so the line breaks of a title don't move with the sliders.
function _title_parts(plot_dims::Tuple, dim_names::Vector{Symbol}, sel_vals, sim_data = nothing)
    parts = Tuple{String, Vector{String}}[]
    base_vars = get_base_variables()
    n_params = length(dim_names) - length(base_vars)
    kept = _kept_by_field(sim_data)

    for i in 1:length(dim_names)
        name_sym = dim_names[i]

        # Skip base variables that do not physically exist in this simulation, or that the plotted statistic doesn't
        # keep (an error over N has no position: its slider value would be meaningless in the title)
        if !isnothing(sim_data) && (name_sym in base_vars) && (!(name_sym in sim_data.domain.dim_keys) || !(name_sym in kept))
            continue
        end

        name = frontend_key(name_sym)   # custom display labels (set_label!) apply to titles too

        if i in plot_dims
            continue
        elseif i <= length(sel_vals)
            val = i <= n_params ? _param_display_value(i, sel_vals[i]) : _drawn_value(sim_data, name_sym, sel_vals[i])
            # (a named value, every parameter of a joint sweep: N = 40, IC Cell = 0.15)
            if i <= n_params && (_is_joint_key(name_sym) || haskey(manager.value_labels, name_sym))
                data = manager.plot_data[]
                shown = isempty(data) ? Any[] : get(_primary_sweep(data).active_param_values, i, Any[])
                sci = _param_sci(i)
                push!(parts, (_param_text(name_sym, val, _fmt_value; sci), [_param_text(name_sym, v, _fmt_value; sci) for v in shown]))
                continue
            end
            others = ["$name = $v" for v in _title_values(i, i <= n_params, name_sym, sim_data)]
            push!(parts, ("$name = $(_fmt_value(val; sci = i <= n_params && _param_sci(i)))", others))
        end
    end
    return parts
end

# The dimensions the plotted field keeps: every dimension for the solution, those of a statistic otherwise
function _kept_by_field(sim_data)
    isnothing(sim_data) && return Symbol[]
    u = haskey(manager.widgets, :u_axis) ? manager.widgets[:u_axis].selection[] : :Solution
    (u isa Symbol && u !== :Solution && haskey(sim_data.stats, u)) || return collect(Symbol, sim_data.domain.dim_keys)
    return collect(Symbol, PDEStudioCore.get_kept_dims(u, sim_data.domain))
end

# The texts the value of title part `i` can show: every swept value of a parameter, the ends of an axis of the data
function _title_values(i::Int, is_param::Bool, dim::Symbol, sim_data)
    try
        if is_param
            data = manager.plot_data[]
            isempty(data) && return String[]
            pd = _primary_sweep(data)
            i <= length(pd.active_param_values) || return String[]
            sci = _sci_set(pd.active_param_values[i])
            return unique!([_fmt_value(v; sci) for v in pd.active_param_values[i]])
        end
        # (the range of the dimension's slider spans every dataset: the texts don't change with the parameter sliders)
        slider = get(manager.widgets, dim, nothing)
        vals = slider isa Makie.Slider && length(slider.range[]) > 1 ? slider.range[] :
               isnothing(sim_data) ? nothing : _get_dim_vals(Val(manager.mode[]), sim_data, dim)
        (isnothing(vals) || isempty(vals)) && return String[]
        return unique!([_fmt_value(v) for v in (first(vals), last(vals), minimum(vals), maximum(vals))])
    catch
        return String[]
    end
end

# The title of a subplot: the custom title of the UI settings, or the default title fitted to the plot width (its parts,
# or a text such as the label of a compared method)
function _set_title!(ax, default_title)
    custom = manager.ui[:labels][:title]
    text = custom != "default" ? custom : default_title isa AbstractString ? String(default_title) :
           join((first(p) for p in default_title), " | ")
    manager.title_texts[objectid(ax)] = replace(text, "\n" => " | ")   # (the title in one line, as the API reports it)
    if custom != "default"
        ax.title[] = _math_label(custom)
    elseif ax isa Axis3
        # (the space above a 3D axis doesn't grow with the title: one line, shortened to the plot width)
        width, font, size = _title_metrics(ax)
        ax.title[] = _composed_math_label(default_title isa AbstractString ? _fit_label(default_title, ax) :
                                          _shorten_middle(text, s -> _text_width(s, font, size) <= width))
    else
        ax.title[] = _composed_math_label(default_title isa AbstractString ? _fit_label(default_title, ax) :
                                          _fit_title(default_title, ax))
    end
    return nothing
end

# The plot width and the title font of an axis (the size of the UI settings: the axis gets it after its title)
function _title_metrics(ax)
    width = first(_plot_size())
    gen = get(manager.ui, :axis_general, Dict{Symbol, Any}())
    return width, ax.titlefont[], Float64(get(gen, :title_size, ax.titlesize[]))
end

# A title of one text (e.g. the label of a compared method) that fits the plot width: broken after spaces or underscores
# where a line would be wider, a word wider than the plot shortened with "…"
function _fit_label(label::AbstractString, ax)
    width, font, size = _title_metrics(ax)
    fits(s) = _text_width(s, font, size) <= width
    (isempty(label) || fits(label)) && return String(label)
    label = _without_common_start(label)
    (ax isa Axis3 || fits(label)) && return _shorten_middle(label, fits)   # (3D axes: one line)
    lines = String[""]
    for word in (m.match for m in eachmatch(r"[^ _]+[ _]*|[ _]+", label))   # (a word with the separators after it)
        if isempty(lines[end]) || fits(rstrip(lines[end] * word))
            lines[end] *= word
        else
            push!(lines, word)
        end
    end
    if length(lines) > 2   # (at most two lines: the rest is shortened in its middle, the ends of names differ)
        return join([_shorten_to(rstrip(lines[1]), fits), _shorten_middle(rstrip(join(lines[2:end])), fits)], "\n")
    end
    return join((_shorten_middle(rstrip(l), fits) for l in lines), "\n")
end

# A compared value's label (e.g. a method name) without the words it shares at its start with the labels of the other
# compared plots it is most alike (`upwind_scheme_without_limiter` next to `upwind_scheme_with_limiter`: "…without_limiter")
function _without_common_start(label::AbstractString)
    labels = String.(string.(manager.compare_state[3]))
    (label in labels && length(labels) > 1) || return String(label)
    words(s) = [m.match for m in eachmatch(r"[^ _]+[ _]*|[ _]+", s)]
    mine = words(label)
    n = 0   # (the most words it shares with another label: those it is confused with)
    for other in labels
        other == label && continue
        w = words(other)
        n = max(n, something(findfirst(i -> i > length(w) || w[i] != mine[i], 1:length(mine)), length(mine) + 1) - 1)
    end
    n = min(n, length(mine) - 1)   # (the last word stays)
    return n <= 0 ? String(label) : "…" * join(mine[(n + 1):end])
end

# `s` shortened in its middle ("upwind_first…without_limiter") until it fits: the start and the end, where names of
# compared methods (or the time of a title) differ, stay
function _shorten_middle(s::AbstractString, fits)
    fits(s) && return String(s)
    n = length(s)
    for keep in (n - 1):-1:2
        head = cld(keep, 2)
        t = first(s, head) * "…" * last(s, keep - head)
        fits(t) && return t
    end
    return first(s, 1) * "…"
end

function _shorten_to(s::AbstractString, fits)
    fits(s) && return String(s)
    n = length(s)
    while n > 1 && !fits(first(s, n - 1) * "…")
        n -= 1
    end
    return first(s, max(n - 1, 1)) * "…"
end

# A title that fits the width of its plot (the plot width of the layout): its parts are broken into lines where a
# line would be wider. The breaks are chosen for the widest text of each part, so they stay as the values change.
function _fit_title(parts::AbstractVector, ax)
    texts = String[first(p) for p in parts]
    length(texts) > 1 || return join(texts, " | ")
    width, font, size = _title_metrics(ax)
    widest = [maximum(s -> _text_width(s, font, size), [text; others]) for (text, others) in parts]
    sep = _text_width(" | ", font, size)
    lines, used = [[texts[1]]], widest[1]
    for k in 2:length(texts)
        if used + sep + widest[k] <= width
            push!(lines[end], texts[k])
            used += sep + widest[k]
        else
            push!(lines, [texts[k]])
            used = widest[k]
        end
    end
    return join((join(l, " | ") for l in lines), "\n")
end

const _TEXT_WIDTHS = Dict{Tuple{String, Any, Float64}, Float64}()   # (measured once per text, font and size)

# The width of `str` in pixels, drawn with `font` (a font or the name of one of the theme's fonts, e.g. `:bold`)
function _text_width(str::AbstractString, font, size::Real)
    length(_TEXT_WIDTHS) > 10_000 && empty!(_TEXT_WIDTHS)
    return get!(() -> _measure_text(String(str), font, Float64(size)), _TEXT_WIDTHS, (String(str), font, Float64(size)))
end

function _measure_text(str::String, font, size::Float64)
    try
        f = font isa Symbol ? Makie.to_font(Makie.to_value(Makie.current_default_theme().fonts[font])) : Makie.to_font(font)
        return Float64(Makie.widths(Makie.text_bb(str, f, Float32(size)))[1])
    catch
        return 0.6 * size * length(str)   # (an estimate, should Makie's text layout change)
    end
end

# The value of the dimension `dim` that is drawn for the slider value `v`: the nearest one on the axis of the dataset
# (each dataset shows its snapshot / grid line nearest to the slider).
function _drawn_value(sim_data, dim::Symbol, v)
    (isnothing(sim_data) || !(v isa Real)) && return v
    vals = _get_dim_vals(Val(manager.mode[]), sim_data, dim)
    (isnothing(vals) || isempty(vals)) && return v
    return vals[findmin(x -> abs(x - v), vals)[2]]
end

"""
    plot_reference_lines!(ax::Axis, exponents::Vector; label, color, line_style, curves, kwargs...)

Draws reference slopes `C xᵖ` (convergence rates on a log-log plot), labelled `slope −2` at their middle. With the
drawn data `curves` (one vector of `(x, y)` points per method, see `_drawn_curves`) a slope runs just below the curve
whose slope (fitted on the log-log points) is closest to it, over that curve's x range, and stays inside the visible y
range; without data it spans the axis from a corner.
"""
function plot_reference_lines!(
    ax::Axis,
    exponents::Vector;
    label::String = "Reference Lines",
    color = :black,
    line_style = :dash,
    curves = Vector{Tuple{Float64, Float64}}[],
    kwargs...
)
    if isnothing(exponents) || isempty(exponents); return []; end
    curves = [c for c in ([(x, y) for (x, y) in c if isfinite(x) && isfinite(y) && x > 0 && y > 0] for c in curves)
              if length(unique(first.(c))) >= 2]
    isempty(curves) && return _corner_reference_lines!(ax, exponents; label, color, line_style, kwargs...)

    plotted_lines = []
    slopes = [_loglog_slope(c) for c in curves]
    used = zeros(Int, length(curves))
    log_x = ax.xscale[] === log10
    lims = ax.finallimits[]
    ylo, yhi = lims.origin[2], lims.origin[2] + lims.widths[2]
    lines_drawn = Tuple{Real, Vector{Float64}, Vector{Float64}}[]
    for p in exponents
        (p isa Real && p != 0) || continue
        j = argmin(abs.(slopes .- p))
        used[j] += 1
        c = curves[j]
        x0, x1 = extrema(first.(c))
        xs = log_x ? 10 .^ range(log10(x0), log10(x1), length = 50) : collect(range(x0, x1, length = 50))
        C = 0.5^used[j] * minimum(y / x^p for (x, y) in c)   # (below the curve, a further slope lower still)
        ys = C .* xs .^ p
        lo, hi = extrema(ys)
        # (inside the visible y range, as long as it fits in it)
        lo < ylo && ylo > 0 && hi * ylo / lo <= yhi && (ys .*= 1.02 * ylo / lo)
        push!(lines_drawn, (p, xs, ys))
        push!(plotted_lines, lines!(ax, Point2f.(xs, ys); color = color, linestyle = line_style, label = label, kwargs...))
    end
    # (the labels once all lines are known: clear of each other, of the other slopes and of the data, as far as possible)
    placed = NTuple{4, Float64}[]
    data_pts = reduce(vcat, (_densify(c, log_x, ax.yscale[] === log10) for c in curves); init = Tuple{Float64, Float64}[])
    for (k, (p, xs, ys)) in enumerate(lines_drawn)
        others = [data_pts; [(x, y) for (q, (_, xq, yq)) in enumerate(lines_drawn) if q != k for (x, y) in zip(xq, yq)]]
        text = "slope " * _fmt_exponent(p)
        m, below = _slope_label_place(ax, xs, ys, p < 0, length(text), placed, others)
        left = (p < 0) == below   # (beside the line, not on it)
        t = text!(ax, xs[m], ys[m]; text = text, color = color, label = label, fontsize = ax.xticklabelsize[],
                  font = ax.xticklabelfont[],
                  align = (left ? :right : :left, below ? :top : :bottom), offset = (left ? -4 : 4, below ? -4 : 4))
        push!(plotted_lines, t)
    end
    return plotted_lines
end

# Where the label of a slope (`xs`, `ys`) goes: `(i, below)`, beside point `i` of the line, below it (left of a falling,
# right of a rising slope) or above it on the other side. The middle of the line first, then other points along it
# and the other side, the first whose label box (estimated from the text length) stays inside the axis and clear of the
# boxes in `placed` and of the points `others` (the other lines, the data), else the one with the least overlap. Its
# box is added to `placed`.
function _slope_label_place(ax, xs, ys, falling::Bool, nchars::Int, placed, others = Tuple{Float64, Float64}[])
    lims = ax.finallimits[]
    lo, hi = lims.origin, lims.origin .+ lims.widths
    W, H = Makie.widths(ax.layoutobservables.computedbbox[])
    W, H = W > 0 && H > 0 ? (W, H) : (500.0, 400.0)   # (before the first layout)
    frac(v, a, b, scale) = scale === log10 ? (v > 0 && a > 0 ? (log10(v) - log10(a)) / (log10(b) - log10(a)) : 0.5) :
                           scale isa Makie.Symlog10 ? (scale(v) - scale(a)) / (scale(b) - scale(a)) : (v - a) / (b - a)
    fs = Float64(ax.xticklabelsize[])
    w, h = 0.55 * fs * nchars, 1.2 * fs
    px(x, y) = (frac(x, lo[1], hi[1], ax.xscale[]) * W, frac(y, lo[2], hi[2], ax.yscale[]) * H)
    obstacles = [px(x, y) for (x, y) in others]
    function box(i, below)
        X, Y = px(xs[i], ys[i])
        left = falling == below   # (the side away from the line)
        x0 = left ? X - 4 - w : X + 4
        return below ? (x0, x0 + w, Y - 4 - h, Y - 4) : (x0, x0 + w, Y + 4, Y + 4 + h)
    end
    overlap(a, b) = max(0, min(a[2], b[2]) - max(a[1], b[1]) + 2) * max(0, min(a[4], b[4]) - max(a[3], b[3]) + 2)
    n = length(xs)
    best, best_cost = (cld(n, 2), true), Inf
    for f in (0.5, 0.3, 0.7, 0.15, 0.85, 0.05, 0.95), below in (true, false)
        i = clamp(round(Int, f * (n - 1)) + 1, 1, n)
        b = box(i, below)
        outside = (b[1] < 0) + (b[2] > W) + (b[3] < 0) + (b[4] > H)
        crossed = count(o -> b[1] <= o[1] <= b[2] && b[3] <= o[2] <= b[4], obstacles)
        cost = 50 * sum((overlap(b, q) for q in placed); init = 0.0) + 100 * crossed + 1e6 * outside   # (labels apart first)
        cost == 0 && (best = (i, below); break)
        cost < best_cost && ((best, best_cost) = ((i, below), cost))
    end
    push!(placed, box(best...))
    return best
end

# Points along a curve, a few per segment (evenly on the axis scales), so a label box can't sit on it unnoticed
function _densify(c, log_x::Bool, log_y::Bool)
    fwd(v, lg) = lg ? log10(v) : v
    bwd(v, lg) = lg ? 10^v : v
    out = Tuple{Float64, Float64}[]
    for i in 1:length(c) - 1, s in range(0, 1, length = 9)[1:end-1]
        (a, b), (d, e) = c[i], c[i + 1]
        push!(out, (bwd(fwd(a, log_x) + s * (fwd(d, log_x) - fwd(a, log_x)), log_x),
                    bwd(fwd(b, log_y) + s * (fwd(e, log_y) - fwd(b, log_y)), log_y)))
    end
    isempty(c) || push!(out, last(c))
    return out
end

# The slope of a curve on a log-log plot (least squares)
function _loglog_slope(c)
    lx, ly = log10.(first.(c)), log10.(last.(c))
    mx = sum(lx) / length(lx)
    den = sum((lx .- mx) .^ 2)
    return den > 0 ? sum((lx .- mx) .* (ly .- sum(ly) / length(ly))) / den : 0.0
end

# An exponent as in a slope label: −2, 1.5
_fmt_exponent(p) = replace(isinteger(p) ? string(Int(p)) : _fmt_compare(Float64(p)), "-" => "−")

# The curves drawn in subplot `i` by a 1D style, as `(x, y)` points (one vector per method), for anchoring reference
# slopes to the data
function _drawn_curves(i::Int)
    out = Vector{Tuple{Float64, Float64}}[]
    haskey(manager.caches, i) || return out
    for cache in values(manager.caches[i])
        try
            u = cache.obs_u[]
            x = cache isa EulerianPlotCache ? cache.obs_x[] : [first(p) for p in cache.obs_pts[]]
            (x isa AbstractVector && u isa AbstractVector && length(x) == length(u)) || continue
            push!(out, [(Float64(a), Float64(b)) for (a, b) in zip(x, u) if a isa Real && b isa Real])
        catch
        end
    end
    return out
end

# Reference slopes over the whole axis, from its lower (positive exponents) or upper left corner
function _corner_reference_lines!(ax::Axis, exponents::Vector; label, color, line_style, kwargs...)
    if isnothing(exponents) || isempty(exponents); return []; end

    plotted_lines = []
    for p_signed in exponents
        if p_signed == 0; continue; end
        
        pts = lift(ax.finallimits, ax.xscale, ax.yscale) do lims, xscl, yscl
            xmin, xmax = lims.origin[1], lims.origin[1] + lims.widths[1]
            ymin, ymax = lims.origin[2], lims.origin[2] + lims.widths[2]
            
            xmin = max(1e-12, xmin)
            xmax = max(1e-11, max(xmax, xmin + 1e-11))
            ymin = max(1e-12, ymin)
            ymax = max(1e-11, max(ymax, ymin + 1e-11))
            
            if xmin >= xmax || ymin >= ymax
                return [Point2f(1.0, 1.0), Point2f(10.0, 10.0)]
            end
            
            xs = xscl == log10 ? (10 .^ range(log10(xmin), log10(xmax), length=100)) : collect(range(xmin, xmax, length=100))
            
            y_anchor = p_signed > 0 ? ymin : ymax
            ref_x = xs[1]
            C = ref_x > 0 ? (y_anchor / (ref_x^p_signed)) : 0.0
            ys = C .* (xs .^ p_signed)
            
            return Point2f.(xs, ys)
        end
        
        l = lines!(ax, pts; color=color, linestyle=line_style, label=label, kwargs...)
        # Deleting the line (`delete_plots_by_label!` on every UI step) also detaches its listeners from the axis
        # limits; they would otherwise pile up (one per UI step and exponent).
        append!(getfield(l, :deregister_callbacks), pts.inputs)
        push!(plotted_lines, l)
    end
    return plotted_lines
end
"""
    get_colorrange(ui_app::Dict, u_data::AbstractArray)

Extracts the exact color range bounds from the UI dictionary or dynamically calculates the global `[min, max]` extrema if the user has requested automatic default scaling. 

Always returns a `Makie.Vec2f` wrapped in an Observable to prevent ComputePipeline strict typing crashes during contourf level recalculations.
"""
# Widens a (numerically) constant range `[lo, hi]` (relative width up to `rtol`) to a relative width of 1e-3 (absolute
# 1e-6 around zero). A field that is constant up to floating-point noise (e.g. the initial state of a Riemann problem in
# `Float32`) would otherwise get contour levels spaced below the data's precision, which makes Makie's `contourf` fail.
# (Colours are `Float32`, so colour ranges use the default; axis limits the precision of the data, see
# `calculate_padded_axis_range`.)
function _pad_degenerate_range(lo::Real, hi::Real; rtol::Real = 1e-5)
    scale = max(abs(lo), abs(hi))
    hi - lo > rtol * scale && return (lo, hi)
    pad = max(1e-3 * scale, 1e-6)
    return (lo - pad, hi + pad)
end

function get_colorrange(ui_app::Dict, u_data::AbstractArray)
    cr_val = ui_app[:color_range] 
    
    if length(cr_val) != 2 || !all(v -> v isa Real, cr_val)   # automatic (also for a value that isn't [lo, hi])
        valid_u = filter(isfinite, vec(u_data))
        l_u, h_u = isempty(valid_u) ? (0.0, 1.0) : (minimum(valid_u), maximum(valid_u))
        l_u, h_u = _pad_degenerate_range(l_u, h_u)
        
        # Use Makie.Vec2f to perfectly match ComputePipeline's expected output type
        return Observable(Makie.Vec2f(l_u, h_u))
    else
        return Observable(Makie.Vec2f(cr_val[1], cr_val[2]))
    end
end

"""
    apply_axis_limits_overrides!(ax)

Overrides Makie's automatic axis scaling with rigid, user-defined boundary limits set on the axis pages of the UI tab (`lims`). Bypassed if the global Camera Lock is actively tracking a manual pan/zoom state.
"""
function apply_axis_limits_overrides!(ax)
    
    if manager.camera_locked[]
        return
    end
    ui_x = _axis_ui(:x_axis)
    ui_y = _axis_ui(:y_axis)
    ui_z = ax isa Axis3 && haskey(manager.ui, :z_axis) ? _axis_ui(:z_axis) : nothing
    manual = (_manual_lims(ui_x), _manual_lims(ui_y), isnothing(ui_z) ? nothing : _manual_lims(ui_z))
    was = get(manager.axis_manual_limits, ax, (false, false, false))
    
    try
        # a limit that was reset (`[]`) goes back to automatic: the axis keeps what was set until the data sets it again
        if any(was .& isnothing.(manual))
            data = get(manager.axis_data_extrema, ax, nothing)
            if ax isa Axis && !isnothing(data)
                set_axis_limits_manager!(ax, data.xs, data.us; precision = data.precision)
            else
                reset_limits!(ax)
            end
        end
        # (in the direction the axis has: Makie's `xlims!(ax, lo, hi)` sets `xreversed = lo > hi`)
        rev(ui) = !isnothing(ui) && get(ui, :reversed, false) === true
        isnothing(manual[1]) || xlims!(ax, _ordered(manual[1]..., rev(ui_x))...)
        isnothing(manual[2]) || ylims!(ax, _ordered(manual[2]..., rev(ui_y))...)
        isnothing(manual[3]) || zlims!(ax, _ordered(manual[3]..., rev(ui_z))...)
    catch
        @warn "Failed to apply manual axis limits. Please ensure the input is a 2-element vector like [-5.0, 5.0]."
    end
    manager.axis_manual_limits[ax] = Tuple(!isnothing(m) for m in manual)
    return
end

# `lims` of an axis page as `(lo, hi)` if it holds two finite numbers that differ (in either order), otherwise `nothing`
function _manual_lims(ui)
    l = get(ui, :lims, nothing)
    _valid_lims(l) || return nothing
    return (Float64(l[1]), Float64(l[2]))
end
_valid_lims(l) = l isa Union{AbstractVector, Tuple} && length(l) == 2 && all(v -> v isa Real && isfinite(v), l) && l[1] != l[2]

"""
    delete_plots_by_label!(ax::Axis, label_to_delete::String)

A targeted garbage collector for Makie scenes. 
Iterates through all drawn primitives on an axis and deletes any object whose `label` attribute exactly matches `label_to_delete`. 
Used to instantly clear and redraw HUDs, outlier markers, and extrema lines without destroying the primary data surfaces.
"""
function delete_plots_by_label!(ax::Axis, label_to_delete::String)
    plots_to_delete = [p for p in ax.scene.plots if haskey(p,:label) && p.label[] == label_to_delete]
    
    if !isempty(plots_to_delete)
        for p in plots_to_delete
            delete!(ax.scene, p)
        end
        return true
    end
    return false
end

# Makie's `limits!` sets the direction of an axis from the order of the limits (`xlims!(ax, lo, hi)` sets
# `xreversed = lo > hi`), so increasing limits switch a reversed axis back. These set the limits in the order of the
# direction the axis has (or the one given: `xrev`, `yrev`, `zrev`), whatever order they come in.
_ordered(lo, hi, rev::Bool) = rev ? (max(lo, hi), min(lo, hi)) : (min(lo, hi), max(lo, hi))
function _limits!(ax::Axis, x0, x1, y0, y1; xrev::Bool = ax.xreversed[], yrev::Bool = ax.yreversed[])
    return limits!(ax, _ordered(x0, x1, xrev)..., _ordered(y0, y1, yrev)...)
end
function _limits!(ax::Axis3, x0, x1, y0, y1, z0, z1; xrev::Bool = ax.xreversed[], yrev::Bool = ax.yreversed[],
                  zrev::Bool = ax.zreversed[])
    return limits!(ax, _ordered(x0, x1, xrev)..., _ordered(y0, y1, yrev)..., _ordered(z0, z1, zrev)...)
end

"""
    set_axis_limits_manager!(ax::Axis, xs, us; precision = Float64)

Safely computes and applies the optimal bounding box for a 2D axis. 

Handles extreme edge cases (like purely horizontal/vertical lines) by applying dynamic padding factors. It also proactively catches negative values before activating `log10` scales to prevent the Makie rendering engine from fatally crashing on domain errors.
"""
function set_axis_limits_manager!(ax::Axis, xs, us; precision::Type{<:AbstractFloat} = Float64)
    
    ui_x = _axis_ui(:x_axis)
    ui_y = _axis_ui(:y_axis)
    
    raw_xlims = _safe_extrema(xs)
    raw_ylims = _safe_extrema(us)
    # (with the value of the smallest magnitude that isn't zero: the automatic linear range of a symlog scale)
    small_x, small_y = _smallest_nonzero(xs), _smallest_nonzero(us)
    manager.axis_data_extrema[ax] = (xs = (collect(raw_xlims), filter(isfinite, [small_x])),
                                     us = (collect(raw_ylims), filter(isfinite, [small_y])), precision = precision)

    kind_x, kind_y = _axis_kind(ui_x), _axis_kind(ui_y)
    use_log_x = kind_x === :log
    use_log_y = kind_y === :log

    # (line and scatter plots are drawn without their non-positive values, `apply_log_mask`; gridded plots, or data
    # without a positive value, fall back to a linear scale)
    if raw_xlims[1] <= 0 && use_log_x
        use_log_x = false
        @warn "X-Axis data has no positive values to draw on a logarithmic scale (or is a gridded plot): log_scale temporarily disabled."
    end
    if raw_ylims[1] <= 0 && use_log_y
        use_log_y = false
        @warn "Y-Axis data has no positive values to draw on a logarithmic scale (or is a gridded plot): log_scale temporarily disabled."
    end

    # (a symlog scale draws any value: linear up to `linthresh`, by default the decade of the smallest magnitude drawn)
    new_xscale = kind_x === :symlog ? _symlog_scale(ui_x, small_x) : use_log_x ? log10 : identity
    new_yscale = kind_y === :symlog ? _symlog_scale(ui_y, small_y) : use_log_y ? log10 : identity

    # Calculate and apply the valid padded limits before changing the scale
    is_locked = manager.camera_locked[]
    
    if !is_locked
        final_xlims = _padded_range(raw_xlims, ui_x, use_log_x, new_xscale, precision)
        final_ylims = _padded_range(raw_ylims, ui_y, use_log_y, new_yscale, precision)
        try _limits!(ax, final_xlims..., final_ylims...; xrev = get(ui_x, :reversed, false) === true,
                     yrev = get(ui_y, :reversed, false) === true) catch; end
    else
        # Safety net: If camera is locked but the current limits are invalid for a log scale, 
        # force an override to prevent a hard Makie crash.
        curr_lims = ax.finallimits[]
        if (use_log_x && curr_lims.origin[1] <= 0) || (use_log_y && curr_lims.origin[2] <= 0)
            final_xlims = calculate_padded_axis_range(raw_xlims, ui_x[:padding], use_log_x; precision, fine_labels = _fine_labels(ui_x))
            final_ylims = calculate_padded_axis_range(raw_ylims, ui_y[:padding], use_log_y; precision, fine_labels = _fine_labels(ui_y))
            try _limits!(ax, final_xlims..., final_ylims...; xrev = get(ui_x, :reversed, false) === true,
                         yrev = get(ui_y, :reversed, false) === true) catch; end
        end
    end

    # NOW update the scales safely
    _same_scale(ax.xscale[], new_xscale) || (ax.xscale[] = new_xscale)
    _same_scale(ax.yscale[], new_yscale) || (ax.yscale[] = new_yscale)
    _set_ticks!(ax, ui_x, ui_y)
    _set_aspect!(ax)   # (a log scale has no equal aspect: after the scales)

    return
end

# --- Log axes with zeros: the symlog scale and the floor of a log scale ---

# The scale an axis page asks for (`:linear`, `:log` or `:symlog`; `symlog` wins over `log_scale`, the window and
# `studio_option!` keep only one of them on)
_axis_kind(ui) = get(ui, :symlog, false) === true ? :symlog : get(ui, :log_scale, false) === true ? :log : :linear

# The floor of a log axis (`log_floor`): values at or below it are drawn at it; 0.0 for none (or another scale)
function _log_floor(ui)
    _axis_kind(ui) === :log || return 0.0
    f = get(ui, :log_floor, 0.0)
    return f isa Real && !(f isa Bool) && isfinite(f) && f > 0 ? Float64(f) : 0.0
end

# The value of the smallest magnitude that isn't zero in the slices (signed, so it lies inside their range), or NaN
function _smallest_nonzero(slices)
    best = NaN
    for slice in slices, v in slice
        v isa Real && isfinite(v) && v != 0 && !(abs(v) >= abs(best)) && (best = Float64(v))
    end
    return best
end

# The linear range of a symlog axis: `linthresh` of the page, or (0: automatic) the smallest
# magnitude drawn that isn't zero, rounded down to a power of ten (`small`, NaN for none: 1)
function _linthresh(ui, small = NaN)
    t = get(ui, :linthresh, 0.0)
    t isa Real && !(t isa Bool) && isfinite(t) && t > 0 && return Float64(t)
    return isfinite(small) && small != 0 ? exp10(floor(log10(abs(small)))) : 1.0
end
_symlog_scale(ui, small = NaN) = Makie.Symlog10(_linthresh(ui, small))

# The linear range of a symlog scale (`nothing` for other scales)
_scale_linthresh(s) = s isa Makie.Symlog10 ? s.upper : nothing

# (a new scale object every time: the same scale if its parameters are the same)
_same_scale(a, b) = a === b || (a isa Makie.Symlog10 && b isa Makie.Symlog10 && (a.lower, a.upper, a.linscale) == (b.lower, b.upper, b.linscale))

# The padded limits of an axis with the data range `raw` on the scale `scale` (a symlog scale pads on its own scale)
function _padded_range(raw, ui, use_log, scale, precision)
    scale isa Makie.Symlog10 || return calculate_padded_axis_range(raw, ui[:padding], use_log; precision, fine_labels = _fine_labels(ui))
    lo, hi = raw
    (isfinite(lo) && isfinite(hi)) || return (-scale.upper, scale.upper)
    a, b = scale(lo), scale(hi)
    w = b - a
    w <= 0 && (w = 1.0; a -= 0.5; b += 0.5)   # (one value: a decade around it on the scale)
    pad = w * ui[:padding] / 2
    inv = Makie.inverse_transform(scale)
    return (inv(a - pad), inv(b + pad))
end

# The value an axis draws for a coordinate `a` (`floor`: `_log_floor`, `log`: the axis is logarithmic): on a log axis
# values that aren't positive are left out (NaN), or with a floor, values at or below it are drawn at it
function _log_value(a, log::Bool, floor::Float64)
    log || return a
    fa = float(a)
    floor > 0 && isfinite(fa) && fa <= floor && return oftype(fa, floor)
    return fa > 0 ? fa : oftype(fa, NaN)
end

"""
    _plot_log_floor!(ax)

Marks the floor of a log axis (`log_floor`) as a dotted line across the plot, tagged "Log Floor" (replaced on every UI
step): the values drawn on it are at or below it, not equal to it (its tick label says `≤`).
"""
function _plot_log_floor!(ax::Axis)
    delete_plots_by_label!(ax, "Log Floor")
    for (ui, scale, line!) in ((_axis_ui(:x_axis), ax.xscale[], vlines!), (_axis_ui(:y_axis), ax.yscale[], hlines!))
        f = _log_floor(ui)
        (f > 0 && scale === log10) || continue
        p = line!(ax, [f]; color = (:gray35, 0.9), linestyle = :dot, linewidth = 1.5, label = "Log Floor")
        translate!(p, 0, 0, 40)
    end
    return nothing
end
_plot_log_floor!(ax) = nothing

# The ticks of an axis: on a log10 axis decades with 2, 3 or 5 between them as the range and the size of the axis allow
# (`_Log10Ticks`), labelled as plain numbers or powers of ten (Makie's defaults give ticks like 10^2.5 and labels like
# 0.000001); otherwise the UI's tick count, or Makie's default. A custom tick format or scale offset
# (set_axis_styles!) is kept.
function _set_ticks!(ax::Axis, ui_x, ui_y)
    for (ui, format, ticks, scale, horizontal) in ((ui_x, ax.xtickformat, ax.xticks, ax.xscale[], true),
                                                   (ui_y, ax.ytickformat, ax.yticks, ax.yscale[], false))
        # (formatter first, and both only on a change: every assignment redraws the ticks)
        base = if get(ui, :scale_offset, 0.0) == 0.0 && get(ui, :tick_format, "default") == "default"
            floor = _log_floor(ui)
            scale === log10 ? (floor > 0 ? _FloorLabels(floor) : _log10_labels) :
                scale isa Makie.Symlog10 ? _symlog_labels : Makie.automatic
        else
            _base_format(format[])   # (the custom format or scale offset of `set_axis_styles!`)
        end
        f = _with_tick_labels(base, ui)
        _same_format(format[], f) || (format[] = f)
        # (ticks of one's own replace the automatic ones of every scale)
        t = something(_custom_ticks(ui, scale), Some(_axis_ticks(ax, ui, scale, horizontal)))
        _same_ticks(ticks[], t) || (ticks[] = t)
    end
    return nothing
end

# --- ticks of one's own (`ticks`, `tick_labels` of the axis scopes) ---

# A tick value the axis can draw: a number (not a Bool) that is finite as the Float64 the axis uses
_finite_tick(v) = v isa Real && !(v isa Bool) && isfinite(Float64(v))

# The tick values of the axis page (`ticks`), sorted, as the scale can draw them (a log axis: the positive ones), or
# `nothing` for automatic ticks
function _custom_ticks(ui, scale)
    raw = get(ui, :ticks, Any[])
    raw isa Union{AbstractVector, Tuple} || return nothing
    # (checked as the axis draws them, in Float64: a finite BigFloat can overflow to Inf there)
    vals = Float64[Float64(v) for v in raw if _finite_tick(v) && (scale !== log10 || v > 0)]
    isempty(vals) && return nothing
    return sort!(unique!(vals))
end

# The texts of tick values of the axis page (`tick_labels`) as `value => label` pairs (a label that is math as a whole
# drawn as math, `_math_label`), sorted by value; empty for none
function _tick_label_pairs(ui)
    raw = get(ui, :tick_labels, nothing)
    raw isa AbstractDict || return Pair{Float64, Any}[]
    out = Pair{Float64, Any}[Float64(k) => _math_label(String(v)) for (k, v) in raw
                             if _finite_tick(k) && v isa AbstractString]
    return sort!(out; by = first)
end

"""
    _TickLabels(base, labels)

The labels of an axis with texts of its own for some tick values (`tick_labels`, as `value => label` pairs): the
labels of the formatter `base` (Makie's default, a log or symlog formatter, a tick format of the look), and the given
text for the ticks at those values (equal up to round-off). E.g. Knudsen numbers with ∞ drawn at a finite stand-in
value: `ticks = [0.01, 0.1, 1, 1000]`, `tick_labels = Dict(1000 => "∞")`.
"""
struct _TickLabels <: Function
    base::Any
    labels::Vector{Pair{Float64, Any}}
end
function (f::_TickLabels)(values)
    base = Makie.get_ticklabels(f.base, values)
    return _overlay_tick_labels(base, values, f.labels)
end

# The labels `base` of the tick values `values` with the texts of `labels` (`value => text`) on the ticks they name
function _overlay_tick_labels(base, values, labels)
    out = Any[l for l in base]
    isempty(values) && return out
    for (i, label) in _tick_label_matches(values, labels)
        out[i] = label
    end
    return out
end

# A log axis with Makie's automatic labels (an inset): the values and labels of Makie's own log locator (powers of
# ten as rich text, which `get_ticklabels` of the automatic formatter can't give: it writes decimals), with the texts
# on the ticks they name; an override that names no tick leaves every label as Makie draws it
function Makie.get_ticks(l::Makie.LogTicks, scale::Makie.LogFunctions, f::_TickLabels, vmin, vmax)
    values, base = Makie.get_ticks(l, scale, f.base, vmin, vmax)
    return values, _overlay_tick_labels(base, values, f.labels)
end

# The ticks of `values` that the `value => label` pairs `labels` name, as `index => label`. Each value goes to its
# nearest tick (found by a sorted search) if it is equal to it up to round-off: within 1e-9 of the value or of the
# spacing to the neighbouring ticks (a zero tick of a linear range), but at most 1e-6 of that spacing (a value between
# two close ticks at a large offset, such as 1e12 + 15 between 1e12 + 10 and 1e12 + 20, or 30 s between two minute
# ticks in milliseconds, names neither), and always within a few units in the last place. A value exactly between two
# ticks names none; a tick named by several values gets the nearest one's text. Distances and spacings are taken in
# halves, so that ticks such as [-1e308, 1e308] don't overflow.
function _tick_label_matches(values, labels)
    ticks = Float64[Float64(v) for v in values]
    order = Int[j for j in sortperm(ticks) if isfinite(ticks[j])]
    sorted = ticks[order]
    n = length(sorted)
    best = Dict{Int, Tuple{Float64, Any}}()   # position in `sorted` => (half distance, label)
    n == 0 && return Pair{Int, Any}[]
    half_gap(a, b) = abs(a / 2 - b / 2)
    for (k, label) in labels
        k = Float64(k)
        isfinite(k) || continue
        p = searchsortedfirst(sorted, k)   # (the first tick ≥ k: the nearest is it or the one before)
        lo, hi = max(p - 1, 1), min(p, n)
        dlo, dhi = half_gap(sorted[lo], k), half_gap(sorted[hi], k)
        lo != hi && dlo == dhi && sorted[lo] != sorted[hi] && continue   # (exactly between two ticks: ambiguous)
        i, d = dlo <= dhi ? (lo, dlo) : (hi, dhi)
        # (the half spacing to the distinct neighbouring ticks; a lone tick: round-off of the value alone)
        j0 = i; while j0 > 1 && sorted[j0 - 1] == sorted[i]; j0 -= 1; end
        j1 = i; while j1 < n && sorted[j1 + 1] == sorted[i]; j1 += 1; end
        gap = min(j0 > 1 ? half_gap(sorted[i], sorted[j0 - 1]) : Inf, j1 < n ? half_gap(sorted[i], sorted[j1 + 1]) : Inf)
        ulps = 4 * eps(max(abs(k), abs(sorted[i]))) / 2
        rel = 1e-9 * max(abs(k), abs(sorted[i])) / 2
        tol = isfinite(gap) ? min(max(min(max(rel, 1e-9 * gap), 1e-6 * gap), ulps), gap / 2) : max(rel, ulps)
        d <= tol || continue
        (!haskey(best, i) || d < first(best[i])) && (best[i] = (d, label))
    end
    out = Pair{Int, Any}[]
    for (i, (_, label)) in best
        v = sorted[i]
        # (every tick of that value: duplicates are labelled alike)
        for j in searchsortedfirst(sorted, v):searchsortedlast(sorted, v)
            push!(out, order[j] => label)
        end
    end
    return out
end

# The formatter `base` with the texts of the axis page's `tick_labels` (`base` itself without them)
function _with_tick_labels(base, ui)
    labels = _tick_label_pairs(ui)
    return isempty(labels) ? base : _TickLabels(base, labels)
end
_base_format(f) = f isa _TickLabels ? f.base : f

# (a formatter is set again only if it changes: every assignment redraws the ticks)
_same_format(a, b) = a === b
_same_format(a::_TickLabels, b::_TickLabels) = _same_format(a.base, b.base) && isequal(a.labels, b.labels)

# Ticks of one's own on a 3D axis (`ticks`, `tick_labels` of the scopes `x_axis_nd`, `y_axis_nd`, `z_axis_3d`): the
# automatic ticks otherwise; the labels in the scope's `tick_format` or `scale_offset` as on a 2D axis
# (`_ui_tick_format`), Makie's automatic ones otherwise. Axis3 draws every tick it is given, also outside its limits,
# so the values go in as `_LimitedTicks`
function _set_axis3_ticks!(ax::Axis3, uis)
    for (i, ui, ticks, format) in zip(1:3, uis, (ax.xticks, ax.yticks, ax.zticks), (ax.xtickformat, ax.ytickformat, ax.ztickformat))
        f = _with_tick_labels(_ui_tick_format(ui, i > 1), ui)
        _same_format(format[], f) || (format[] = f)
        vals = _custom_ticks(ui, identity)
        t = isnothing(vals) ? Makie.automatic : _LimitedTicks(vals)
        _same_ticks(ticks[], t) || (ticks[] = t)
    end
    return nothing
end

"""
    _LimitedTicks(values)

Ticks of one's own (`ticks`) of a 3D axis: those of `values` inside the axis's current limits (Axis3 would draw ticks
and grid lines outside its box, which a 2D axis leaves out), recomputed by Makie whenever the limits change.
"""
struct _LimitedTicks
    values::Vector{Float64}
end
Base.:(==)(a::_LimitedTicks, b::_LimitedTicks) = a.values == b.values
function Makie.get_tickvalues(t::_LimitedTicks, vmin, vmax)
    lo, hi = minmax(Float64(vmin), Float64(vmax))
    # (a tick on a bound may miss it by the rounding of the bounds: within 1e-9 of them, but at most 1e-6 of the span,
    # so a large offset (1e9 + 2048) doesn't admit ticks half a unit outside; and a few units in their last place.
    # The span in halves: [-1e308, 1e308] doesn't overflow)
    half_span = hi / 2 - lo / 2
    tol = max(min(1e-9 * max(abs(lo), abs(hi)), 2e-6 * half_span), 4 * max(eps(lo), eps(hi)))
    return Float64[v for v in t.values if lo - tol <= v <= hi + tol]
end

# The base labels of an axis scope's `scale_offset` (`_OffsetLabels`) or `tick_format` (a format string), or
# `Makie.automatic` for neither; `signed`: the offset labels say the sign of the deviation (the vertical axis)
function _ui_tick_format(ui, signed::Bool)
    off = get(ui, :scale_offset, 0.0)
    off != 0.0 && return _OffsetLabels(Float64(off), signed)
    fmt = get(ui, :tick_format, "default")
    # (a format that can't label numbers, e.g. "{" kept by a look or state written before it was checked: the
    # automatic labels instead of a formatter that fails every drawing)
    return fmt == "default" || !_valid_tick_format(fmt) ? Makie.automatic : fmt
end

const _TICK_FORMAT_CHECKS = Dict{String, Bool}()   # (format => whether it labels numbers; checked once each)
const _TICK_FORMAT_LOCK = ReentrantLock()            # (a leaf lock: nothing else is taken while it is held)

# Whether `fmt` is a tick format the axes can label every tick value with: "default", or a format string of Makie
# (`Format.format`, e.g. "{:.2f}", "{:.1e} m") that formats fractional, negative and large numbers ("{" or "{:d}" fail)
function _valid_tick_format(fmt)
    fmt isa AbstractString || return false
    fmt == "default" && return true
    key = String(fmt)
    known = lock(() -> get(_TICK_FORMAT_CHECKS, key, nothing), _TICK_FORMAT_LOCK)
    isnothing(known) || return known
    ok = try
        all(l -> l isa AbstractString, Makie.get_ticklabels(key, [0.5, -2.25, 1.0e10, 0.0]))
    catch e
        _is_interrupt(e) && rethrow()
        false
    end
    lock(_TICK_FORMAT_LOCK) do
        length(_TICK_FORMAT_CHECKS) >= 256 && empty!(_TICK_FORMAT_CHECKS)
        _TICK_FORMAT_CHECKS[key] = ok
    end
    return ok
end

# The labels of a `scale_offset`: the offset, and each tick's deviation from it ("1.0 + 2.0e-03")
struct _OffsetLabels <: Function
    offset::Float64
    signed::Bool
end
function (f::_OffsetLabels)(t)
    off = f.offset
    f.signed && return map(v -> "$(round(off, sigdigits=3)) $(v - off < 0 ? "-" : "+") $(@sprintf("%.1e", abs(v - off)))", t)
    return map(v -> "$(round(off, sigdigits=3)) + $(@sprintf("%.1e", v - off))", t)
end

function _axis_ticks(ax, ui, scale, horizontal)
    count = get(ui, :tick_count, 0)
    # (a horizontal axis over a swept parameter gets its ticks at the swept values)
    labelsize = Float64((horizontal ? ax.xticklabelsize : ax.yticklabelsize)[])
    scale === log10 && return _Log10Ticks(ax.layoutobservables.computedbbox, horizontal, max(count, 0), labelsize,
                                         horizontal ? _swept_axis_values() : nothing, _log_floor(ui))
    scale isa Makie.Symlog10 && return _SymlogTicks(ax.layoutobservables.computedbbox, horizontal, max(count, 0), labelsize)
    return count > 0 ? LinearTicks(count) : Makie.automatic
end

# The swept values the horizontal axis shows (its variable a swept parameter with numeric values; a joint sweep by its
# first parameter), positive and sorted, or `nothing`
function _swept_axis_values()
    w = manager.widgets
    haskey(w, :x_axis) || return nothing
    sel = w[:x_axis].selection[]
    (isnothing(sel) || sel === :none) && return nothing
    var = occursin('|', string(sel)) ? Symbol(split(string(sel), '|')[2]) : Symbol(sel)
    data = manager.plot_data[]
    isempty(data) && return nothing
    pd = _primary_sweep(data)
    i = findfirst(isequal(var), manager.plot_vars)
    (isnothing(i) || i > length(pd.active_param_values)) && return nothing
    vals = _shown_sweep_values(var, pd.active_param_values[i])
    _is_numeric_sweep(vals) || return nothing
    pos = sort!(unique!(Float64[v for v in vals if v > 0]))
    return length(pos) >= 2 ? pos : nothing
end

"""
    _Log10Ticks(box, horizontal, count, labelsize)

The ticks of a log10 axis: 1, 2, 3, 5 × 10ᵏ, 1, 2, 5 × 10ᵏ, the decades or every k-th decade, the densest of them
whose labels don't overlap on the axis (`box`: the observable box of the axis area, which Makie updates before it
recomputes the ticks of a resized axis) and that has at most `count` ticks (`0`: up to 10). An axis over a swept
parameter (`values`: its swept values) gets its ticks at the swept values instead: all of them, or every k-th, the
densest that fits.
"""
struct _Log10Ticks
    box::Any
    horizontal::Bool
    count::Int
    labelsize::Float64
    values::Union{Nothing, Vector{Float64}}
    floor::Float64   # (`log_floor`: a tick at the floor, labelled `≤ floor`, and none below it; 0: none)
end
_Log10Ticks(box, horizontal, count, labelsize, values = nothing) = _Log10Ticks(box, horizontal, count, labelsize, values, 0.0)

# (an axis's ticks are set again only if they change: every assignment redraws them)
_same_ticks(a, b) = a === b
_same_ticks(a::AbstractVector, b::AbstractVector) = isequal(a, b)
_same_ticks(a::_LimitedTicks, b::_LimitedTicks) = isequal(a.values, b.values)
_same_ticks(a::_Log10Ticks, b::_Log10Ticks) =
    a.box === b.box && a.horizontal == b.horizontal && a.count == b.count && a.labelsize == b.labelsize &&
    isequal(a.values, b.values) && a.floor == b.floor


function Makie.get_tickvalues(t::_Log10Ticks, vmin, vmax)
    t.floor > 0 && return _floor_ticks(t, vmin, vmax)
    length_px = Float64(Makie.widths(t.box[])[t.horizontal ? 1 : 2])
    fits = ticks -> _log_labels_fit(ticks, vmin, vmax, length_px, t.horizontal, t.labelsize)
    max_ticks = t.count > 0 ? t.count : 10
    if !isnothing(t.values)
        swept = _swept_ticks(t.values, vmin, vmax; max_ticks = max_ticks, fits = fits)
        isnothing(swept) || return swept
    end
    return _log10_ticks(vmin, vmax; max_ticks = max_ticks, fits = fits)
end

# The ticks of a log axis with a floor: the floor (when it is shown) and the ticks above it whose labels keep apart
# from each other and from the floor's
function _floor_ticks(t::_Log10Ticks, vmin, vmax)
    f = t.floor
    # (the floor out of the range, or limits of another scale while the scale changes: the ticks without a floor)
    (0 < vmin <= f * (1 + 1e-9) && f <= vmax) || return Makie.get_tickvalues(_Log10Ticks(t.box, t.horizontal, t.count, t.labelsize, t.values), vmin, vmax)
    length_px = Float64(Makie.widths(t.box[])[t.horizontal ? 1 : 2])
    above(ticks) = filter(v -> v > f * (1 + 1e-6), ticks)
    with_floor(ticks) = [f; above(ticks)]
    fits = ticks -> _log_labels_fit(with_floor(ticks), vmin, vmax, length_px, t.horizontal, t.labelsize; floor = f)
    max_ticks = max((t.count > 0 ? t.count : 10) - 1, 1)
    ticks = if !isnothing(t.values) && !isnothing(_swept_ticks(t.values, f, vmax; max_ticks, fits))
        _swept_ticks(t.values, f, vmax; max_ticks, fits)
    else
        _log10_ticks(f, vmax; max_ticks, fits)
    end
    ticks = with_floor(ticks)
    # (a tick too close to the floor for its label: left out)
    while length(ticks) > 1 && !_log_labels_fit(ticks[1:2], vmin, vmax, length_px, t.horizontal, t.labelsize; floor = f)
        deleteat!(ticks, 2)
    end
    return ticks
end

"""
    _FloorLabels(floor)

The labels of the ticks of a log axis with a floor: as `_log10_labels`, the floor's with `≤` in front (the values drawn
there are at or below it).
"""
struct _FloorLabels <: Function
    floor::Float64
end
function (f::_FloorLabels)(values)
    labels = Any[l for l in _log10_labels(values)]
    for (i, v) in enumerate(values)
        isapprox(v, f.floor; rtol = 1e-6) || continue
        labels[i] = labels[i] isa AbstractString ? "≤ " * labels[i] : rich("≤ ", labels[i])
    end
    return labels
end

"""
    _SymlogTicks(box, horizontal, count, labelsize)

The ticks of a symlog axis: zero and the decades (or every k-th decade) beyond its linear range, the densest whose
labels don't overlap and that has at most `count` ticks (`0`: up to 10); a range on one side of the linear range gets
the ticks of a log axis (with 2 and 5 between the decades if few decades are shown), a range inside it linear ticks.
"""
struct _SymlogTicks
    box::Any
    horizontal::Bool
    count::Int
    labelsize::Float64
end
_same_ticks(a::_SymlogTicks, b::_SymlogTicks) =
    a.box === b.box && a.horizontal == b.horizontal && a.count == b.count && a.labelsize == b.labelsize

function Makie.get_tickvalues(t::_SymlogTicks, scale, vmin, vmax)
    T = _scale_linthresh(scale)
    linear() = Makie.get_tickvalues(WilkinsonTicks(5, k_min = 3), vmin, vmax)
    (isnothing(T) || !(isfinite(vmin) && isfinite(vmax)) || vmin >= vmax) && return linear()
    length_px = Float64(Makie.widths(t.box[])[t.horizontal ? 1 : 2])
    max_ticks = t.count > 0 ? t.count : 10
    fits = ticks -> _symlog_labels_fit(ticks, scale, vmin, vmax, length_px, t.horizontal, t.labelsize)
    # (on one side of the linear range: a log axis, mirrored for negative values)
    vmin >= T && return _log10_ticks(vmin, vmax; max_ticks, fits)
    vmax <= -T && return reverse!(-_log10_ticks(-vmax, -vmin; max_ticks, fits = ticks -> fits(reverse(-ticks))))
    k0 = ceil(Int, log10(T) - 1e-9)   # (the first decade beyond the linear range)
    kpos = vmax >= exp10(k0) ? floor(Int, log10(vmax) + 1e-9) : k0 - 1
    kneg = vmin <= -exp10(k0) ? floor(Int, log10(-vmin) + 1e-9) : k0 - 1
    max(kpos, kneg) >= k0 || return linear()   # (inside the linear range)
    zero = vmin <= 0 <= vmax ? [0.0] : Float64[]
    candidates = Vector{Float64}[]
    for k in 1:max(max(kpos, kneg) - k0 + 1, 1)   # (every k-th decade: the multiples of k, from the largest one down)
        top = max(kpos, kneg)
        es = [e for e in k0:top if mod(top - e, k) == 0]
        ticks = sort!([zero; [exp10(e) for e in es if e <= kpos]; [-exp10(e) for e in es if e <= kneg]])
        length(ticks) >= 2 && push!(candidates, ticks)
    end
    isempty(candidates) && return linear()
    i = findfirst(c -> length(c) <= max_ticks && fits(c), candidates)
    return isnothing(i) ? candidates[end] : candidates[i]
end

# Whether the labels of the ticks of a symlog axis keep apart (as `_log_labels_fit`, at their places on the scale)
function _symlog_labels_fit(ticks, scale, vmin, vmax, length_px, horizontal, labelsize)
    length_px > 0 || return true
    a, b = scale(vmin), scale(vmax)
    pos = (scale.(ticks) .- a) ./ (b - a) .* length_px
    return _labels_apart(pos, _symlog_labels(ticks), horizontal, labelsize)
end

# Labels of the ticks of a symlog axis: 0, and the others as `_log10_labels` of their magnitudes, with a minus sign
function _symlog_labels(values)
    nonzero = [abs(v) for v in values if v != 0]
    mags = isempty(nonzero) ? Any[] : Any[l for l in _log10_labels(nonzero)]
    labels = Any[]
    j = 0
    for v in values
        v == 0 && (push!(labels, "0"); continue)
        j += 1
        l = mags[j]
        push!(labels, v > 0 ? l : l isa AbstractString ? "−" * l : rich("−", l))
    end
    return labels
end

# Ticks at swept values in `[vmin, vmax]`: all of them, or every k-th (from the first), the densest with at most
# `max_ticks` ticks whose labels fit; `nothing` with fewer than two in range
function _swept_ticks(values, vmin, vmax; max_ticks::Int = 10, fits = Returns(true))
    tol = 1e-9 * (log10(vmax) - log10(vmin))   # (values at the limits, which come back from the log scale with round-off)
    in_range = filter(v -> log10(vmin) - tol <= log10(v) <= log10(vmax) + tol, values)
    length(in_range) >= 2 || return nothing
    for k in 1:length(in_range) - 1
        ticks = in_range[1:k:end]
        length(ticks) >= 2 || break
        length(ticks) <= max_ticks && fits(ticks) && return ticks
    end
    return in_range[[1, length(in_range)]]
end

function _log10_ticks(vmin, vmax; max_ticks::Int = 10, fits = Returns(true))
    (isfinite(vmin) && isfinite(vmax) && 0 < vmin < vmax) || return Float64[]
    lo, hi = floor(Int, log10(vmin)), ceil(Int, log10(vmax))
    decades = hi - lo
    tick(m, e) = e >= 0 ? m * 10.0^e : m / 10.0^(-e)   # (0.3, not 0.30000000000000004)
    in_range(ticks) = filter(t -> vmin <= t <= vmax, ticks)
    # (densest first; every k-th decade: the multiples of k, so 10⁻⁶, 10⁻⁴, 10⁻²)
    candidates = Vector{Float64}[]
    decades <= 1 && push!(candidates, in_range([tick(m, e) for e in lo:hi for m in (1, 2, 3, 5)]))
    decades <= 3 && push!(candidates, in_range([tick(m, e) for e in lo:hi for m in (1, 2, 5)]))
    for k in 1:max(decades, 1)
        push!(candidates, in_range([tick(1, e) for e in lo:hi if mod(e, k) == 0]))
    end
    filter!(c -> length(c) >= 2, candidates)
    # (less than one step of that grid in range: three round values)
    isempty(candidates) && return unique(in_range(round.([vmin, sqrt(vmin * vmax), vmax]; sigdigits = 2)))
    i = findfirst(c -> length(c) <= max_ticks && fits(c), candidates)
    return isnothing(i) ? candidates[argmin(length.(candidates))] : candidates[i]
end

# Whether the labels of log10 ticks keep apart on an axis of `length_px` pixels (estimated sizes: digits are about
# 0.55 em wide, superscripts 0.66 times that); `true` while the axis has no size yet.
function _log_labels_fit(ticks, vmin, vmax, length_px, horizontal, labelsize; floor::Float64 = 0.0)
    length_px > 0 || return true
    pos = (log10.(ticks) .- log10(vmin)) ./ (log10(vmax) - log10(vmin)) .* length_px
    labels = floor > 0 ? _FloorLabels(floor)(ticks) : _log10_labels(ticks)
    return _labels_apart(pos, labels, horizontal, labelsize)
end

# Whether tick labels at the positions `pos` (pixels along the axis, increasing) keep apart
function _labels_apart(pos, labels, horizontal, labelsize)
    sizes = horizontal ? [_label_width(l, labelsize) for l in labels] :
                         [(l isa Makie.RichText ? 1.3 : 1.0) * labelsize for l in labels]
    gap = (horizontal ? 1.2 : 0.3) * labelsize
    return all(pos[i + 1] - pos[i] >= (sizes[i] + sizes[i + 1]) / 2 + gap for i in 1:length(pos) - 1)
end

_label_width(l::AbstractString, size) = 0.55 * size * length(l)
_label_width(l::Makie.RichText, size) =
    sum(c -> _label_width(c, l.type === :sup ? 0.66 * size : size), l.children; init = 0.0)

# Labels of log10 ticks: plain numbers if all of them are in [1e-3, 1e5) (0.002, 50, 1000), powers of ten otherwise
# (10⁻⁶, 2×10⁻⁶), as rich text like Makie's own log labels
function _log10_labels(values)
    all(v -> 1e-3 <= abs(v) < 1e5, values) && return [_plain_number(v) for v in values]
    return map(values) do v
        v > 0 || return string(v)
        m, e = _power_parts(v)
        exponent = superscript(e < 0 ? "−$(-e)" : string(e); offset = Vec2f(0.1f0, 0.0f0))
        m == "1" ? rich("10", exponent) : rich(m, "×10", exponent)
    end
end

# Shortest decimal of a rounded value without a trailing ".0" (0.001, 20, 2.5)
_plain_number(v) = (s = string(round(Float64(v), sigdigits = 6)); endswith(s, ".0") ? s[1:end-2] : s)

# v = m × 10^e with 1 <= m < 10 (3 significant digits): ("2", -6) for 2e-6
function _power_parts(v::Real)
    e = floor(Int, log10(v))
    m = round(e >= 0 ? v / 10.0^e : v * 10.0^(-e), sigdigits = 3)
    m >= 10 && ((m, e) = (m / 10, e + 1))
    return _plain_number(m), e
end


"""
    calculate_layout_dictionary(num_plots, cols_req, link_mode, has_legend, is_detached, halign, valign, has_colorbar)

A pure mathematical layout engine. 
Calculates the exact matrix coordinate mapping `(row, column)` for N subplots, intelligently routing space for dynamic grid comparisons, detached external legends, and global vs. local colorbars based on the active axis linking modes.
"""
function calculate_layout_dictionary(num_plots::Int, cols_req::Int, link_mode::Symbol, has_legend::Bool, is_detached::Bool, halign::Symbol, valign::Symbol, has_colorbar::Bool)
    cols = min(num_plots, cols_req)
    rows = ceil(Int, num_plots / cols)
    
    layout_dict = Dict{Symbol, Any}()
    layout_dict[:Plots] = Vector{Tuple{Any, Any}}(undef, num_plots)
    layout_dict[:Colorbars] = Vector{Tuple{Any, Any}}()
    layout_dict[:Legend] = nothing
    
    row_offset = (has_legend && is_detached && valign == :top) ? 1 : 0
    col_offset = (has_legend && is_detached && halign == :left) ? 1 : 0

    if link_mode in (:decoupled, :axes_only) && has_colorbar
        for i in 1:num_plots
            r = (i - 1) ÷ cols + 1
            c = (i - 1) % cols + 1
            
            p_row = r + row_offset
            p_col = (2 * c - 1) + col_offset
            cb_col = (2 * c) + col_offset
            
            layout_dict[:Plots][i] = (p_row, p_col)
            push!(layout_dict[:Colorbars], (p_row, cb_col))
        end
        max_core_col = 2 * cols + col_offset
        max_core_row = rows + row_offset
    else
        for i in 1:num_plots
            r = (i - 1) ÷ cols + 1
            c = (i - 1) % cols + 1
            
            p_row = r + row_offset
            p_col = c + col_offset
            
            layout_dict[:Plots][i] = (p_row, p_col)
        end
        max_core_col = cols + col_offset
        max_core_row = rows + row_offset
        
        if has_colorbar
            cb_col = max_core_col + 1
            max_core_col += 1
            push!(layout_dict[:Colorbars], (1 + row_offset : rows + row_offset, cb_col))
        end
    end
    
    if has_legend
        if is_detached
            if valign == :top
                layout_dict[:Legend] = (1, 1:max_core_col)
            elseif valign == :bottom
                layout_dict[:Legend] = (max_core_row + 1, 1:max_core_col)
            elseif halign == :left
                layout_dict[:Legend] = (1+row_offset : max_core_row, 1)
            else 
                layout_dict[:Legend] = (1+row_offset : max_core_row, max_core_col + 1)
            end
        else
            layout_dict[:Legend] = layout_dict[:Plots][1]
        end
    end
    return layout_dict
end

"""
    _parse_legend_position(target = <active compare target>)

Parses the UI dropdown logic to determine the precise Makie anchoring coordinates for the legend block. 
Returns `(is_detached, halign, valign)`.
"""
function _parse_legend_position(target = manager.compare_state[1])
    base_align = manager.widgets[:legend_base].selection[]
    add_align  = manager.widgets[:legend_add].selection[]
    
    if base_align == :none || add_align == :none
        return (false, :none, :none)
    end
    
    is_detached = (add_align == :detached)
    
    if target != :none && target != :methods && !is_detached
        return (true, :center, :top)
    end
    
    valign = (:top in (base_align, add_align)) ? :top : 
             (:bottom in (base_align, add_align) ? :bottom : :center)
             
    halign = (:left in (base_align, add_align)) ? :left : 
             (:right in (base_align, add_align) ? :right : :center)

    return (is_detached, halign, valign)
end

# --- wrapping a legend into rows (columns) of entries ---
# A legend whose cell doesn't make room for its length (a horizontal legend with `tellwidth = false` above or below the
# plots, a shared legend at an edge of a figure page) is wrapped into more banks (rows of a horizontal legend, columns
# of a vertical one) until it fits. `across` is the legend's long side: 1 (width) or 2 (height).

# The number of entries of `leg`
_legend_entry_count(leg) = sum(e -> length(last(e)), leg.entrygroups[]; init = 0)

# The length `leg` needs along `across` and the room its cell gives it
_legend_need_room(leg, across::Int) = (leg.layoutobservables.computedbbox[].widths[across],
                                       leg.layoutobservables.suggestedbbox[].widths[across])

# Whether `leg` is longer than its cell along `across` (half a unit of slack)
_legend_overflows(leg, across::Int) = ((need, room) = _legend_need_room(leg, across); need > room + 0.5)

# Wraps `leg` into the fewest banks with which it fits its cell along `across` (from one, a bank at a time; at most one
# entry per bank, where it stays if even that doesn't fit). Returns the banks.
function _wrap_legend!(leg, across::Int)
    n = max(_legend_entry_count(leg), 1)
    leg.nbanks[] == 1 || (leg.nbanks[] = 1)
    k = 1
    while k < n && _legend_overflows(leg, across)
        k += 1
        leg.nbanks[] = k
    end
    return k
end

# The horizontal legends above or below the plots, which `_resize_to_settled_layout!` keeps wrapped to the width of
# their cell (weak: a legend deleted with its plot drops out), and the plot layouts widened for one of them (with the
# alignment they had)
const _WRAPPED_LEGENDS = WeakKeyDict{Any, Nothing}()
const _WIDENED_LAYOUTS = WeakKeyDict{Any, Any}()

# (a layout doesn't listen to its alignment: it is laid out again here)
_set_alignmode!(gl, am) = (gl.alignmode[] = am; Makie.GridLayoutBase.update!(gl); gl)

# Wraps the horizontal legend `leg` to the width of its cell (the plots' columns, of fixed width). One too wide even
# with one entry per row overhangs its cell on both sides: where it reaches out of its layout (beyond the plots'
# labels), the layout is padded as far, so the figure (window or export, sized by the layout) makes room and it is
# never cut off. Whether anything changed.
function _rewrap_legend!(leg)
    gl = Makie.GridLayoutBase.gridcontent(leg).parent
    before = (Int(leg.nbanks[]), gl.alignmode[])
    haskey(_WIDENED_LAYOUTS, gl) && _set_alignmode!(gl, pop!(_WIDENED_LAYOUTS, gl))
    _wrap_legend!(leg, 1)
    if _legend_overflows(leg, 1)
        need, room = _legend_need_room(leg, 1)
        over = (need - room) / 2                           # (centred over its cell, the plots' columns)
        G = Makie.GridLayoutBase
        pad_l = max(0.0, over - G.compute_effective_protrusion_inside(gl, G.Left()))   # (beyond the plots' labels)
        pad_r = max(0.0, over - G.compute_effective_protrusion_inside(gl, G.Right()))
        if pad_l > 0.5 || pad_r > 0.5
            am = gl.alignmode[]
            _WIDENED_LAYOUTS[gl] = am
            pads = am isa Outside ? am.padding : Makie.GridLayoutBase.RectSides{Float32}(0, 0, 0, 0)
            _set_alignmode!(gl, Outside(pads.left + pad_l, pads.right + pad_r, pads.bottom, pads.top))
        end
    end
    return (Int(leg.nbanks[]), gl.alignmode[]) != before
end

# `resize_to_layout!`, then the legends above or below the plots wrapped to the width they got (a step of its own, not
# a listener: the layout doesn't take changes made while it is being solved), until nothing changes. The window and
# the export figure are sized by the layout, so the plots' width is known only after the first resize.
function _resize_to_settled_layout!(fig)
    for _ in 1:4
        resize_to_layout!(fig)
        legends = [leg for leg in keys(_WRAPPED_LEGENDS) if any(b -> b === leg, fig.content)]
        changed = false
        for leg in legends
            changed |= _rewrap_legend!(leg)
        end
        changed || break
    end
    return fig
end

"""
    create_or_update_legend!(plot_layout::GridLayout, plotted_objects::Vector, labels::Vector)

Destroys any existing legend within the layout and builds a fresh, accurately positioned Makie `Legend` block matching the exact styles (colors, line widths, markers) of the currently drawn primitives.
"""
function create_or_update_legend!(plot_layout::GridLayout, plotted_objects::Vector, labels::Vector)
    
    for c in copy(plot_layout.content)
        if c.content isa Makie.Legend; delete!(c.content); end
    end
    # (the room made for the old legend, `_rewrap_legend!`, goes with it)
    haskey(_WIDENED_LAYOUTS, plot_layout) && _set_alignmode!(plot_layout, pop!(_WIDENED_LAYOUTS, plot_layout))
    
    if isempty(plotted_objects) || isempty(labels); return; end
    
    layout_dict = manager.layout_dict[]
    if !haskey(layout_dict, :Legend) || isnothing(layout_dict[:Legend]); return; end
    
    ui_style = manager.ui[:axis_general]
    title_str = manager.ui[:labels][:legend_label]
    # (lines over a parameter or time: the default title names it, after the methods if there are several)
    line_target = manager.line_state[1]
    if title_str == "Methods" && !isnothing(manager.line_state[2])
        name = frontend_key(line_target === :time ? :t : line_target)
        # (compared methods are the subplots' titles: the legend names the values only)
        title_str = length(manager.methods[]) > 1 && manager.compare_state[1] !== :methods ? "Methods, $name" : name
        title_str = _composed_math_label(title_str)   # (composed from a name: math where it is safe)
    end
    final_title = isempty(strip(title_str)) ? nothing : _math_label(title_str)
    font_size = ui_style[:font_size] 
    regular, bold = _plot_fonts()
    
    is_detached, halign, valign = _parse_legend_position()
    # (an entry that is math as a whole, a method or series named `raw"$\theta=1$"`, is math; an entry composed of
    # names, "Euler, $\theta$ = 1", is mixed text and math where that is safe)
    entry_labels = Any[_composed_math_label(l) for l in labels]

    if halign==:none && valign==:none; return; end
    leg_pos = layout_dict[:Legend]

    try
        if is_detached
            orientation = (valign == :top || valign == :bottom) ? :horizontal : :vertical
            tw = orientation == :vertical
            th = !tw 
            leg = Legend(plot_layout[leg_pos...], plotted_objects, entry_labels, final_title;
                orientation=orientation, tellheight=th, tellwidth=tw, merge=true, unique=true,
                titlesize=font_size, labelsize=font_size, titlefont=bold, labelfont=regular)
            # (a row above or below the plots doesn't make room for itself: wrapped to their width once the figure is
            # sized, `_resize_to_settled_layout!`, in the window and in exports)
            orientation === :horizontal && (_WRAPPED_LEGENDS[leg] = nothing)
        else
            Legend(plot_layout[leg_pos...], plotted_objects, entry_labels, final_title;
                orientation=:vertical, tellheight=false, tellwidth=false,
                halign=halign, valign=valign, merge=true, unique=true,
                titlesize=font_size, labelsize=font_size, titlefont=bold, labelfont=regular, margin=(10, 10, 10, 10)
            )
        end
    catch e
        _is_interrupt(e) && rethrow()
        @error "Failed to create legend" exception=(e, catch_backtrace())
    end
end

"""
    create_or_update_colorbar!(plot_layout::GridLayout, plot_object, color_range_obs, default_label::String, plot_idx::Int=1)

Builds and binds a Makie `Colorbar` to a specific plot primitive, securely linking its colormap and `color_range_obs` bounds to the global UI state.
"""
function create_or_update_colorbar!(plot_layout::GridLayout, plot_object, color_range_obs, default_label::String, plot_idx::Int=1)
    
    ui_stl = manager.ui[:plot_style]
    if !haskey(ui_stl, :color_map); return; end 
    safe_limits = color_range_obs isa Tuple ? color_range_obs : lift(cr -> (Float64(cr[1]), Float64(cr[2])), color_range_obs)
    layout_dict = manager.layout_dict[]
    cb_list = layout_dict[:Colorbars]
    isempty(cb_list) && return
    
    is_global = length(cb_list) == 1
    
    if is_global && plot_idx > 1; return; end
    
    if plot_idx == 1
        for c in copy(plot_layout.content)
            if c.content isa Makie.Colorbar; delete!(c.content); end
        end
    end
    
    cb_pos = is_global ? cb_list[1] : cb_list[plot_idx]
    
    ui_lbl = manager.ui[:labels]
    ui_gen = manager.ui[:axis_general]
    final_label = ui_lbl[:colorbar_label] == "default" ? _composed_math_label(default_label) : _math_label(ui_lbl[:colorbar_label])
    regular, _ = _plot_fonts()
    
    try
        Colorbar(plot_layout[cb_pos...];
            colormap = ui_stl[:color_map], 
            limits = safe_limits,
            label = final_label,
            labelfont = regular,
            ticklabelfont = regular,
            labelsize = ui_gen[:label_size], 
            ticklabelsize = ui_gen[:ticklabel_size] 
        )
    catch e
        _is_interrupt(e) && rethrow()
        @error "Failed to create colorbar." exception=(e, catch_backtrace())
    end

    # (the gap before the colourbar's column, which exists now; a 3D axis keeps a label margin outside its cell, of
    # which Makie's 30 px are counted in: it is empty unless the z label is on the right, whose margin is larger)
    ax = _axis_in_cell(plot_layout, is_global ? 1 : plot_idx)
    margin = ax isa Axis3 ? _AXIS3_PROTRUSION : 0.0
    cb_col = last(cb_pos)
    1 < cb_col <= plot_layout.size[2] && colgap!(plot_layout, cb_col - 1, Fixed(_colorbar_gap(ui_gen) - margin))
end

# The colourbar gap of the look (`axis_general.colorbar_gap`, px; a value that is not a finite number: the default)
function _colorbar_gap(ui_gen)
    g = get(ui_gen, :colorbar_gap, MASTER_UI_DICT[:axis_general][:colorbar_gap])
    return g isa Real && isfinite(g) ? Float64(g) : Float64(MASTER_UI_DICT[:axis_general][:colorbar_gap])
end

# The axis of subplot `i` of the plot layout (`nothing` if it has none)
function _axis_in_cell(plot_layout::GridLayout, i::Int)
    plots = manager.layout_dict[][:Plots]
    i <= length(plots) || return nothing
    r, c = plots[i]
    for gc in plot_layout.content
        gc.content isa Union{Axis, Axis3} || continue
        sp = gc.span
        (r in sp.rows && c in sp.cols) && return gc.content
    end
    return nothing
end

# The smallest relative width of an axis range that Makie's tick labels resolve (below it every label reads the same):
# narrower ranges are drawn as constant.
const _AXIS_MIN_RTOL = 1e-6

"""
    calculate_padded_axis_range(raw_limits::Tuple, padding_factor::Real, is_log_scale::Bool; precision = Float64,
                                fine_labels = false)

Computes the padding around raw data limits, safely handling both linear and logarithmic coordinate spaces. A range
that is constant up to the round-off of the data's floating-point type `precision` (relative width up to
`100 eps(precision)`), or narrower than the default tick labels can resolve (relative width 1e-6), gets a relative
width of 1e-3 instead, so the noise doesn't fill the axis with repeated tick labels. With `fine_labels` (the axis has a
`scale_offset`, whose offset labels resolve such deviations) only round-off is drawn flat.
"""
function calculate_padded_axis_range(raw_limits::Tuple, padding_factor::Real, is_log_scale::Bool;
                                     precision::Type{<:AbstractFloat} = Float64, fine_labels::Bool = false)
    min_raw, max_raw = raw_limits
    if isnothing(min_raw) || isnothing(max_raw) || !isfinite(min_raw) || !isfinite(max_raw)
        return is_log_scale ? (0.1, 1.0) : (0.0, 1.0)
    end

    if is_log_scale && min_raw > 0
        log_min, log_max = log10(min_raw), log10(max_raw)
        log_range = max(log_max - log_min, 0.1) 
        pad = log_range * padding_factor / 2.0
        return (10^(log_min - pad), 10^(log_max + pad))
    else
        # A field constant up to the round-off of its type (e.g. a constant Float32 state), or varying by less than the
        # tick labels can show (`_AXIS_MIN_RTOL`), gets the relative range of the colour ranges, so noise doesn't fill
        # the axis with repeated tick labels; larger small variations stay visible; an exact zero keeps ±0.1.
        # With labels that resolve small deviations (`fine_labels`: a `scale_offset`) only round-off is flattened.
        min_raw == max_raw == 0 && return (-0.1, 0.1)
        rtol = fine_labels ? 100 * eps(precision) : max(100 * eps(precision), _AXIS_MIN_RTOL)
        lo, hi = _pad_degenerate_range(min_raw, max_raw; rtol)
        (lo, hi) == (min_raw, max_raw) || return (lo, hi)
        pad = (max_raw - min_raw) * padding_factor / 2.0
        return (min_raw - pad, max_raw + pad)
    end
end

# Whether the tick labels of an axis resolve deviations far below the value (`set_axis_styles!`): offset labels
# (`1.0 + 5.0e-10`). A custom tick format doesn't count, it may show fewer digits than the default labels.
_fine_labels(ui) = get(ui, :scale_offset, 0.0) != 0

"""
    _safe_extrema(data_slices)

Calculates the absolute minimum and maximum boundaries across a collection of data slices, gracefully filtering out `NaN` and `Inf` values inserted by outlier masking logic.
"""
function _safe_extrema(data_slices)
    mins, maxs = Float64[], Float64[]
    for slice in data_slices
        valid_data = filter(isfinite, slice)
        if !isempty(valid_data)
            push!(mins, minimum(valid_data))
            push!(maxs, maximum(valid_data))
        end
    end
    isempty(mins) && return (0.0, 1.0)
    return (minimum(mins), maximum(maxs))
end

"""
    plot_extrema_lines_manager!(ax::Axis, data_tuples, valid_methods, is_3d_axis)

Analyzes the active slices to locate the absolute max/min spikes across the domain and overlays dashed targeting lines from the X-axis directly to the extrema coordinates.
"""
function plot_extrema_lines_manager!(ax::Axis, data_tuples, valid_methods, is_3d_axis)
    # Clear old extrema lines
    delete_plots_by_label!(ax, "Extrema_Max")
    delete_plots_by_label!(ax, "Extrema_Min")
    
    is_3d_axis && return
    
    ui_ext = get(manager.ui, :outliers_extrema, Dict())
    track_max = get(ui_ext, :track_max, false)
    track_min = get(ui_ext, :track_min, false)
    (!track_max && !track_min) && return

    ui_stl = manager.ui[:plot_style]
    colors = get(ui_stl, :colors, [:black])
    lw = haskey(ui_stl, :line_width) ? (ui_stl[:line_width] / 2) : 2.0 

    if length(data_tuples) == 2  # 1D data only (x, u)
        xs_all = data_tuples[1]
        us_all = data_tuples[end]
        
        for (m_idx, m_name) in enumerate(valid_methods)
            x_data, u_data = xs_all[m_idx], us_all[m_idx]

            (eltype(x_data) <: Point) && continue
            (x_data isa AbstractVector && u_data isa AbstractVector) || continue

            valid_pairs = filter(p -> isfinite(p[2]), collect(zip(x_data, u_data)))
            isempty(valid_pairs) && continue
            
            c = colors[mod1(m_idx, length(colors))]
            
            if track_max
                max_u, idx = findmax(p -> p[2], valid_pairs)
                max_x = valid_pairs[idx][1]
                linesegments!(ax, [Point2f(max_x, 0), Point2f(max_x, max_u)]; color=(c, 0.7), linestyle=:dash, linewidth=lw, label="Extrema_Max")
            end
            if track_min
                min_u, idx = findmin(p -> p[2], valid_pairs)
                min_x = valid_pairs[idx][1]
                linesegments!(ax, [Point2f(min_x, 0), Point2f(min_x, min_u)]; color=(c, 0.7), linestyle=:dot, linewidth=lw, label="Extrema_Min")
            end
        end
    end
end

plot_extrema_lines_manager!(ax::Axis3, args...) = nothing

"""
    apply_outlier_mask(ax::Axis, data_tuples, valid_methods, is_3d_axis)

Processes raw scalar data arrays based on Interquartile Range (IQR) thresholding. 
Can visually mark statistical outliers with heavy crosses on the plot, completely remove them by injecting `NaN`s, or both, ensuring heavily spiked data does not ruin the global colormap scaling.
"""
function apply_outlier_mask(ax::Axis, data_tuples, valid_methods, is_3d_axis)
    # 1. Always clear the old markers first
    delete_plots_by_label!(ax, "Outlier")
    
    ui_ext = get(manager.ui, :outliers_extrema, Dict())
    remove_outs = get(ui_ext, :remove_outliers, false)
    mark_outs   = get(ui_ext, :mark_outliers, false)

    # 2. If both features are inactive, exit early and return unmodified data
    if !remove_outs && !mark_outs
        return data_tuples
    end

    thresh = get(ui_ext, :outlier_threshold, 1.5)
    u_slices = data_tuples[end]
    new_u_slices = Any[]
    
    # Fetch method colors so the markers match the plot lines
    ui_stl = manager.ui[:plot_style]
    colors = get(ui_stl, :colors, [:red])

    for (m_idx, m_name) in enumerate(valid_methods)
        u_clean = u_slices[m_idx]
        out_idx = _find_outlier_indices(u_clean, thresh)

        # 3. Draw the Outliers immediately on the axis
        if !isempty(out_idx) && mark_outs && !is_3d_axis
            c = colors[mod1(m_idx, length(colors))]
            xs = data_tuples[1][m_idx]
            
            if eltype(xs) <: Real && length(data_tuples) == 2 # 1D Line/Scatter Plot
                segments = Point2f[]
                for idx in out_idx
                    x_val, u_val = Float64(xs[idx]), Float64(u_clean[idx])
                    push!(segments, Point2f(x_val, 0.0), Point2f(x_val, u_val))
                end
                linesegments!(ax, segments; color=(c, 0.6), linewidth=2.0, linestyle=:dash, label="Outlier")
                
            elseif eltype(xs) <: Point2f # Native 2D Lagrangian Point Cloud
                pts = Point2f[xs[idx] for idx in out_idx]
                scatter!(ax, pts; color=c, marker=:xcross, markersize=15, label="Outlier")
                
            elseif length(data_tuples) >= 3 # 2D Eulerian Heatmap/Contour Fallback
                xs, ys = data_tuples[1][m_idx], data_tuples[2][m_idx]
                pts = Point2f[]
                if out_idx isa Vector{CartesianIndex{2}}
                    for idx in out_idx; push!(pts, Point2f(xs[idx[1]], ys[idx[2]])); end
                else
                    for idx in out_idx; push!(pts, Point2f(xs[idx], ys[idx])); end
                end
                scatter!(ax, pts; color=c, marker=:xcross, markersize=15, label="Outlier")
            end
        end

        # 4. Conditionally apply NaN masking
        if remove_outs && !isempty(out_idx)
            u_clean_copy = copy(u_clean)
            if !(eltype(u_clean_copy) <: AbstractFloat)
                u_clean_copy = float.(u_clean_copy)
            end
            for idx in out_idx
                u_clean_copy[idx] = NaN
            end
            push!(new_u_slices, u_clean_copy)
        else
            push!(new_u_slices, u_clean)
        end
    end

    # Return modified tuple only if removal was explicitly requested
    return remove_outs ? (data_tuples[1:end-1]..., new_u_slices) : data_tuples
end

# Safety fallback for Axis3
apply_outlier_mask(ax::Axis3, data_tuples, valid_methods, is_3d_axis) = data_tuples

"""
    apply_log_mask(ax, data_tuples)

On a logarithmic axis, values that aren't positive can't be drawn: for line and scatter plots (positions and values)
they are left out (`NaN`: a gap in a line, no marker; for particles of a 2D plot: a particle whose position on a log axis isn't positive,
the values are left alone), so the axis stays logarithmic and its limits come from the
positive values. With a floor (`log_floor` of the 1D axis pages) the values at or below it are drawn at it instead,
so a curve that is zero (exactly conserved) stays visible on the floor's dotted line (`_plot_log_floor!`). A symlog
scale (`symlog`) draws every value. Gridded plots (heatmaps, contours) aren't masked: their axes fall back to linear scales when the data
leaves the positive range (see `set_axis_limits_manager!`).
"""
function apply_log_mask(ax::Axis, data_tuples)
    length(data_tuples) == 2 || return data_tuples
    ui_x, ui_y = _axis_ui(:x_axis), _axis_ui(:y_axis)
    log_x, log_y = _axis_kind(ui_x) === :log, _axis_kind(ui_y) === :log
    (log_x || log_y) || return data_tuples
    floor_x, floor_y = _log_floor(ui_x), _log_floor(ui_y)
    drawn(v, floor) = eltype(v) <: Real ? map(a -> _log_value(a, true, floor), v) : v
    xs, us = data_tuples
    # (particles of a 2D plot: the series are `(points, u)`; a point is left out when its coordinate on a log axis isn't
    # positive, and the values (the colour) are left alone)
    is_points(v) = eltype(v) <: Union{AbstractVector, Tuple} && !(eltype(v) <: StaticVector{1} || eltype(v) <: Tuple{Any})
    if all(is_points, xs)
        mask_point(p) = (log_x && !(p[1] > 0)) || (log_y && !(p[2] > 0)) ? map(a -> oftype(float(a), NaN), p) : p
        return (map(v -> map(mask_point, v), xs), us)
    end
    return (log_x ? map(v -> drawn(v, floor_x), xs) : xs, log_y ? map(v -> drawn(v, floor_y), us) : us)
end
apply_log_mask(ax::Axis3, data_tuples) = data_tuples

"""
    _find_outlier_indices(y_data::AbstractVector, threshold::Real)

Calculates the Q1 and Q3 quartiles of a dataset to determine the Interquartile Range (IQR). Returns the exact indices of elements falling outside `Q1 - threshold * IQR` and `Q3 + threshold * IQR`.
"""
function _find_outlier_indices(y_data::AbstractVector, threshold::Real)
    if length(y_data) < 5; return Int[]; end
    finite_y_data = filter(isfinite, y_data)
    if length(finite_y_data) < 5; return Int[]; end

    q1, q3 = quantile(finite_y_data, 0.25), quantile(finite_y_data, 0.75)
    iqr = q3 - q1
    lower_bound, upper_bound = q1 - threshold * iqr, q3 + threshold * iqr
    
    return findall(y -> isfinite(y) && (y < lower_bound || y > upper_bound), y_data)
end

function _find_outlier_indices(matrix::AbstractMatrix, threshold::Real)
    flat_vector = vec(matrix)
    linear_outlier_indices = _find_outlier_indices(flat_vector, threshold)
    return CartesianIndices(matrix)[linear_outlier_indices]
end

"""
    set_axis_styles!(ax, def_x, def_y, def_title)

Maps the deep hierarchical UI dictionary (fonts, label padding, grid visibility, axis ticks, scale offsets) directly onto a native Makie `Axis` or `Axis3` object.
"""
# Whether a subplot shows its x and y label: the lowest subplot of its column and the leftmost of its row (`true, true`
# for a single plot, or an axis outside the subplot grid of the layout)
function _outer_labels(ax::Axis)
    plots = get(manager.layout_dict[], :Plots, nothing)
    gc = ax.layoutobservables.gridcontent[]
    (isnothing(plots) || length(plots) < 2 || isnothing(gc)) && return true, true
    r, c = first(gc.span.rows), first(gc.span.cols)
    (r, c) in plots || return true, true
    # (Compare: fields: every subplot plots another field, so each keeps its y label)
    return !any(p -> p[2] == c && p[1] > r, plots), manager.compare_state[1] === :fields || !any(p -> p[1] == r && p[2] < c, plots)
end

function set_axis_styles!(ax::Axis, def_x::AbstractString, def_y::AbstractString, def_title::AbstractString)
    
    gen = manager.ui[:axis_general]
    lbl = manager.ui[:labels]
    x_ui, y_ui = _axis_ui(:x_axis), _axis_ui(:y_axis)

    # (a default label that is math as a whole, e.g. a name `set_label!(:x, raw"$\xi$")`, is math as the options are)
    ax.xlabel = lbl[:x_label] == "default" ? _composed_math_label(def_x) : _math_label(lbl[:x_label])
    ax.ylabel = lbl[:y_label] == "default" ? _composed_math_label(def_y) : _math_label(lbl[:y_label])
    ax.title  = lbl[:title]   == "default" ? _composed_math_label(def_title) : _math_label(lbl[:title])
    _set_axis_fonts!(ax)
    # (a grid of subplots shows the axis labels once per row and column: they are the same in every subplot)
    show_x, show_y = _outer_labels(ax)
    ax.xlabelvisible[] == show_x || (ax.xlabelvisible = show_x)
    ax.ylabelvisible[] == show_y || (ax.ylabelvisible = show_y)

    ax.titlesize = gen[:title_size] 
    ax.xlabelsize = ax.ylabelsize = gen[:label_size] 
    ax.xticklabelsize = ax.yticklabelsize = gen[:ticklabel_size] 

    haskey(x_ui, :label_offset) && (ax.xlabelpadding = x_ui[:label_offset]) 
    haskey(y_ui, :label_offset) && (ax.ylabelpadding = y_ui[:label_offset]) 
    
    ax.xgridvisible, ax.xticklabelsvisible = x_ui[:grid_visibility], x_ui[:tick_label_visibility] 
    rx, ry = get(x_ui, :reversed, false) === true, get(y_ui, :reversed, false) === true
    ax.xreversed[] == rx || (ax.xreversed = rx)
    ax.yreversed[] == ry || (ax.yreversed = ry)
    ax.ygridvisible, ax.yticklabelsvisible = y_ui[:grid_visibility], y_ui[:tick_label_visibility] 

    # (the same base labels as a 3D axis, `_ui_tick_format`)
    x_fmt, y_fmt = _ui_tick_format(x_ui, false), _ui_tick_format(y_ui, true)
    x_fmt === Makie.automatic || (ax.xtickformat = x_fmt)
    y_fmt === Makie.automatic || (ax.ytickformat = y_fmt)

    # (after the formats: the ticks are drawn with them; the default format depends on the scale)
    _set_ticks!(ax, x_ui, y_ui)
    _set_aspect!(ax)
end

# --- equal aspect of the 2D plots (`axis_general.aspect`) ---

# Why the axis `ax` isn't drawn with an equal aspect although the look asks for it, or `nothing` (it is, or the look
# doesn't ask): only 2D plots with linear x and y axes have one
function _equal_aspect_reason(ax)
    get(manager.ui[:axis_general], :aspect, :auto) === :equal || return nothing
    ax isa Axis3 && return "a 3D plot keeps its box"
    _ui_template_scope(:x_axis) === :x_axis_nd || return "a 1D plot has no common unit of x and the values"
    (ax.xscale[] === identity && ax.yscale[] === identity) || return "a log or symlog axis has no common unit"
    return nothing
end
_equal_aspect(ax) = ax isa Axis && get(manager.ui[:axis_general], :aspect, :auto) === :equal && isnothing(_equal_aspect_reason(ax))

# Draws the axis with an equal aspect where the look asks for it and it applies (`DataAspect`: the plot area takes the
# ratio of the drawn limits, fitted into its cell), else as Makie's default (the area fills its cell)
function _set_aspect!(ax::Axis)
    a = _equal_aspect(ax) ? DataAspect() : nothing
    ax.aspect[] == a || (ax.aspect = a)
    return nothing
end
_set_aspect!(ax) = nothing

"""
    _fit_equal_aspect!(axes)

Gives the rows of a static figure (an export, a figure panel) with axes drawn at an equal aspect the height that the
limits ask for: the axis width stays (the export's `axis_size`, else the window's Plot Width) and the height is
`width · Δy / Δx` of the limits as drawn. A row of several subplots (a comparison with decoupled limits) takes the
tallest; the others keep their width and ratio inside it (`DataAspect`), centred. Called when the limits are final.
"""
function _fit_equal_aspect!(axes)
    heights = Dict{Tuple{Any, Int}, Float64}()
    for ax in axes
        (ax isa Axis && ax.aspect[] isa DataAspect) || continue
        gc = ax.layoutobservables.gridcontent[]
        isnothing(gc) && continue
        w = _plot_size()[1]
        lims = ax.finallimits[]
        dx, dy = abs(lims.widths[1]), abs(lims.widths[2])
        (isfinite(dx) && isfinite(dy) && dx > 0 && dy > 0) || continue
        key = (gc.parent, first(gc.span.rows))
        heights[key] = max(get(heights, key, 0.0), w * dy / dx)
    end
    for ((layout, row), h) in heights
        rowsize!(layout, row, Fixed(h))
    end
    return nothing
end

# Makie's label margin of an `Axis3` (`protrusions`) and the label distances it is made for
const _AXIS3_PROTRUSION = 30.0
const _MAKIE_AXIS3_OFFSETS = (40.0, 40.0, 50.0)

"""
    _axis3_z_on_right(azimuth)

`true` if an `Axis3` seen from `azimuth` (radians) draws its z axis (and the z label) on the right of the box. The z axis
is the vertical edge Makie picks (`Makie/src/makielayout/blocks/axis3d.jl`, the label of dimension 3), seen along the
camera's horizontal right vector `(-sin(azimuth), cos(azimuth))`. (A reversed x or y axis picks the other edge of the
data, which is drawn at the same place: the side doesn't change.)
"""
function _axis3_z_on_right(azimuth::Real)
    az = mod1(Float64(azimuth), 2π)
    px = !(π / 2 <= az < 3π / 2) ? 1.0 : -1.0   # (the edge at the high end of x, or the low end)
    py = 0 <= az < π ? -1.0 : 1.0
    return -sin(az) * px + cos(az) * py > 0
end

"""
    _axis3_protrusions(ax::Axis3)
    _axis3_protrusions(x_offset, y_offset, z_offset, label_size, z_on_right, below)

The label margins `(left, right, bottom, top)` of a 3D axis, outside its cell (the plot area keeps its size; the figure
grows by the margins). Makie's margin is 30 px on every side. The side of the x and y labels (below the box when the
camera looks from above, `below`, else above) gets as much more as they are moved further out than Makie's distance of
40 px. The z label's side: on the left (the default camera) as much more as it is moved further out than Makie's 50 px
(the box rarely fills the width of its cell, so that is enough); on the right the whole room of the label (its distance
and size), so that it stays clear of the colourbar. With Makie's distances and the default camera (looks written before
0.9.5) the margins are Makie's.
"""
function _axis3_protrusions(x_offset::Real, y_offset::Real, z_offset::Real, label_size::Real, z_on_right::Bool,
                            below::Bool = true)
    m = _AXIS3_PROTRUSION
    mx, my, mz = _MAKIE_AXIS3_OFFSETS
    fin(o) = o isa Real && isfinite(o) ? Float64(o) : 0.0
    xy = m + max(0.0, fin(x_offset) - mx, fin(y_offset) - my)
    left = z_on_right ? m : m + max(0.0, fin(z_offset) - mz)
    right = z_on_right ? max(m, fin(z_offset) + fin(label_size) + 6.0) : m
    return (left, right, below ? xy : m, below ? m : xy)
end
function _axis3_protrusions(ax::Axis3)
    z_right = _axis3_z_on_right(ax.azimuth[])
    return _axis3_protrusions(ax.xlabeloffset[], ax.ylabeloffset[], ax.zlabeloffset[], ax.zlabelsize[], z_right,
                              ax.elevation[] >= 0)
end

# Sets the label margins of a 3D axis (`_axis3_protrusions`); `resize`: the window follows when they change (a turn of
# the camera that moves the z label to the other side)
function _update_axis3_protrusions!(ax::Axis3; resize::Bool = false)
    prot = _axis3_protrusions(ax)
    ax.protrusions[] == prot && return
    ax.protrusions = prot
    if resize && !manager.is_exporting
        fig = ax.parent
        fig isa Figure && resize_to_layout!(fig)
    end
    return
end

function set_axis_styles!(ax::Axis3, def_x::AbstractString, def_y::AbstractString, def_z::AbstractString, def_title::AbstractString)
    
    gen = manager.ui[:axis_general]
    lbl = manager.ui[:labels]
    x_ui, y_ui, z_ui = _axis_ui(:x_axis), _axis_ui(:y_axis), _axis_ui(:z_axis)

    ax.xlabel = lbl[:x_label] == "default" ? _composed_math_label(def_x) : _math_label(lbl[:x_label])
    ax.ylabel = lbl[:y_label] == "default" ? _composed_math_label(def_y) : _math_label(lbl[:y_label])
    ax.zlabel = lbl[:z_label] == "default" ? _composed_math_label(def_z) : _math_label(lbl[:z_label])
    ax.title  = lbl[:title]   == "default" ? _composed_math_label(def_title) : _math_label(lbl[:title])
    _set_axis_fonts!(ax)

    ax.titlesize = gen[:title_size] 
    ax.xlabelsize = ax.ylabelsize = ax.zlabelsize = gen[:label_size] 
    ax.xticklabelsize = ax.yticklabelsize = ax.zticklabelsize = gen[:ticklabel_size] 

    ax.xgridvisible, ax.xticklabelsvisible = x_ui[:grid_visibility], x_ui[:tick_label_visibility] 
    ax.ygridvisible, ax.yticklabelsvisible = y_ui[:grid_visibility], y_ui[:tick_label_visibility] 
    ax.zgridvisible, ax.zticklabelsvisible = z_ui[:grid_visibility], z_ui[:tick_label_visibility] 
    for (attr, ui) in ((:xreversed, x_ui), (:yreversed, y_ui), (:zreversed, z_ui))
        r = get(ui, :reversed, false) === true
        getproperty(ax, attr)[] == r || setproperty!(ax, attr, r)
    end

    # (the 2D/3D scopes: the 3D offset, `label_offset` is the padding of their 2D axes)
    ax.xlabeloffset = get(x_ui, :label_offset_3d, get(x_ui, :label_offset, 40.0))
    ax.ylabeloffset = get(y_ui, :label_offset_3d, get(y_ui, :label_offset, 40.0))
    haskey(z_ui, :label_offset) && (ax.zlabeloffset = z_ui[:label_offset]) 
    _update_axis3_protrusions!(ax)
    _set_axis3_ticks!(ax, (x_ui, y_ui, z_ui))

    ax.perspectiveness = 0.5
    if !manager.camera_locked[]
        ax.aspect = (1, 1, 0.6)
    end
end

# --- fonts and math labels ----------------------------------------------------------------------------------------

# A label of the `labels` scope whose whole text is enclosed in dollar signs (`"$\delta$"`, at least one character
# between them) is math: it is drawn as a `LaTeXString`, whether it was given as one (`L"\delta"`), typed into the text
# box or read from a CSV file or look preset (which store the text). Any other text, also one with dollar signs inside
# it ("cost in $"), is drawn as text. The same rule holds for the default axis and colourbar labels and the legend
# entries (names given with `set_label!`, External Series labels); composed texts follow `_composed_math_label`.
# A text the math engine can't lay out (`raw"$\frac{1$"`) is drawn as text instead of failing the plot.
function _math_label(s)
    s isa Makie.LaTeXStrings.LaTeXString && return _checked_latex(s)
    s isa AbstractString || return s
    _is_whole_math(s) || return s
    return lock(_COMPOSED_MATH_LOCK) do
        get!(_COMPOSED_MATH_CACHE, (String(s), UInt(0))) do
            length(_COMPOSED_MATH_CACHE) >= 512 && empty!(_COMPOSED_MATH_CACHE)
            _laid_out(Makie.LaTeXStrings.LaTeXString(String(s)), s)
        end
    end
end
# A `LaTeXString` given as one (`L"…"`, `studio_option!(:labels, :title, LaTeXString(…))`): itself if the math engine
# lays it out, else its text (as a malformed plain text is drawn), so that it can't fail the plot either
function _checked_latex(s::Makie.LaTeXStrings.LaTeXString)
    return lock(_COMPOSED_MATH_LOCK) do
        get!(_COMPOSED_MATH_CACHE, (String(s), UInt(1))) do
            length(_COMPOSED_MATH_CACHE) >= 512 && empty!(_COMPOSED_MATH_CACHE)
            _laid_out(s, String(s))
        end
    end
end
# `tex` if the math engine lays it out, else `fallback`
function _laid_out(tex, fallback)
    try
        Makie.MathTeXEngine.generate_tex_elements(tex)
    catch e
        e isa InterruptException && rethrow()
        return fallback
    end
    return tex
end
_is_whole_math(s::AbstractString) = length(s) >= 3 && startswith(s, '$') && endswith(s, '$')

# A text the studio composes from names (default axis and colourbar labels such as "|$\rho$|", titles
# "$\theta$ = 0.5", legend entries "Euler, $\theta$ = 1"): math as a whole (`_math_label`), or mixed text and math
# when it is safe, else the text as it is. Mixed means: every part in dollar signs is exactly a name that is math as a
# whole (`set_label!`, `set_value_label!`, an External Series label), the text between them has none of the characters
# TeX reads as commands in text (`\ { } _ ^ ~`: "mood_u2" would get a subscript), no escaped `\$`, no line break (a
# title broken into lines), and the math engine lays the whole text out. The `labels` options are text written as a
# whole and keep `_math_label`: "cost $5 to $10" typed there stays text. Legend entries take this rule (a method's line
# "Euler, $\theta$ = 1" and an External Series label alike). The text parts are set in the math engine's font, as
# Makie draws a `LaTeXString`.
function _composed_math_label(s)
    s isa Makie.LaTeXStrings.LaTeXString && return _checked_latex(s)
    s isa AbstractString || return s
    _is_whole_math(s) && return _math_label(s)
    occursin('$', s) || return s
    names = _math_names()
    isempty(names) && return s
    key = (String(s), hash(names))
    return lock(_COMPOSED_MATH_LOCK) do
        get!(_COMPOSED_MATH_CACHE, key) do
            length(_COMPOSED_MATH_CACHE) >= 512 && empty!(_COMPOSED_MATH_CACHE)   # (titles change with the sliders)
            _mixed_math(String(s), names)
        end
    end
end
const _COMPOSED_MATH_CACHE = Dict{Tuple{String, UInt}, Any}()
const _COMPOSED_MATH_LOCK = ReentrantLock()
const _TEX_TEXT_SPECIALS = ('\\', '{', '}', '_', '^', '~')

# The names that are math as a whole: given with `set_label!` (also component names), `set_value_label!`, and the
# labels of the External Series
function _math_names()
    names = Set{String}()
    add(n) = (n isa AbstractString && _is_whole_math(n) && count(==('$'), n) == 2) && push!(names, String(n))
    foreach(add, values(manager.labels))
    foreach(d -> foreach(add, values(d)), values(manager.value_labels))
    data = get(get(manager.ui, :series, Dict{Symbol, Any}()), :data, nothing)
    data isa AbstractDict && foreach(k -> add(string(k)), keys(data))
    return names
end

# `s` as a `LaTeXString` of text and math if it is safe (see `_composed_math_label`), else `s`
function _mixed_math(s::String, names::Set{String})
    (occursin('\n', s) || occursin("\\\$", s)) && return s
    parts = split(s, '$')
    (length(parts) >= 3 && isodd(length(parts))) || return s   # (an odd number of dollar signs: unbalanced)
    for (i, p) in enumerate(parts)
        if iseven(i)
            ("\$" * p * "\$") in names || return s
        else
            any(c -> c in _TEX_TEXT_SPECIALS, p) && return s
        end
    end
    return _laid_out(Makie.LaTeXStrings.LaTeXString(s), s)
end

_font_key(s) = join(split(lowercase(s)), " ")

# The installed font named exactly `name` (its family, or family and style: "Liberation Serif", "Liberation Serif
# Bold"; case and spaces don't matter), searched where Makie searches (the system's font folders and Makie's own
# fonts), and the closest other font (or `nothing`). Makie's own search takes the best partial match, e.g.
# "DejaVu Serif" finds "Liberation Serif" when only that is installed: such a match is not taken.
function _find_font(name::AbstractString)
    f = Makie.FreeTypeAbstraction.findfont(String(name); additional_fonts = Makie.assetpath("fonts"))
    isnothing(f) && return nothing, nothing
    want = _font_key(name)
    exact = want == _font_key(f.family_name) || want == _font_key(f.family_name * " " * f.style_name)
    return exact ? (f, nothing) : (nothing, f)
end

# Where `_find_font` searches, for messages: the top font folders of FreeTypeAbstraction (their subfolders are searched
# too) and Makie's own fonts
function _font_search_places()
    FT = Makie.FreeTypeAbstraction
    dirs = isdefined(FT, :valid_fontpaths) ? String[d for d in FT.valid_fontpaths if d isa AbstractString] : String[]
    top = filter(d -> !any(o -> o != d && startswith(d, rstrip(o, '/') * "/"), dirs), dirs)
    folders = isempty(top) ? "the system's font folders" : "the folders " * join(top, ", ") * " with their subfolders"
    return folders * " and Makie's own fonts"
end

const _FONT_CACHE = Dict{String, Any}()
const _FONT_CACHE_LOCK = ReentrantLock()
const _FONT_FILE_KEYS = Set{String}()   # (the keys of `_FONT_CACHE` that were read from a file)
const _FONT_FILE_OF = WeakKeyDict{Any, String}()   # (a font read from a file => its absolute path, for messages)

"""
    _resolve_font(name) -> (regular, bold) or a String

The fonts for the option `axis_general.font`: the regular and bold font of Makie's theme for `"default"` (TeX Gyre
Heros, or what `Makie.update_theme!(fonts = …)` set), the font
of a file path (for both), or the installed font of that name and its bold variant (`"<name> Bold"`, the regular one
if there is none) for the titles. A name that isn't installed returns why, as text: it is never replaced by another
font. Always loaded fonts (`FTFont`), never Makie's names `:regular` / `:bold`: a text attribute of Makie keeps the type
it was created with, so the axes are created with these fonts (`_axis_font_kwargs`) and can switch between them.
"""
function _resolve_font(name::AbstractString)
    key = String(strip(name))
    if isempty(key) || key == "default"
        fonts = Makie.CURRENT_DEFAULT_THEME[:fonts]
        return (Makie.to_font(fonts, :regular), Makie.to_font(fonts, :bold))
    end
    return lock(_FONT_CACHE_LOCK) do
        get!(_FONT_CACHE, key) do
            if isfile(key)
                push!(_FONT_FILE_KEYS, key)   # (read from a file: dropped by `_forget_font_files!`, also once it is gone)
                f = try
                    Makie.FreeTypeAbstraction.FTFont(key)
                catch
                    nothing
                end
                isnothing(f) || (_FONT_FILE_OF[f] = normpath(abspath(key)))
                return isnothing(f) ? "font: the file $(repr(key)) is no font Makie can read" : (f, f)
            end
            regular, near = _find_font(key)
            if isnothing(regular)
                hint = isnothing(near) ? "" : " (the closest installed font is \"$(near.family_name) $(near.style_name)\")"
                return "font: no font named $(repr(key)) is installed where Makie looks for fonts ($(_font_search_places()))" *
                       "$hint. A font that other programs find (through fontconfig, e.g. TeX Live's fonts) can be " *
                       "elsewhere: give the path of its file (`fc-list` prints the paths of the fonts it knows), the " *
                       "exact name of a font in those places, or \"default\""
            end
            bold, _ = _find_font(key * " Bold")
            (isnothing(bold) || bold.family_name != regular.family_name) && (bold = regular)
            return (regular, bold)
        end
    end
end

# The regular and bold font of the plots' text (`axis_general.font`); an error if the font isn't installed (the option
# is checked when it is set, so only a value written into the dictionary by hand gets here)
function _plot_fonts()
    fonts = _resolve_font(string(get(get(manager.ui, :axis_general, Dict{Symbol, Any}()), :font, "default")))
    fonts isa AbstractString && error(fonts)
    return fonts
end

# The fonts of a new axis (as keywords of `Axis` / `Axis3`), see `_resolve_font`
function _axis_font_kwargs(is_3d::Bool = false)
    regular, bold = _plot_fonts()
    kw = (titlefont = bold, xlabelfont = regular, ylabelfont = regular, xticklabelfont = regular, yticklabelfont = regular)
    return is_3d ? merge(kw, (zlabelfont = regular, zticklabelfont = regular)) : kw
end

function _set_axis_fonts!(ax::Union{Axis, Axis3})
    regular, bold = _plot_fonts()
    ax.titlefont = bold
    ax.xlabelfont = ax.ylabelfont = regular
    ax.xticklabelfont = ax.yticklabelfont = regular
    if ax isa Axis3
        ax.zlabelfont = ax.zticklabelfont = regular
    end
    return nothing
end

"""
    _valid_color(c)
    _valid_colormap(c)

`true` if Makie can convert `c` to a colour (or every entry of a vector / tuple of colours) or to a colormap.
"""
function _valid_color(c)
    c isa AbstractVector && return all(_valid_color, c)
    try
        Makie.to_color(c)
        return true
    catch
        return false
    end
end
function _valid_colormap(c)
    try
        Makie.to_colormap(c)
        return true
    catch
        return false
    end
end

# `c` if it is a valid colour, otherwise `fallback` (with a warning naming `what`).
function _safe_color(c, fallback, what::AbstractString)
    _valid_color(c) && return c
    @warn "Invalid $what $(repr(c)); using $(repr(fallback)) instead."
    return fallback
end

"""
    plot_HUD!(ax::Axis)

Injects arbitrary user-defined shapes (scatter points, connected polygons, tracking lines) in relative screen-space coordinates (0.0, 1.0) directly on top of the active plot axes to highlight specific regions of interest.
"""
function plot_HUD!(ax::Axis)
    # Always clear the previous HUD before drawing or exiting
    delete_plots_by_label!(ax, "HUD")
    
    ui_hud = manager.ui[:hud]
    if !ui_hud[:visible] || isempty(ui_hud[:points])::Bool; return; end 
    
    pts = ui_hud[:points] 
    try
        x_pct = [Float64(p[1]) for p in pts]
        y_pct = [Float64(p[2]) for p in pts]
        
        if ui_hud[:close_loop] && length(x_pct) > 2 
            push!(x_pct, x_pct[1])
            push!(y_pct, y_pct[1])
        end

        mode  = lowercase(strip(ui_hud[:mode])) 
        color = _safe_color(ui_hud[:color], MASTER_UI_DICT[:hud][:color], "HUD color")
        lw    = ui_hud[:line_width] 
        ls    = ui_hud[:line_style] 
        ms    = ui_hud[:marker_size] 

        # Add label="HUD" to all primitives so they can be targeted and deleted
        if mode == "scatter"
            scatter!(ax, x_pct, y_pct; color=color, markersize=ms, space=:relative, label="HUD")
        elseif mode == "scatterlines"
            scatterlines!(ax, x_pct, y_pct; color=color, linewidth=lw, linestyle=ls, markersize=ms, space=:relative, label="HUD")
        elseif mode == "polygon"
            poly_pts = Point2f.(zip(x_pct, y_pct))
            poly!(ax, poly_pts; color=(color, 0.3), strokecolor=color, strokewidth=lw, space=:relative, label="HUD")
        else
            lines!(ax, x_pct, y_pct; color=color, linewidth=lw, linestyle=ls, space=:relative, label="HUD")
        end
    catch e
        @warn "Failed to plot HUD. Ensure 'points' is a vector of tuples, e.g., [(0.1, 0.1), (0.9, 0.9)]."
    end
end

plot_HUD!(ax::Axis3) = nothing

# The vertical variable of the plot a series' second coordinate lives in: the dependent field of a 1D plot (`u_field`:
# the subplot's own, else the selected one), the y variable of a 2D plot, `nothing` for 3D plots (no series)
function _series_vertical(u_field = nothing)
    w = manager.widgets
    haskey(w, :plot_style) || return nothing
    style = _base_style(w[:plot_style].selection[])
    dim = get(PLOT_DIM_MAP, style, 1)
    (dim == 3 || is_surface(style)) && return nothing
    return dim == 1 ? something(u_field, w[:u_axis].selection[]) : w[:y_axis].selection[]
end

# The labels of the External Series in the order they are drawn: as `series_order` lists them (the order added), then
# the labels of `data` it doesn't list, alphabetically (a look written before `series_order` draws as it did then)
function _series_label_order(ui)
    labels = unique!([string(k) for k in keys(ui[:data])])
    order = get(ui, :series_order, String[])
    listed = _valid_series_order(order) ? filter!(in(Set(labels)), unique!([string(l) for l in order])) : String[]
    return vcat(listed, sort!(setdiff(labels, listed)))
end

# The External Series (`manager.ui[:series]`, `studio_add_series!`) as `(label, x, y, errors)`, in their order, if
# the plot shows the x variable and the vertical variable they were added for (else none); `u_field`: the subplot's
# field. `errors`: the `(down, up)` of each point (`series_errors`), `nothing` without (or with a different count)
function _shown_series(u_field = nothing)
    ui = get(manager.ui, :series, nothing)
    out = Tuple{String, Vector{Float64}, Vector{Float64}, Union{Nothing, Vector{NTuple{2, Float64}}}}[]
    (isnothing(ui) && return out)
    (ui[:visible] === true && _valid_series_data(ui[:data]) && !isempty(ui[:data])) || return out
    vertical = _series_vertical(u_field)
    isnothing(vertical) && return out
    x_sel = haskey(manager.widgets, :x_axis) ? manager.widgets[:x_axis].selection[] : nothing
    (ui[:x_axis] === :none || ui[:x_axis] === x_sel) || return out
    (ui[:y_axis] === :none || ui[:y_axis] === vertical) || return out
    all_errors = get(ui, :series_errors, nothing)
    all_errors = _valid_series_errors(all_errors) ? all_errors : Dict{String, Any}()
    points = Dict(string(k) => v for (k, v) in ui[:data])
    for label in _series_label_order(ui)
        pts = points[label]
        errs = get(all_errors, string(label), nothing)
        errs = isnothing(errs) || length(errs) != length(pts) ? nothing :
               NTuple{2, Float64}[(Float64(e[1]), Float64(e[2])) for e in errs]
        push!(out, (string(label), Float64[p[1] for p in pts], Float64[p[2] for p in pts], errs))
    end
    return out
end

# The look of the series `label` (style index `k`): its `series_styles` entry over the scope's options and the
# methods' markers. Returns `(; lw, ls, marker, ms)`; `lw == 0`: no line, `marker === nothing`: no markers.
function _series_look(label::AbstractString, k::Int)
    ui, ui_app = manager.ui[:series], manager.ui[:plot_style]
    own = get(get(ui, :series_styles, Dict{String, Any}()), label, nothing)
    st = own isa AbstractDict && _valid_series_style(own) ? Dict{Symbol, Any}(Symbol(a) => b for (a, b) in own) :
         Dict{Symbol, Any}()
    style = get(st, :style, :auto)
    lw = Float32(get(st, :line_width, ui[:line_width]))
    ls = get(st, :line_style, ui[:line_style])
    ms = Float32(get(st, :marker_size, ui[:marker_size]))
    marker = if haskey(st, :marker)
        _no_marker(st[:marker]) ? nothing : st[:marker]
    else
        m, on = _marker_and_size(ui_app, k)
        on > 0 && !_no_marker(m) ? m : nothing
    end
    style === :lines && (marker = nothing)
    style === :markers && (lw = 0.0f0)
    style in (:markers, :markers_lines) && isnothing(marker) && (marker = :circle)   # (the style asks for markers)
    ms > 0 || (marker = nothing)
    return (; lw, ls, marker, ms)
end

# The points of a series that a log axis can draw (the others NaN: left out) and the error bars to draw: the indices
# of the drawn points whose bar fits the axis too (on a log y axis the low end must be positive)
function _series_on_axes(x, u, errs)
    ui_x, ui_y = _axis_ui(:x_axis), _axis_ui(:y_axis)
    log_x, log_y = _axis_kind(ui_x) === :log, _axis_kind(ui_y) === :log
    floor_x, floor_y = _log_floor(ui_x), _log_floor(ui_y)
    keep = [(!log_x || xi > 0 || floor_x > 0) && (!log_y || ui > 0 || floor_y > 0) for (xi, ui) in zip(x, u)]
    xs = [k ? _log_value(xi, log_x, floor_x) : NaN for (k, xi) in zip(keep, x)]
    us = [k ? _log_value(ui, log_y, floor_y) : NaN for (k, ui) in zip(keep, u)]
    bars = isnothing(errs) ? Int[] :
           [i for i in eachindex(x) if keep[i] && (!log_y || u[i] - errs[i][1] > 0 || floor_y > 0) &&
                                            (errs[i][1] > 0 || errs[i][2] > 0)]
    return xs, us, bars
end

# The colour / marker index of the `j`-th series: after the methods (or the lines) in the lists of `plot_style`
_series_style_index(j::Int) = (isempty(manager.series) ? length(manager.methods[]) : length(manager.series)) + j

# The colour of the series `label` (its style index `k`): its own (`series_colors`: a colour, or the name of an active
# method, whose colour it takes), else the `k`-th of the methods' colours
function _series_color(label::AbstractString, k::Int)
    colors = manager.ui[:plot_style][:colors]
    own = get(get(get(manager.ui, :series, Dict{Symbol, Any}()), :series_colors, Dict{String, Any}()), label, nothing)
    if own isa Symbol && own in manager.methods[]
        i = _style_index(own)
        isnothing(i) || return Makie.to_color(colors[mod1(i, end)])
    end
    !isnothing(own) && _valid_color(own) && return Makie.to_color(own)
    return Makie.to_color(colors[mod1(k, end)])
end

"""
    plot_series!(ax::Axis, u_field)

Draws the External Series (*UI → External Series*, `studio_add_series!`) in a 1D or 2D subplot, in the plot's
coordinates (above a heatmap: e.g. a curve `y(x)` separating regions), tagged "External Series" (replaced on every
UI step); nothing if the plot does not show their x and vertical variable.
"""
function plot_series!(ax::Axis, u_field)
    delete_plots_by_label!(ax, "External Series")
    ui_app, ui = manager.ui[:plot_style], get(manager.ui, :series, nothing)
    isnothing(ui) && return nothing
    for (j, (label, x, u, errs)) in enumerate(_shown_series(u_field))
        k = _series_style_index(j)
        color = _series_color(label, k)
        (; lw, ls, marker, ms) = _series_look(label, k)
        xs, us, bars = _series_on_axes(x, u, errs)
        if !isempty(bars)   # (vertical error bars, below the markers, in the series' colour)
            ui_y = _axis_ui(:y_axis)
            log_y, floor_y = _axis_kind(ui_y) === :log, _log_floor(ui_y)
            lowers = [max(_log_value(u[i] - errs[i][1], log_y, floor_y), oftype(u[i], 0)) for i in bars]
            downs = [us[i] - lowers[j] for (j, i) in enumerate(bars)]
            eb = errorbars!(ax, xs[bars], us[bars], downs, [errs[i][2] for i in bars]; color,
                            linewidth = lw > 0 ? lw : 1.5f0, whiskerwidth = max(ms, 6.0f0) * 0.8f0, label = "External Series")
            translate!(eb, 0, 0, 49)
        end
        # (a width of 0 draws no line at all, whatever the style: Cairo can't stroke a dashed line of width 0)
        p = if lw <= 0
            isnothing(marker) && continue
            scatter!(ax, xs, us; color, marker, markersize = ms, label = "External Series")
        elseif !isnothing(marker)
            scatterlines!(ax, xs, us; color, linewidth = lw, linestyle = ls, marker, markersize = ms, label = "External Series")
        else
            lines!(ax, xs, us; color, linewidth = lw, linestyle = ls, label = "External Series")
        end
        translate!(p, 0, 0, 50)   # (above a heatmap or filled contours; CairoMakie draws by z)
    end
    return nothing
end
plot_series!(ax::Axis3, u_field) = nothing

# The slices of a 1D subplot with the shown External Series added (for the axis limits); `field` is `:x` or `:y`
# (on a log axis without the points it leaves out; with the ends of the drawn error bars)
function _with_series(slices, field::Symbol)
    shown = _shown_series()
    isempty(shown) && return slices
    extra = Any[]
    for (_, x, u, errs) in shown
        xs, us, bars = _series_on_axes(x, u, errs)
        push!(extra, field === :x ? xs : us)
        isempty(bars) && continue
        if field === :y
            ui_y = _axis_ui(:y_axis)
            log_y, floor_y = _axis_kind(ui_y) === :log, _log_floor(ui_y)
            push!(extra, [_log_value(u[i] - errs[i][1], log_y, floor_y) for i in bars])
            push!(extra, [_log_value(u[i] + errs[i][2], log_y, floor_y) for i in bars])
        else
            push!(extra, xs[bars])
            push!(extra, xs[bars])
        end
    end
    return Any[collect(slices); extra]
end


"""
    _dependent_label(field, component) -> String

The default name of the dependent variable on a colourbar or a y axis. For `:Solution` with several components it is the
name given by `set_label!(:component_i, name)` (it replaces "Solution"), unless `set_label!(:Solution, ...)` was set
(that wins) or the component still has its default name ("Component i"). Explicit `colorbar_label` / `y_label` options
are applied on top of this by the callers.
"""
function _dependent_label(field, component)
    base = frontend_key(field)
    (field === :Solution && component isa Integer) || return base
    base == "Solution" || return base   # (`set_label!(:Solution, ...)` wins)
    haskey(manager.widgets, :component) || return base
    length(manager.widgets[:component].options[]) > 1 || return base
    name = get(manager.labels, Symbol("component_$component"), nothing)
    (isnothing(name) || isempty(strip(name)) || name == "Component $component") && return base
    return name
end

# The component shown in subplot `i`: the compared one with *Compare: component*, else the selected one
function _subplot_component(i::Int)
    target, _, _, picks = manager.compare_state
    target == :component && i <= length(picks) && return picks[i]
    return haskey(manager.widgets, :component) ? manager.widgets[:component].selection[] : 1
end

function _apply_axis_styles!(ax, T::Symbol; u = nothing, component = nothing)
    u_field = u
    x = frontend_key(manager.widgets[:x_axis].selection[])
    y = frontend_key(manager.widgets[:y_axis].selection[])
    z = frontend_key(manager.widgets[:z_axis].selection[])
    u = _dependent_label(something(u, manager.widgets[:u_axis].selection[]), component)   # (Compare: fields: the subplot's own)
    
    dim = PLOT_DIM_MAP[T] 
    def_title = ax.title[]
    
    if ax isa Axis
        def_y = dim == 1 ? _transform_label(u, _curve_transform(T)) : y   # (a transformed curve says so)
        set_axis_styles!(ax, x, def_y, def_title)
        plot_HUD!(ax)
        plot_series!(ax, u_field)   # (1D and 2D plots)
        _plot_log_floor!(ax)
    elseif ax isa Axis3
        def_z = dim == 2 ? u : z
        set_axis_styles!(ax, x, y, def_z, def_title)
    end
end

function _find_first_drawable_primitive(cache_dict)
    for method_name in keys(cache_dict)
        prims = cache_dict[method_name].primitives
        for (pkey, prim) in prims
            if pkey in COLORBAR_SUPPORTED_PLOTS
                return prim
            end
        end
    end
    return nothing
end

"""
    _collect_legend_elements(ui_app::Dict)

Scans the active `PlotCache` and constructs the precise array of `Makie.LineElement`, `Makie.MarkerElement`, and `Makie.PolyElement` prototypes needed to render a visually accurate legend block.
"""
# The plot cache of a method or series in the first subplot that draws it, or `nothing`
function _legend_cache(key::Symbol)
    for i in sort!(collect(keys(manager.caches)))
        haskey(manager.caches[i], key) && _draws_something(manager.caches[i][key]) && return manager.caches[i][key]
    end
    return nothing
end

# Whether a cache has a finite value to draw: a series without one (the reference method of an error statistic, all NaN)
# gets no legend entry
function _draws_something(cache)
    u = cache.obs_u[]
    u isa AbstractArray{<:Real} || return true
    x = cache isa EulerianPlotCache ? cache.obs_x[] : nothing
    (x isa AbstractVector{<:Real} && x isa AbstractVector && length(x) == length(u) && u isa AbstractVector) ||
        return any(isfinite, u)
    return any(i -> isfinite(x[i]) && isfinite(u[i]), eachindex(u))
end

function _collect_legend_elements(ui_app::Dict)
    
    plotted_objects = []
    labels_for_legend = String[]
    ids = empty!(manager.legend_ids)
    
    isempty(manager.caches) && return [], []
    
    get_color(idx) = get(ui_app, :colors, nothing) !== nothing ? ui_app[:colors][mod1(idx, end)] : :black 

    seen = Set{String}()
    for method_name in (isempty(manager.series) ? manager.methods[] : manager.series)
        cache = _legend_cache(method_name)   # (any subplot: compared methods draw their lines in their own)
        if !isnothing(cache)
            m_idx = something(_style_index(method_name), 1)
            prims = cache.primitives
            color = get_color(m_idx)
            
            group = []
            is_base = false
            
            method_label_str = frontend_key(method_name)
            # (compared methods with lines over a parameter: the lines of a value share the label and colour)
            method_label_str in seen && continue
            push!(seen, method_label_str)
            
            for (pkey, prim) in prims
                deps = get(STYLE_DEPENDENCIES, pkey, Symbol[])
                
                if pkey == :contour_f
                    push!(plotted_objects, [Makie.PolyElement(color=Makie.to_colormap(ui_app[:color_map])[end])]) 
                    push!(labels_for_legend, "$(method_label_str) (Base)")
                    push!(ids, "method:" * string(method_name) * " (base)")
                    is_base = true
                end
                
                if :line_width in deps && :colors in deps
                    ls = (ui_app[:dashed_lines] && :dashed_lines in deps && ui_app[:line_width] > 0) ? ui_app[:line_styles][mod1(m_idx, end)] : nothing 
                    push!(group, Makie.LineElement(color=color, linewidth=ui_app[:line_width], linestyle=ls)) 
                end
                
                if :markers in deps && :colors in deps && !_no_marker(ui_app[:markers][mod1(m_idx, end)])
                    mrk = ui_app[:markers][mod1(m_idx, end)] 
                    push!(group, Makie.MarkerElement(color=color, marker=mrk, markersize=ui_app[:marker_size])) 
                end
            end
            
            if !isempty(group)
                push!(plotted_objects, group)
                if !is_base
                    push!(labels_for_legend, method_label_str)
                    push!(ids, "method:" * string(method_name))
                end
            end
        end
    end
    # (the External Series, after the methods, if the plot shows them)
    ui = get(manager.ui, :series, nothing)
    for (j, (label, _, _, _)) in enumerate(_shown_series())
        k = _series_style_index(j)
        c = _series_color(label, k)
        (; lw, ls, marker, ms) = _series_look(label, k)
        group = Any[]
        lw > 0 && push!(group, Makie.LineElement(color = c, linewidth = lw, linestyle = ls))
        isnothing(marker) || push!(group, Makie.MarkerElement(; color = c, marker, markersize = ms))
        isempty(group) && continue   # (neither line nor markers: nothing is drawn)
        push!(plotted_objects, group)
        push!(labels_for_legend, label)
        push!(ids, "external:" * string(label))
    end

    return plotted_objects, labels_for_legend
end

"""
    extract_and_store_camera_state!(plot_layout::GridLayout)

Scrapes the precise mathematical bounding boxes, Azimuth, and Elevation angles from all actively drawn Makie axes and locks them into the persistent `Camera_Cache`. Used for exporting perfectly aligned animation frames.
"""
function extract_and_store_camera_state!(plot_layout::GridLayout)
    cam_opts = Dict{Symbol, Any}()
    axes = [c.content for c in plot_layout.content if c.content isa Axis || c.content isa Axis3]
    for (i, ax) in enumerate(axes)
        if ax isa Axis
            lims = ax.finallimits[]
            cam_opts[Symbol("Axis_$(i)_Limits")] = Float64[lims.origin[1], lims.origin[1] + lims.widths[1], lims.origin[2], lims.origin[2] + lims.widths[2]]
        elseif ax isa Axis3
            lims = ax.finallimits[]
            cam_opts[Symbol("Axis_$(i)_Limits3D")]  = Float64[
                lims.origin[1], lims.origin[1] + lims.widths[1], 
                lims.origin[2], lims.origin[2] + lims.widths[2], 
                lims.origin[3], lims.origin[3] + lims.widths[3]
            ]
            cam_opts[Symbol("Axis_$(i)_Azimuth")]   = Float64(ax.azimuth[])
            cam_opts[Symbol("Axis_$(i)_Elevation")] = Float64(ax.elevation[])
        end
    end
    manager.camera_cache = cam_opts
end

"""
    _enforce_camera_lock!(axes::Vector)

Overrides the automatic scaling of a newly drawn plot to forcibly match the bounding box stored in the `Camera_Cache`. 
If the camera is not globally locked by the user, the cache is instantly cleared after application to allow auto-scaling to resume on the next frame.
"""
function _enforce_camera_lock!(axes::Vector)
    
    is_locked = manager.camera_locked[]
    cam_opts = manager.camera_cache
    
    if !isempty(cam_opts)
        for (i, ax) in enumerate(axes)
            if ax isa Axis && haskey(cam_opts, Symbol("Axis_$(i)_Limits"))
                l = cam_opts[Symbol("Axis_$(i)_Limits")]
                try _limits!(ax, l[1], l[2], l[3], l[4]) catch; end
            elseif ax isa Axis3
                try
                    if haskey(cam_opts, Symbol("Axis_$(i)_Limits3D"))
                        l = cam_opts[Symbol("Axis_$(i)_Limits3D")]
                        _limits!(ax, l[1], l[2], l[3], l[4], l[5], l[6])
                    end
                    if haskey(cam_opts, Symbol("Axis_$(i)_Azimuth"))
                        ax.azimuth[] = Float32(cam_opts[Symbol("Axis_$(i)_Azimuth")])
                    end
                    if haskey(cam_opts, Symbol("Axis_$(i)_Elevation"))
                        ax.elevation[] = Float32(cam_opts[Symbol("Axis_$(i)_Elevation")])
                    end
                catch
                end
            end
        end
        
        # If it wasn't permanently locked by the user, clear the camera again
        if !is_locked
            empty!(manager.camera_cache)
        end
    end
end