/*
 * Copyright (C) 2022 Xilinx, Inc.
 * Copyright (C) 2022 - 2025 Advanced Micro Devices, Inc.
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

#include "gstvvasoverlaymeta.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>

GType
gst_vvas_overlay_meta_api_get_type (void)
{
  static GType type = 0;
  static const gchar *tags[] =
      { GST_META_TAG_VIDEO_STR, GST_META_TAG_VIDEO_SIZE_STR,
    GST_META_TAG_VIDEO_ORIENTATION_STR, NULL
  };

  if (g_once_init_enter (&type)) {
    GType _type = gst_meta_api_type_register ("GstVvasOverlayMetaAPI", tags);
    g_once_init_leave (&type, _type);
  }

  return type;
}

static gboolean
gst_vvas_overlay_meta_init (GstMeta * meta, gpointer params, GstBuffer * buffer)
{
  GstVvasOverlayMeta *vvasmeta = (GstVvasOverlayMeta *) meta;

  vvas_overlay_shape_info_init (&vvasmeta->shape_info);
  return TRUE;
}

static gboolean
gst_vvas_overlay_meta_free (GstMeta * meta, GstBuffer * buffer)
{
  GstVvasOverlayMeta *vvasmeta = (GstVvasOverlayMeta *) meta;

  vvas_overlay_shape_info_free (&vvasmeta->shape_info);
  return TRUE;
}

static gboolean
transform_overlay_meta (GstVvasOverlayMeta * dmeta, gpointer data)
{
  GstVideoMetaTransform *trans;
  gdouble hfactor = 1, vfactor = 1;
  gint fw, fh, tw, th;
  VvasList *head, *pt_head = NULL;

  trans = (GstVideoMetaTransform *) data;
  fw = GST_VIDEO_INFO_WIDTH (trans->in_info);
  tw = GST_VIDEO_INFO_WIDTH (trans->out_info);
  fh = GST_VIDEO_INFO_HEIGHT (trans->in_info);
  th = GST_VIDEO_INFO_HEIGHT (trans->out_info);

  if (0 == fw || 0 == fh) {
    return FALSE;
  }

  hfactor = tw * 1.0 / fw;
  vfactor = th * 1.0 / fh;

  GST_LOG ("Xform from %dx%d -> %dx%d, hfactor: %lf, vfactor: %lf",
      fw, fh, tw, th, hfactor, vfactor);

  if (dmeta->shape_info.num_rects) {
    head = dmeta->shape_info.rect_params;
    while (head) {
      VvasOverlayRectParams *rect_params = (VvasOverlayRectParams *) head->data;
      rect_params->points.x *= hfactor;
      rect_params->points.y *= vfactor;
      rect_params->width *= hfactor;
      rect_params->height *= vfactor;
      head = head->next;
    }
  }

  if (dmeta->shape_info.num_text) {
    head = dmeta->shape_info.text_params;
    while (head) {
      VvasOverlayTextParams *text_params = (VvasOverlayTextParams *) head->data;
      text_params->points.x *= hfactor;
      text_params->points.y *= vfactor;
      head = head->next;
    }
  }


  if (dmeta->shape_info.num_lines) {
    head = dmeta->shape_info.line_params;
    while (head) {
      VvasOverlayLineParams *line_params = (VvasOverlayLineParams *) head->data;
      line_params->start_pt.x *= hfactor;
      line_params->start_pt.y *= vfactor;
      line_params->end_pt.x *= hfactor;
      line_params->end_pt.y *= vfactor;
      head = head->next;
    }
  }

  if (dmeta->shape_info.num_arrows) {
    head = dmeta->shape_info.arrow_params;
    while (head) {
      VvasOverlayArrowParams *arrow_params =
          (VvasOverlayArrowParams *) head->data;
      arrow_params->start_pt.x *= hfactor;
      arrow_params->start_pt.y *= vfactor;
      arrow_params->end_pt.x *= hfactor;
      arrow_params->end_pt.y *= vfactor;
      head = head->next;
    }
  }

  if (dmeta->shape_info.num_circles) {
    double from_area, to_area;

    from_area = fw * fh;
    to_area = tw * th;
    head = dmeta->shape_info.circle_params;
    while (head) {
      VvasOverlayCircleParams *circle_params =
          (VvasOverlayCircleParams *) head->data;
      double from_circle_area, to_circle_area, to_radius;

      from_circle_area = M_PI * (circle_params->radius * circle_params->radius);
      to_circle_area = (to_area * from_circle_area) / from_area;
      to_radius = to_circle_area / M_PI;
      to_radius = sqrt (to_radius);
      GST_LOG ("radius %d -> %lf", circle_params->radius, to_radius);

      circle_params->center_pt.x *= hfactor;
      circle_params->center_pt.y *= vfactor;
      circle_params->radius = to_radius;
      head = head->next;
    }
  }

  head = dmeta->shape_info.polygn_params;
  while (head) {
    VvasOverlayPolygonParams *polygn_params =
        (VvasOverlayPolygonParams *) head->data;
    pt_head = polygn_params->poly_pts;
    while (pt_head) {
      VvasOverlayCoordinates *poly_pts =
          (VvasOverlayCoordinates *) pt_head->data;
      poly_pts->x *= hfactor;
      poly_pts->y *= vfactor;
      pt_head = pt_head->next;
    }
    head = head->next;
  }
  return TRUE;
}

static gboolean
add_and_copy_overlay_meta (GstBuffer * dest, GstVvasOverlayMeta * smeta)
{
  GstVvasOverlayMeta *dmeta;
  dmeta = gst_buffer_add_vvas_overlay_meta (dest);
  if (!dmeta) {
    GST_ERROR ("Unable to add meta to buffer");
    return FALSE;
  }

  vvas_overlay_shape_info_copy (&dmeta->shape_info, &smeta->shape_info);
  return TRUE;
}

static gint32
clamp_overlay_coordinate (gint64 value, guint limit)
{
  if (!limit || value < 0)
    return 0;
  if ((guint64) value >= limit)
    return (gint32) limit - 1;
  return (gint32) value;
}

/* Hershey font metrics of OpenCV 4.9, which vvas_xoverlay uses to draw labels
 * (cv::getTextSize() and cv::putText() at thickness 1): the advance of each
 * upright character from ' ' to '~' at scale 1, per font face, as returned by
 * cv::getTextSize(). A line's width is the sum of its characters' advances. */
