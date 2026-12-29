# ==============================================================================
# --- UIStyles.jl ---
# ==============================================================================

const LEGEND_SUPPORTED_PLOTS = (:lines_1d, :scatter_colors, :scatter_lines, :contour_colors, :contour_surface)
const COLORBAR_SUPPORTED_PLOTS = (:heatmap_flat, :scatter_1d, :scatter_2d, :scatter_surface, :contour_f, :contour_3d, :scatter_3d, :heatmap_surface, :volume_3d, :contour_cmap, :lines_2d, :lines_3d)
const REPLOT_OPTIONS = (:use_color_map, :line_direction, :method_index, :padding, :log_scale, :dashed_lines, :levels, :rasterization_enabled, :rasterization_quality, :legend_label, :data, :markers, :labels, :transform, :transform_reference,
                         :font, :marker_unit, :categorical, :clip_axis, :clip_value, :clip_side, :clip_thickness, :symlog, :linthresh, :log_floor)
const LAYOUT_OPTIONS = (:plot_style, :compare_target, :compare_columns, :compare_values, :compare_link, :line_target, :line_values, :legend_base, :legend_add, :plot_width, :plot_height)
# The values of `axis_general.aspect`: the plot area fills its cell, or x and y drawn at the same scale (2D plots)
const ASPECT_MODES = (:auto, :equal)
const PLOT_AXIS_OPTIONS = (:x_axis, :y_axis, :z_axis, :u_axis, :component)
const EXPLORATION_OPTIONS = (:anim_target, :component)

# --- SYMBOL / LABEL ROUTING ---
const SYMBOL_TO_LABEL_MAP = Dict{Symbol, String}(
    :reference_error => "u − u_ref",
    :inset => "Zoom Inset",
    :series => "External Series",
    :hud => "HUD",
    :fps => "FPS",
    :x_axis => "X-Axis",
    :y_axis => "Y-Axis",
    :z_axis => "Z-Axis",
    :u_axis => "U-Axis (Dep)",
    :ui => "UI",
    :none => "Disabled",
    :outliers_extrema => "Outliers & Extrema",
    :dpi => "DPI",
    
    # Plot Styles
    :lines_1d => "1D Lines",
    :lines_2d => "2D Lines",
    :lines_3d => "3D Lines",
    :scatter_1d => "1D Scatter",
    :scatter_2d => "2D Scatter",
    :scatter_3d => "3D Scatter",
    :scatter_lines => "Scatter Lines",
    :scatter_colors => "Scatter Colors",
    :scatter_surface => "2D Scatter (Surface)",
    :contour_colors => "Contour Lines",
    :contour_cmap => "Contour Colormap",
    :contour_f => "Contour Filled",
    :contour_surface => "Contour Surface",
    :contour_3d => "3D Contour",
    :heatmap_flat => "Flat",
    :heatmap_surface => "Surface",
    :volume_3d => "3D Cloud (Volume)",
    :particles => "Particles",
    :particles_1d => "1D Particles",
    :particles_lines => "Particle Lines",
    :particles_colors => "Particle Colors",
    :particles_2d => "2D Particles",
    :particles_surface => "2D Particles (Surface)",
    :particles_3d => "3D Particles",

    :x => "Position (X)",
    :y => "Position (Y)",
    :z => "Position (Z)",
    :t => "Time (T)",
)

"""
    set_label!(sym::Symbol, label::AbstractString)

Registers a custom display name for a backend Symbol: a method (`set_label!(:rk4, "RK4")`), a parameter
(`set_label!(:Grid_Ns__1, "N")` instead of the automatic "Grid Ns[1]"), a statistic or a dimension. It is used in
menus, axis labels, titles, legends and slider labels. Labels only change what is displayed; files always store the
backend names. A label that is math as a whole (`set_label!(:x, raw"\$\\xi\$")`) is drawn as math in the default
axis and colourbar labels and in the legend, as the `labels` options are. Texts the studio composes of such names
and more (titles `name = value`, a transformed label "|`\$\\rho\$`|", legend entries) are drawn as mixed text and math
when that is safe (each part in dollar signs is such a name, no TeX characters `\\ { } _ ^ ~` in the text around
them), else as text; the text parts are then set in the math font.
"""
function set_label!(sym::Symbol, label::AbstractString)
    return manager.labels[sym] = String(label)
end

