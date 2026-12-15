/*
 * Copyright (C) 2026 Advanced Micro Devices, Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#ifndef __GST_VVAS_TILE_COMPOSITION_LAYOUT_H__
#define __GST_VVAS_TILE_COMPOSITION_LAYOUT_H__

#include <gst/gst.h>
#include <gst/video/video.h>

G_BEGIN_DECLS
/* Upper bound on tiles in one layout. Sizes fixed per-tile arrays; tile masks
 * are 32-bit, so this must stay below 32. */
#define GST_VVAS_TILE_COMPOSITION_MAX_TILES 16
/* Upper bound on the rows and on the columns of one grid. */
#define GST_VVAS_TILE_COMPOSITION_MAX_GRID_SIDE 4
/* Deprecated: tile count of the default 2x2 layout. Use
 * gst_vvas_tile_composition_layout_get_n_tiles() instead. */
#define GST_VVAS_TILE_COMPOSITION_TILE_COUNT 4

/* Byte alignment a producer's first byte and the master stride must have.
 * DMA writers such as the ISP frame buffer write need it (device tree
 * xlnx,dma-align = 0x20). */
#define GST_VVAS_TILE_COMPOSITION_DMA_ALIGN 32
/* A producer narrower than its tile is centred in it, with its master x
 * rounded to a multiple of this many pixels, which keeps its first byte
 * GST_VVAS_TILE_COMPOSITION_DMA_ALIGN aligned for any pixel size. */
#define GST_VVAS_TILE_COMPOSITION_CONTENT_X_ALIGN 32
#define GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR                                 \
  (gst_vvas_tile_composition_layout_error_quark ())
typedef struct _GstVvasTileCompositionLayout GstVvasTileCompositionLayout;

#define GST_TYPE_VVAS_TILE_COMPOSITION_LAYOUT                                  \
  (gst_vvas_tile_composition_layout_get_type ())

typedef enum
{
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT,
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_UNSUPPORTED_FORMAT,
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY,
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_STRIDE,
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_OUT_OF_BOUNDS,
  GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_OVERFLOW
} GstVvasTileCompositionLayoutError;

typedef struct _GstVvasTileCompositionTile
{
  guint tile_id;
  guint row;
  guint column;
  guint x;
  guint y;
  guint width;
  guint height;
  gsize plane_offset[GST_VIDEO_MAX_PLANES];
} GstVvasTileCompositionTile;

GST_EXPORT
GQuark gst_vvas_tile_composition_layout_error_quark (void);

GST_EXPORT
GType gst_vvas_tile_composition_layout_get_type (void) G_GNUC_CONST;

/**
 * gst_vvas_tile_composition_layout_new:
 * @master_info: complete master geometry, including actual stride and size
 * @layout_version: immutable version assigned by the owning coordinator
 * @error: (nullable): return location for a validation error
 *
 * Creates an immutable 2x2 packed RGB/BGR tile composition layout. Equivalent
 * to gst_vvas_tile_composition_layout_new_grid() with two rows and two columns.
 * Programmer-error precondition failures return %NULL without setting @error.
 *
 * Returns: (transfer full) (nullable): a new layout, or %NULL on failure.
 */
GST_EXPORT
GstVvasTileCompositionLayout *gst_vvas_tile_composition_layout_new (
    const GstVideoInfo *master_info, guint64 layout_version, GError **error);

/**
 * gst_vvas_tile_composition_layout_new_grid:
 * @master_info: complete master geometry, including actual stride and size
 * @rows: number of tile rows, at least one
 * @columns: number of tile columns, at least one
 * @layout_version: immutable version assigned by the owning coordinator
 * @error: (nullable): return location for a validation error
 *
 * Creates an immutable packed RGB/BGR layout of @rows x @columns equally sized
 * tiles. Tile ids run row-major: tile_id = row * @columns + column. The master
 * width must be divisible by @columns and the height by @rows, so every tile
 * has the same size and the tiles cover the master without gaps.
 * @rows and @columns must not exceed
 * %GST_VVAS_TILE_COMPOSITION_MAX_GRID_SIDE, and @rows * @columns must not
 * exceed %GST_VVAS_TILE_COMPOSITION_MAX_TILES.
 * Programmer-error precondition failures return %NULL without setting @error.
 *
 * Returns: (transfer full) (nullable): a new layout, or %NULL on failure.
 */
GST_EXPORT
GstVvasTileCompositionLayout *gst_vvas_tile_composition_layout_new_grid (
    const GstVideoInfo *master_info, guint rows, guint columns,
    guint64 layout_version, GError **error);

/**
 * gst_vvas_tile_composition_layout_choose_grid:
 * @n_tiles: number of tiles the grid must hold
 * @rows: (inout): number of tile rows, or 0 to choose it
 * @columns: (inout): number of tile columns, or 0 to choose it
 *
 * Fills in whichever of @rows and @columns is 0 so that the grid holds
 * @n_tiles. With both 0 the grid is as square as possible and never taller
 * than wide: columns = ceil(sqrt(@n_tiles)) and rows = ceil(@n_tiles /
 * columns), giving 1x1, 1x2, 2x2, 2x3, 3x3, 3x4 and 4x4 (rows x columns).
 * With one of them set, the other is the smallest that holds @n_tiles. A
 * non-zero value is never changed.
 *
 * Returns: %TRUE if the resulting grid holds @n_tiles, has at most
 * %GST_VVAS_TILE_COMPOSITION_MAX_GRID_SIDE rows and columns, and has at most
 * %GST_VVAS_TILE_COMPOSITION_MAX_TILES tiles.
 */
