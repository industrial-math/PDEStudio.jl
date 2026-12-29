# Plot Styles: Scatter

*The Scatter styles are chosen with **Plot Style** in the Plot tab; their options are on the page of each style under
**UI → Plot styles**. Options such as the colormap are shared by all styles that use them.*

The *Scatter* family is the most versatile rendering class in the studio, acting as the primary bridge between Eulerian meshes and Lagrangian particle clouds. Instead of drawing continuous shapes, it plots discrete data points at explicit mathematical coordinates. 

## Particle Styles
The *Particles* group of the style page has the same plot types drawn from Lagrangian data: the particles at their
computed positions instead of grid points (see [Grid and Particle Styles](../rendering.md)). They share the options of
the scatter style they are based on.

| Particle style | Based on |
| :--- | :--- |
| **1D Particles** (`:particles_1d`), **Particle Lines** (`:particles_lines`), **Particle Colors** (`:particles_colors`) | `:scatter_1d`, `:scatter_lines`, `:scatter_colors` |
| **2D Particles** (`:particles_2d`), **2D Particles (Surface)** (`:particles_surface`) | `:scatter_2d`, `:scatter_surface` |
| **3D Particles** (`:particles_3d`) | `:scatter_3d` |

## Shared Marker Options
Because every scatter plot relies on discrete geometry, they uniformly support the following structural modifiers:
*   **Markers (`:markers`):** Defines the geometric shape of the points (e.g., circles, crosses, triangles); `:none` draws no marker for that method or line (a line without points next to lines with markers).
*   **Marker Size (`:marker_size`):** Controls the size of the plotted geometries, in pixels (the 2D and 3D styles
    can draw it in particle spacings instead, see *Particle Pictures* below).

## 1D Scatter Styles
These styles are optimized for single-axis data projections, often used to compare discrete nodal outputs against analytical curves.

| Style | Description | Additional Dependencies |
| :--- | :--- | :--- |
| **1D Scatter** (`:scatter_1d`) | Discrete points bound to a continuous scalar colormap, displaying a single method. | `:color_map`, `:color_range`, `:method_index`. |
| **Scatter Colors** (`:scatter_colors`) | Categorically colored points that support overlaying multiple numerical methods simultaneously. | `:colors`. |
| **Scatter Lines** (`:scatter_lines`) | Discrete markers connected by continuous strokes, merging point tracking with line aesthetics. | `:colors`, `:line_width`, `:line_styles`, `:dashed_lines`, `:markers`, `:marker_size`, `:reference`. |

## Multi-Dimensional Scatter Styles
These styles handle complex 2D domains and 3D volumetric point clouds, relying exclusively on colormaps since multi-method spatial overlaps are visually unreadable.

| Style | Description | Additional Dependencies |
| :--- | :--- | :--- |
| **2D Scatter** (`:scatter_2d`) | 2D particle grids or moving tracking points, tied directly to the Colorbar system. | `:color_map`, `:color_range`, `:method_index`, `:marker_unit`, `:categorical`. |
| **2D Scatter Surface** (`:scatter_surface`) | Projects 2D points into an `Axis3` bounding box, elevating them along the Z-axis based on their scalar magnitude. | `:color_map`, `:color_range`, `:method_index`, `:marker_unit`, `:categorical`. |
| **3D Scatter** (`:scatter_3d`) | True volumetric point clouds floating in 3D space, perfect for Lagrangian simulations. | `:color_map`, `:color_range`, `:method_index`, `:marker_unit`, `:categorical`, `:clip_axis`, `:clip_value`, `:clip_side`, `:clip_thickness`. |

## Particle Pictures
Options of the 2D and 3D scatter styles for pictures of particle clouds (on the page of the style under **UI → Plot
styles**, or with `studio_option!(:plot_style, key, value)`). They are part of the look and are saved with it; a look
written before them loads with their defaults.

