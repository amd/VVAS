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

#include <gst/gst.h>
#include <gst/video/video.h>
#include <gst/vvas/gstvvastilecompositionlayout.h>

static void
init_video_info (GstVideoInfo * info, GstVideoFormat format, guint width,
    guint height, gint stride, gsize size)
{
  gboolean ret;

  gst_video_info_init (info);
  ret = gst_video_info_set_format (info, format, width, height);
  g_assert_true (ret);
  GST_VIDEO_INFO_PLANE_OFFSET (info, 0) = 0;
  GST_VIDEO_INFO_PLANE_STRIDE (info, 0) = stride;
  GST_VIDEO_INFO_SIZE (info) = size;
}

static void
test_valid_bgr_probed_layout (void)
{
  GstVideoInfo master_info;
  GstVideoInfo input_info;
  GstVideoInfo tile_info;
  GstVvasTileCompositionLayout *layout;
  GstVvasTileCompositionLayout *layout_ref;
  const GstVideoInfo *stored_master_info;
  const GstVvasTileCompositionTile *tile;
  const guint expected_x[] = { 0, 960, 0, 960 };
  const guint expected_y[] = { 0, 0, 540, 540 };
  const gsize expected_offset[] = { 0, 2880, 3179520, 3182400 };
  guint tile_id;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888,
      6359040);
  layout = gst_vvas_tile_composition_layout_new (&master_info, 7, &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_version (layout), ==,
      7);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_allocation_size
      (layout), ==, 6359040);

  stored_master_info =
      gst_vvas_tile_composition_layout_get_master_info (layout);
  g_assert_nonnull (stored_master_info);
  g_assert_cmpint (GST_VIDEO_INFO_FORMAT (stored_master_info), ==,
      GST_VIDEO_FORMAT_BGR);
  g_assert_cmpint (GST_VIDEO_INFO_PLANE_STRIDE (stored_master_info, 0), ==,
      5888);

  for (tile_id = 0; tile_id < GST_VVAS_TILE_COMPOSITION_TILE_COUNT; tile_id++) {
    tile = gst_vvas_tile_composition_layout_get_tile (layout, tile_id);
    g_assert_nonnull (tile);
    g_assert_cmpuint (tile->tile_id, ==, tile_id);
    g_assert_cmpuint (tile->row, ==, tile_id / 2);
    g_assert_cmpuint (tile->column, ==, tile_id % 2);
    g_assert_cmpuint (tile->x, ==, expected_x[tile_id]);
    g_assert_cmpuint (tile->y, ==, expected_y[tile_id]);
    g_assert_cmpuint (tile->width, ==, 960);
    g_assert_cmpuint (tile->height, ==, 540);
    g_assert_cmpuint (tile->plane_offset[0], ==, expected_offset[tile_id]);
  }
  g_assert_null (gst_vvas_tile_composition_layout_get_tile (layout, 4));

  /* A 536-line producer is centred in the 540-line tile: two lines down. */
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 960, 536, 2880, 1543680);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 3,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      3182400 + 2 * 5888);
  g_assert_cmpint (GST_VIDEO_INFO_PLANE_STRIDE (&tile_info, 0), ==, 5888);
  g_assert_cmpuint (GST_VIDEO_INFO_SIZE (&tile_info), ==, 6359040);
  g_assert_cmpuint (GST_VIDEO_INFO_WIDTH (&tile_info), ==, 960);
  g_assert_cmpuint (GST_VIDEO_INFO_HEIGHT (&tile_info), ==, 536);

  g_assert_cmpint (GST_MINI_OBJECT_REFCOUNT_VALUE (layout), ==, 1);
  layout_ref = gst_vvas_tile_composition_layout_ref (layout);
  g_assert_true (layout_ref == layout);
  g_assert_cmpint (GST_MINI_OBJECT_REFCOUNT_VALUE (layout), ==, 2);
  gst_vvas_tile_composition_layout_unref (layout_ref);
  g_assert_cmpint (GST_MINI_OBJECT_REFCOUNT_VALUE (layout), ==, 1);
  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_valid_rgb_packed_layout (void)
{
  GstVideoInfo master_info;
  GstVideoInfo input_info;
  GstVideoInfo tile_info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_RGB, 1920, 1080, 5760,
      6220800);
  layout = gst_vvas_tile_composition_layout_new (&master_info, 8, &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);

  init_video_info (&input_info, GST_VIDEO_FORMAT_RGB, 960, 540, 2880, 1555200);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 2,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==, 3110400);
  g_assert_cmpint (GST_VIDEO_INFO_PLANE_STRIDE (&tile_info, 0), ==, 5760);

  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_reject_invalid_master_layouts (void)
{
  GstVideoInfo info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1919, 1080, 5757, 6217560);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_NV12, 1920, 1080, 1920, 3110400);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_UNSUPPORTED_FORMAT);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5759, 6220800);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_STRIDE);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888, 6358911);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_OUT_OF_BOUNDS);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888, 6359040);
  GST_VIDEO_INFO_WIDTH (&info) = 0;
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888, 6359040);
  GST_VIDEO_INFO_HEIGHT (&info) = 0;
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 0, 6359040);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_STRIDE);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, -5888, 6359040);
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_STRIDE);
  g_clear_error (&error);

  init_video_info (&info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888, 6359040);
  GST_VIDEO_INFO_PLANE_OFFSET (&info, 0) = 32;
  layout = gst_vvas_tile_composition_layout_new (&info, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);
}