GST_EXPORT
gboolean gst_vvas_tile_composition_layout_choose_grid (guint n_tiles,
    guint *rows, guint *columns);

/**
 * gst_vvas_tile_composition_layout_ref:
 * @layout: a tile composition layout
 *
 * Returns: (transfer full): @layout with its reference count increased.
 */
GST_EXPORT
GstVvasTileCompositionLayout *gst_vvas_tile_composition_layout_ref (
    GstVvasTileCompositionLayout *layout);

GST_EXPORT
void gst_vvas_tile_composition_layout_unref (
    GstVvasTileCompositionLayout *layout);

/**
 * gst_vvas_tile_composition_layout_get_master_info:
 * @layout: a tile composition layout
 *
 * Returns: (transfer none): immutable master video information owned by
 * @layout.
 */
GST_EXPORT
const GstVideoInfo *
gst_vvas_tile_composition_layout_get_master_info (
    const GstVvasTileCompositionLayout *layout);

GST_EXPORT
gsize gst_vvas_tile_composition_layout_get_allocation_size (
    const GstVvasTileCompositionLayout *layout);

GST_EXPORT
guint64 gst_vvas_tile_composition_layout_get_version (
    const GstVvasTileCompositionLayout *layout);

GST_EXPORT
guint gst_vvas_tile_composition_layout_get_n_tiles (
    const GstVvasTileCompositionLayout *layout);

GST_EXPORT
guint gst_vvas_tile_composition_layout_get_rows (
    const GstVvasTileCompositionLayout *layout);

GST_EXPORT
guint gst_vvas_tile_composition_layout_get_columns (
    const GstVvasTileCompositionLayout *layout);

/**
 * gst_vvas_tile_composition_layout_get_tile:
 * @layout: a tile composition layout
 * @tile_id: tile index below gst_vvas_tile_composition_layout_get_n_tiles()
 *
 * Returns: (transfer none) (nullable): immutable tile-slot geometry.
 */
GST_EXPORT
const GstVvasTileCompositionTile *
gst_vvas_tile_composition_layout_get_tile (
    const GstVvasTileCompositionLayout *layout, guint tile_id);

/**
 * gst_vvas_tile_composition_layout_get_content_origin:
 * @layout: a tile composition layout
 * @tile_id: tile index below gst_vvas_tile_composition_layout_get_n_tiles()
 * @content_width: producer width, at most the tile width
 * @content_height: producer height, at most the tile height
 * @x: (out): master x of the producer's top-left pixel
 * @y: (out): master y of the producer's top-left pixel
 *
 * Places a producer centred in its tile. Nothing writes the margins: no
 * producer, and overlay shapes are kept inside the producer frame. Newly
 * allocated master buffers are black there; a producer that renegotiates to a
 * smaller frame leaves its old picture in the new margins. A producer
 * narrower than the tile gets the multiple of
 * %GST_VVAS_TILE_COMPOSITION_CONTENT_X_ALIGN at or left of its centred master
 * x, or the next one if that would start left of the tile. A producer as wide
 * as the tile starts at the tile's x.
 *
 * Returns: %TRUE when the producer fits the tile at such an x.
 */
GST_EXPORT
gboolean gst_vvas_tile_composition_layout_get_content_origin (
    const GstVvasTileCompositionLayout *layout, guint tile_id,
    guint content_width, guint content_height, guint *x, guint *y);

/**
 * gst_vvas_tile_composition_layout_prepare_tile_info:
 * @layout: a tile composition layout
 * @tile_id: tile index below gst_vvas_tile_composition_layout_get_n_tiles()
 * @input_info: producer caps information, at most the tile size
 * @tile_info: (out): prepared tile view
 * @error: (nullable): return location for a validation error
 *
 * Validates a producer against its tile slot. @tile_info retains the producer
 * width and height, but uses the master's stride, the absolute offset of the
 * producer centred in its tile (see
 * gst_vvas_tile_composition_layout_get_content_origin()) and the full master
 * allocation size. The producer's first byte and the master stride must be
 * multiples of %GST_VVAS_TILE_COMPOSITION_DMA_ALIGN. Programmer-error
 * precondition failures return %FALSE without setting @error.
 *
 * Returns: %TRUE when @tile_info was prepared.
 */
GST_EXPORT
gboolean gst_vvas_tile_composition_layout_prepare_tile_info (
    const GstVvasTileCompositionLayout *layout,
    guint tile_id,
    const GstVideoInfo *input_info,
    GstVideoInfo *tile_info,
    GError **error);

G_END_DECLS
#endif /* __GST_VVAS_TILE_COMPOSITION_LAYOUT_H__ */
