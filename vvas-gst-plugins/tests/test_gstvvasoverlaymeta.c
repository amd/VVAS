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

#include <stdlib.h>
#include <string.h>
#include <gst/gst.h>
#include <gst/vvas/gstvvasoverlaymeta.h>
#include <vvas_utils/vvas_utils.h>

/* A 640x360 producer frame placed at (160, 0) of a 1920x1080 master, as for a
 * pillarboxed 3x2 (rows x columns) grid. Expected positions come from what
 * vvas_xoverlay draws with OpenCV 4.9: a label's background box is its
 * cv::getTextSize() width + 1 by the stacked line heights + 1, because
 * cv::rectangle() fills its end point. */
#define ORIGIN_X 160
#define ORIGIN_Y 0
#define TILE_W 640
#define TILE_H 360
#define MASTER_W 1920
#define MASTER_H 1080

typedef struct
{
  GstBuffer *src_buffer;
  GstBuffer *dest_buffer;
  GstVvasOverlayMeta *src;
  GstVvasOverlayMeta *dest;
} Fixture;

static void
fixture_init (Fixture * f)
{
  f->src_buffer = gst_buffer_new ();
  f->dest_buffer = gst_buffer_new ();
  f->src = gst_buffer_add_vvas_overlay_meta (f->src_buffer);
  f->dest = gst_buffer_add_vvas_overlay_meta (f->dest_buffer);
  g_assert_nonnull (f->src);
  g_assert_nonnull (f->dest);
}

static void
fixture_clear (Fixture * f)
{
  gst_buffer_unref (f->src_buffer);
  gst_buffer_unref (f->dest_buffer);
}

static gboolean
fixture_translate_size (Fixture * f, guint tile_w, guint tile_h)
{
  return gst_vvas_overlay_meta_append_translated (f->dest, f->src, ORIGIN_X,
      ORIGIN_Y, tile_w, tile_h, MASTER_W, MASTER_H);
}

static gboolean
fixture_translate (Fixture * f, guint tile_w)
{
  return fixture_translate_size (f, tile_w, TILE_H);
}

static VvasOverlayTextParams *
add_text (Fixture * f, const gchar * str, guint font, gfloat size, gint x,
    gint y, gboolean above)
{
  VvasOverlayTextParams *text = calloc (1, sizeof (*text));

  text->disp_text = strdup (str);
  text->text_font.font_num = font;
  text->text_font.font_size = size;
  text->points.x = x;
  text->points.y = y;
  text->bottom_left_origin = above;
  text->apply_bg_color = 1;
  f->src->shape_info.text_params =
      vvas_list_append (f->src->shape_info.text_params, text);
  f->src->shape_info.num_text++;
  return text;
}

static VvasOverlayTextParams *
dest_text (Fixture * f)
{
  g_assert_cmpuint (f->dest->shape_info.num_text, ==, 1);
  return (VvasOverlayTextParams *) f->dest->shape_info.text_params->data;
}

/* Places one label and checks the result; labels always come out anchored at
 * the top-left of their box. */
static void
check_text (const gchar * str, guint font, gfloat size, gint x, gint y,
    gboolean above, guint tile_w, guint tile_h, const gchar * want_text,
    gint want_x, gint want_y)
{
  Fixture f;
  VvasOverlayTextParams *text;

  fixture_init (&f);
  add_text (&f, str, font, size, x, y, above);
  g_assert_true (fixture_translate_size (&f, tile_w, tile_h));
  text = dest_text (&f);
  g_assert_cmpstr (text->disp_text, ==, want_text);
  g_assert_cmpuint (text->bottom_left_origin, ==, 0);
  if (*want_text) {
    g_assert_cmpint (text->points.x, ==, ORIGIN_X + want_x);
    g_assert_cmpint (text->points.y, ==, ORIGIN_Y + want_y);
  }
  fixture_clear (&f);
}

/* "person : 0.87", font 3, scale 0.5: 115 px wide (box 116), one 22 px line
 * (box 23). Above the anchor when there is room, else below it. */
static void
test_label_edges (void)
{
  check_text ("person : 0.87", 3, 0.5f, 600, 100, TRUE, TILE_W, TILE_H,
      "person : 0.87", TILE_W - 116, 100 - 23);
  check_text ("person : 0.87", 3, 0.5f, 10, 5, TRUE, TILE_W, TILE_H,
      "person : 0.87", 10, 5);
  check_text ("person : 0.87", 3, 0.5f, 10, 355, FALSE, TILE_W, TILE_H,
      "person : 0.87", 10, TILE_H - 23);
}