#define OVERLAY_FONT_FIRST_CHAR 32
#define OVERLAY_FONT_N_CHARS 95
#define OVERLAY_FONT_N_FACES 8
#define OVERLAY_FONT_ITALIC 16
/* Widest glyph of any face, upright or italic; used for italic text, other
 * faces and bytes outside ' '..'~'. */
#define OVERLAY_FONT_MAX_ADVANCE 35
/* vvas_xoverlay draws at most this many lines of this many bytes. */
#define OVERLAY_TEXT_MAX_LINES 10
#define OVERLAY_TEXT_MAX_LINE_BYTES 255

static const guint8 overlay_font_advance[OVERLAY_FONT_N_FACES]
    [OVERLAY_FONT_N_CHARS] = {
  {16, 10, 16, 22, 20, 24, 26, 8, 14, 14, 16, 26, 10, 26, 10, 22, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 20, 10, 10, 24, 26, 24, 18, 29, 18, 21, 21, 21,
        19, 18, 21, 22, 8, 16, 21, 17, 24, 22, 22, 21, 22, 21, 20, 16, 22, 18,
        24, 20, 18, 20, 14, 22, 14, 22, 18, 12, 19, 19, 18, 19, 18, 12, 19, 19,
        8, 10, 17, 8, 30, 19, 19, 19, 19, 13, 17, 12, 19, 16, 22, 17, 16, 17,
        14,
      8, 14, 24},
  {8, 5, 8, 11, 10, 13, 12, 4, 6, 6, 10, 12, 5, 12, 5, 10, 10, 10, 10, 10, 10,
        10, 10, 10, 10, 10, 5, 5, 10, 12, 10, 9, 14, 10, 10, 11, 10, 10, 9, 11,
        10, 4, 7, 10, 9, 12, 10, 11, 10, 11, 10, 10, 10, 11, 10, 12, 10, 10, 10,
        6, 10, 6, 12, 10, 6, 9, 10, 10, 10, 10, 8, 10, 10, 4, 5, 9, 4, 14, 10,
      10, 10, 10, 8, 9, 8, 10, 8, 12, 10, 10, 10, 6, 4, 6, 10},
  {16, 11, 18, 23, 19, 24, 25, 9, 14, 14, 16, 25, 11, 25, 11, 23, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 20, 11, 11, 24, 25, 24, 19, 27, 20, 20, 21, 21,
        19, 18, 21, 22, 9, 17, 21, 17, 24, 22, 22, 20, 22, 20, 20, 17, 22, 20,
        26, 20, 19, 20, 14, 22, 14, 22, 18, 12, 20, 20, 18, 20, 18, 14, 20, 20,
        9, 9, 19, 9, 31, 20, 19, 20, 20, 14, 17, 11, 20, 16, 24, 18, 16, 18, 15,
      8, 15, 24},
  {16, 10, 16, 22, 20, 24, 25, 8, 14, 14, 16, 26, 10, 26, 10, 22, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 20, 10, 10, 24, 26, 24, 18, 27, 20, 22, 21, 22,
        21, 20, 23, 24, 11, 15, 22, 18, 25, 23, 22, 22, 22, 22, 20, 19, 24, 20,
        24, 20, 21, 20, 14, 22, 14, 22, 18, 12, 20, 21, 19, 21, 19, 13, 19, 22,
        11, 11, 21, 11, 33, 22, 20, 21, 20, 17, 17, 15, 22, 18, 24, 20, 19, 18,
      15, 8, 15, 24},
  {16, 11, 18, 23, 20, 24, 26, 9, 14, 14, 16, 25, 11, 25, 11, 23, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 20, 11, 11, 24, 25, 24, 19, 27, 20, 22, 21, 22,
        21, 20, 23, 24, 12, 16, 22, 18, 26, 23, 22, 22, 22, 22, 20, 20, 24, 20,
        24, 20, 22, 20, 14, 22, 14, 22, 18, 12, 20, 21, 19, 21, 19, 14, 19, 23,
        12, 13, 22, 12, 34, 23, 20, 21, 20, 17, 17, 15, 23, 18, 24, 20, 19, 18,
      15, 8, 15, 24},
  {12, 8, 12, 14, 15, 16, 17, 7, 10, 10, 10, 18, 8, 18, 8, 15, 13, 13, 13, 13,
        13, 13, 13, 13, 13, 13, 8, 10, 16, 18, 16, 13, 17, 14, 16, 14, 16, 15,
        14, 16, 17, 9, 12, 16, 13, 19, 16, 15, 15, 15, 16, 15, 15, 17, 14, 18,
        15, 13, 13, 10, 15, 10, 16, 18, 8, 14, 15, 12, 15, 12, 11, 13, 17, 9,
        9, 16, 9, 25, 17, 13, 15, 14, 13, 13, 11, 17, 14, 18, 14, 14, 12, 11, 6,
      11, 16},
  {16, 10, 16, 22, 20, 24, 26, 8, 14, 14, 16, 26, 10, 26, 10, 22, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 20, 10, 10, 24, 26, 24, 18, 29, 20, 23, 20, 23,
        20, 20, 23, 24, 17, 15, 24, 19, 33, 24, 21, 25, 22, 25, 20, 19, 24, 23,
        28, 24, 23, 21, 14, 22, 14, 22, 18, 12, 16, 14, 11, 16, 10, 8, 15, 15,
        7, 7, 14, 8, 25, 18, 14, 15, 15, 13, 11, 9, 15, 15, 21, 16, 15, 14, 14,
      8, 14, 24},
  {16, 11, 18, 21, 21, 26, 26, 9, 15, 15, 16, 26, 10, 26, 10, 22, 21, 21, 21,
        21, 21, 21, 21, 21, 21, 21, 10, 10, 24, 26, 24, 18, 27, 23, 24, 21, 23,
        19, 21, 22, 24, 16, 17, 24, 18, 28, 23, 21, 23, 21, 24, 20, 18, 22, 21,
        23, 20, 22, 21, 14, 22, 14, 22, 18, 12, 16, 14, 12, 16, 12, 9, 16, 15,
        8, 8, 14, 8, 25, 18, 14, 15, 16, 14, 12, 8, 16, 15, 21, 16, 16, 13, 15,
      8, 15, 24},
};

