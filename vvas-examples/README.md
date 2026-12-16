# VVAS Examples

Example scripts and configuration files for running inference pipelines on
AMD embedded platforms using VVAS GStreamer plugins.

## Prerequisites

1. **Board setup** — VVAS tarball installed, FPGA bitstream programmed,
   environment variables set.

2. **Models** — The INT8 configs (`resnet50_int8_*`, `yoloxm_int8_*`) use the
   models preinstalled under `/etc/vai/models/`. For other configs, edit the
   inference JSON as needed for your setup, with the model directory structured
   as follows:
   ```
   <path-to-your-model>/resnet50/
   ├── ResNet50.onnx              # ONNX model (ONNXRT backend)
   ├── vitisai_config.json        # VitisAI EP configuration (ONNXRT backend)
   └── ResNet50/                  # Compiled model cache (cache-key)
       └── ResNet50.rai           # Compiled model (VART backend: vart-model-path)
   ```

3. **Input video** — A raw NV12 file for pipeline testing.

## Quick Start

Run ResNet50 classification on a raw NV12 file:
```bash
cd /etc/vvas/examples
./01_classify_resnet50_int8.sh <INPUT_FILE.NV12> <WIDTH> <HEIGHT>
```

## Example Scripts

All scripts are installed to `/etc/vvas/examples/` on the board.

| Script | Description | Input |
|--------|-------------|-------|
| `01_classify_resnet50_int8.sh` | ResNet50 INT8 classification with overlay output (ONNXRT). | NV12 file |
| `02_detect_yoloxm_int8.sh` | YOLOX-m INT8 object detection with bounding boxes (VART). | NV12 file |
| `camera/camera_run_resnet50.sh` | One to six MIPI cameras, ResNet50, tiled DisplayPort output. Run `camera/camera_init.sh` first. Init and run require explicit sensor IDs; see `camera/README.md`. | MIPI cameras |
| `camera/camera_run_yoloxm.sh` | One to six MIPI cameras, YOLOX-m, tiled DisplayPort output. Run `camera/camera_init.sh` first. Init and run require explicit sensor IDs; see `camera/README.md`. | MIPI cameras |

The cascaded and external-preprocessing patterns below have no dedicated
script; build them from the pipeline patterns and configs in this file.

### Usage

Camera initialization requires `--sensor TYPE:ID[,ID...]`.
`camera_run_yoloxm.sh` and `camera_run_resnet50.sh` require
`--sensor ID[,ID...]`; see the [camera examples](scripts/camera/README.md).

File-input scripts take three arguments:
```bash
./<script>.sh <INPUT_FILE.NV12> <WIDTH> <HEIGHT>
```

Example:
```bash
./02_detect_yoloxm_int8.sh /dev/shm/test_1920x1080.nv12 1920 1080
```

File-input scripts write output files to `/tmp/output/`.

### common.sh

The file-input scripts source `common.sh` which defines shared variables:

| Variable | Value |
|----------|-------|
| `$XCLBIN` | `/run/media/mmcblk0p1/x_plus_ml.xclbin` |
| `$INFER_DIR` | `/etc/vvas/configs/infer` |
| `$METACONVERT` | `/etc/vvas/configs/metaconvert/metaconvert_config.json` |
| `$MODEL_DIR` | `/dev/shm/models` |
| `$OUTPUT_DIR` | `/tmp/output` |

To customize paths for your setup, edit `common.sh` instead of modifying
each script individually.

### Switching Backends

Each script uses a default config file. To switch between ONNXRT and VART
backends, edit the `config-file` path in the script or copy the script and
change the config. For example, to run INT8 classification with VART instead of
ONNXRT, change:
```
config-file=$INFER_DIR/resnet50_int8_onnxrt_intppe.json
```
to:
```
config-file=$INFER_DIR/resnet50_int8_vart_zerocopy_intppe.json
```

## Configuration Files

All configs are installed to `/etc/vvas/configs/` on the board.

### Inference Configs (`/etc/vvas/configs/infer/`)

#### Classification (ResNet)