static void
test_reject_invalid_tile_layouts (void)
{
  GstVideoInfo master_info;
  GstVideoInfo input_info;
  GstVideoInfo tile_info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888,
      6359040);
  layout = gst_vvas_tile_composition_layout_new (&master_info, 1, &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);

  init_video_info (&input_info, GST_VIDEO_FORMAT_RGB, 960, 536, 2880, 1543680);
  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 0,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_UNSUPPORTED_FORMAT);
  g_clear_error (&error);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 960, 541, 2880, 1558080);
  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 0,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 961, 536, 2883, 1545288);
  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 0,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 960, 540, 2880, 1555200);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 3,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 960, 1, 2880, 2880);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 3,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);

  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 4,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  g_clear_error (&error);

  gst_vvas_tile_composition_layout_unref (layout);
}

typedef struct
{
  guint rows;
  guint columns;
  guint width;
  guint height;
} GridCase;

static const GridCase grid_cases[] = {
  {1, 1, 3840, 2160},
  {1, 2, 3840, 2160},
  {2, 1, 3840, 2160},
  {2, 2, 3840, 2160},
  {2, 3, 3840, 2160},
  {3, 2, 3840, 2160},
  {3, 3, 3840, 2160},
  {4, 4, 3840, 2160},
  {3, 4, 3840, 2160},
  {4, 1, 3840, 2160},
  {1, 4, 3840, 2160},
  {2, 4, 3840, 2160},
  {3, 3, 1920, 1080},
};