/* "car" and "0.93", font 0, scale 1: 51 and 71 px wide, two 37 px lines. */
static void
test_label_multiline (void)
{
  check_text ("car\n0.93", 0, 1.0f, 630, 50, TRUE, TILE_W, TILE_H,
      "car\n0.93", TILE_W - 72, 50);
  check_text ("car\n0.93", 0, 1.0f, 0, 340, FALSE, TILE_W, TILE_H,
      "car\n0.93", 0, TILE_H - 75);
  /* Only two lines fit 80 rows. */
  check_text ("a\nb\nc\nd", 0, 1.0f, 0, 0, FALSE, TILE_W, 80, "a\nb", 0, 0);
}

/* Glyphs reach past the box: '(' and '|' 7 px above it at scale 3, script
 * faces 8 px per unit of scale left of the anchor, italic 2 per unit left and
 * an unknown face is placed with the widest glyph (35 px) and the widest
 * margins. */
static void
test_label_glyph_margins (void)
{
  check_text ("(|)", 0, 3.0f, 5, 0, FALSE, TILE_W, TILE_H, "(|)", 5, 7);
  check_text ("ab", 6, 1.0f, 0, 0, FALSE, TILE_W, TILE_H, "ab", 8, 0);
  check_text ("ab", 19, 2.0f, 0, 0, FALSE, TILE_W, TILE_H, "ab", 4, 3);
  check_text ("ab", 9, 1.0f, 630, 100, TRUE, TILE_W, TILE_H, "ab", 565, 62);
}

/* Text that cannot fit is cut: font 3 at scale 1 keeps "perso" in a 100 px
 * tile, and a label with no room for one line is emptied. */
static void
test_label_cut_to_tile (void)
{
  check_text ("person : 0.87", 3, 1.0f, 50, 100, TRUE, 100, TILE_H, "perso",
      4, 62);
  check_text ("person", 0, 1.0f, 0, 0, FALSE, 10, 10, "", 0, 0);
  check_text ("a", 0, 1.0f, 5, 1000, TRUE, TILE_W, 30, "", 0, 0);
}

static VvasOverlayRectParams *
add_rect (Fixture * f, guint thickness, gboolean filled)
{
  VvasOverlayRectParams *rect = calloc (1, sizeof (*rect));

  rect->points.x = 0;
  rect->points.y = 0;
  rect->width = TILE_W;
  rect->height = TILE_H;
  rect->thickness = thickness;
  rect->apply_bg_color = filled;
  f->src->shape_info.rect_params =
      vvas_list_append (f->src->shape_info.rect_params, rect);
  f->src->shape_info.num_rects++;
  return rect;
}

static void
test_rect_stroke_inset_by_half_thickness (void)
{
  Fixture f;
  VvasOverlayRectParams *rect;

  fixture_init (&f);
  add_rect (&f, 2, FALSE);
  g_assert_true (fixture_translate (&f, TILE_W));
  rect = (VvasOverlayRectParams *) f.dest->shape_info.rect_params->data;
  g_assert_cmpint (rect->points.x, ==, ORIGIN_X + 1);
  g_assert_cmpint (rect->points.y, ==, 1);
  g_assert_cmpuint (rect->width, ==, TILE_W - 2);
  g_assert_cmpuint (rect->height, ==, TILE_H - 2);
  fixture_clear (&f);

  fixture_init (&f);
  add_rect (&f, 2, TRUE);
  g_assert_true (fixture_translate (&f, TILE_W));
  rect = (VvasOverlayRectParams *) f.dest->shape_info.rect_params->data;
  g_assert_cmpint (rect->points.x, ==, ORIGIN_X);
  g_assert_cmpuint (rect->width, ==, TILE_W);
  fixture_clear (&f);
}

static void
test_line_and_circle_strokes_stay_inside (void)
{
  Fixture f;
  VvasOverlayLineParams *line = calloc (1, sizeof (*line));
  VvasOverlayCircleParams *circle = calloc (1, sizeof (*circle));

  fixture_init (&f);
  line->start_pt.x = 0;
  line->start_pt.y = 0;
  line->end_pt.x = TILE_W - 1;
  line->end_pt.y = TILE_H - 1;
  line->thickness = 3;
  f.src->shape_info.line_params =
      vvas_list_append (f.src->shape_info.line_params, line);
  f.src->shape_info.num_lines++;
  circle->center_pt.x = 5;
  circle->center_pt.y = 180;
  circle->radius = 20;
  circle->thickness = 2;
  f.src->shape_info.circle_params =
      vvas_list_append (f.src->shape_info.circle_params, circle);
  f.src->shape_info.num_circles++;
  g_assert_true (fixture_translate (&f, TILE_W));

  line = (VvasOverlayLineParams *) f.dest->shape_info.line_params->data;
  g_assert_cmpint (line->start_pt.x, ==, ORIGIN_X + 2);
  g_assert_cmpint (line->start_pt.y, ==, 2);
  g_assert_cmpint (line->end_pt.x, ==, ORIGIN_X + TILE_W - 3);
  g_assert_cmpint (line->end_pt.y, ==, TILE_H - 3);
  circle = (VvasOverlayCircleParams *) f.dest->shape_info.circle_params->data;
  g_assert_cmpuint (circle->radius, ==, 4);
  g_assert_cmpint (circle->center_pt.x, ==, ORIGIN_X + 5);
  fixture_clear (&f);
}