| Config | Backend | Preprocessing | Postprocess |
|--------|---------|---------------|-------------|
| `resnet50_onnxrt.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_resnet50` |
| `resnet50_vart.json` | VART | Internal | `libvvascore_postprocess_resnet50` |
| `resnet50_onnxrt_extppe.json` | ONNXRT VitisAI EP | External | `libvvascore_postprocess_resnet50` |
| `resnet50_onnxrt_softmax.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_vart` (SOFTMAX) |
| `resnet50_vart_softmax.json` | VART | Internal | `libvvascore_postprocess_vart` (SOFTMAX) |
| `resnet50_l2.json` | VART | Internal | `libvvascore_postprocess_resnet50` (cascaded L2) |
| `resnet18_onnxrt.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_resnet18` |
| `resnet18_vart.json` | VART | Internal | `libvvascore_postprocess_resnet18` |
| `resnet18_onnxrt_extppe.json` | ONNXRT VitisAI EP | External | `libvvascore_postprocess_resnet18` |

#### Classification (ResNet50 INT8, models in `/etc/vai/models/`)

| Config | Backend | Preprocessing | Postprocess |
|--------|---------|---------------|-------------|
| `resnet50_int8_onnxrt_intppe.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_resnet50` |
| `resnet50_int8_onnxrt_extppe.json` | ONNXRT VitisAI EP | External | `libvvascore_postprocess_resnet50` |
| `resnet50_int8_vart_zerocopy_intppe.json` | VART | Internal | `libvvascore_postprocess_resnet50` |
| `resnet50_int8_vart_extppe.json` | VART | External | `libvvascore_postprocess_resnet50` |
| `resnet50_int8_vart_zerocopy_extppe.json` | VART | External | `libvvascore_postprocess_resnet50` |
| `resnet50_int8_vart_extppe_column{0,4,8,12}.json` | VART | External | `libvvascore_postprocess_resnet50` (fixed AIE start column, for multi-instance spatial sharing) |
| `resnet50_int8_l2.json` | VART | Internal | `libvvascore_postprocess_resnet50` (cascaded L2) |

#### Detection (YOLOX-m INT8, models in `/etc/vai/models/`)

| Config | Backend | Preprocessing | Postprocess |
|--------|---------|---------------|-------------|
| `yoloxm_int8_onnxrt_intppe.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_yolo` |
| `yoloxm_int8_vart_zerocopy.json` | VART | Internal | `libvvascore_postprocess_yolo` |
| `yoloxm_int8_vart_extppe.json` | VART | External | `libvvascore_postprocess_yolo` |
| `yoloxm_int8_vart_extppe_column{0,4,8,12}.json` | VART | External | `libvvascore_postprocess_yolo` (fixed AIE start column) |

#### Segmentation

| Config | Backend | Preprocessing | Postprocess |
|--------|---------|---------------|-------------|
| `segmentation_onnxrt_intppe.json` | ONNXRT VitisAI EP | Internal | `libvvascore_postprocess_vart` (SOFTMAXSEG) |

#### Detection (YOLOv5n)

| Config | Backend | Postprocess |
|--------|---------|-------------|
| `yolov5n_onnxrt.json` | ONNXRT VitisAI EP | `libvvascore_postprocess_yolo` |
| `yolov5n_vart.json` | VART | `libvvascore_postprocess_yolo` |
| `yolov5n_onnxrt_nms.json` | ONNXRT VitisAI EP | `libvvascore_postprocess_vart` (NMS) |
| `yolov5n_vart_nms.json` | VART | `libvvascore_postprocess_vart` (NMS) |

### Metaconvert Config (`/etc/vvas/configs/metaconvert/`)

| Config | Description |
|--------|-------------|
| `metaconvert_config.json` | Controls overlay rendering — label colors per cascade level |
| `metaconvert_segmentation.json` | Segmentation mask rendering with per-class colors |

## Pipeline Patterns

### 1. Internal Preprocessing (default)

Preprocessing (resize, color conversion, normalization) is handled by the
`vvas_xinfer` plugin internally using the HW image processing IP. Simplest
pipeline — single `vvas_xinfer` element does everything.

```
filesrc → rawvideoparse → vvas_xinfer → metaconvert → overlay → filesink
```

### 2. External Preprocessing

Preprocessing is done by `vvas_xabrscaler` upstream of `vvas_xinfer`. The
`vvas_xmetaaffixer` element maps inference metadata back to the original
resolution for overlay rendering.