static void
check_grid_case (const GridCase * grid)
{
  GstVideoInfo master_info;
  GstVvasTileCompositionLayout *layout;
  const GstVvasTileCompositionTile *tile;
  gint stride = grid->width * 3 + 256;
  gsize size = (gsize) stride * grid->height;
  guint n_tiles = grid->columns * grid->rows;
  guint tile_id;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, grid->width,
      grid->height, stride, size);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, grid->rows,
      grid->columns, 3, &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_n_tiles (layout), ==,
      n_tiles);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_rows (layout), ==,
      grid->rows);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_columns (layout), ==,
      grid->columns);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_allocation_size
      (layout), ==, size);

  for (tile_id = 0; tile_id < n_tiles; tile_id++) {
    guint row = tile_id / grid->columns;
    guint column = tile_id % grid->columns;
    guint tile_width = grid->width / grid->columns;
    guint tile_height = grid->height / grid->rows;
    gsize end;

    tile = gst_vvas_tile_composition_layout_get_tile (layout, tile_id);
    g_assert_nonnull (tile);
    g_assert_cmpuint (tile->tile_id, ==, tile_id);
    g_assert_cmpuint (tile->row, ==, row);
    g_assert_cmpuint (tile->column, ==, column);
    g_assert_cmpuint (tile->x, ==, column * tile_width);
    g_assert_cmpuint (tile->y, ==, row * tile_height);
    g_assert_cmpuint (tile->width, ==, tile_width);
    g_assert_cmpuint (tile->height, ==, tile_height);
    g_assert_cmpuint (tile->plane_offset[0], ==,
        (gsize) tile->y * stride + (gsize) tile->x * 3);
    end = tile->plane_offset[0] + (gsize) (tile_height - 1) * stride +
        (gsize) tile_width *3;
    g_assert_cmpuint (end, <=,
        gst_vvas_tile_composition_layout_get_allocation_size (layout));
  }
  g_assert_null (gst_vvas_tile_composition_layout_get_tile (layout, n_tiles));

  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_grid_geometry (void)
{
  guint i;

  for (i = 0; i < G_N_ELEMENTS (grid_cases); i++)
    check_grid_case (&grid_cases[i]);
}

static void
test_grid_2x2_matches_default (void)
{
  GstVideoInfo master_info;
  GstVvasTileCompositionLayout *legacy;
  GstVvasTileCompositionLayout *grid;
  guint tile_id;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5888,
      6359040);
  legacy = gst_vvas_tile_composition_layout_new (&master_info, 7, &error);
  g_assert_no_error (error);
  grid = gst_vvas_tile_composition_layout_new_grid (&master_info, 2, 2, 7,
      &error);
  g_assert_no_error (error);
  g_assert_nonnull (legacy);
  g_assert_nonnull (grid);
  g_assert_cmpuint (gst_vvas_tile_composition_layout_get_n_tiles (grid), ==, 4);

  for (tile_id = 0; tile_id < 4; tile_id++) {
    const GstVvasTileCompositionTile *a =
        gst_vvas_tile_composition_layout_get_tile (legacy, tile_id);
    const GstVvasTileCompositionTile *b =
        gst_vvas_tile_composition_layout_get_tile (grid, tile_id);

    g_assert_cmpuint (a->x, ==, b->x);
    g_assert_cmpuint (a->y, ==, b->y);
    g_assert_cmpuint (a->width, ==, b->width);
    g_assert_cmpuint (a->height, ==, b->height);
    g_assert_cmpuint (a->plane_offset[0], ==, b->plane_offset[0]);
  }

  gst_vvas_tile_composition_layout_unref (legacy);
  gst_vvas_tile_composition_layout_unref (grid);
}