"""
    set_value_label!(param::Symbol, value => label, ...)
    set_value_label!(param::Symbol)

Names values of a swept parameter: `set_value_label!(:Grid_randomness_factor, (0.0,) => "lattice", (0.2,) => "jittered")`.
Titles, compared subplots, the lines of *Lines* and the slider label show the name instead of `parameter = value`.
For a joint sweep (`joint_sweep`) name its tuples: `set_value_label!(Symbol("IC_type&IC_cell"), ("sharp", 0.1) => "sharp")`.
The values of a field drawn with categorical colours (`studio_option!(:plot_style, :categorical, true)`) are named the
same way: `set_value_label!(:tags, 1 => "inlet", 2 => "wall")` names the legend entries.
Without values it removes the names of `param`. Like [`set_label!`](@ref), names only change what is shown (exports
keep them, as `Scene, Value_Labels`); returns the names of `param`.
"""
function set_value_label!(param::Symbol, pairs::Pair...)
    isempty(pairs) && (delete!(manager.value_labels, param); return Dict{Any, String}())
    names = get!(() -> Dict{Any, String}(), manager.value_labels, param)
    for (v, label) in pairs
        names[v] = String(label)
    end
    return copy(names)
end

# The name of a swept value (`set_value_label!`), or `nothing`; a joint sweep's value by its tuple, also when shown by
# its first entry
function _value_label(param, v)
    names = get(manager.value_labels, param, nothing)
    isnothing(names) && return nothing
    haskey(names, v) && return names[v]
    if _is_joint_key(param) && !(v isa Tuple)
        raw = _joint_raw(param, v)
        isnothing(raw) || return get(names, raw, nothing)
    end
    return nothing
end

"""
    frontend_key(s::Symbol)

Translates an internal variable or method `Symbol` into a clean, human-readable string suitable for dropdown menus, Makie axis labels, or legend entries.
"""
function frontend_key(s::Symbol)
    # 1. Check User-Defined dynamic labels first
    if haskey(manager.labels, s)
        return manager.labels[s]
    end
    haskey(manager.series_labels, s) && return manager.series_labels[s]   # (a line of *Lines*: method and value)
    # 2. Default Mappings
    if haskey(SYMBOL_TO_LABEL_MAP, s)
        return SYMBOL_TO_LABEL_MAP[s]
    end
    # 3. A joint sweep of several parameters (`Grid_Ns__1&IC_cell`) is named and shown by its first parameter
    parts = split(String(s), '&')
    length(parts) > 1 && !isempty(first(parts)) && return frontend_key(Symbol(first(parts)))
    # 4. Algorithmic Fallback: words at underscores (as written when they have capitals: `PDE_tau` is "PDE Tau"),
    #    an entry of a tuple parameter in brackets (`Grid_Ns__1` is "Grid Ns[1]", `Ns__all` "Ns (all)")
    m = match(r"^(.+?)__([A-Za-z0-9]+)$", String(s))
    isnothing(m) || return frontend_key(Symbol(m.captures[1])) * (m.captures[2] == "all" ? " (all)" : "[$(m.captures[2])]")
    words = filter(!isempty, split(String(s), "_"))
    return join((w == lowercase(w) ? titlecase(w) : uppercasefirst(w) for w in words), " ")
end
frontend_key(s) = string(s)  # numbers, `nothing`, … (e.g. menu values that are not symbols)

"""
    menu_opt(sym::Symbol)

Helper function that uses `frontend_key` to automatically generate a formatted Makie dropdown tuple: `("Nice String", :key)`.
"""
menu_opt(sym::Symbol) = _menu_label_ok((frontend_key(sym), sym))

# A menu option whose label is empty (an empty display name) gets the name of its key instead (an empty label makes
# Makie's Menu overflow the stack when it opens).
_menu_label_ok(opt) = opt isa Tuple && length(opt) == 2 && isempty(strip(string(opt[1]))) ? (string(opt[2]), opt[2]) : opt

is_surface(T::Symbol) = contains(String(T),"surface")

# --- 1. ROUTING & DIMENSIONALITY ---
const PLOT_DIM_MAP = Dict(
    :lines_1d           => 1,
    :scatter_1d         => 1,
    :scatter_lines      => 1,
    :scatter_colors     => 1,
    :lines_2d           => 2,
    :heatmap_flat       => 2,
    :contour_colors     => 2,
    :contour_cmap       => 2, 
    :contour_f          => 2,
    :scatter_2d         => 2,
    :scatter_surface    => 2,
    :heatmap_surface    => 2,
    :contour_surface    => 2,
    :contour_3d         => 3,
    :lines_3d           => 3,
    :scatter_3d         => 3,
    :volume_3d          => 3,
)

