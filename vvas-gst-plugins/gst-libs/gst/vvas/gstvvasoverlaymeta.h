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

#ifndef __GST_VVAS_OVERLAY_META_H__
#define __GST_VVAS_OVERLAY_META_H__

#include <gst/gst.h>
#include <gst/video/video.h>
#include <gst/vvas/gstinferenceprediction.h>
#include <string.h>
#include <vvas_core/vvas_overlay_shape_info.h>

G_BEGIN_DECLS

#define GST_VVAS_OVERLAY_META_API_TYPE (gst_vvas_overlay_meta_api_get_type ())
#define GST_VVAS_OVERLAY_META_INFO (gst_vvas_overlay_meta_get_info ())

typedef struct _GstVvasOverlayMeta GstVvasOverlayMeta;

struct _GstVvasOverlayMeta
{
  GstMeta meta;

  /** Overlay information */
  VvasOverlayShapeInfo shape_info;
};

GST_EXPORT
GType gst_vvas_overlay_meta_api_get_type (void);

GST_EXPORT
const GstMetaInfo *gst_vvas_overlay_meta_get_info (void);

/**
 * gst_vvas_overlay_meta_append_translated:
 *
 * Appends a copy of @src's shapes to @dest, moved from a tile_width x
 * tile_height frame to (@origin_x, @origin_y) of a master_width x
 * master_height frame. Every shape is kept inside the tile as vvas_xoverlay
 * will draw it: strokes are inset by half their thickness and labels are moved
 * so their whole text box fits, so nothing lands outside the tile.
 *
 * Returns: %FALSE if a size is 0.
 */
GST_EXPORT
gboolean gst_vvas_overlay_meta_append_translated (GstVvasOverlayMeta *dest,
    const GstVvasOverlayMeta *src,
    guint origin_x,
    guint origin_y,
    guint tile_width,
    guint tile_height,
    guint master_width,
    guint master_height);

#define gst_buffer_get_vvas_overlay_meta(b)                                    \
  ((GstVvasOverlayMeta *)gst_buffer_get_meta (                                 \
      (b), GST_VVAS_OVERLAY_META_API_TYPE))
#define gst_buffer_add_vvas_overlay_meta(b)                                    \
  ((GstVvasOverlayMeta *)gst_buffer_add_meta (                                 \
      (b), GST_VVAS_OVERLAY_META_INFO, NULL))

G_END_DECLS

#endif /* __GST_VVAS_OVERLAY_META_H__ */