```
filesrc → rawvideoparse → tee → abrscaler (mean/scale) → xinfer → metaaffixer → fakesink
                           └→ metaaffixer → metaconvert → overlay → filesink
```

Use this pattern when you need to control preprocessing parameters
(normalization values, aspect ratio) independently from inference.

### 3. Cascaded Pipeline

Two inference stages in series — typically detection (L1) followed by
classification (L2). The L2 stage processes each detected bounding box
individually.

```
filesrc → rawvideoparse → xinfer (L1: detect) → xinfer (L2: classify) → metaconvert → overlay → filesink
```

The L2 config must include `"inference-level": 2`.

## Config Fields Reference

Refer to the VVAS documentation for detailed configuration descriptions and advanced options.

### preprocess-config

| Field | Description | Example |
|-------|-------------|---------|
| `xclbin-location` | FPGA bitstream path | `/run/media/mmcblk0p1/x_plus_ml.xclbin` |
| `library-name` | HW preprocessing library | `libvvas_image_process_hw_lib.so` |
| `library-config` | Kernel configuration | `{"kernel-name":"image_processing:{image_processing_1}"}` |
| `mean-r/g/b` | Mean subtraction values | ResNet: 123.675, 116.28, 103.53 |
| `scale-r/g/b` | Scale normalization values | ResNet: 0.017124, 0.017507, 0.017429 |
| `maintain-aspect-ratio` | Preserve aspect ratio (1=yes, 0=no) | YOLOv5: 1, ResNet: 0 |
| `symmetric-padding` | Symmetric padding for letterboxing | YOLOv5: 1, ResNet: 0 |

### infer-config

| Field | Description | Values |
|-------|-------------|--------|
| `inference-level` | Pipeline level | 1 (default) or 2 (cascaded) |
| `model-format` | Input color format | `RGB` |
| `inference-backend-runtime` | Backend selection | `onnxrt` or `vart` |

### onnxrt-config

| Field | Description |
|-------|-------------|
| `onnx-model-path` | Path to .onnx model file |
| `input-tensor-layout` | Tensor layout | `NCHW` |
| `onnxrt-ep` | Execution provider | `vitisai` |
| `vitisai-ep-config.config-file-path` | VitisAI config path |
| `vitisai-ep-config.cache-dir` | Compiled model cache directory (parent of model dir) |
| `vitisai-ep-config.cache-key` | Compiled model subdirectory name |

### vart-config

| Field | Description |
|-------|-------------|
| `vart-model-path` | Path to the compiled model (`.rai` file) |

### postprocess-config

| Field | Description |
|-------|-------------|
| `library-path` | Postprocess shared library path |
| `library-config` | Library-specific parameters |

#### ResNet postprocess (`libvvascore_postprocess_resnet50/18`)

| Field | Description | Default |
|-------|-------------|---------|
| `topk` | Number of top predictions | 1 |
| `label-file-path` | Path to class labels file (required) | none |

#### YOLOv5 postprocess (`libvvascore_postprocess_yolo`)

| Field | Description | Default |
|-------|-------------|---------|
| `preset` | Model family: `yolov5`, `yolov7`, `yolov8`, `yolov9`, `yolov11`, `yolov12`, `yolox` | none |
| `conf_thresh` | Confidence threshold | 0.25 |
| `iou_thresh` | IoU threshold for NMS | 0.45 |
| `preds_per_location` | Predictions (anchors) per grid location | 1 (3 for the `yolov5`/`yolov7` presets) |
| `class_label_file` | Path to class labels file | built-in COCO labels |

See `vvas-gst-plugins/sys/infer/vvas_postprocess_models/README.md` for all fields.

## Standard Paths on Board

| What | Path |
|------|------|
| Preinstalled models | `/etc/vai/models/<model_name>/` |
| User models | `/dev/shm/models/<model_name>/` |
| FPGA bitstream | `/run/media/mmcblk0p1/x_plus_ml.xclbin` |
| Inference configs | `/etc/vvas/configs/infer/` |
| Metaconvert config | `/etc/vvas/configs/metaconvert/metaconvert_config.json` |
| Label files | `/etc/vvas/configs/infer/imagenet-classes-1000.txt` |
| Example scripts | `/etc/vvas/examples/` |
| Script output | `/tmp/output/` |