/* Per face: cap height and baseline of cv::getTextSize() at scale 1, and how
 * far putText() glyphs reach past vvas_xoverlay's label background box, in px
 * per unit of scale (left, right, bottom; upright then italic). Above the box
 * glyphs reach top * scale - 5 px: the overlay leaves 4 px of headroom over
 * the cap height, plus 1 px of stroke. */
typedef struct
{
  guint8 cap;
  guint8 base;
  guint8 top;
  guint8 left[2];
  guint8 right[2];
  guint8 bottom[2];
} OverlayFontExtent;

static const OverlayFontExtent overlay_font_extent[OVERLAY_FONT_N_FACES] = {
  {21, 9, 4, {0, 0}, {0, 0}, {0, 0}},   /* SIMPLEX */
  {9, 5, 3, {0, 1}, {0, 0}, {0, 0}},    /* PLAIN */
  {21, 9, 4, {0, 0}, {0, 0}, {0, 0}},   /* DUPLEX */
  {21, 9, 4, {0, 2}, {0, 2}, {0, 0}},   /* COMPLEX */
  {21, 9, 4, {0, 2}, {0, 2}, {0, 0}},   /* TRIPLEX */
  {13, 6, 3, {0, 2}, {0, 2}, {1, 0}},   /* COMPLEX_SMALL */
  {21, 9, 4, {8, 8}, {2, 2}, {3, 3}},   /* SCRIPT_SIMPLEX */
  {21, 9, 4, {7, 7}, {3, 3}, {3, 3}},   /* SCRIPT_COMPLEX */
};