const EULERIAN_PLOT_STYLE_OPTIONS = Dict{Symbol, Vector{Any}}(
    :lines   => Any[menu_opt(:lines_1d), menu_opt(:lines_2d), menu_opt(:lines_3d)],
    :scatter => Any[menu_opt(:scatter_1d), menu_opt(:scatter_lines), menu_opt(:scatter_colors), menu_opt(:scatter_2d), menu_opt(:scatter_3d)],
    :contour => Any[menu_opt(:contour_colors), menu_opt(:contour_cmap), menu_opt(:contour_f), menu_opt(:contour_surface), menu_opt(:contour_3d)],
    :heatmap => Any[menu_opt(:heatmap_flat), menu_opt(:heatmap_surface)],
    :volume  => Any[menu_opt(:volume_3d)]
)

const LAGRANGIAN_PLOT_STYLE_OPTIONS = Dict{Symbol, Vector{Any}}(
    :scatter => Any[menu_opt(:scatter_1d), menu_opt(:scatter_2d), menu_opt(:scatter_surface), menu_opt(:scatter_3d), menu_opt(:scatter_lines), menu_opt(:scatter_colors)] 
)

"""
    PARTICLE_STYLES

The particle styles: the scatter styles drawn from Lagrangian data (the particles at their positions, as computed).
They are the names users see (style chooser, `@launch particles_2d`, presets, CSV files); internally the studio
draws the scatter style of the same name in the Lagrangian mode (`manager.mode`, which selects the data the backend
delivers and the plot caches). Every other style draws Eulerian (grid) data. Particle data in a grid style and grid
data in a particle style are converted by PDEStudioCore.
"""
const PARTICLE_STYLES = Dict(:particles_1d => :scatter_1d, :particles_lines => :scatter_lines,
                             :particles_colors => :scatter_colors, :particles_2d => :scatter_2d,
                             :particles_surface => :scatter_surface, :particles_3d => :scatter_3d)
const _PARTICLE_STYLE_OF = Dict(v => k for (k, v) in PARTICLE_STYLES)
# The particle styles by the spatial dimension of the particles
const PARTICLE_STYLES_BY_DIM = Dict(1 => [:particles_1d, :particles_lines, :particles_colors],
                                    2 => [:particles_2d, :particles_surface], 3 => [:particles_3d])

_is_particle_style(s::Symbol) = haskey(PARTICLE_STYLES, s)
# The data a (user-facing) style draws: `:lagrangian` for the particle styles, `:eulerian` otherwise
_style_mode(s::Symbol) = _is_particle_style(s) ? :lagrangian : :eulerian
# The internal plot type of a style name (particle styles -> their scatter style)
_base_style(s::Symbol) = get(PARTICLE_STYLES, s, s)
# The user-facing name of the internal plot type `base` in `mode`
_public_style(base::Symbol, mode::Symbol = manager.mode[]) = mode === :lagrangian ? get(_PARTICLE_STYLE_OF, base, base) : base

const STYLE_DEPENDENCIES = Dict{Symbol, Vector{Symbol}}(
    :lines_1d         => [:colors, :line_width, :line_styles, :dashed_lines, :reference],
    :scatter_1d       => [:color_map, :color_range, :markers, :marker_size, :method_index],
    :scatter_colors   => [:colors, :markers, :marker_size],
    :scatter_lines    => [:colors, :line_width, :line_styles, :dashed_lines, :markers, :marker_size, :reference],
    
    :lines_2d         => [:color_map, :color_range, :line_width, :line_direction, :method_index],
    :lines_3d         => [:color_map, :color_range, :line_width, :line_direction, :method_index],
    
    :scatter_2d       => [:color_map, :color_range, :markers, :marker_size, :marker_unit, :categorical, :method_index],
    :scatter_surface  => [:color_map, :color_range, :markers, :marker_size, :marker_unit, :categorical, :method_index],
    :scatter_3d       => [:color_map, :color_range, :markers, :marker_size, :marker_unit, :categorical, :method_index,
                          :clip_axis, :clip_value, :clip_side, :clip_thickness],
    
    :contour_colors          => [:colors, :color_range, :levels, :line_width, :labels],
    :contour_cmap     => [:color_map, :color_range, :levels, :line_width, :labels, :method_index],
    :contour_f        => [:color_map, :color_range, :levels, :method_index],
    :contour_surface  => [:colors, :levels, :line_width],
    :heatmap_flat          => [:color_map, :color_range, :method_index],
    :heatmap_surface          => [:color_map, :color_range, :method_index],
    :volume_3d           => [:color_map, :color_range, :method_index],
    :contour_3d       => [:color_map, :color_range, :levels, :method_index]
)