static void
test_grid_2x3_offsets (void)
{
  GstVideoInfo master_info;
  GstVvasTileCompositionLayout *layout;
  const gsize expected_offset[] = {
    0, 3840, 7680, 12718080, 12721920, 12725760
  };
  guint tile_id;
  GError *error = NULL;

  /* 2 rows x 3 columns, stride 3840 * 3 + 256 = 11776, tile 1280x1080 */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 3840, 2160, 11776,
      25436160);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 2, 3, 1,
      &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);
  for (tile_id = 0; tile_id < 6; tile_id++)
    g_assert_cmpuint (gst_vvas_tile_composition_layout_get_tile (layout,
            tile_id)->plane_offset[0], ==, expected_offset[tile_id]);
  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_grid_3x3_offsets (void)
{
  GstVideoInfo master_info;
  GstVvasTileCompositionLayout *layout;
  const gsize expected_offset[] = {
    0, 3840, 7680, 8478720, 8482560, 8486400, 16957440, 16961280, 16965120
  };
  guint tile_id;
  GError *error = NULL;

  /* stride 11776, tile 1280x720 */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 3840, 2160, 11776,
      25436160);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 3, 3, 1,
      &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);
  for (tile_id = 0; tile_id < 9; tile_id++)
    g_assert_cmpuint (gst_vvas_tile_composition_layout_get_tile (layout,
            tile_id)->plane_offset[0], ==, expected_offset[tile_id]);
  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_grid_prepare_tile_info (void)
{
  GstVideoInfo master_info;
  GstVideoInfo input_info;
  GstVideoInfo tile_info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;

  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 3840, 2160, 11776,
      25436160);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 2, 3, 1,
      &error);
  g_assert_no_error (error);
  g_assert_nonnull (layout);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 1280, 1080, 3840,
      4147200);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 4,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==, 12721920);
  g_assert_cmpint (GST_VIDEO_INFO_PLANE_STRIDE (&tile_info, 0), ==, 11776);
  g_assert_cmpuint (GST_VIDEO_INFO_SIZE (&tile_info), ==, 25436160);
  g_assert_cmpuint (GST_VIDEO_INFO_WIDTH (&tile_info), ==, 1280);
  g_assert_cmpuint (GST_VIDEO_INFO_HEIGHT (&tile_info), ==, 1080);

  /* Narrower: centred at x 1440, already a multiple of 32. */
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 960, 1080, 2880, 3110400);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 4,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      12721920 + 160 * 3);

  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 1296, 1080, 3888,
      4199040);
  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 4,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);

  /* Shorter: centred, 40 lines down. */
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 1280, 1000, 3840,
      3840000);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 5,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      12725760 + 40 * 11776);
  g_assert_cmpuint (GST_VIDEO_INFO_HEIGHT (&tile_info), ==, 1000);

  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 6,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  g_clear_error (&error);

  gst_vvas_tile_composition_layout_unref (layout);
}

static void
check_grid_rejected (guint rows, guint columns,
    GstVvasTileCompositionLayoutError code)
{
  GstVideoInfo master_info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;

  /* 1280x1024 divides by 1, 2 and 4 but not by 3. */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1280, 1024, 4096,
      4194304);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, rows,
      columns, 1, &error);
  g_assert_null (layout);
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR, code);
  g_clear_error (&error);
}