/* Worst case over all faces, for a face OpenCV does not define. */
static const OverlayFontExtent overlay_font_extent_unknown =
    { 21, 9, 4, {8, 8}, {3, 3}, {3, 3} };

/* Space a label needs around its anchor, in px, as vvas_xoverlay draws it
 * with the anchor at the top-left of its background box. */
typedef struct
{
  guint left;                   /* glyphs left of the anchor */
  guint top;                    /* glyphs above the anchor */
  guint right;                  /* glyphs right of the widest line's box */
  guint bottom;                 /* glyphs below the last line's box */
  guint line_height;            /* box height of one line */
  guint64 max_box_width;        /* box width that fits in the tile */
} OverlayTextMetrics;

static const OverlayFontExtent *
overlay_font_extent_for (guint font_num, gboolean * italic)
{
  guint face = font_num & ~OVERLAY_FONT_ITALIC;

  *italic = (font_num & OVERLAY_FONT_ITALIC) != 0;
  return face < OVERLAY_FONT_N_FACES ? &overlay_font_extent[face] :
      &overlay_font_extent_unknown;
}

static guint
overlay_char_advance (guint font_num, guchar c)
{
  if (font_num < OVERLAY_FONT_N_FACES && c >= OVERLAY_FONT_FIRST_CHAR &&
      c < OVERLAY_FONT_FIRST_CHAR + OVERLAY_FONT_N_CHARS)
    return overlay_font_advance[font_num][c - OVERLAY_FONT_FIRST_CHAR];
  return OVERLAY_FONT_MAX_ADVANCE;
}

/* Width of a line's background box: cv::getTextSize() width rounded up, plus
 * the column cv::rectangle() draws at its end point. */
static guint64
overlay_line_box_width (guint64 advance, gdouble scale)
{
  return (guint64) ceil (advance * scale + 1) + 1;
}

static void
overlay_text_metrics (const VvasOverlayTextParams * text, guint tile_width,
    OverlayTextMetrics * m)
{
  gdouble scale = MAX (text->text_font.font_size, 0.0f);
  gboolean italic;
  const OverlayFontExtent *e =
      overlay_font_extent_for (text->text_font.font_num, &italic);
  guint64 sides;

  m->left = (guint) ceil (e->left[italic] * scale);
  m->right = (guint) ceil (e->right[italic] * scale);
  m->bottom = (guint) ceil (e->bottom[italic] * scale);
  m->top = (guint) MAX (ceil (e->top * scale - 5), 0);
  /* cv::getTextSize() height + baseline + thickness + 4, as
   * vvas_overlay_rgb_draw_text() stacks lines. */
  m->line_height = (guint) ceil (e->cap * scale + 1) +
      (guint) ceil (e->base * scale + 0.5) + 1 + 4;
  sides = (guint64) m->left + m->right;
  m->max_box_width = tile_width > sides ? tile_width - sides : 0;
}

/* Rewrites a label's text to the lines and characters that fit in the tile,
 * the way vvas_xoverlay splits it (strtok() on '\n', at most
 * OVERLAY_TEXT_MAX_LINES lines of OVERLAY_TEXT_MAX_LINE_BYTES bytes), and
 * returns the widest kept line's box width and the kept lines' box height.
 * A label that cannot show one character is emptied, so nothing is drawn. */