# In UIStyles.jl
const PRESET_DESCRIPTIONS = Dict{Symbol, String}(
    :publication => "Clean, high-contrast style for papers.",
    :heatmap     => "Optimized layout and margins for 2D heatmaps.",
    :component   => "Splits components into separate linked plots.",
    :compact3d   => "Adjusts 3D axis labels for tighter packing.",
    :nolabels    => "Removes all axis and title labels.",
    :darkmode    => "High-contrast colors for dark themes."
)

# --- 2. MASTER UI TEMPLATES ---
# The default distances of the 3D axis labels from their axes (px; Makie's defaults are 40 for x and y, 50 for z)
const AXIS3_LABEL_OFFSET = 60.0
const AXIS3_Z_LABEL_OFFSET = 65.0

"""
    create_master_ui_dict()

Creates the definitive Master Dictionary containing every possible UI option natively. 
This establishes the default state (font sizes, grid visibility, axis paddings, colors) and serves as the structural baseline before any user CSVs are applied.
"""
function create_master_ui_dict()
    master = Dict{Symbol, Dict{Symbol, Any}}()
    
    # 1. Universal Scopes (LOWERCASE)
    master[:axis_general] = Dict{Symbol, Any}(
        :font_size      => 24, 
        :title_size     => 26, 
        :label_size     => 24, 
        :ticklabel_size => 22,
        # the space between a plot and its colourbar in px (measured from the plot's cell; 3D axes: from the box the
        # axis is fitted into, its label margin not counted); negative values move the colourbar into the plot's area
        :colorbar_gap   => 16.0,
        # the font of all text of the plots (labels, ticks, legend, title, colourbar): "default" (Makie's TeX Gyre
        # Heros), a font name installed on the machine ("Liberation Serif") or the path of a font file (`_plot_fonts`)
        :font           => "default",
        # the aspect of the 2D plots (heatmaps, contours, 2D particles and lines): :auto (the plot area fills its
        # cell) or :equal (one unit of x as long as one unit of y). In exports and figure panels the axis width is kept
        # and the height follows the drawn limits; in the window the plot area is fitted into its cell. Not applied to
        # 1D plots, 3D plots and log or symlog axes (`_equal_aspect_reason`)
        :aspect         => :auto,
    )
    
    master[:labels] = Dict{Symbol, Any}(
        :title          => "default", 
        :x_label        => "default", 
        :y_label        => "default", 
        :z_label        => "default", 
        :colorbar_label => "default", 
        :legend_label   => "Methods",
    )
    
    master[:hud] = Dict{Symbol, Any}(
        :visible     => false,
        :mode        => "lines", 
        :close_loop  => false,   
        :points      => Any[],   
        :color       => :red,
        :line_width  => 3.0,
        :line_style  => :dash,
        :marker_size => 15.0
    )  
    
    master[:export] = Dict{Symbol, Any}(
        :save_formats         => ["png"], 
        :create_savefolder    => false,
        :animation_time       => 10.0, 
        :animation_FPS        => 30,
        :rasterization_enabled=> false,
        :rasterization_quality=> 2,
        :dpi                  => 300,
        :mp4_compression      => 15,
        # the size of each axis (plot area) in the export: [] (the window's Plot Width / Height), (width, height, unit)
        # or (width, unit) (the height keeps the window's ratio); units :cm, :mm, :in, :pt, :px (1 px = 1/96 inch)
        :axis_size            => Any[],
    )
    # Data from outside (a paper's errors, a measurement, a curve y(x) over a heatmap) drawn in the 1D and 2D plots
    # like the HUD, in the plot's coordinates: `data` maps a label to its points `[(x, y), …]` in the plotted x
    # variable (`x_axis`) and the vertical one (`y_axis`: the dependent field of a 1D plot, the y variable of a 2D
    # plot), set when the data is added: the series show while the plot shows those (`:none`: any). Their colours and
    # markers continue the methods' lists of `plot_style`, after the methods; `series_colors` gives a series its own
    # colour (label => a colour, or the name of a method, whose colour it takes), `series_styles` its own look (label =>
    # Dict(:style => :lines | :markers | :markers_lines, :marker, :marker_size, :line_style, :line_width), each optional:
    # the scope's options below otherwise), `series_errors` its error bars (label => [(down, up), …], one per point,
    # the lengths below and above the value), `series_order` the order of legend entries, colours and markers (the
    # labels as added; labels it doesn't list follow alphabetically, so a look written before the key draws as then).
    # `csv_x`, `csv_y`, `csv_errors` (one column, or two: "low, high") and
    # `csv_group` name the columns of a CSV with a header that Load / a drop reads (empty: the first two numbers).
    master[:series] = Dict{Symbol, Any}(
        :visible     => true,
        :data        => Dict{String, Any}(),
        :series_colors => Dict{String, Any}(),
        :series_styles => Dict{String, Any}(),
        :series_errors => Dict{String, Any}(),
        :series_order => String[],
        :csv_x       => "",
        :csv_y       => "",
        :csv_errors  => "",
        :csv_group   => "",
        :x_axis      => :none,
        :y_axis      => :none,
        :line_style  => :dash,
        :line_width  => 2.0,
        :marker_size => 10.0,
    )
    # Zoom insets of the 1D subplots: corner axes showing the curves in a region, with a box marking it. The first one
    # has the named options; `more_insets` lists further ones (`studio_inset!` adds to it)
    master[:inset] = Dict{Symbol, Any}(
        :visible     => false,
        :plot        => 1,        # the subplot
        :x_lims      => Any[],    # [lo, hi]
        :y_lims      => Any[],
        :position    => :rt,      # the corner: :rt, :lt, :rb, :lb
        :size        => 0.4,      # of the subplot's width and height
        :more_insets => Any[],    # [(x_lo, x_hi, y_lo, y_hi), (x_lo, x_hi, y_lo, y_hi, corner, size, plot), …]
    )
    master[:outliers_extrema] = Dict{Symbol, Any}(
        :remove_outliers      => false, 
        :mark_outliers        => false, 
        :outlier_threshold    => 1.5, 
        :track_max            => false, 
        :track_min            => false,
    )
    
    # 2. Universal Axis Templates
    axis_dict(pad, default_offset=15.0) = Dict{Symbol, Any}(
        :grid_visibility       => true, 
        :tick_label_visibility => true, 
        :tick_count        => 0, 
        :tick_format       => "default", 
        :scale_offset      => 0.0, 
        :log_scale         => false, 
        :reversed          => false,   # (values falling along the axis: ε → 0 to the right)
        :padding           => pad,
        :label_offset      => default_offset,
        :lims              => Any[],
        # ticks of one's own: `ticks` the values ([]: automatic, as `tick_count` and the scale give them), `tick_labels`
        # the texts of some tick values (value => text, math in dollar signs; the others keep the axis's format), e.g.
        # a swept value that stands for infinity drawn as "∞" (`_TickLabels`)
        :ticks             => Any[],
        :tick_labels       => Dict{Float64, String}(),
    )

    # (the axes of 1D plots also take values that a log scale can't draw, see `_axis_kind`: `symlog`, a scale linear
    # around zero up to `linthresh` (0: automatic) and logarithmic beyond, instead of `log_scale`; `log_floor`, on a
    # log scale the values at or below it drawn at it (0: none, those values are left out))
    log_zero() = Dict{Symbol, Any}(:symlog => false, :linthresh => 0.0, :log_floor => 0.0)
    master[:x_axis_1d] = merge(axis_dict(0.0, 15.0), log_zero())
    # (the vertical axis of 1D plots also takes a display transform of the plotted curves, see `CURVE_TRANSFORMS`:
    # applied when they are drawn and exported, never stored in the data; `transform_reference` is the method of
    # `:ratio_to`)
    master[:y_axis_1d] = merge(axis_dict(0.05, 15.0), log_zero(),
                               Dict{Symbol, Any}(:transform => :none, :transform_reference => :none))
    
    # 2D and 3D plots share these: `label_offset` is the gap between tick labels and axis label of the 2D axes
    # (heatmaps, contours, as in 1D), `label_offset_3d` the distance of the label from the axis line in 3D (Axis3).
    # The 3D distances leave room for tick labels of four or five characters at the default tick label size (Makie's
    # own 40 and 50 put the x and y labels onto tick labels like "−0.1"); see `_axis3_protrusions`
    master[:x_axis_nd] = merge(axis_dict(0.0, 15.0), Dict{Symbol, Any}(:label_offset_3d => AXIS3_LABEL_OFFSET))
    master[:y_axis_nd] = merge(axis_dict(0.0, 15.0), Dict{Symbol, Any}(:label_offset_3d => AXIS3_LABEL_OFFSET))
    master[:z_axis_3d] = axis_dict(0.05, AXIS3_Z_LABEL_OFFSET)
    
    master[:plot_style] = Dict{Symbol, Any}(
        # (each legible on white, contrast ≥ 3:1; any two apart also with simulated colour blindness, CIEDE2000 ≥ 15.
        # State files store `colors`, so this list draws new sessions only; until 0.9.8 it ended in :orange, :purple, :yellow)
        :colors          => [(:black,.8), :blue, :teal, :darkgoldenrod, :deeppink, :saddlebrown],
        :color_map       => :viridis,
        :color_range     => Any[],
        :line_width      => 3.0,
        :line_direction  => :horizontal,
        :line_styles     => [:solid, :dash, :dot, (:dash, :dense), (:dot, :dense)],
        :markers         => [:circle, :rect, :utriangle, :dtriangle, :cross],
        :marker_size     => 8.0,
        # the particle pictures of the 2D and 3D scatter styles (see "Particle pictures" in PlottingUtils.jl):
        # `marker_size` in pixels (`:px`) or in particle spacings (`:spacing`), one colour and a legend entry per
        # value of the field (`categorical`), and the clip of the 3D particles (`clip_axis` `:none`: off)
        :marker_unit     => :px,
        :categorical     => false,
        :clip_axis       => :none,
        :clip_value      => 0.0,
        :clip_side       => :below,
        :clip_thickness  => 0.0,
        :levels          => 15,
        :method_index    => 1,
        :dashed_lines    => false,
        :labels          => false,
        :reference       => Any[],
    )
    
    return master
