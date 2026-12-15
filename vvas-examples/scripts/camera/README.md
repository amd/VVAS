# Multi-Camera Zero-Copy VART GStreamer Pipelines

End-to-end zero-copy GStreamer pipelines using `v4l2src` DMABUF-import
camera buffers, VART inference, tile composition, and `kmssink` DisplayPort
output for one to six cameras. The encode example trades the zero-copy
property for a drawn-in overlay, as described below. `camera_init.sh`
configures connected cameras by sensor type and ID. Initialization and
the two DisplayPort inference runners require explicit sensor IDs with
`--sensor`. The number of cameras determines the composed layout;
`--camera-resolution` and `--display-resolution` set the camera picture
and display sizes.

`camera_run_yoloxm_encode.sh` is the exception in this set: it runs the same
YOLOX-M inference but writes each camera to its own file with the VCU2
hardware encoder, with the detections drawn into the picture, instead of
compositing to a display. It is also the one pipeline here that is not
zero-copy — see [Encoding to file](#encoding-to-file).

## Installation

Camera examples are installed by the local embedded VVAS build:

```bash
./build_install_vvas.sh
```

The top-level build script always enables the `mipi-camera` Meson option for
the local build. When enabled, the scripts are installed to:

```text
/etc/vvas/examples/camera/
```

The matching inference configs are installed to:

```text
/etc/vvas/configs/infer/
```

For Yocto recipes or direct Meson configuration, `mipi-camera=false` remains
the default; set that option to `true` when camera examples are required.

## Scripts

| Script | Purpose |
|--------|---------|
| `camera_init.sh` | FMC, sensor, ISP, and `isp_media_server` initialization for the selected cameras. |
| `compute_preprocess_params.sh` | Converts model preprocessing profiles to Q0.23 hardware controls. |
| `camera_run_yoloxm.sh` | YOLOX-M INT8 VART inference on one to six cameras to DisplayPort. |
| `camera_run_resnet50.sh` | ResNet50 INT8 VART inference on one to six cameras to DisplayPort. |
| `camera_run_yoloxm_encode.sh` | YOLOX-M INT8 VART inference on one to six cameras, VCU2 H.265 or H.264 encode, one file per camera, no display. |

## Prerequisites

- VEK385 camera hardware and the required ISP/RPU setup: the camera PDI and
  device tree overlay loaded, so that the ISP nodes, `/proc/vsi/isp_subdevN`
  and the `visp_lilo` FMC control exist.
- VVAS runtime, `x_plus_ml.xclbin`, and the corresponding compiled VART
  model artifacts.
- The `preprocess_int8_out_ibits` V4L2 control from the matching kernel patch.
- A VEK385 platform image with matching camera, ISP, and preprocess hardware
  support.
- A configured `mmi-dc` DisplayPort output. Not required by
  `camera_run_yoloxm_encode.sh`, which writes files instead of driving a
  display.
- Run the scripts as root.

## Supported cameras

`OX03F10` and `IMX728` are always supported. The rootfs can add cameras in
`/usr/share/camera/supported_cameras.txt`, one sensor tuning folder of
`/usr/share/Tuning_files` per line, in upper or lower case. Blank lines and
`#` comments are ignored, and a built-in camera listed again is ignored:

```text
IMX623
OX08B40
```

For `camera_init.sh`, sensor types in `--sensor` are case-insensitive, so
`imx728`, `IMX728`, and `ImX728` all select `/usr/share/Tuning_files/IMX728`.
A line matches its folder ignoring case; when two folders differ only in
case, the line must match one exactly. In each listed folder, `camera_init.sh`
uses the
calibration file `X.json` together with `auto_X.json` and `manual_X.json`,
found in the folder itself or in one subfolder such as a per-resolution
folder. A camera without exactly one such set, or without a folder, is
skipped with a warning; this applies to the built-in cameras too. Folders of
`/usr/share/Tuning_files` that are not built in or listed are not offered.

When the file is missing, `camera_init.sh` reports the fallback at `INFO`
level and offers only `OX03F10` and `IMX728`.

## Sensor IDs

A sensor ID is the camera channel identifier used by the FMC wiring and the
scripts. The table lists those IDs in ISP-slot order:

| FMC | Sensor IDs (ISP 0, 1, 2, ...) |
|-----|-------------------------------|
| `96716A` (default) | 0 1 4 5 8 9 |
| `9296A` | 2 3 6 7 |

On `96716A`, IDs `0,1` connect through MIPI1/deserializer 1 to ISP slots 0,1;
IDs `4,5` connect through MIPI3/deserializer 3 to slots 2,3; and IDs `8,9`
connect through MIPI5/deserializer 5 to slots 4,5.
A six-ISP design can use all six IDs when they are connected and initialized.
On `9296A`, the four slots map to IDs `2,3,6,7`. `camera_init.sh` reads
available ISPs and each ISP's virtual channel from the device tree.

When any selected sensor ID is not on the FMC or has no ISP in the loaded
camera PDI, `camera_init.sh` stops before writing any configuration and lists
every such ID, for example `--sensor ox03f10:0,1 --sensor imx728:2,3`:

```text
ERROR: sensor IDs 2 3 are not on FMC 96716A (valid: 0 1 4 5 8 9)
```

## Other FMC cards

`96716A` and `9296A` are always supported and keep the values above. The
rootfs can add cards in `/usr/share/camera/supported_fmc.txt`, one card per
line as `NAME FMC_ID HW_MCM`. `FMC_ID` is written to the `visp_lilo` FMC
control and `HW_MCM` is `0` or `1`. Blank lines and `#` comments are ignored:

```text
# NAME  FMC_ID  HW_MCM
12345A  2       1
```

A line with another layout, or one naming a built-in card, is skipped with a
warning; when a name is listed twice, the first line is used. `--fmc` matches
card names ignoring letter case. When the file is missing, `camera_init.sh`
reports the fallback at `INFO` level and offers only the built-in cards.

The added cards take their sensor IDs, in ISP-slot order, from
`/usr/share/camera/supported_sensorid.txt`. Spaces or commas separate the
IDs:

```text
SENSOR_ID : 2 3 6 7
```

With IDs, an added card works like a built-in one: the first ID is ISP slot
0, and IDs outside the list are rejected. With `SENSOR_ID :` and no IDs, or
without the file, sensor IDs are not checked: requested IDs go in ascending
order to the ISPs of the loaded camera PDI. A file without exactly one
`SENSOR_ID` line, or with an ID that is not a number or is
listed twice, stops `camera_init.sh` when an added card is selected; with a
built-in card it is only a warning.

## Usage

List the supported cameras, the ISPs of the loaded camera PDI, and every FMC
card with the state of each sensor ID. `--list` shows every card; `--fmc`
only moves the `(default)` mark to `(selected)`:

```bash
/etc/vvas/examples/camera/camera_init.sh --list
Cameras:
  ox03f10 (built-in)
  imx728 (built-in)

Camera ISPs in the loaded PDI: 0 1 2 3

FMC cards:
  96716A (default)  fmc_id 1  hw_mcm 1  sensor IDs 0 1 4 5 8 9
    ready: 0 1 4 5
    not in the loaded PDI: 8 9
  9296A  fmc_id 0  hw_mcm 0  sensor IDs 2 3 6 7
    ready: 2 3 6 7
  12345A  fmc_id 2  hw_mcm 1  sensor IDs any (SENSOR_ID is empty)
    any IDs assigned in ascending order to ISPs 0 1 2 3
```

A sensor ID is `ready` when the loaded camera PDI has its ISP and that ISP's
firmware and driver started. Otherwise it is listed as `not in the loaded
PDI`, `firmware or driver did not start` (see "Troubleshooting"), or `no
camera PDI loaded`.

Run camera initialization once after boot. `--sensor` (or `-s`) requires a
sensor type and a comma-separated ID list as `TYPE:ID[,ID...]`. Omitting
`--sensor` or supplying a type without IDs is an error, including with
`--dry-run`:

```bash
/etc/vvas/examples/camera/camera_init.sh --sensor OX03F10:0,1,4,5
```

The list can include all six `96716A` IDs, including `8,9`. For cameras of
different types, give `--sensor` once per type:

```bash
/etc/vvas/examples/camera/camera_init.sh --sensor ox03f10:0,1
/etc/vvas/examples/camera/camera_init.sh --sensor ox03f10:0,1 --sensor imx728:4,5
/etc/vvas/examples/camera/camera_init.sh --sensor ox03f10:0,1,4 --sensor imx728:5,8,9
/etc/vvas/examples/camera/camera_init.sh --sensor ox03f10:0 --sensor imx728:1,5
/etc/vvas/examples/camera/camera_init.sh --sensor OX03F10:0,1,4,5,8,9
/etc/vvas/examples/camera/camera_init.sh --sensor oX03f10:0,1,4,5,8,9
```

`--sensor=VALUE` and `-s VALUE` are the same as `--sensor VALUE`. Sensor type
matching ignores letter case. Give explicit IDs for every type in a
mixed-camera setup. A numeric-only init option such as `--sensor 8,9` is
invalid because init needs the sensor type; use `--sensor OX03F10:8,9`.

On a board with fewer sensors connected than the design supports, list the
connected sensor IDs: configuring an absent sensor causes RPU register/ACK
failures. `--list` prints the supported sensor types and FMC cards.
`--fmc=9296A` selects the other built-in FMC, and `--fmc=NAME` selects a card
from `supported_fmc.txt`.

`camera_init.sh --dry-run` resolves the FMC mapping, prints the selected
sensor-to-ISP and virtual-channel assignments, and checks ISP firmware/driver
health. It returns before prerequisite checks, FMC-control or sensor
configuration writes, and `isp_media_server` startup. This mapping preview
does not test whether a physical sensor streams. For two OX03F10 cameras on
the default FMC:

```bash
/etc/vvas/examples/camera/camera_init.sh --sensor ox03f10:0,1 --dry-run
```

```text
[camera-init] FMC=96716A (fmc_id=1, hw_mcm=1), 2 camera(s):
[camera-init]   sensor ID 0 -> ISP 0, vc_id 0, sensor ox03f10
[camera-init]   sensor ID 1 -> ISP 1, vc_id 1, sensor ox03f10
```

Each DisplayPort inference runner requires `--sensor ID[,ID...]` and runs only the
requested initialized cameras. Omitting the option is an error, including with
`--dry-run`. Select four or all six cameras on `96716A` explicitly:

```bash
/etc/vvas/examples/camera/camera_run_yoloxm.sh --sensor 0,1,4,5
/etc/vvas/examples/camera/camera_run_resnet50.sh --sensor 0,1,4,5
/etc/vvas/examples/camera/camera_run_yoloxm.sh --sensor 0,1,4,5,8,9
/etc/vvas/examples/camera/camera_run_resnet50.sh --sensor 0,1,4,5,8,9
```

The runners also accept any explicit subset of initialized cameras, including
IDs `8,9`. Cameras are composed in ascending sensor ID order: one camera fills
the display, two split it side by side, three or four share a 2x2 grid, and
five or six use a 3x2 grid; with three cameras the fourth tile stays black.
Each runner takes at most six cameras:

```bash
/etc/vvas/examples/camera/camera_run_yoloxm.sh --sensor 0,4
/etc/vvas/examples/camera/camera_run_resnet50.sh --sensor 1
```

The two DisplayPort inference runners take sensor IDs only; sensor types were set by
`camera_init.sh`. Repeated `--sensor` options add up, so `--sensor 0 --sensor 4`
is the same as `--sensor 0,4`. `--help` and `camera_init.sh --list` do not
require sensor IDs.

Select the camera picture and display sizes (see "Layout"):

```bash
/etc/vvas/examples/camera/camera_run_yoloxm.sh --sensor 0,1,4,5 --camera-resolution=1280x720
/etc/vvas/examples/camera/camera_run_yoloxm.sh -s 0 --display-resolution=1920x1080
CAMERA_RESOLUTION=1280x720 DISPLAY_RESOLUTION=1920x1080 /etc/vvas/examples/camera/camera_run_resnet50.sh -s 0
```

The DisplayPort runner's `--dry-run` discovers initialized cameras and their
media topology, resolves the camera and display sizes and frame rate, and
prints the GStreamer graph. It returns before the normal root/preflight checks,
camera-profile configuration, and pipeline launch. The graph is a preview; it
does not test whether a physical sensor streams. On a host without camera media
nodes, the runner can print placeholder capture devices, as described below.

Print the YOLOX-M graph without starting the cameras:

```bash
/etc/vvas/examples/camera/camera_run_yoloxm.sh -s 0,1 --dry-run
```

For two initialized OX03F10 cameras, output includes lines like these. Device
paths vary with the loaded PDI and probe order; the long pipeline line is
abbreviated here:

```text
[camera-yoloxm] Camera 1: sensor ID 0 (ox03f10) ... sink_0
[camera-yoloxm] Camera 2: sensor ID 1 (ox03f10) ... sink_1
[camera-yoloxm] Dry-run 2 camera(s), sensor IDs 0 1:
gst-launch-1.0 ... framerate=30/1 ...
```

The runners find the initialized cameras at start-up from the configuration
`camera_init.sh` stored in `/proc/vsi/isp_subdevN`: an ISP with a
calibration file is initialized, and its `sensor_id` and `sensor` give the
camera. Each camera's media topology comes from
`media-ctl -d /dev/mediaN --print-dot`: the media node whose ISP entity is
`visp-isp-subdev-lilo.<ISP>`, its `preprocess_accel` entity, the preprocess
`v4l-subdev`, and the tensor and display capture nodes. Matching by ISP
entity name keeps the scripts unchanged on platform variants whose preprocess
accelerators sit at different addresses (for example `b00a0000` or
`800000b0000`) and independent of device node numbering. A dry run on a host
without camera media nodes prints placeholder capture devices for the sensor
IDs given with `-s`.

Sample `media-ctl -d /dev/media0 --print-dot` output for one camera:

```text
n00000001 [label="vcap_visp_ss_00 output 1\n/dev/video0", ...]
n00000005 [label="vcap_visp_ss_00 output 0\n/dev/video1", ...]
n00000009 [label="{{<port0> 0} | visp-isp-subdev-lilo.0\n/dev/v4l-subdev0 | {<port1> 1 | <port2> 2 | <port3> 3 | <port4> 4}}", ...]
n00000009:port2 -> n0000000f:port0
n00000009:port1 -> n00000005
n0000000f [label="{{<port0> 0} | b00a0000.preprocess_accel\n/dev/v4l-subdev1 | {<port1> 1}}", ...]
n0000000f:port1 -> n00000001
```

From this node the runners take ISP `visp-isp-subdev-lilo.0`, preprocess
`b00a0000.preprocess_accel` on `/dev/v4l-subdev1`, the tensor capture
`/dev/video0` (fed by preprocess pad 1) and the display capture `/dev/video1`
(fed by ISP pad 1).

`NUM_BUFFERS` is unset by default, which runs continuously. Set it to a
positive value to bound the number of buffers per source for a test run.
Set `SKIP_CAMERA_PROFILE=1` when the camera media formats and preprocessing
controls have already been configured.

To port a runner to another model, edit the **Model settings** block at the
top of the script (tensor size, mean/scale, infer JSON list with one config
per camera position). Runtime knobs are the next block. Change the pipeline
functions only if the GStreamer graph itself changes.

## Layout

| Cameras | Grid (columns x rows) | Tile at the default 3840x2160 display |
|---------|-----------------------|---------------------------------------|
| 1 | 1x1 | 3840x2160 |
| 2 | 2x1 (side by side) | 1920x2160 |
| 3, 4 | 2x2 | 1920x1080 |
| 5, 6 | 3x2 | 1280x1080 |

`vvas_xtilecompositor` chooses this grid itself from the sink pads linked
before the pipeline starts: columns = ceil(sqrt(pads)), rows = ceil(pads /
columns). The scripts do not set it. To use another layout, set `rows` and
`columns` on the compositor, for example `rows=1 columns=3` for three cameras
in one row; tiles without a camera stay black.

Tile ids are row-major, so the first camera is the top-left tile. The cameras
are ordered by ascending sensor ID: the Nth camera feeds compositor pad
`sink_N` and uses the Nth inference config, whose model instance starts at
AIE column 4N. Each tile is the display size divided by the grid.

`--camera-resolution=WxH` (or `CAMERA_RESOLUTION`) is the picture the ISP
delivers for each camera. The default is `1920x1080` for up to four cameras
and `1280x720` for five or six, so the picture fits the 3x2 tile. The
compositor does not choose it. When it is smaller than the tile, the
compositor centres it and leaves black bars around it; with the defaults, one
or two cameras show a 1920x1080 picture with bars and four cameras fill the
screen.

`--display-resolution=WxH` (or `DISPLAY_RESOLUTION`, default `3840x2160`) is the
composed output and must be a mode that the display connector advertises,
such as `3840x2160` or `1920x1080`. The display-mode preflight checks it before
launch.

The camera picture must be a mode the camera supports; an unsupported mode is
reported by media-ctl or when the stream starts. It must also fit its tile:
`vvas_xtilecompositor` rejects a camera that does not fit when the pipeline
starts and logs the tile and camera sizes.

The compositor itself checks that every camera picture starts on a 32-byte
boundary of the composed frame, which the ISP frame buffer write DMA requires
(device tree `xlnx,dma-align = 0x20`); it rounds a centred picture's x to a
multiple of 32 pixels and rejects a misplaced tile at negotiation.

Other notes:

- A tile without a camera has no compositor pad and is never written, so it
  stays black. The compositor never paints the bars either.
- The scripts set only ISP pad 1 to the camera picture size; the inference
  preprocess path is configured separately and is unchanged.
- Tile frames must be packed BGR or RGB.
- `vvas_xtilecompositor` requires `vvas_xoverlay` directly downstream.

## Troubleshooting

`camera_init.sh` checks that the ISP firmware and driver of every ISP started
before it writes any configuration. The RPU running an ISP's firmware can miss
its `INIT_FIRMWARE` handshake when the camera PDI loads; its ISPs then never
appear, although the RPU still reports `running`:

```text
ERROR: ISPs 0, 1 (sensor IDs 0 1) are unavailable: the RPU 6 ISP firmware did not complete INIT_FIRMWARE
ERROR: kernel: visp_mbox_driver axi:visp_mbox_rpu_6: INIT_FIRMWARE sync failed for RPU id: 6
ERROR: reload the camera PDI before isp_media_server starts, or select only available sensor IDs: 4 5
```

Reload the camera PDI, or run only the listed available sensor IDs. When a
failed RPU serves only cameras that were not selected, the script prints a
warning and continues.

`camera_init.sh` stores each camera's sensor settings but does not open the
sensor. The ISP driver registers the sensor with the ISP firmware when a runner
first reads an ISP pad format, so a sensor the firmware cannot drive is reported
by the YOLOX-M and ResNet50 runners, with the kernel's reason:

```text
ERROR: visp-isp-subdev-lilo.0: the ISP driver could not register sensor ox11f10 (pad 0 reports unknown/0x0)
ERROR: kernel: visp-isp-subdev-lilo b0020000.visp_ss: CamDevice register sensor ox11f10 driver Failed, ret is 1
ERROR: check that the ISP firmware supports sensor ox11f10 and that the camera is connected;
ERROR: re-running camera_init.sh does not change this
```

Use a sensor type the ISP firmware supports, and check the camera connection.
When the sensor does not answer, this check can wait several minutes for the
driver's timeouts before it reports.

## Logging

The scripts print stage, configuration, validation, per-camera setup, and
pipeline lifecycle messages to the terminal.
`GST_DEBUG` remains user-controlled and defaults to level 1; set it explicitly
to a higher level only when GStreamer or inference debug output is needed.

## Pipeline and formats

Both runners use `v4l2src` with DMABUF import and one inference branch per
live camera. Each camera has separate preprocess/tensor and ISP/display input
paths:

```text
Preprocess path (master, RGBx tensor):
v4l2src → vvas_xinfer → vvas_xmetaaffixer.sink_master

ISP path (slave, CAMERA_RESOLUTION BGR):
v4l2src → vvas_xmetaaffixer.sink_slave_0 → vvas_xmetaconvert
        → vvas_xtilecompositor → vvas_xoverlay → kmssink
```

The two paths are repeated for each live camera and joined by
`vvas_xmetaaffixer` so inference metadata is applied to the corresponding ISP
frame. Each camera links one compositor pad.

The preprocess/tensor sizes are:

- YOLOX-M: `640x640`
- ResNet50: `224x224`

The YOLOX-M and ResNet50 display runners use 30 FPS when all selected sensors
are OX03F10, and 25 FPS for IMX728 or mixed sensor selections. Set `FPS=N` to
override the sensor-based frame rate. The rate must not exceed what every
selected sensor supports; the runner raises the ISP input rate to FPS before
configuring the outputs. The composed output is
`DISPLAY_RESOLUTION` at that frame rate on the `mmi-dc` DisplayPort connector.
The default DRM connector and plane IDs are
`46` and `34`; override them with `DP_CONNECTOR_ID` and `DP_PLANE_ID` when
required by the display.

The runners configure their model-specific media formats and invoke the helper
installed at `/etc/vvas/examples/camera/compute_preprocess_params.sh` by its
absolute rootfs path. Model profile values are supplied in RGB order; the
helper programs the preprocess controls in GBR order: control 1 is G, control
2 is B, and control 3 is R. YOLOX-M uses zero-mean, unit-scale values, while
ResNet50 uses ImageNet normalization.

### Encoding to file

`camera_init.sh` must have run once since boot: this script encodes only
cameras that `camera_init.sh` has already initialized. It sets media pad
formats and the preprocess normalization parameters, but does not initialize
sensors or start `isp_media_server`.

`camera_run_yoloxm_encode.sh` runs one independent pipeline per camera, each
writing its own Matroska file and log, so a failure is attributable to a
single camera rather than to the set. The default is four cameras, 300 frames
each, at 10 Mbps into `/tmp`.

Inference is always on. Each camera reads two streams: the model-sized tensor
from ISP pad 2 through the preprocess accelerator, which `vvas_xinfer`
consumes, and the picture from ISP pad 1. `vvas_xmetaaffixer` scales the
detections back onto the picture, `vvas_xoverlay` draws them, and the result
is encoded. The detections are therefore part of the recorded video, not a
side-channel.

Cameras are selected either way round. `--sensor ID[,ID...]` names exactly
which cameras to encode, by the same FMC channel IDs `camera_init.sh` takes.
`--cameras=N` asks for the first N initialized cameras, for when the count is
what matters and any N will do. The two are mutually exclusive.

```bash
/etc/vvas/examples/camera/camera_run_yoloxm_encode.sh
/etc/vvas/examples/camera/camera_run_yoloxm_encode.sh --cameras=6
/etc/vvas/examples/camera/camera_run_yoloxm_encode.sh --sensor 4,5,8 --num-buffers=600
/etc/vvas/examples/camera/camera_run_yoloxm_encode.sh --bitrate=20000 --output-dir=/run/media/sda1
/etc/vvas/examples/camera/camera_run_yoloxm_encode.sh --codec=h264
```

Capture is `BGR` and is not selectable: `vvas_xoverlay` has to draw into the
picture before the encoder sees it, and it does not accept the `NV16` the ISP
would otherwise hand over untouched. The encoder needs 4:2:0 and the ISP
cannot emit it, so each camera carries one CPU `videoconvert` to NV12 after
the overlay. This pipeline is consequently **not** zero-copy, unlike the
display runners.

`--codec` selects H.265 (default) or H.264. `--num-buffers` sets the frames
per camera and must be at least 1 — there is no unbounded mode, because N
cameras recording until stopped fill the root filesystem. `--dry-run` prints
the per-camera pipelines without starting them.

A background poller reads the CSI-2 and D-PHY status registers while
recording, so a degraded camera link is reported as a link fault rather than
appearing as missing detections or a stalled pipeline. `--no-err-det` turns it
off and `--err-det-verbosity=N` controls how much it reports.

Output is one `vcu_cam<N>.mkv` per camera with a matching `vcu_cam<N>.log`
beside it, named by position with `--cameras` and `vcu_sensor<ID>.mkv` by
sensor ID with `--sensor`. A per-camera summary is printed at the end, and
exit status is 0 only if every camera produced a usable file.