static void
overlay_text_fit_lines (VvasOverlayTextParams * text,
    const OverlayTextMetrics * m, guint tile_height, guint64 * box_width,
    guint64 * box_height)
{
  gdouble scale = MAX (text->text_font.font_size, 0.0f);
  guint font_num = text->text_font.font_num;
  guint64 room = tile_height > (guint64) m->top + m->bottom + 1 ?
      tile_height - ((guint64) m->top + m->bottom + 1) : 0;
  const gchar *p = text->disp_text;
  GString *kept = g_string_new (NULL);
  guint lines = 0;

  *box_width = 0;
  *box_height = 0;
  while (p && *p && lines < OVERLAY_TEXT_MAX_LINES) {
    guint64 advance = 0;
    guint64 width = 0;
    gsize start;
    guint bytes = 0;

    if (*p == '\n') {
      p++;
      continue;
    }
    lines++;
    if (*box_height + m->line_height > room)
      break;
    start = kept->len;
    for (; *p && *p != '\n' && bytes < OVERLAY_TEXT_MAX_LINE_BYTES;
        p++, bytes++) {
      guint64 next = advance + overlay_char_advance (font_num, (guchar) * p);

      if (overlay_line_box_width (next, scale) > m->max_box_width)
        break;
      advance = next;
      width = overlay_line_box_width (advance, scale);
      g_string_append_c (kept, *p);
    }
    while (*p && *p != '\n')
      p++;
    if (kept->len == start)
      break;
    g_string_append_c (kept, '\n');
    *box_width = MAX (*box_width, width);
    *box_height += m->line_height;
  }
  if (kept->len)
    g_string_truncate (kept, kept->len - 1);
  /* cv::rectangle() also fills the last line's end row. */
  if (*box_height)
    *box_height += 1;
  /* shape_info frees disp_text with free(). */
  free (text->disp_text);
  text->disp_text = strdup (kept->str);
  g_string_free (kept, TRUE);
}

/* Keeps everything vvas_xoverlay draws for a label inside its tile. The label
 * is anchored at the top-left of its box; it goes above the original anchor
 * when bottom_left_origin is set and there is room, otherwise below it (the
 * overlay's own rule at the frame top). It then moves inside the tile, and
 * text that still does not fit is cut. */
static void
fit_overlay_text (VvasOverlayTextParams * text, guint tile_width,
    guint tile_height)
{
  OverlayTextMetrics m;
  guint64 box_width;
  guint64 box_height;
  gint64 x = text->points.x;
  gint64 y = text->points.y;
  gint64 max_x;
  gint64 max_y;

  overlay_text_metrics (text, tile_width, &m);
  overlay_text_fit_lines (text, &m, tile_height, &box_width, &box_height);
  if (text->bottom_left_origin && y - (gint64) box_height - m.top >= 0)
    y -= box_height;
  text->bottom_left_origin = 0;

  max_x = (gint64) tile_width - (gint64) box_width - m.right;
  max_y = (gint64) tile_height - (gint64) box_height - m.bottom;
  text->points.x = (gint32) CLAMP (x, (gint64) m.left,
      MAX (max_x, (gint64) m.left));
  text->points.y = (gint32) CLAMP (y, (gint64) m.top,
      MAX (max_y, (gint64) m.top));
}

/* Half of a stroke drawn centred on a shape's edge, capped so a tile keeps at
 * least one pixel inside. vvas_xoverlay passes the thickness to OpenCV as an
 * int, where a negative value means filled: no stroke past the edge. */
static guint
overlay_stroke_inset (guint32 thickness, guint tile_size)
{
  guint inset;

  if ((gint32) thickness <= 0 || !tile_size)
    return 0;
  inset = thickness / 2 + thickness % 2;
  return MIN (inset, (tile_size - 1) / 2);
}

/* Moves a point drawn with a stroke of @thickness inside the tile. */
static void
inset_overlay_point (VvasOverlayCoordinates * point, guint32 thickness,
    guint tile_width, guint tile_height)
{
  guint inset_x = overlay_stroke_inset (thickness, tile_width);
  guint inset_y = overlay_stroke_inset (thickness, tile_height);

  point->x = tile_width ? (gint32) CLAMP ((gint64) point->x, (gint64) inset_x,
      (gint64) tile_width - 1 - inset_x) : 0;
  point->y = tile_height ? (gint32) CLAMP ((gint64) point->y, (gint64) inset_y,
      (gint64) tile_height - 1 - inset_y) : 0;
}