end

const MASTER_UI_DICT = create_master_ui_dict()

# Options that were removed because nothing read them. Files and presets that still name them load as before with
# the keys ignored (they are not kept in `manager.ui` nor exported again); other unknown keys are not in this list.
const REMOVED_UI_OPTIONS = Dict{Symbol, Tuple{Vararg{Symbol}}}(
    :plot_style   => (:bottom_margin, :show_lines, :show_scatter),
    :axis_general => (:sort_legend, :legend_pos),
)
_is_removed_ui_option(scope::Symbol, key::Symbol) = key in get(REMOVED_UI_OPTIONS, _ui_template_scope(scope), ())

# The UI scopes kept in `manager.ui`: the general scopes, one scope per axis variant (the renderer uses the variant of
# the active plot type, see `_ui_template_scope`) and the plot style options shared by all plot types.
const UI_GENERAL_SCOPES = (:axis_general, :labels, :hud, :series, :outliers_extrema, :inset)
const UI_AXIS_SCOPES = (:x_axis_1d, :y_axis_1d, :x_axis_nd, :y_axis_nd, :z_axis_3d)
const UI_SCOPES = (UI_GENERAL_SCOPES..., :export, UI_AXIS_SCOPES..., :plot_style)

"""
    switch_ui_plot_type!(plot_type::Symbol)

Makes `plot_type` the active plot type. `manager.ui` keeps every UI scope (see `UI_SCOPES`), including one scope per
axis variant (`x_axis_1d`, `y_axis_1d` for 1D plots, `x_axis_nd`, `y_axis_nd` for 2D and 3D plots, `z_axis_3d`), so
axis settings survive switching between 1D and 2D/3D plots; the renderer reads the variant of the active plot type.
Missing scopes are filled from `MASTER_UI_DICT`, existing settings are kept.
"""
function switch_ui_plot_type!(plot_type::Symbol)
    if !haskey(PLOT_DIM_MAP, plot_type)
        @warn "Unknown plot style :$plot_type ignored."
        return
    end
    manager.active_plot_type = plot_type
    for scope in UI_SCOPES
        haskey(manager.ui, scope) || (manager.ui[scope] = deepcopy(MASTER_UI_DICT[scope]))
    end
    return nothing