static void
test_grid_rejections (void)
{
  check_grid_rejected (0, 2,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (2, 0,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (1, 17,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (4, 5,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  /* more than four rows or columns, even with at most 16 tiles */
  check_grid_rejected (1, 5,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (5, 1,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (2, 8,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (1, 16,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_ARGUMENT);
  check_grid_rejected (2, 3,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  check_grid_rejected (3, 2,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
}

static void
test_content_origin_centres_producer (void)
{
  GstVideoInfo master_info;
  GstVideoInfo input_info;
  GstVideoInfo tile_info;
  GstVvasTileCompositionLayout *layout;
  GError *error = NULL;
  guint x;
  guint y;

  /* 2x3 at 3840x2160: 1280x1080 tiles, a 16:9 producer gets 180-line bars. */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 3840, 2160, 11520,
      24883200);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 2, 3, 1,
      &error);
  g_assert_no_error (error);
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          4, 1280, 720, &x, &y));
  g_assert_cmpuint (x, ==, 1280);
  g_assert_cmpuint (y, ==, 1080 + 180);
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 1280, 720, 3840, 2764800);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 4,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      1260 * 11520 + 1280 * 3);
  g_assert_cmpuint (GST_VIDEO_INFO_WIDTH (&tile_info), ==, 1280);
  g_assert_cmpuint (GST_VIDEO_INFO_HEIGHT (&tile_info), ==, 720);

  /* Larger than the tile in either axis is rejected. */
  g_assert_false (gst_vvas_tile_composition_layout_get_content_origin (layout,
          0, 1296, 720, &x, &y));
  g_assert_false (gst_vvas_tile_composition_layout_get_content_origin (layout,
          0, 1280, 1088, &x, &y));
  g_assert_false (gst_vvas_tile_composition_layout_get_content_origin (layout,
          0, 0, 720, &x, &y));
  g_assert_false (gst_vvas_tile_composition_layout_get_content_origin (layout,
          6, 1280, 720, &x, &y));
  gst_vvas_tile_composition_layout_unref (layout);

  /* 2x1 at 1280x720: 1280x360 tiles, a 16:9 producer gets 320-pixel bars. */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1280, 720, 3840,
      2764800);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 2, 1, 1,
      &error);
  g_assert_no_error (error);
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 640, 360, 1920, 691200);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 1,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      360 * 3840 + 320 * 3);
  gst_vvas_tile_composition_layout_unref (layout);

  /* The centred master x is rounded down to a multiple of 32 pixels. */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 1920, 1080, 5760,
      6220800);
  layout = gst_vvas_tile_composition_layout_new (&master_info, 1, &error);
  g_assert_no_error (error);
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 848, 476, &x, &y));
  g_assert_cmpuint (x, ==, 992);
  g_assert_cmpuint (y, ==, 32);
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 832, 468, &x, &y));
  g_assert_cmpuint (x, ==, 1024);
  g_assert_cmpuint (y, ==, 36);
  gst_vvas_tile_composition_layout_unref (layout);

  /* 1x4 at 960x540: tile 1 starts at x 240, which is not a multiple of 32
   * pixels. */
  init_video_info (&master_info, GST_VIDEO_FORMAT_BGR, 960, 540, 2880, 1555200);
  layout = gst_vvas_tile_composition_layout_new_grid (&master_info, 1, 4, 1,
      &error);
  g_assert_no_error (error);
  /* As wide as the tile: placed at the tile's x, then rejected for DMA. */
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 240, 128, &x, &y));
  g_assert_cmpuint (x, ==, 240);
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 240, 128, 720, 92160);
  g_assert_false (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 1,
          &input_info, &tile_info, &error));
  g_assert_error (error, GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR,
      GST_VVAS_TILE_COMPOSITION_LAYOUT_ERROR_INVALID_GEOMETRY);
  g_clear_error (&error);
  /* Centred x 256 is aligned. */
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 208, 112, &x, &y));
  g_assert_cmpuint (x, ==, 256);
  init_video_info (&input_info, GST_VIDEO_FORMAT_BGR, 208, 112, 624, 69888);
  g_assert_true (gst_vvas_tile_composition_layout_prepare_tile_info (layout, 1,
          &input_info, &tile_info, &error));
  g_assert_no_error (error);
  g_assert_cmpuint (GST_VIDEO_INFO_PLANE_OFFSET (&tile_info, 0), ==,
      (540 - 112) / 2 * 2880 + 256 * 3);
  /* Centred x 248 rounds down past the tile, so it rounds up to 256, which
   * still fits a 224-wide producer but not a 232-wide one. */
  g_assert_true (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 224, 128, &x, &y));
  g_assert_cmpuint (x, ==, 256);
  g_assert_false (gst_vvas_tile_composition_layout_get_content_origin (layout,
          1, 232, 128, &x, &y));
  gst_vvas_tile_composition_layout_unref (layout);
}