static void
translate_overlay_point (VvasOverlayCoordinates * point, guint origin_x,
    guint origin_y, guint master_width, guint master_height)
{
  point->x = clamp_overlay_coordinate ((gint64) origin_x + point->x,
      master_width);
  point->y = clamp_overlay_coordinate ((gint64) origin_y + point->y,
      master_height);
}

/* Longest arrow-head barb, in px, that cv::arrowedLine() can draw at @tip
 * pointing back to @tail and stay inside the tile: each barb leaves the tip at
 * 45 degrees either side of the shaft. One pixel is kept for rounding. */
static gdouble
overlay_arrow_barb_room (const VvasOverlayCoordinates * tail,
    const VvasOverlayCoordinates * tip, guint32 thickness, guint tile_width,
    guint tile_height)
{
  gdouble angle = atan2 ((gdouble) tail->y - tip->y,
      (gdouble) tail->x - tip->x);
  gdouble low_x = overlay_stroke_inset (thickness, tile_width);
  gdouble low_y = overlay_stroke_inset (thickness, tile_height);
  gdouble high_x = (gdouble) tile_width - 1 - low_x;
  gdouble high_y = (gdouble) tile_height - 1 - low_y;
  gdouble room = G_MAXDOUBLE;
  gint side;

  for (side = -1; side <= 1; side += 2) {
    gdouble dx = cos (angle + side * G_PI / 4);
    gdouble dy = sin (angle + side * G_PI / 4);

    if (dx > 1e-9)
      room = MIN (room, (high_x - tip->x - 1) / dx);
    else if (dx < -1e-9)
      room = MIN (room, (tip->x - low_x - 1) / -dx);
    if (dy > 1e-9)
      room = MIN (room, (high_y - tip->y - 1) / dy);
    else if (dy < -1e-9)
      room = MIN (room, (tip->y - low_y - 1) / -dy);
  }
  return MAX (room, 0);
}

/* Shortens the arrow head so its barbs stay inside the tile. The arrow's end
 * points are already inside. */
static void
fit_overlay_arrow (VvasOverlayArrowParams * arrow, guint tile_width,
    guint tile_height)
{
  VvasOverlayCoordinates *a = &arrow->start_pt;
  VvasOverlayCoordinates *b = &arrow->end_pt;
  VvasOverlayCoordinates mid;
  gdouble scale = 1;
  gdouble limit = arrow->tipLength;
  gdouble length;

  switch (arrow->arrow_direction) {
    case ARROW_DIRECTION_START:
      length = hypot (a->x - b->x, a->y - b->y);
      if (length > 0)
        limit = overlay_arrow_barb_room (b, a, arrow->thickness, tile_width,
            tile_height) / length;
      break;
    case ARROW_DIRECTION_END:
      length = hypot (a->x - b->x, a->y - b->y);
      if (length > 0)
        limit = overlay_arrow_barb_room (a, b, arrow->thickness, tile_width,
            tile_height) / length;
      break;
    case ARROW_DIRECTION_BOTH_ENDS:
      /* Two arrows from the midpoint, each with half the tip length. */
      mid.x = MIN (a->x, b->x) + ABS (b->x - a->x) / 2;
      mid.y = MIN (a->y, b->y) + ABS (b->y - a->y) / 2;
      scale = 2;
      length = hypot (b->x - mid.x, b->y - mid.y);
      if (length > 0)
        limit = MIN (limit, overlay_arrow_barb_room (&mid, b, arrow->thickness,
                tile_width, tile_height) / length * scale);
      length = hypot (a->x - mid.x, a->y - mid.y);
      if (length > 0)
        limit = MIN (limit, overlay_arrow_barb_room (&mid, a, arrow->thickness,
                tile_width, tile_height) / length * scale);
      break;
    default:
      return;
  }
  arrow->tipLength = (gfloat) MIN ((gdouble) arrow->tipLength, limit);
}