end

"""
    set_plot_preset!()

A global reset routine. 
It purges the actively mutated `manager.ui` dictionary, forces a hard reload of all base layout options and exploration variables, and triggers a `:Layout` rebuild to return the studio to a pristine default state.
"""
function set_plot_preset!()
    # 1. Clear the UI dictionary completely and rebuild the defaults of the active plot style right away,
    #    so `manager.ui` is never left empty (UI triggers read it before the next layout rebuild).
    empty!(manager.ui)
    base_layout = get_base_layout_options()
    plot_type = (manager.active_plot_type === :none ? _base_style(base_layout[:plot_style]) : manager.active_plot_type)
    manager.active_plot_type = :none
    switch_ui_plot_type!(haskey(PLOT_DIM_MAP, plot_type) ? plot_type : _base_style(base_layout[:plot_style]))

    # 2. Reset Layout and Sliders safely
    apply_layout_options!(base_layout)
    empty!(manager.slider_cache)
    empty!(manager.pending_sliders)
    
    # 3. Reset Camera
    manager.camera_cache = Dict{Symbol, Any}()
    
    # 4. Reset Exploration Options
    manager.exploration_cache = Dict{Symbol, Any}(:anim_target => :none, :component => 1)

    manager.triggers[:Layout][] += 1
    @debug "UI and Layout have been directly reset to defaults."
    return
end