static void
test_choose_grid (void)
{
  /* rows, columns chosen for 1..16 tiles with both left at 0 */
  static const guint expected[][2] = {
    {1, 1}, {1, 2}, {2, 2}, {2, 2}, {2, 3}, {2, 3}, {3, 3}, {3, 3},
    {3, 3}, {3, 4}, {3, 4}, {3, 4}, {4, 4}, {4, 4}, {4, 4}, {4, 4},
  };
  guint n;
  guint rows;
  guint columns;

  for (n = 1; n <= GST_VVAS_TILE_COMPOSITION_MAX_TILES; n++) {
    rows = columns = 0;
    g_assert_true (gst_vvas_tile_composition_layout_choose_grid (n, &rows,
            &columns));
    g_assert_cmpuint (rows, ==, expected[n - 1][0]);
    g_assert_cmpuint (columns, ==, expected[n - 1][1]);
  }

  /* one side set: the other is the smallest that holds the tiles */
  rows = 1;
  columns = 0;
  g_assert_true (gst_vvas_tile_composition_layout_choose_grid (3, &rows,
          &columns));
  g_assert_cmpuint (columns, ==, 3);
  g_assert_cmpuint (rows, ==, 1);
  rows = 0;
  columns = 4;
  g_assert_true (gst_vvas_tile_composition_layout_choose_grid (16, &rows,
          &columns));
  g_assert_cmpuint (columns, ==, 4);
  g_assert_cmpuint (rows, ==, 4);
  rows = 0;
  columns = 2;
  g_assert_true (gst_vvas_tile_composition_layout_choose_grid (5, &rows,
          &columns));
  g_assert_cmpuint (columns, ==, 2);
  g_assert_cmpuint (rows, ==, 3);

  /* both set: kept, extra tiles allowed */
  rows = 2;
  columns = 3;
  g_assert_true (gst_vvas_tile_composition_layout_choose_grid (4, &rows,
          &columns));
  g_assert_cmpuint (columns, ==, 3);
  g_assert_cmpuint (rows, ==, 2);

  /* rejections */
  rows = columns = 0;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (0, &rows,
          &columns));
  rows = columns = 0;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid
      (GST_VVAS_TILE_COMPOSITION_MAX_TILES + 1, &rows, &columns));
  rows = 2;
  columns = 2;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (5, &rows,
          &columns));
  rows = 1;
  columns = 0;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (17, &rows,
          &columns));
  /* the other side would need more than four */
  rows = 1;
  columns = 0;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (5, &rows,
          &columns));
  rows = 0;
  columns = 2;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (9, &rows,
          &columns));
  rows = 5;
  columns = 1;
  g_assert_false (gst_vvas_tile_composition_layout_choose_grid (5, &rows,
          &columns));
}

int
main (int argc, char **argv)
{
  gst_init (&argc, &argv);
  g_test_init (&argc, &argv, NULL);

  g_test_add_func ("/vvas/tile-composition-layout/valid-bgr-probed",
      test_valid_bgr_probed_layout);
  g_test_add_func ("/vvas/tile-composition-layout/valid-rgb-packed",
      test_valid_rgb_packed_layout);
  g_test_add_func ("/vvas/tile-composition-layout/reject-master",
      test_reject_invalid_master_layouts);
  g_test_add_func ("/vvas/tile-composition-layout/reject-tile",
      test_reject_invalid_tile_layouts);
  g_test_add_func ("/vvas/tile-composition-layout/grid-geometry",
      test_grid_geometry);
  g_test_add_func ("/vvas/tile-composition-layout/grid-2x2-matches-default",
      test_grid_2x2_matches_default);
  g_test_add_func ("/vvas/tile-composition-layout/grid-2x3-offsets",
      test_grid_2x3_offsets);
  g_test_add_func ("/vvas/tile-composition-layout/grid-3x3-offsets",
      test_grid_3x3_offsets);
  g_test_add_func ("/vvas/tile-composition-layout/grid-prepare-tile",
      test_grid_prepare_tile_info);
  g_test_add_func ("/vvas/tile-composition-layout/content-origin",
      test_content_origin_centres_producer);
  g_test_add_func ("/vvas/tile-composition-layout/grid-reject",
      test_grid_rejections);
  g_test_add_func ("/vvas/tile-composition-layout/choose-grid",
      test_choose_grid);

  return g_test_run ();
}