static void
translate_overlay_rect (VvasOverlayRectParams * rect, guint32 thickness,
    guint origin_x, guint origin_y, guint tile_width, guint tile_height,
    guint master_width, guint master_height)
{
  guint inset_x = overlay_stroke_inset (thickness, tile_width);
  guint inset_y = overlay_stroke_inset (thickness, tile_height);
  gint64 left = CLAMP ((gint64) rect->points.x, (gint64) inset_x,
      (gint64) tile_width - inset_x);
  gint64 top = CLAMP ((gint64) rect->points.y, (gint64) inset_y,
      (gint64) tile_height - inset_y);
  gint64 right = CLAMP ((gint64) rect->points.x + rect->width,
      (gint64) inset_x, (gint64) tile_width - inset_x);
  gint64 bottom = CLAMP ((gint64) rect->points.y + rect->height,
      (gint64) inset_y, (gint64) tile_height - inset_y);

  left = CLAMP ((gint64) origin_x + left, 0, (gint64) master_width);
  top = CLAMP ((gint64) origin_y + top, 0, (gint64) master_height);
  right = CLAMP ((gint64) origin_x + right, 0, (gint64) master_width);
  bottom = CLAMP ((gint64) origin_y + bottom, 0, (gint64) master_height);
  rect->points.x = (gint32) MIN (left,
      master_width ? (gint64) master_width - 1 : 0);
  rect->points.y = (gint32) MIN (top,
      master_height ? (gint64) master_height - 1 : 0);
  rect->width = right > left ? (guint32) (right - left) : 0;
  rect->height = bottom > top ? (guint32) (bottom - top) : 0;
}

static void
translate_overlay_shape_info (VvasOverlayShapeInfo * shape_info,
    guint origin_x, guint origin_y, guint tile_width, guint tile_height,
    guint master_width, guint master_height)
{
  VvasList *head;

  /* Everything vvas_xoverlay draws stays inside the tile, strokes, label
   * glyphs and arrow heads included, so nothing lands in a letterbox margin
   * or a neighbouring tile. */
  for (head = shape_info->rect_params; head; head = head->next) {
    VvasOverlayRectParams *rect = (VvasOverlayRectParams *) head->data;

    /* vvas_xoverlay fills a rectangle with a background colour. */
    translate_overlay_rect (rect, rect->apply_bg_color ? 0 : rect->thickness,
        origin_x, origin_y, tile_width, tile_height, master_width,
        master_height);
  }
  for (head = shape_info->text_params; head; head = head->next) {
    VvasOverlayTextParams *text = (VvasOverlayTextParams *) head->data;

    fit_overlay_text (text, tile_width, tile_height);
    translate_overlay_point (&text->points, origin_x, origin_y, master_width,
        master_height);
  }
  for (head = shape_info->line_params; head; head = head->next) {
    VvasOverlayLineParams *line = (VvasOverlayLineParams *) head->data;

    inset_overlay_point (&line->start_pt, line->thickness, tile_width,
        tile_height);
    inset_overlay_point (&line->end_pt, line->thickness, tile_width,
        tile_height);
    translate_overlay_point (&line->start_pt, origin_x, origin_y,
        master_width, master_height);
    translate_overlay_point (&line->end_pt, origin_x, origin_y, master_width,
        master_height);
  }
  for (head = shape_info->arrow_params; head; head = head->next) {
    VvasOverlayArrowParams *arrow = (VvasOverlayArrowParams *) head->data;

    inset_overlay_point (&arrow->start_pt, arrow->thickness, tile_width,
        tile_height);
    inset_overlay_point (&arrow->end_pt, arrow->thickness, tile_width,
        tile_height);
    fit_overlay_arrow (arrow, tile_width, tile_height);
    translate_overlay_point (&arrow->start_pt, origin_x, origin_y,
        master_width, master_height);
    translate_overlay_point (&arrow->end_pt, origin_x, origin_y, master_width,
        master_height);
  }
  for (head = shape_info->circle_params; head; head = head->next) {
    VvasOverlayCircleParams *circle = (VvasOverlayCircleParams *) head->data;
    guint inset = overlay_stroke_inset (circle->thickness,
        MIN (tile_width, tile_height));
    guint max_radius;

    inset_overlay_point (&circle->center_pt, circle->thickness, tile_width,
        tile_height);
    max_radius = MIN (MIN ((guint) circle->center_pt.x,
            tile_width ? tile_width - 1 - circle->center_pt.x : 0),
        MIN ((guint) circle->center_pt.y,
            tile_height ? tile_height - 1 - circle->center_pt.y : 0));
    max_radius = max_radius > inset ? max_radius - inset : 0;
    circle->radius = MIN (circle->radius, max_radius);
    translate_overlay_point (&circle->center_pt, origin_x, origin_y,
        master_width, master_height);
  }
  for (head = shape_info->polygn_params; head; head = head->next) {
    VvasOverlayPolygonParams *polygon = (VvasOverlayPolygonParams *) head->data;
    VvasList *point;

    for (point = polygon->poly_pts; point; point = point->next) {
      inset_overlay_point ((VvasOverlayCoordinates *) point->data,
          polygon->thickness, tile_width, tile_height);
      translate_overlay_point ((VvasOverlayCoordinates *) point->data,
          origin_x, origin_y, master_width, master_height);
    }
  }
  for (head = shape_info->mask_params; head; head = head->next) {
    VvasOverlayMaskParams *mask = (VvasOverlayMaskParams *) head->data;

    translate_overlay_rect (&mask->mask_roi, 0, origin_x, origin_y,
        tile_width, tile_height, master_width, master_height);
  }
}