"""
    set_ui_opt!(scope::Symbol, key::Symbol, val::Any)

Sets a UI option in `manager.ui`. `x_axis`, `y_axis` and `z_axis` (the names used by older CSV files and by the
built-in presets) set the axis variant of the active plot type (see `_ui_template_scope`).
"""
function set_ui_opt!(scope::Symbol, key::Symbol, val::Any)
    scope = scope in (:x_axis, :y_axis, :z_axis) ? _ui_template_scope(scope) : scope
    if !haskey(manager.ui, scope)
        manager.ui[scope] = Dict{Symbol, Any}()
    end
    manager.ui[scope][key] = val
end

"""
    apply_plot_preset!(::Val{:preset_name})

A dispatched hook defining explicit aesthetic profiles (e.g., `:publication`, `:heatmap`, `:darkmode`). By overloading this method, you can execute a batch of custom `set_ui_opt!` instructions to dramatically alter the UI in a single click.
"""
function apply_plot_preset!(::Val{T}) where T
    @warn "Unknown plot preset ignored: $T"
end
# ==============================================================================
# --- BUILT-IN PRESETS ---
# ==============================================================================

function apply_plot_preset!(::Val{:publication})
    set_ui_opt!(:labels, :title, "")
    set_ui_opt!(:labels, :legend_label, "")

    set_ui_opt!(:axis_general, :font_size, 18)
    set_ui_opt!(:axis_general, :label_size, 18)
    set_ui_opt!(:axis_general, :title_size, 22)
    set_ui_opt!(:axis_general, :ticklabel_size, 16)
    
    # every axis variant (`x_axis` alone would be the one of the style shown, see `_ui_template_scope`)
    for scope in (:x_axis_1d, :x_axis_nd)
        set_ui_opt!(scope, :padding, 0.0)
    end
    # the 2D axes only: a 3D axis keeps its default label offsets (`label_offset_3d`, and `label_offset` of
    # `:z_axis_3d`), at 5 its labels sit on the tick labels; `:compact3d` is the preset that pulls them in
    for scope in UI_AXIS_SCOPES
        scope === :z_axis_3d && continue
        set_ui_opt!(scope, :label_offset, 5.0)
    end

    set_ui_opt!(:plot_style, :line_width, 2.5)
    set_ui_opt!(:plot_style, :dashed_lines, false)
    set_ui_opt!(:plot_style, :line_styles, [:solid, (:dash, :dense), (:dot, :dense), :dash, :dot])
    set_ui_opt!(:export, :save_formats, ["pdf", "svg", "png"])

    apply_layout_options!(Dict(
        :legend_base => :top,
        :legend_add  => :detached,
    ))
end

function apply_plot_preset!(::Val{:heatmap})
    apply_layout_options!(Dict(
        :plot_style     => :heatmap_flat,
        :compare_target => :methods,
        :compare_link   => :fully_coupled
    ))
    
    # the axis variant of the heatmap (`x_axis` would be that of the style shown before, e.g. the 1D lines)
    set_ui_opt!(:x_axis_nd, :label_offset, 10.0)
    set_ui_opt!(:y_axis_nd, :label_offset, 10.0)
    set_ui_opt!(:x_axis_nd, :padding, 0.0)
    set_ui_opt!(:y_axis_nd, :padding, 0.0)
end

function apply_plot_preset!(::Val{:component})
    apply_layout_options!(Dict(
        :compare_target  => :component,
        :compare_columns => 1,
        :compare_link    => :decoupled
    ))
    
    set_ui_opt!(:labels, :title, "default")
    set_ui_opt!(:labels, :y_label, "")
end

function apply_plot_preset!(::Val{:compact3d})
    # the axes of the 3D styles, whatever style is shown
    set_ui_opt!(:x_axis_nd, :label_offset_3d, 5.0)
    set_ui_opt!(:y_axis_nd, :label_offset_3d, 5.0)
    set_ui_opt!(:z_axis_3d, :label_offset, 15.0)
end

function apply_plot_preset!(::Val{:nolabels})
    for key in keys(MASTER_UI_DICT[:labels])
        set_ui_opt!(:labels, key, "")
    end
end

function apply_plot_preset!(::Val{:darkmode})
    set_ui_opt!(:plot_style, :colors, [:cyan, :magenta, :yellow, :white])
end

# ==============================================================================
# --- THE ORCHESTRATOR ---
# ==============================================================================