static VvasOverlayCircleParams *
add_circle (Fixture * f, gint x, gint y, guint radius, guint32 thickness)
{
  VvasOverlayCircleParams *circle = calloc (1, sizeof (*circle));

  circle->center_pt.x = x;
  circle->center_pt.y = y;
  circle->radius = radius;
  circle->thickness = thickness;
  f->src->shape_info.circle_params =
      vvas_list_append (f->src->shape_info.circle_params, circle);
  f->src->shape_info.num_circles++;
  return circle;
}

/* cv::circle() draws a dot of half the stroke around a zero-radius centre, so
 * the centre moves inside by that much. A negative thickness means filled. */
static void
test_circle_centre_inset (void)
{
  Fixture f;
  VvasOverlayCircleParams *circle;

  fixture_init (&f);
  add_circle (&f, 0, 180, 20, 4);
  add_circle (&f, 0, 180, 20, (guint32) - 1);
  g_assert_true (fixture_translate (&f, TILE_W));
  circle = (VvasOverlayCircleParams *) f.dest->shape_info.circle_params->data;
  g_assert_cmpint (circle->center_pt.x, ==, ORIGIN_X + 2);
  g_assert_cmpuint (circle->radius, ==, 0);
  circle =
      (VvasOverlayCircleParams *) f.dest->shape_info.circle_params->next->data;
  g_assert_cmpint (circle->center_pt.x, ==, ORIGIN_X);
  g_assert_cmpuint (circle->radius, ==, 0);
  fixture_clear (&f);
}

static VvasOverlayArrowParams *
add_arrow (Fixture * f, gint x0, gint y0, gint x1, gint y1,
    VvasOverlayArrowDirection direction, gfloat tip)
{
  VvasOverlayArrowParams *arrow = calloc (1, sizeof (*arrow));

  arrow->start_pt.x = x0;
  arrow->start_pt.y = y0;
  arrow->end_pt.x = x1;
  arrow->end_pt.y = y1;
  arrow->arrow_direction = direction;
  arrow->tipLength = tip;
  arrow->thickness = 1;
  f->src->shape_info.arrow_params =
      vvas_list_append (f->src->shape_info.arrow_params, arrow);
  f->src->shape_info.num_arrows++;
  return arrow;
}

/* cv::arrowedLine() draws the head's barbs 45 degrees either side of the
 * shaft. Along the top edge one barb would leave the tile, so the head
 * shrinks; in the middle of the tile it is kept. */
static void
test_arrow_head_inside (void)
{
  Fixture f;
  VvasList *head;

  fixture_init (&f);
  add_arrow (&f, 100, 2, 300, 2, ARROW_DIRECTION_END, 0.1f);
  add_arrow (&f, 2, 2, 300, 2, ARROW_DIRECTION_BOTH_ENDS, 0.5f);
  add_arrow (&f, 100, 100, 300, 100, ARROW_DIRECTION_END, 0.1f);
  g_assert_true (fixture_translate (&f, TILE_W));
  head = f.dest->shape_info.arrow_params;
  g_assert_cmpfloat (((VvasOverlayArrowParams *) head->data)->tipLength, ==,
      0.0f);
  g_assert_cmpfloat (((VvasOverlayArrowParams *) head->next->data)->tipLength,
      ==, 0.0f);
  g_assert_cmpfloat (((VvasOverlayArrowParams *) head->next->next->
          data)->tipLength, ==, 0.1f);
  fixture_clear (&f);
}

int
main (int argc, char **argv)
{
  gst_init (&argc, &argv);
  g_test_init (&argc, &argv, NULL);

  g_test_add_func ("/vvas/overlay-meta/label-edges", test_label_edges);
  g_test_add_func ("/vvas/overlay-meta/label-multiline", test_label_multiline);
  g_test_add_func ("/vvas/overlay-meta/label-glyph-margins",
      test_label_glyph_margins);
  g_test_add_func ("/vvas/overlay-meta/label-cut-to-tile",
      test_label_cut_to_tile);
  g_test_add_func ("/vvas/overlay-meta/rect-inset",
      test_rect_stroke_inset_by_half_thickness);
  g_test_add_func ("/vvas/overlay-meta/line-circle-inset",
      test_line_and_circle_strokes_stay_inside);
  g_test_add_func ("/vvas/overlay-meta/circle-centre-inset",
      test_circle_centre_inset);
  g_test_add_func ("/vvas/overlay-meta/arrow-head-inside",
      test_arrow_head_inside);

  return g_test_run ();
}