gboolean
gst_vvas_overlay_meta_append_translated (GstVvasOverlayMeta * dest,
    const GstVvasOverlayMeta * src, guint origin_x, guint origin_y,
    guint tile_width, guint tile_height, guint master_width,
    guint master_height)
{
  VvasOverlayShapeInfo copied;

  g_return_val_if_fail (dest != NULL, FALSE);
  g_return_val_if_fail (src != NULL, FALSE);
  if (!tile_width || !tile_height || !master_width || !master_height)
    return FALSE;

  vvas_overlay_shape_info_init (&copied);
  vvas_overlay_shape_info_copy (&copied,
      (VvasOverlayShapeInfo *) & src->shape_info);
  translate_overlay_shape_info (&copied, origin_x, origin_y, tile_width,
      tile_height, master_width, master_height);

  dest->shape_info.rect_params =
      vvas_list_concat (dest->shape_info.rect_params, copied.rect_params);
  dest->shape_info.text_params =
      vvas_list_concat (dest->shape_info.text_params, copied.text_params);
  dest->shape_info.line_params =
      vvas_list_concat (dest->shape_info.line_params, copied.line_params);
  dest->shape_info.arrow_params =
      vvas_list_concat (dest->shape_info.arrow_params, copied.arrow_params);
  dest->shape_info.circle_params =
      vvas_list_concat (dest->shape_info.circle_params, copied.circle_params);
  dest->shape_info.polygn_params =
      vvas_list_concat (dest->shape_info.polygn_params, copied.polygn_params);
  dest->shape_info.mask_params =
      vvas_list_concat (dest->shape_info.mask_params, copied.mask_params);
  dest->shape_info.num_rects += copied.num_rects;
  dest->shape_info.num_text += copied.num_text;
  dest->shape_info.num_lines += copied.num_lines;
  dest->shape_info.num_arrows += copied.num_arrows;
  dest->shape_info.num_circles += copied.num_circles;
  dest->shape_info.num_polys += copied.num_polys;
  dest->shape_info.num_masks += copied.num_masks;

  memset (&copied, 0, sizeof (copied));
  return TRUE;
}

static gboolean
gst_vvas_overlay_meta_transform (GstBuffer * dest, GstMeta * meta,
    GstBuffer * buffer, GQuark type, gpointer data)
{
  GstVvasOverlayMeta *dmeta, *smeta;
  gboolean ret = FALSE;

  smeta = (GstVvasOverlayMeta *) meta;

  if (GST_META_TRANSFORM_IS_COPY (type)) {
    ret = add_and_copy_overlay_meta (dest, smeta);
  } else if (GST_VIDEO_META_TRANSFORM_IS_SCALE (type)) {
    dmeta = gst_buffer_get_vvas_overlay_meta (dest);
    if (!dmeta) {
      if (!add_and_copy_overlay_meta (dest, smeta)) {
        return ret;
      }
      dmeta = gst_buffer_get_vvas_overlay_meta (dest);
    }
    ret = transform_overlay_meta (dmeta, data);
  }
  return ret;
}

const GstMetaInfo *
gst_vvas_overlay_meta_get_info (void)
{
  static const GstMetaInfo *vvas_overlay_meta_info = NULL;

  if (g_once_init_enter ((GstMetaInfo **) & vvas_overlay_meta_info)) {
    const GstMetaInfo *meta =
        gst_meta_register (GST_VVAS_OVERLAY_META_API_TYPE, "GstVvasOverlayMeta",
        sizeof (GstVvasOverlayMeta),
        (GstMetaInitFunction) gst_vvas_overlay_meta_init,
        (GstMetaFreeFunction) gst_vvas_overlay_meta_free,
        gst_vvas_overlay_meta_transform);
    g_once_init_leave ((GstMetaInfo **) & vvas_overlay_meta_info,
        (GstMetaInfo *) meta);
  }
  return vvas_overlay_meta_info;
}