"""
    set_plot_preset!(name)

The public entry point for loading visual themes.
It checks if the requested `name` exists as a hardcoded `apply_plot_preset!` dispatch. If not, it loads the custom
`<save path>/Presets/<name>.toml` (or `.csv`) template. Only the visual part of a file is applied (scene, UI styles, labels,
exploration); simulation parameters and blueprints are ignored, so a visual preset never changes the physics.
"""
function set_plot_preset!(name::Union{Symbol, AbstractString})
    name = Symbol(name)
    # 1. Check for Hardcoded functions
    if haskey(PRESET_DESCRIPTIONS, name)

        apply_plot_preset!(Val(name))
        manager.triggers[:Layout][] += 1
        @info "Applied hardcoded preset: $name"
        return true
    end

    # 2. Check Disk CSVs (saved presets use lower-case file names)
    preset_path = _preset_file(preset_dir(), name)
    if isnothing(preset_path)
        @warn "Preset '$name' not found in Disk or Hardcoded styles."
        return false
    end

    parsed, raw = _read_state(preset_path)
    visual = Dict(k => v for (k, v) in parsed if k in VISUAL_CSV_CATEGORIES)
    load_and_apply_csv!(visual, raw)
    manager.presets[name] = _preset_description(raw, "Custom disk preset")
    _render_editor!()
    manager.triggers[:Layout][] += 1
    @info "Applied custom disk preset: $name"
    return true
end

# ==============================================================================
# --- MODULAR UI MODIFIERS ---
# ==============================================================================
"""
    apply_ui_style!(prim_key::Union{Symbol, AbstractString}, prim::Any, ui_app::Dict, color::Any, cr_obs::Observable = Observable((0.0, 1.0)))

The runtime style applicator. 
It queries the strict `STYLE_DEPENDENCIES` matrix to determine exactly which attributes (e.g., line width, colormaps, color limits) the given Makie primitive `prim` fundamentally supports. It then safely binds those values in-place directly from the UI dictionary `ui_app`, averting `MethodError`s on incompatible primitives.
"""
# The marker of the `i`-th method or line and its size: `:none` (or `nothing`, a blank character) draws no marker
function _marker_and_size(ui_app::AbstractDict, i::Integer)
    m = ui_app[:markers][mod1(i, end)]
    return _no_marker(m) ? (:circle, 0.0f0) : (m, Float32(ui_app[:marker_size]))
end
# The line style of the `i`-th method: its dash pattern if dashed lines are on, solid otherwise and for a width of 0
# (Cairo can't stroke a dashed line of width 0: it goes into an error state and drops what is drawn after it)
_method_line_style(ui_app::AbstractDict, i::Integer) =
    (ui_app[:dashed_lines] && ui_app[:line_width] > 0) ? ui_app[:line_styles][mod1(i, end)] : nothing
_no_marker(m) = m === :none || isnothing(m) || (m isa AbstractChar && isspace(m)) || (m isa AbstractString && isempty(strip(m)))

function apply_ui_style!(prim_key::Union{Symbol, AbstractString}, prim::Any, ui_app::Dict, color::Any, cr_obs::Observable = Observable((0.0, 1.0));
                         index::Union{Nothing, Integer} = nothing)
    k = Symbol(prim_key)
    deps = get(STYLE_DEPENDENCIES, k, Symbol[])
    
    try
        if :colors in deps && haskey(prim.attributes, :color)
            prim.color[] = Makie.to_color(color)
        elseif :color_map in deps && haskey(prim.attributes, :colormap)
            prim.colormap[] = Makie.to_colormap(ui_app[:color_map])
        end
        
        if :color_range in deps && haskey(prim.attributes, :colorrange)
            prim.colorrange[] = cr_obs[]
        end
        
        if :levels in deps && haskey(prim.attributes, :levels)
            lvls = ui_app[:levels]
            prim.levels[] = range(cr_obs[][1], cr_obs[][2], length=max(2, lvls))
        end
        
        if :line_width in deps && haskey(prim.attributes, :linewidth)
            prim.linewidth[] = Float64(ui_app[:line_width])
            if :dashed_lines in deps && !isnothing(index) && haskey(prim.attributes, :linestyle)
                prim.linestyle[] = _method_line_style(ui_app, index)   # (dashes are off at width 0)
            end
        end
        
        if :markers in deps && haskey(prim.attributes, :marker)
            # (the scatter styles with one drawing per method or line take its marker, the others the first one)
            prim.marker[] = isnothing(index) || !(k in (:scatter_colors, :scatter_lines)) ? first(ui_app[:markers]) :
                            first(_marker_and_size(ui_app, index))
        end

        if :marker_size in deps && haskey(prim.attributes, :markersize)
            prim.markersize[] = isnothing(index) ? Float32(ui_app[:marker_size]) : last(_marker_and_size(ui_app, index))
        end
    catch e
        @warn "Failed to apply UI style dynamically to $k" exception=(e, catch_backtrace())
    end
end