*   **Marker unit (`:marker_unit`):** `:px` (default) draws `marker_size` in pixels; `:spacing` in units of the
    particle spacing of the drawn particles, in data space, so the cloud covers the same part of the plot at every
    export size. For particles the spacing is the median distance of a drawn particle to its nearest neighbour (in
    the step drawn, before a clip; exact for a lattice, also when the cloud doesn't fill its box or has holes), for a
    grid the geometric mean of its node distances; with fewer than two distinct particles it is PDEStudioCore's
    `domain.spacing`. The size is the marker's drawn extent for Makie's built-in marker shapes (symbols such as
    `:circle`, `:rect`, `:utriangle`, `:cross`): at `1` (`studio_option!(:plot_style, :marker_size, 1.0)`) a circle is
    one spacing in diameter, so the circles of a lattice touch, and squares (`:rect`) tile the lattice without seams:
    they are drawn larger by `PDEStudio.RECT_OVERLAP` (3 %) of a spacing plus half a figure unit (1/192 inch) on 2D
    axes, since squares that only touch show thin lines of the background in PNG and in PDF viewers (with colours
    that are partly transparent the overlap shows as darker lines). On a 2D axis the automatic limits include the half
    marker at the border, so the outer squares are drawn whole. A cloud whose spacing varies in space can't tile with
    one size. A character marker (`'o'`) is sized as a glyph of that font size and draws smaller than one spacing.
    Markers in data space are stretched on an axis whose x and y scales differ, and in 3D they get smaller with the
    distance from the camera. With a sweep over the particle count each run uses its own spacing. Switching to
    `:spacing` keeps `marker_size` as it is (a loaded file draws as stored): a size above 3, such as the pixel default
    8, is now that many spacings, and the status line and the log say so.
*   **Categorical colours (`:categorical`):** `true` gives each distinct value of the shown field (e.g. the integer
    `tags` of the boundary patches) its own colour and a legend entry in place of the colorbar. The colours are the
    first ones of a short colour list such as `:Set1_9` or `:tab10` (`:color_map`), otherwise evenly spaced along the
    colormap. The legend names the values by `set_value_label!(:tags, 1 => "inlet", 2 => "wall")` (saved with the look as
    `Scene, Value_Labels`), else by the number; the colorbar label (`:colorbar_label`) is its title. At most
    `PDEStudio.MAX_CATEGORIES` (20) values: a field with more is drawn with the colormap, the status line says
    so, and `studio_option!` refuses the option. `studio_categories(plot)` lists the values and their names.
*   **Clip (`:clip_axis`, `:clip_value`, `:clip_side`, `:clip_thickness`), 3D Particles only:** draws only the
    particles with `axis ≤ value` (`clip_side = :below`) or `axis ≥ value` (`:above`), or, with `clip_thickness > 0`,
    the slab `|axis − value| ≤ thickness / 2`; `clip_axis = :none` (default) is off. The axis is a dimension of the
    particles (`:x`, `:y`, `:z`). The clip is a view filter: the box of the 3D axis keeps the extent of all particles
    (unlike `studio_view!` limits), `studio_data` returns the particles drawn, and the colour range is that of the drawn
    particles unless `:color_range` is set. Scripts use `studio_clip!(:y, 0.0; side = :above)` and
    `studio_clear_clip!()`.

```julia
launch_plotter(config; style = :particles_2d)
studio_option!(:plot_style, :marker_unit, :spacing); studio_option!(:plot_style, :marker_size, 1.0)
studio_set!(:u_axis => :tags); studio_option!(:plot_style, :color_map, :Set1_4)
set_value_label!(:tags, 0 => "fluid", 1 => "bottom", 2 => "top", 3 => "sides")
studio_option!(:plot_style, :categorical, true)
studio_set!(:plot_style => :particles_3d)        # 3D data
studio_clip!(:z, 0.5; thickness = 0.2)           # a slab around z = 0.5
```