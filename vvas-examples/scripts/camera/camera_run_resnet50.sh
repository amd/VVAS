#!/bin/bash
########################################################################
# Copyright (C) 2026 Advanced Micro Devices, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
########################################################################
#
# One- to six-camera ResNet50 INT8 VART demo to a 4K DisplayPort
# composed output. Select the initialized cameras explicitly by FMC channel ID
# with --sensor.
#
# Preprocess (master, RGBx tensor):
#   v4l2src -> vvas_xinfer -> vvas_xmetaaffixer.sink_master
# ISP (slave, CAMERA_RESOLUTION BGR):
#   v4l2src -> vvas_xmetaaffixer.sink_slave_0 -> vvas_xmetaconvert
#           -> vvas_xtilecompositor -> vvas_xoverlay -> kmssink
#
# --sensor selects initialized cameras on ISP slots 0-5. Cameras are composed
# in ascending sensor ID order: the lowest ID feeds compositor sink_0 and uses
# the first inference config.
# vvas_xtilecompositor chooses its grid from the number of cameras: one
# camera fills the display, two split it side by side, three or four share a
# 2x2 grid, and five or six use a 3x2 grid (columns x rows). A camera picture
# smaller than its tile is centred with black bars; a tile without a camera
# stays black.
#
# Edit Section 1 to port this example to another model. Edit Section 8 to
# change the GStreamer graph.

set -euo pipefail

# ---- 1. MODEL SETTINGS — edit these to run a different model ----
MODEL_NAME="ResNet50"
LOG_TAG="camera-resnet50"
readonly TENSOR_WIDTH=224
readonly TENSOR_HEIGHT=224
# Model profile values are RGB; the helper maps them to GBR hardware slots.
# ResNet50 profile: ImageNet mean/scale with
# quant-scale-factor=32.
readonly MEAN_R=123.675
readonly MEAN_G=116.28
readonly MEAN_B=103.53
readonly SCALE_R=0.017124
readonly SCALE_G=0.017507
readonly SCALE_B=0.017429
readonly QUANT_SCALE_FACTOR=32
INFER_DIR="${INFER_DIR:-/etc/vvas/configs/infer}"
# One config per camera position; each model instance uses four exclusive
# AIE columns, so position N starts at column 4N.
INFER_CFGS=(
  "$INFER_DIR/resnet50_int8_vart_extppe_column0.json"
  "$INFER_DIR/resnet50_int8_vart_extppe_column4.json"
  "$INFER_DIR/resnet50_int8_vart_extppe_column8.json"
  "$INFER_DIR/resnet50_int8_vart_extppe_column12.json"
  "$INFER_DIR/resnet50_int8_vart_extppe_column16.json"
  "$INFER_DIR/resnet50_int8_vart_extppe_column20.json"
)

# ---- 2. RUNTIME OPTIONS — override from the environment ----
# Sensor IDs are selected only with --sensor ID[,ID...].
SENSOR_SELECTION=""
# Empty until resolve_resolutions(): 1920x1080 for up to four cameras,
# 1280x720 for five or six, unless CAMERA_RESOLUTION or --camera-resolution is set.
CAMERA_RESOLUTION="${CAMERA_RESOLUTION:-}"
DISPLAY_RESOLUTION="${DISPLAY_RESOLUTION:-3840x2160}"
DRY_RUN="${DRY_RUN:-0}"
NUM_BUFFERS="${NUM_BUFFERS:-0}"
COOLDOWN_SECONDS="${COOLDOWN_SECONDS:-0}"
QUEUE_BUFFERS="${QUEUE_BUFFERS:-3}"
# Resolve the default from selected sensor types; FPS overrides it when set.
FPS="${FPS:-}"
SKIP_CAMERA_PROFILE="${SKIP_CAMERA_PROFILE:-0}"
DISPLAY_FPS="${DISPLAY_FPS:-0}"
DISPLAY_DRIVER="${DISPLAY_DRIVER:-mmi-dc}"
DP_CONNECTOR_ID="${DP_CONNECTOR_ID:-46}"
DP_PLANE_ID="${DP_PLANE_ID:-34}"
XCLBIN="${XCLBIN:-/run/media/mmcblk0p1/x_plus_ml.xclbin}"
METACONVERT_CFG="${METACONVERT_CFG:-/etc/vvas/configs/metaconvert/metaconvert_config.json}"

# ---- Error Detection ----
# ERR_DET_ENABLE    : 1=enable background error detection, 0=disable (default: 1)
# ERR_DET_INTERVAL  : polling interval in seconds (default: 1)
# ERR_DET_VERBOSITY : 0=silent, 1=errors only, 2=errors+warnings, 3=all (default: 1)
# ERR_DET_GRACE     : initial delay in seconds before first poll, to allow
#                     D-PHY init + link lock to complete (default: 3)
ERR_DET_ENABLE="${ERR_DET_ENABLE:-1}"
ERR_DET_INTERVAL="${ERR_DET_INTERVAL:-1}"
ERR_DET_VERBOSITY="${ERR_DET_VERBOSITY:-1}"
ERR_DET_GRACE="${ERR_DET_GRACE:-3}"
ERR_DET_PID=""

# ---- 3. VEK385 PLATFORM LAYOUT — change only if the board changes ----
readonly DT_ROOT="/sys/firmware/devicetree/base"
readonly ISP_COMPATIBLE="xlnx,visp-ss-lilo-1.0"
# ISP pad 2 supplies this picture size to the inference preprocess path.
# It is independent of the camera picture on ISP pad 1 for display.
readonly ISP_WIDTH=1920
readonly ISP_HEIGHT=1080
# Resolved by resolve_resolutions().
OUTPUT_WIDTH=3840
OUTPUT_HEIGHT=2160
CAMERA_WIDTH=1920
CAMERA_HEIGHT=1080
readonly CAMERA_FORMAT=BGR
readonly TENSOR_FORMAT=RGBx
readonly CAMERA_MEDIA_FORMAT=RBG888_1X24
readonly TENSOR_MEDIA_FORMAT=RGBA8888_1X32
# Per-camera tables in composition order, filled by select_cameras().
# Platform variants place the preprocess accelerators at different addresses
# (x1*4: b00a0000.preprocess_accel, x1*2*2: 800000b0000.preprocess_accel), and
# device node numbers follow probe order, so neither is hardcoded: each camera
# is found by its ISP entity name visp-isp-subdev-lilo.<ISP>.
SENSOR_IDS=()
SENSOR_TYPES=()
MEDIA_NODE_IDS=()
ISP_ENTITIES=()
PREPROCESS_ENTITIES=()
PREPROCESS_SUBDEVS=()
TENSOR_DEVICES=()
DISPLAY_DEVICES=()
NUM_CAMERAS=0
# Initialized cameras read back from /proc/vsi, keyed by ISP.
declare -A INIT_ID_OF_ISP=()
declare -A INIT_TYPE_OF_ISP=()
# Media topology keyed by ISP, from discover_topology().
declare -A TOPOLOGY_OF_ISP=()
readonly PREPROCESS_HELPER="/etc/vvas/examples/camera/compute_preprocess_params.sh"

# ---- 4. Helpers ----
log() {
  printf '[%s] %s\n' "$LOG_TAG" "$*"
}

die() {
  echo "ERROR: $*" >&2
  exit 2
}

usage() {
  cat <<EOF
Usage: $(basename "$0") --sensor ID[,ID...] [--camera-resolution=WxH] [--display-resolution=WxH] [--display-fps] [--dry-run]

Initializes the ${MODEL_NAME} camera preprocessing profile and runs one- to six-camera
VART-HW inference to a ${DISPLAY_RESOLUTION} DisplayPort output.

Options:
  --sensor ID[,ID...], --sensor=ID[,ID...], -s ID[,ID...]
                            Required. Select cameras by FMC camera channel ID.
                            May be repeated; the IDs add up.
                            Sensor types are fixed by camera_init.sh. Cameras
                            are composed in ascending sensor ID order: one
                            camera fills the display, two split it side by
                            side, three or four share a 2x2 grid, and five
                            or six use a 3x2 grid.
                            FMC IDs: 0,1,4,5,8,9 on 96716A; 2,3,6,7 on 9296A.
  --camera-resolution=WxH   ISP output picture per camera (default 1920x1080
                            for up to four cameras, 1280x720 for more;
                            overrides CAMERA_RESOLUTION)
  --display-resolution=WxH  Display mode (default ${DISPLAY_RESOLUTION};
                            overrides DISPLAY_RESOLUTION)
  --display-fps             Log per-camera FPS to the console (overrides DISPLAY_FPS)
  --err-det-verbosity=N     MIPI/D-PHY/VISP error detection verbosity level:
                              0 = silent (detection runs but no output)
                              1 = errors only (default; SOTSYNCERR, ECC_2bit,
                                  SLBF, WC_corrupt, IncorrectLanes, HS/ESC_ABORT,
                                  INIT_DONE failures)
                              2 = errors + warnings (SOTERR, CRC, ECC_1bit,
                                  CL_STATUS ERR_CONTROL, PKT_CNT skew, dead-link
                                  transients, VISP ISR)
                              3 = all registers every cycle (full diagnostic dump;
                                  bypasses fast path — use for debugging only)
                            Overrides ERR_DET_VERBOSITY environment variable
  --no-err-det              Disable MIPI error detection entirely
  --dry-run                 Print the gst-launch graph and exit; requires --sensor
  -h, --help                Show this help message

The camera picture must be a mode the camera supports and fit its tile (the
display divided by the grid vvas_xtilecompositor chooses); a smaller picture is
centred in its tile with black bars. The display connector must advertise the
display resolution.

Environment:
  FPS=N                    Override the sensor-based frame rate: 30 FPS when
                            all selected sensors are OX03F10, 25 FPS otherwise
  CAMERA_RESOLUTION=WxH     Same as --camera-resolution; the option overrides it
  DISPLAY_RESOLUTION=3840x2160
                            Same as --display-resolution; the option overrides it
  NUM_BUFFERS=0             Continuous run; set a positive bound for testing
  DISPLAY_FPS=1             Same as --display-fps; the option overrides the environment
  SKIP_CAMERA_PROFILE=1     Do not repeat media/control configuration
  DP_CONNECTOR_ID=46        DRM DisplayPort connector
  DP_PLANE_ID=34            DRM primary plane
  ERR_DET_VERBOSITY=1       Same as --err-det-verbosity; the flag overrides it
  ERR_DET_ENABLE=0          Same as --no-err-det; the flag overrides it
  ERR_DET_INTERVAL=1        Polling interval in seconds
  ERR_DET_GRACE=3           Initial delay before first poll (D-PHY init time)
EOF
}

parse_args() {
  local -a sensors=()
  local value
  while (( $# > 0 )); do
    case "$1" in
      -s|--sensor)
        if (( $# < 2 )) || [[ "$2" == -* ]]; then
          die "$1 needs one or more sensor IDs (use --sensor ID[,ID...])"
        fi
        sensors+=("$2")
        shift
        ;;
      --sensor=*) sensors+=("${1#--sensor=}") ;;
      -sensor) die "use --sensor (two dashes) or -s" ;;
      --cameras=*) die "--cameras was removed; select cameras with --sensor ID[,ID...] (see --help)" ;;
      --camera-resolution=*) CAMERA_RESOLUTION="${1#--camera-resolution=}" ;;
      --display-resolution=*) DISPLAY_RESOLUTION="${1#--display-resolution=}" ;;
      --display-fps) DISPLAY_FPS=1 ;;
      --err-det-verbosity=*) ERR_DET_VERBOSITY="${1#--err-det-verbosity=}" ;;
      --no-err-det) ERR_DET_ENABLE=0 ;;
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  for value in "${sensors[@]}"; do
    [[ "$value" =~ ^[0-9]+(,[0-9]+)*$ ]] ||
      die "--sensor requires numeric camera IDs as a comma-separated list (got '$value')"
  done
  (( ${#sensors[@]} > 0 )) ||
    die "--sensor is required: provide one or more camera IDs (for example --sensor 0,1,4,5); see --help"
  SENSOR_SELECTION="$(IFS=,; echo "${sensors[*]}")"
}

# ---- 5. Validation and preflight ----
# Parses WxH into PARSED_WIDTH and PARSED_HEIGHT. Base 10 stops a value such as
# 0800 being read as octal.
parse_resolution() {
  local name="$1"
  local value="$2"

  if ! [[ "$value" =~ ^([0-9]{1,5})x([0-9]{1,5})$ ]]; then
    echo "ERROR: ${name} must be WxH with at most 5 digits each (got $value)" >&2
    exit 2
  fi
  PARSED_WIDTH=$((10#${BASH_REMATCH[1]}))
  PARSED_HEIGHT=$((10#${BASH_REMATCH[2]}))
  if (( PARSED_WIDTH < 1 || PARSED_HEIGHT < 1 )); then
    echo "ERROR: ${name} must be positive (got $value)" >&2
    exit 2
  fi
}

resolve_resolutions() {
  parse_resolution DISPLAY_RESOLUTION/--display-resolution "$DISPLAY_RESOLUTION"
  OUTPUT_WIDTH="$PARSED_WIDTH"
  OUTPUT_HEIGHT="$PARSED_HEIGHT"
  if [[ -z "$CAMERA_RESOLUTION" ]]; then
    if (( NUM_CAMERAS > 4 )); then
      CAMERA_RESOLUTION=1280x720
    else
      CAMERA_RESOLUTION=1920x1080
    fi
  fi
  parse_resolution CAMERA_RESOLUTION/--camera-resolution "$CAMERA_RESOLUTION"
  CAMERA_WIDTH="$PARSED_WIDTH"
  CAMERA_HEIGHT="$PARSED_HEIGHT"
}

resolve_fps() {
  local type
  [[ -z "$FPS" ]] || return 0
  FPS=25
  for type in "${SENSOR_TYPES[@]}"; do
    [[ "${type,,}" == ox03f10 ]] || return 0
  done
  if (( ${#SENSOR_TYPES[@]} > 0 )); then
    FPS=30
  fi
}

dt_u32() {
  od -An -tu4 --endian=big "$1" | tr -d ' \n'
}

# Prints the ISP index of every camera ISP in the loaded device tree.
dt_isps() {
  local compat
  while IFS= read -r compat; do
    tr '\0' '\n' < "$compat" | grep -qx "$ISP_COMPATIBLE" || continue
    dt_u32 "${compat%/compatible}/isp_id"
    echo
  done < <(find "$DT_ROOT" -maxdepth 3 -name compatible 2>/dev/null) | sort -n
}

# Prints the value of one field ("sensor_id", "calib", ...) from a
# /proc/vsi/isp_subdevN configuration dump.
vsi_field() {
  awk -v key="$2" '
    { field = $1 }
    field == key && $2 == ":" { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }
  ' "$1"
}

# Fills INIT_ID_OF_ISP and INIT_TYPE_OF_ISP from the configuration camera_init.sh
# stored in /proc/vsi. The driver reports default sensor values for ISPs that
# were never configured, so only an ISP with a calibration file counts.
read_initialized_cameras() {
  local isp node
  for isp in $(dt_isps); do
    node="/proc/vsi/isp_subdev${isp}"
    [[ -r "$node" ]] || continue
    [[ -n "$(vsi_field "$node" calib)" ]] || continue
    INIT_ID_OF_ISP[$isp]="$(vsi_field "$node" sensor_id)"
    INIT_TYPE_OF_ISP[$isp]="$(vsi_field "$node" sensor)"
  done
}

# Reads `media-ctl --print-dot` output for one media node and prints
# "<isp index> <isp entity> <preprocess entity> <preprocess subdev N>
# <tensor video> <display video>". The tensor node is fed by preprocess pad 1
# and the display node by ISP pad 1. DOT enumeration avoids querying ISP pad
# formats, which can create sensor instances even during a dry run.
parse_media_topology() {
  awk '
    /\[label="/ {
      id = $1
      label = $0
      sub(/^.*\[label="/, "", label)
      sub(/", shape=.*$/, "", label)
      split(label, fields, /\\n/)
      entity = fields[1]
      sub(/^.* \| /, "", entity)
      node = fields[2]
      sub(/[ |"].*$/, "", node)
      names[id] = entity
      nodes[id] = node
      next
    }
    / -> / {
      destination = $3
      sub(/:.*/, "", destination)
      fed_by[$1] = destination
      next
    }
    END {
      for (id in names) {
        if (names[id] ~ /\.preprocess_accel$/) preprocess = id
        if (names[id] ~ /^visp-isp-subdev-lilo\.[0-9]+$/) isp = id
      }
      index_part = names[isp]
      sub(/^.*\./, "", index_part)
      subdev = nodes[preprocess]
      sub(/^\/dev\/v4l-subdev/, "", subdev)
      tensor = nodes[fed_by[preprocess ":port1"]]
      display = nodes[fed_by[isp ":port1"]]
      if (isp == "" || preprocess == "" || subdev !~ /^[0-9]+$/ ||
          tensor !~ /^\/dev\/video[0-9]+$/ ||
          display !~ /^\/dev\/video[0-9]+$/) exit 1
      print index_part, names[isp], names[preprocess], subdev, tensor, display
    }'
}

# Fills TOPOLOGY_OF_ISP with "<media> <isp entity> <preprocess entity>
# <subdev> <tensor video> <display video>" for every complete camera node.
discover_topology() {
  local node media topology isp rest
  command -v media-ctl >/dev/null 2>&1 || return 0
  for node in /dev/media*; do
    [[ -e "$node" ]] || continue
    media="${node#/dev/media}"
    topology="$(media-ctl -d "$node" --print-dot 2>/dev/null |
                parse_media_topology)" || continue
    read -r isp rest <<< "$topology"
    TOPOLOGY_OF_ISP[$isp]="$media $rest"
  done
}

# Fills the per-camera tables in ascending sensor ID order.
select_cameras() {
  local -A isp_of_id=() wanted=()
  local isp id entry topology media isp_entity preprocess subdev tensor display
  local -a ids=() requested=()

  for isp in "${!INIT_ID_OF_ISP[@]}"; do
    isp_of_id[${INIT_ID_OF_ISP[$isp]}]="$isp"
  done
  local initialized
  initialized="$(printf '%s\n' "${!isp_of_id[@]}" | sort -n | paste -sd' ')"

  [[ "$SENSOR_SELECTION" != *, && "$SENSOR_SELECTION" != ,* && "$SENSOR_SELECTION" != *,,* ]] ||
    die "empty entry in --sensor '$SENSOR_SELECTION'"
  IFS=',' read -r -a requested <<< "$SENSOR_SELECTION"
  for entry in "${requested[@]}"; do
    [[ "$entry" =~ ^[0-9]+$ ]] ||
      die "bad entry '$entry': the runner takes sensor IDs only; sensor types are set by camera_init.sh"
    id=$((10#$entry))
    [[ -z "${wanted[$id]:-}" ]] || die "sensor ID $id is listed more than once"
    wanted[$id]=1
    if [[ -z "${isp_of_id[$id]:-}" ]] && (( DRY_RUN == 0 || ${#isp_of_id[@]} > 0 )); then
      die "sensor ID $id is not initialized; initialized: ${initialized:-none} (run camera_init.sh first)"
    fi
  done
  ids=($(printf '%s\n' "${!wanted[@]}" | sort -n))

  if (( ${#ids[@]} > ${#INFER_CFGS[@]} )); then
    die "${#ids[@]} cameras selected; this example runs at most ${#INFER_CFGS[@]} (select some with --sensor)"
  fi

  for id in "${ids[@]}"; do
    isp="${isp_of_id[$id]:-}"
    if [[ -z "$isp" ]]; then
      # Off-board dry run: show the graph with placeholder capture devices.
      SENSOR_IDS+=("$id")
      SENSOR_TYPES+=("<type>")
      TENSOR_DEVICES+=("<sensor${id}-tensor-video>")
      DISPLAY_DEVICES+=("<sensor${id}-display-video>")
      continue
    fi
    topology="${TOPOLOGY_OF_ISP[$isp]:-}"
    if [[ -z "$topology" ]]; then
      echo "ERROR: no media node holds visp-isp-subdev-lilo.${isp} and its preprocess_accel (sensor ID $id)" >&2
      echo "ERROR: check media-ctl -d /dev/mediaN -p" >&2
      exit 1
    fi
    read -r media isp_entity preprocess subdev tensor display <<< "$topology"
    SENSOR_IDS+=("$id")
    SENSOR_TYPES+=("${INIT_TYPE_OF_ISP[$isp]}")
    MEDIA_NODE_IDS+=("$media")
    ISP_ENTITIES+=("$isp_entity")
    PREPROCESS_ENTITIES+=("$preprocess")
    PREPROCESS_SUBDEVS+=("$subdev")
    TENSOR_DEVICES+=("$tensor")
    DISPLAY_DEVICES+=("$display")
  done
  NUM_CAMERAS="${#SENSOR_IDS[@]}"
  INFER_CFGS=("${INFER_CFGS[@]:0:NUM_CAMERAS}")
}

discover_cameras() {
  log "Discovering initialized cameras and media topology"
  read_initialized_cameras
  discover_topology
  if (( ${#INIT_ID_OF_ISP[@]} == 0 && DRY_RUN != 0 )); then
    log "No initialized cameras found; dry run uses placeholder devices"
  fi
  select_cameras
  local i
  for i in "${!SENSOR_IDS[@]}"; do
    if [[ -n "${MEDIA_NODE_IDS[i]:-}" ]]; then
      log "Camera $((i + 1)): sensor ID ${SENSOR_IDS[i]} (${SENSOR_TYPES[i]}) media=/dev/media${MEDIA_NODE_IDS[i]} isp=${ISP_ENTITIES[i]} preprocess=${PREPROCESS_ENTITIES[i]} subdev=/dev/v4l-subdev${PREPROCESS_SUBDEVS[i]} tensor=${TENSOR_DEVICES[i]} display=${DISPLAY_DEVICES[i]} sink_${i}"
    fi
  done
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "ERROR: run as root" >&2
    exit 1
  fi
}

check_required_commands() {
  local cmd
  log "Checking required commands"
  for cmd in gst-launch-1.0 gst-inspect-1.0 media-ctl modetest \
                v4l2-ctl awk pgrep od; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "ERROR: required command not found: $cmd" >&2
      exit 1
    fi
    log "Found command: $cmd"
  done
}

check_required_files() {
  local path
  log "Checking required model, output, and preprocessing files"
  for path in "${INFER_CFGS[@]}" "$METACONVERT_CFG" \
              "$XCLBIN" "$PREPROCESS_HELPER"; do
    if [[ ! -e "$path" ]]; then
      echo "ERROR: required file is missing: $path" >&2
      exit 1
    fi
    log "Found file: $path"
  done
  if [[ ! -x "$PREPROCESS_HELPER" ]]; then
    echo "ERROR: required helper is not executable: $PREPROCESS_HELPER" >&2
    exit 1
  fi
  log "Preprocess helper is executable: $PREPROCESS_HELPER"
}

check_video_devices() {
  local media_id device
  log "Checking camera capture and media devices"
  for device in "${TENSOR_DEVICES[@]}" "${DISPLAY_DEVICES[@]}"; do
    if [[ ! -e "$device" ]]; then
      echo "ERROR: required device is missing: $device" >&2
      exit 1
    fi
    log "Found device: $device"
  done
  for media_id in "${MEDIA_NODE_IDS[@]}"; do
    device="/dev/media${media_id}"
    if [[ ! -e "$device" ]]; then
      echo "ERROR: required device is missing: $device" >&2
      exit 1
    fi
    log "Found device: $device"
  done
}

check_gst_plugins() {
  local plugin
  log "Checking required GStreamer plugins"
  local plugins=(v4l2src vvas_xinfer vvas_xmetaaffixer vvas_xmetaconvert
                  vvas_xoverlay vvas_xtilecompositor kmssink)
  if (( DISPLAY_FPS != 0 )); then
    plugins+=(perf)
  fi
  for plugin in "${plugins[@]}"; do
    if ! gst-inspect-1.0 "$plugin" >/dev/null 2>&1; then
      echo "ERROR: failed to load GStreamer plugin: $plugin" >&2
      exit 1
    fi
    log "Loaded plugin: $plugin"
  done
}

# Verify the installed compositor chooses its grid from the cameras before
# configuring the camera formats.
check_compositor_auto_grid() {
  if ! gst-inspect-1.0 vvas_xtilecompositor |
      awk '$1 == "rows" { rows=1 }
           $1 == "columns" { columns=1 }
           END { exit !(rows && columns) }'; then
    echo "ERROR: this runner requires the auto-grid vvas_xtilecompositor build (rows/columns properties)" >&2
    echo "ERROR: install the matching VVAS build before running this script" >&2
    exit 1
  fi
}

check_preprocess_controls() {
  local subdev
  for subdev in "${PREPROCESS_SUBDEVS[@]}"; do
    log "Checking preprocess_int8_out_ibits on /dev/v4l-subdev${subdev}"
    if ! v4l2-ctl -d "/dev/v4l-subdev${subdev}" --list-ctrls 2>/dev/null |
        awk '$1 == "preprocess_int8_out_ibits" { found=1 }
             END { exit !found }'; then
      echo "ERROR: /dev/v4l-subdev${subdev} lacks preprocess_int8_out_ibits" >&2
      echo "ERROR: target kernel must include the INT8 preprocess control patch" >&2
      exit 1
    fi
    log "Preprocess control available on /dev/v4l-subdev${subdev}"
  done
  log "All preprocess controls validated"
}

check_display_mode() {
  local display_mode="${OUTPUT_WIDTH}x${OUTPUT_HEIGHT}"
  log "Checking ${display_mode} mode on connector $DP_CONNECTOR_ID"
  if ! modetest -M "$DISPLAY_DRIVER" -c 2>/dev/null |
      awk -v target="$DP_CONNECTOR_ID" -v display_mode="$display_mode" '
        $1 == target { in_target=1; next }
        in_target && $0 ~ ("(^|[ \t])" display_mode "([ \t@]|$)") {
          found=1
        }
        in_target && $0 ~ /^[ \t]*[0-9]+[ \t]/ {
          in_target=0
        }
        END { exit !found }'; then
    echo "ERROR: DP connector $DP_CONNECTOR_ID does not advertise ${display_mode}" >&2
    exit 1
  fi
  log "Connector $DP_CONNECTOR_ID advertises ${display_mode}"
}

check_no_conflicting_pipeline() {
  if pgrep -f 'gst-launch-1.0|comp_4cam_concurrent' >/dev/null 2>&1; then
    echo "ERROR: another GStreamer/compositor process is running" >&2
    exit 1
  fi
  log "No conflicting GStreamer or compositor process found"
}

run_preflight() {
  check_required_commands
  check_required_files
  check_video_devices
  check_gst_plugins
  check_compositor_auto_grid
  check_preprocess_controls
  check_display_mode
  check_no_conflicting_pipeline
}

# ---- 6. Camera and runtime setup ----
setup_runtime_env() {
  unset LD_PRELOAD
  export LD_LIBRARY_PATH="/usr/lib/python3.12/site-packages/vart_ml/lib:/usr/lib/python3.12/site-packages/vart_x/lib:/usr/lib/python3.12/site-packages/voe/lib:/usr/lib/python3.12/site-packages/flexmlrt/lib:/usr/lib/python3.12/site-packages/onnxruntime/capi${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export XLNX_ENABLE_CACHE=0
  export XRT_ELF_FLOW=1
  export XRT_AIARM=true
  export GST_DEBUG="${GST_DEBUG:-1}"
  export GST_DEBUG_NO_COLOR="${GST_DEBUG_NO_COLOR:-1}"
  log "Using XCLBIN=$XCLBIN"
  log "Using inference configs: ${INFER_CFGS[*]}"
}

# Prints one pad's format (CODE/WxH[@num/den]) as the driver reports it.
get_pad_format() {
  local media="$1" entity="$2" pad="$3"
  media-ctl -d "/dev/media${media}" --get-v4l2 "\"${entity}\":${pad}" 2>/dev/null |
    sed -n 's/.*fmt:\([^ ]*\).*/\1/p'
}

# Prints the device tree node of camera ISP <index>.
isp_dt_node() {
  local compat
  while IFS= read -r compat; do
    tr '\0' '\n' < "$compat" | grep -qx "$ISP_COMPATIBLE" || continue
    [[ "$(dt_u32 "${compat%/compatible}/isp_id" 2>/dev/null)" == "$1" ]] || continue
    echo "${compat%/compatible}"
    return 0
  done < <(find "$DT_ROOT" -maxdepth 3 -name compatible 2>/dev/null)
}

# camera_init.sh only stores each camera's sensor settings. The ISP driver
# registers the sensor with the ISP firmware later, on the first access to one
# of the ISP's pad formats, so a sensor the firmware cannot drive is first seen
# here: every pad of that ISP reads back with a 0x0 size, and only the kernel
# log says why. Each further pad access retries the registration, and one that
# waits on an unresponsive sensor can block for minutes.
#
# Read ISP pad 0 to trigger the registration, and stop with the kernel's reason
# when it failed. Call this before any other access to the ISP's pads.
require_sensor_registered() {
  local media="$1" entity="$2" isp="${2##*.}"
  local since out fmt type node name dev="" rpu="" reason line printed=0
  local -a own=(-e "visp") isp_lines=() rpu_lines=()
  type="$(vsi_field "/proc/vsi/isp_subdev${isp}" sensor 2>/dev/null)" || type=""
  since="$(awk '{ print $1 }' /proc/uptime)"
  out="$(media-ctl -d "/dev/media${media}" --get-v4l2 "\"${entity}\":0" 2>&1)" || true
  fmt="$(sed -n 's/.*fmt:\([^] ]*\).*/\1/p' <<< "$out")"
  if [[ -z "$fmt" ]]; then
    echo "ERROR: ${entity} pad 0: cannot read the sensor input format: ${out:-no output from media-ctl}" >&2
    exit 1
  fi
  if [[ "$fmt" != */0x0* ]]; then
    return 0
  fi

  # Quote this ISP's driver lines first, then the mailbox lines of its RPU,
  # which can also concern the other ISP served by that RPU. Fall back to all
  # visp lines when the ISP is not found in the device tree.
  node="$(isp_dt_node "$isp")" || node=""
  if [[ -n "$node" ]]; then
    name="${node##*/}"
    dev="${name#*@}.${name%%@*}"
    own=(-e "${dev}:")
    rpu="$(dt_u32 "${node}/xlnx,rpu" 2>/dev/null)" || rpu=""
    [[ -z "$rpu" ]] || own+=(-e "visp_mbox_rpu_${rpu}:")
  fi
  reason="$(dmesg 2>/dev/null |
            awk -F '[][]' -v since="$since" '$2 + 0 >= since' |
            grep -F "${own[@]}" |
            grep -E 'register sensor .* Failed|isp_device_create|Creat Isp|Failed to get buffer data|Timeout waiting for APU ACK' |
            sed 's/^\[[^]]*\] *//' |
            awk '!seen[$0]++')" || reason=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ -n "$rpu" && "$line" == *"visp_mbox_rpu_${rpu}:"* ]]; then
      rpu_lines+=("$line")
    else
      isp_lines+=("$line")
    fi
  done <<< "$reason"
  echo "ERROR: ${entity}: the ISP driver could not register sensor ${type:-<unknown>} (pad 0 reports ${fmt})" >&2
  for line in ${isp_lines[@]+"${isp_lines[@]}"}; do
    (( printed < 6 )) || break
    echo "ERROR: kernel: ${line}" >&2
    printed=$((printed + 1))
  done
  for line in ${rpu_lines[@]+"${rpu_lines[@]}"}; do
    (( printed < 6 )) || break
    echo "ERROR: kernel (RPU ${rpu} mailbox, shared with its other ISP): ${line}" >&2
    printed=$((printed + 1))
  done
  if (( printed == 0 )); then
    echo "ERROR: check dmesg for visp sensor registration errors" >&2
  fi
  echo "ERROR: check that the ISP firmware supports sensor ${type:-<unknown>} and that the camera is connected;" >&2
  echo "ERROR: re-running camera_init.sh does not change this" >&2
  exit 1
}

# Set one subdev pad format and verify the driver applied it.
#
# media-ctl -V exits 0 even when the driver silently refuses part of a format.
# An ISP output pad in particular cannot run faster than ISP pad 0 is set to: a
# higher rate is accepted, discarded, and leaves the pad unchanged.
# Unverified, the requested value still reaches the GStreamer caps, so the
# pipeline declares a rate the frames do not have and the recording is
# mislabelled while every element reports success.
set_pad_format() {
  local media="$1" entity="$2" pad="$3" want="$4" got
  media-ctl -d "/dev/media${media}" -V "\"${entity}\":${pad} [fmt:${want} field:none]"
  got="$(get_pad_format "$media" "$entity" "$pad")"
  if [[ "$got" != "$want" ]]; then
    echo "ERROR: ${entity} pad ${pad}: requested ${want}, device reports ${got:-<unreadable>}" >&2
    echo "ERROR: media-ctl accepted the request without applying it." >&2
    exit 1
  fi
}

# ISP output pads cannot run faster than ISP pad 0 (the sensor Bayer input) is
# currently set to, and a run at a lower rate leaves pad 0 there. Raise pad 0 to
# FPS first, keeping the Bayer code and size the ISP firmware set from the
# sensor calibration. The firmware reloads that calibration when the camera is
# opened and can overwrite pad 0 meanwhile, so retry the pad 0 + pad 1 pair
# until pad 1 reads back the requested rate.
raise_isp_rate() {
  local media="$1" entity="$2" pad1_want="$3"
  local pad0_cur pad0_want pad1_got attempt
  pad0_cur="$(get_pad_format "$media" "$entity" 0)"
  if [[ "$pad0_cur" != */*x* ]]; then
    echo "ERROR: ${entity} pad 0: cannot read the sensor input format (got ${pad0_cur:-<unreadable>})" >&2
    exit 1
  fi
  pad0_want="${pad0_cur%%@*}@1/${FPS}"
  for attempt in 1 2 3 4 5; do
    media-ctl -d "/dev/media${media}" -V "\"${entity}\":0 [fmt:${pad0_want} field:none]" || true
    sleep 0.3
    media-ctl -d "/dev/media${media}" -V "\"${entity}\":1 [fmt:${pad1_want} field:none]" || true
    pad1_got="$(get_pad_format "$media" "$entity" 1)"
    if [[ "$pad1_got" == "$pad1_want" ]]; then
      (( attempt == 1 )) || log "${entity}: pad 1 reached ${FPS} FPS on attempt ${attempt}"
      return 0
    fi
    sleep 0.5
  done
  echo "ERROR: ${entity}: pad 1 did not reach ${FPS} FPS after ${attempt} attempts" >&2
  echo "ERROR: pad 0 reports $(get_pad_format "$media" "$entity" 0), wanted ${pad0_want}" >&2
  echo "ERROR: pad 1 reports ${pad1_got:-<unreadable>}, wanted ${pad1_want}" >&2
  echo "ERROR: FPS=${FPS} may be above what this sensor supports" >&2
  exit 1
}

configure_camera_profile() {
  local index media subdev

  log "Configuring ${MODEL_NAME} profile: ${CAMERA_WIDTH}x${CAMERA_HEIGHT} camera picture ${CAMERA_FORMAT} -> ${TENSOR_WIDTH}x${TENSOR_HEIGHT} ${TENSOR_FORMAT}"
  for index in "${!MEDIA_NODE_IDS[@]}"; do
    media="${MEDIA_NODE_IDS[$index]}"
    log "Camera $((index + 1)): media=/dev/media${media} isp=${ISP_ENTITIES[$index]}"
    log "Camera $((index + 1)): preprocess=${PREPROCESS_ENTITIES[$index]} subdev=/dev/v4l-subdev${PREPROCESS_SUBDEVS[$index]}"
    require_sensor_registered "$media" "${ISP_ENTITIES[$index]}"
    # pad 0 is the sensor Bayer input; its rate caps pads 1 and 2.
    raise_isp_rate "$media" "${ISP_ENTITIES[$index]}" \
      "${CAMERA_MEDIA_FORMAT}/${CAMERA_WIDTH}x${CAMERA_HEIGHT}@1/${FPS}"
    # Pad 2 and the preprocess input stay at ISP_WIDTH x ISP_HEIGHT because
    # the inference preprocess path is configured separately.
    set_pad_format "$media" "${ISP_ENTITIES[$index]}" 2 \
      "${CAMERA_MEDIA_FORMAT}/${ISP_WIDTH}x${ISP_HEIGHT}@1/${FPS}"
    set_pad_format "$media" "${PREPROCESS_ENTITIES[$index]}" 0 \
      "${CAMERA_MEDIA_FORMAT}/${ISP_WIDTH}x${ISP_HEIGHT}"
    set_pad_format "$media" "${PREPROCESS_ENTITIES[$index]}" 1 \
      "${TENSOR_MEDIA_FORMAT}/${TENSOR_WIDTH}x${TENSOR_HEIGHT}"

    subdev="${PREPROCESS_SUBDEVS[$index]}"
    "$PREPROCESS_HELPER" \
      --mean-r="$MEAN_R" \
      --mean-g="$MEAN_G" \
      --mean-b="$MEAN_B" \
      --scale-r="$SCALE_R" \
      --scale-g="$SCALE_G" \
      --scale-b="$SCALE_B" \
      --quant-scale-factor="$QUANT_SCALE_FACTOR" \
      --v4l-subdev="$subdev"
    log "Camera $((index + 1)): media and preprocessing commands completed"
  done
}

wait_cooldown() {
  if (( COOLDOWN_SECONDS > 0 )); then
    log "Waiting ${COOLDOWN_SECONDS}s after the previous camera teardown"
    sleep "$COOLDOWN_SECONDS"
  fi
}

# ---- 7. Error Detection ----
# Polls CSI-2 RX (PG232), D-PHY RX (PG202), and VISP interrupt counters to
# detect and report capture-path errors.  Bases are auto-discovered from the
# live device tree so error detection works on any design (address-independent).
#
# References:
#   PG232 ISR      https://docs.amd.com/r/en-US/pg232-mipi-csi2-rx/Interrupt-Status-Register
#   PG202 DL_STATUS https://docs.amd.com/r/en-US/pg202-mipi-dphy/DL_STATUS-Register
#   PG202 CL_STATUS https://docs.amd.com/r/en-US/pg202-mipi-dphy/CL_STATUS-Register
#   PG432 Interrupts https://docs.amd.com/r/1.0-English/pg432-versal-ai-edge-series-gen-2-isp/Interrupts

# CSI-2 RX ISR (0x24) bit masks — PG232 v6.0
# Classification validated against 10-iteration 6-camera stress test:
#   9/10 recovered; errors below classified by whether the pipeline can survive.
readonly CSI_ISR_OFF=0x24

# Fatal errors: unrecoverable — link is broken, core must be reset
readonly CSI_FATAL_MASK=$(( (1<<12) | (1<<11) | (1<<22) | (1<<21) | (1<<18) ))
#   bit 12  SOTSYNCERR       — SoT sync completely failed (must disable+re-enable core)
#   bit 11  ECC_2bit         — uncorrectable 2-bit header error (must disable+re-enable)
#   bit 22  WC_corrupt       — word count corrupted beyond ECC repair
#   bit 21  IncorrectLanes   — lane misconfiguration (design error)
#   bit 18  SLBF             — stream line-buffer full (data loss, clock/BW mismatch)

# Non-fatal warnings: link is degraded but pipeline typically recovers
readonly CSI_WARN_MASK=$(( (1<<13) | (1<<10) | (1<<9) | (1<<8) | (1<<27) | (1<<28) | (1<<20) | (1<<30) ))
#   bit 13  SOTERR           — SoT leader corrupted (soft error, reduced confidence)
#   bit 10  ECC_1bit         — corrected 1-bit header error (auto-corrected)
#   bit  9  CRC_err          — payload CRC mismatch (persistent on some links, pipeline survives)
#   bit  8  DataID_err       — unsupported data type in header
#   bit 27  PendingWrite     — internal FIFO underrun (non-continuous clock)
#   bit 28  YUV420_WC_err    — YUV420 word count mismatch
#   bit 20  SPFIFO_full      — short-packet FIFO full
#   bit 30  VCXFE            — VCX frame error

# D-PHY CL_STATUS (0x18) and DLn_STATUS (0x1C–0x28) — PG202 v4.3
readonly DPHY_CL_OFF=0x18
readonly DPHY_DL0_OFF=0x1C
readonly DPHY_DL1_OFF=0x20
readonly DPHY_DL2_OFF=0x24
readonly DPHY_DL3_OFF=0x28
# CL ERR_CONTROL: on continuous-clock D-PHY (no stopstate to clear it) this
# stays latched for the entire run.  Observed in 10/10 passing iterations.
# Downgraded from FATAL to WARN.
readonly DPHY_CL_ERR_MASK=$(( 1<<5 ))          # ERR_CONTROL
readonly DPHY_DL_ERR_MASK=$(( (1<<5) | (1<<4) ))  # ESC_ABORT | HS_ABORT
readonly DPHY_INIT_DONE_BIT=$(( 1<<3 ))
# PKT_CNT skew threshold: 16-bit rolling counters wrap at 65535, causing
# momentary 99% skew during wrap.  Use 50% to avoid false positives from
# counter wrap while still catching genuine deskew failures.
readonly DPHY_SKEW_THRESHOLD=50

# CSI-2 RX Core Status (0x10) and VC data-type registers
readonly CSI_CSR_OFF=0x10
readonly CSI_VC0_DT_OFF=0x64
readonly CSI_VC1_DT_OFF=0x6C

# Human-readable ISR bit names (indexed by bit position)
_csi_isr_bitname() {
  case "$1" in
    31) echo "FR";;              30) echo "VCXFE";;
    29) echo "SKEWCALCHS";;      28) echo "YUV420_WC";;
    27) echo "PendingWrite";;    22) echo "WC_corrupt";;
    21) echo "IncorrectLanes";;  20) echo "SPFIFO_full";;
    19) echo "SPFIFO_ne";;       18) echo "SLBF";;
    17) echo "STOP";;            14) echo "InvalidCodeHS";;
    13) echo "SOTERR";;          12) echo "SOTSYNCERR";;
    11) echo "ECC_2bit";;        10) echo "ECC_1bit";;
     9) echo "CRC_err";;          8) echo "DataID_err";;
     7) echo "VC3_fsync";;        6) echo "VC3_flvl";;
     5) echo "VC2_fsync";;        4) echo "VC2_flvl";;
     3) echo "VC1_fsync";;        2) echo "VC1_flvl";;
     1) echo "VC0_fsync";;        0) echo "VC0_flvl";;
     *) echo "bit${1}";;
  esac
}

_decode_isr_bits() {
  local val=$1 mask=$2 names="" bit
  for bit in 31 30 29 28 27 22 21 20 19 18 17 14 13 12 11 10 9 8 7 6 5 4 3 2 1 0; do
    if (( (val >> bit) & 1 && (mask >> bit) & 1 )); then
      names+="$(_csi_isr_bitname $bit),"
    fi
  done
  echo "${names%,}"
}

# Read a 32-bit register via /dev/mem.  Returns a decimal integer, or "0" on
# any failure.  devmem2 requires a hex address (0x...), so we format it here.
_read_reg() {
  local addr hex_addr val=""
  addr="$1"
  hex_addr="$(printf '0x%X' "$addr")"
  if command -v devmem2 >/dev/null 2>&1; then
    val="$(devmem2 "$hex_addr" w 2>/dev/null | awk '
      /0x[0-9a-fA-F]+$/ { val = $NF }
      END { if (val != "") print strtonum(val); else print 0 }
    ')" || true
  else
    val="$(dd if=/dev/mem bs=1 skip="$addr" count=4 2>/dev/null |
           od -A n -t u4 | awk '{print $1}')" || true
  fi
  echo "${val:-0}"
}

# Write a 32-bit value to a register via /dev/mem.
_write_reg() {
  local addr="$1" val="$2"
  local hex_addr hex_val
  hex_addr="$(printf '0x%X' "$addr")"
  hex_val="$(printf '0x%X' "$val")"
  if command -v devmem2 >/dev/null 2>&1; then
    devmem2 "$hex_addr" w "$hex_val" >/dev/null 2>&1 || true
  fi
}

# Reset all latched error/status registers so error detection starts from a
# clean baseline (W1C clear per PG232/PG202).
err_det_reset() {
  local idx csi_base phy_base link_name

  for idx in "${!MIPI_CSI_BASES[@]}"; do
    csi_base="${MIPI_CSI_BASES[$idx]}"
    phy_base="${MIPI_PHY_BASES[$idx]}"
    link_name="${MIPI_LINK_NAMES[$idx]}"

    _write_reg $(( csi_base + CSI_ISR_OFF )) 0xFFFFFFFF
    _write_reg $(( phy_base + DPHY_DL0_OFF )) 0x30
    _write_reg $(( phy_base + DPHY_DL1_OFF )) 0x30
    _write_reg $(( phy_base + DPHY_DL2_OFF )) 0x30
    _write_reg $(( phy_base + DPHY_DL3_OFF )) 0x30
  done
}

# Auto-discover CSI-2 RX + D-PHY base addresses from /proc/device-tree.
MIPI_CSI_BASES=()
MIPI_PHY_BASES=()
MIPI_LINK_NAMES=()

err_det_discover_links() {
  local i=0 rx_reg phy_reg csi_hex phy_hex csi_base phy_base
  local names=("LinkA" "LinkB" "LinkC" "LinkD" "LinkE" "LinkF")
  MIPI_CSI_BASES=(); MIPI_PHY_BASES=(); MIPI_LINK_NAMES=()

  while true; do
    rx_reg="$(compgen -G "/proc/device-tree/*/*csi2_rx_subsyst_${i}_rx@*/reg" | head -1)" || true
    phy_reg="$(compgen -G "/proc/device-tree/*/*csi2_rx_subsyst_${i}_phy@*/reg" | head -1)" || true
    [[ -z "$rx_reg" || -z "$phy_reg" ]] && break

    csi_hex="$(od -A n -t x1 -N 8 "$rx_reg" 2>/dev/null | tr -d ' \n')" || true
    phy_hex="$(od -A n -t x1 -N 8 "$phy_reg" 2>/dev/null | tr -d ' \n')" || true
    [[ -z "$csi_hex" || -z "$phy_hex" ]] && break

    csi_base=$(( 16#${csi_hex} )) || break
    phy_base=$(( 16#${phy_hex} )) || break

    MIPI_CSI_BASES+=("$csi_base")
    MIPI_PHY_BASES+=("$phy_base")
    MIPI_LINK_NAMES+=("${names[$i]:-Link${i}}")
    (( i++ )) || true
  done

  if (( ${#MIPI_CSI_BASES[@]} == 0 )); then
    log "[ERR-DET] ERROR: device-tree discovery found 0 MIPI links — error detection disabled"
    return
  fi
  local n
  for n in "${!MIPI_LINK_NAMES[@]}"; do
    log "[ERR-DET] ${MIPI_LINK_NAMES[$n]}: CSI=0x$(printf '%X' "${MIPI_CSI_BASES[$n]}") PHY=0x$(printf '%X' "${MIPI_PHY_BASES[$n]}")"
  done
}

# Collect VISP interrupt counts from /proc/interrupts.
_visp_irq_count() {
  local pattern="$1" val=""
  val="$(awk -v pat="$pattern" '$0 ~ pat {
    s=0; for(i=2;i<=NF;i++){if($i~/^[0-9]+$/){s+=$i}else{break}}; print s+0; exit
  }' /proc/interrupts 2>/dev/null)" || true
  echo "${val:-0}"
}

# Core polling function — fast path (verbosity 0–2) checks only ISR + VC DTs;
# full path (on error or verbosity 3) reads all CSI-2 RX, D-PHY, and VISP regs.
err_det_poll() {
  local idx csi_base phy_base link_name
  local isr vc0_dt vc1_dt

  if (( ERR_DET_VERBOSITY < 3 )); then
    local fast_ok=1
    for idx in "${!MIPI_CSI_BASES[@]}"; do
      csi_base="${MIPI_CSI_BASES[$idx]}"

      isr=$(_read_reg $(( csi_base + CSI_ISR_OFF )) )
      : "${isr:=0}"

      if (( isr & (CSI_FATAL_MASK | CSI_WARN_MASK) )); then
        fast_ok=0; break
      fi

      vc0_dt=$(_read_reg $(( csi_base + CSI_VC0_DT_OFF )) )
      vc1_dt=$(_read_reg $(( csi_base + CSI_VC1_DT_OFF )) )
      : "${vc0_dt:=0}" "${vc1_dt:=0}"

      if (( (vc0_dt & 0x3F) == 0 || (vc1_dt & 0x3F) == 0 )); then
        fast_ok=0; break
      fi
    done

    if (( fast_ok )); then
      return 0
    fi
  fi

  local csr cl_status dl0 dl1 dl2 dl3
  local fatal_bits warn_bits
  local pkt0 pkt1 pkt2 pkt3 max_pkt min_pkt skew_pct
  local has_fatal=0 has_warn=0

  for idx in "${!MIPI_CSI_BASES[@]}"; do
    csi_base="${MIPI_CSI_BASES[$idx]}"
    phy_base="${MIPI_PHY_BASES[$idx]}"
    link_name="${MIPI_LINK_NAMES[$idx]}"

    isr=$(_read_reg $(( csi_base + CSI_ISR_OFF )) )
    csr=$(_read_reg $(( csi_base + CSI_CSR_OFF )) )
    vc0_dt=$(_read_reg $(( csi_base + CSI_VC0_DT_OFF )) )
    vc1_dt=$(_read_reg $(( csi_base + CSI_VC1_DT_OFF )) )

    cl_status=$(_read_reg $(( phy_base + DPHY_CL_OFF )) )
    dl0=$(_read_reg $(( phy_base + DPHY_DL0_OFF )) )
    dl1=$(_read_reg $(( phy_base + DPHY_DL1_OFF )) )
    dl2=$(_read_reg $(( phy_base + DPHY_DL2_OFF )) )
    dl3=$(_read_reg $(( phy_base + DPHY_DL3_OFF )) )

    : "${isr:=0}" "${csr:=0}" "${vc0_dt:=0}" "${vc1_dt:=0}"
    : "${cl_status:=0}" "${dl0:=0}" "${dl1:=0}" "${dl2:=0}" "${dl3:=0}"

    vc0_dt=$(( vc0_dt & 0x3F ))
    vc1_dt=$(( vc1_dt & 0x3F ))

    fatal_bits=$(( isr & CSI_FATAL_MASK ))

    if (( fatal_bits != 0 )); then
      (( ERR_DET_VERBOSITY >= 1 )) &&
        log "[ERR-DET] FATAL ${link_name}: CSI ISR=0x$(printf '%08X' "$isr") [$(_decode_isr_bits "$fatal_bits" "$CSI_FATAL_MASK")]"
      has_fatal=1
    fi

    if (( ! (cl_status & DPHY_INIT_DONE_BIT) )); then
      (( ERR_DET_VERBOSITY >= 1 )) &&
        log "[ERR-DET] FATAL ${link_name}: D-PHY clock lane INIT_DONE=0 — PHY not initialized"
      has_fatal=1
    fi

    local lane_idx=0
    for dl_val in $dl0 $dl1 $dl2 $dl3; do
      if (( dl_val & DPHY_DL_ERR_MASK )); then
        local dl_errs=""
        (( dl_val & (1<<5) )) && dl_errs+="ESC_ABORT,"
        (( dl_val & (1<<4) )) && dl_errs+="HS_ABORT,"
        (( ERR_DET_VERBOSITY >= 1 )) &&
          log "[ERR-DET] FATAL ${link_name}: D-PHY DL${lane_idx}_STATUS=0x$(printf '%08X' "$dl_val") — ${dl_errs%,}"
        has_fatal=1
      fi
      if (( ! (dl_val & DPHY_INIT_DONE_BIT) )); then
        (( ERR_DET_VERBOSITY >= 1 )) &&
          log "[ERR-DET] FATAL ${link_name}: D-PHY DL${lane_idx} INIT_DONE=0 — lane not initialized"
        has_fatal=1
      fi
      (( lane_idx++ )) || true
    done

    warn_bits=$(( isr & CSI_WARN_MASK ))

    if (( vc0_dt == 0 && vc1_dt == 0 )); then
      (( ERR_DET_VERBOSITY >= 2 )) &&
        log "[ERR-DET] WARN  ${link_name}: dead link — VC0_DT=0x00 VC1_DT=0x00 (no valid packets)"
      has_warn=1
    fi

    if (( cl_status & DPHY_CL_ERR_MASK )); then
      (( ERR_DET_VERBOSITY >= 2 )) &&
        log "[ERR-DET] WARN  ${link_name}: D-PHY CL_STATUS=0x$(printf '%08X' "$cl_status") — clock lane ERR_CONTROL (persistent with continuous clock)"
      has_warn=1
    fi

    pkt0=$(( (dl0 >> 16) & 0xFFFF ))
    pkt1=$(( (dl1 >> 16) & 0xFFFF ))
    pkt2=$(( (dl2 >> 16) & 0xFFFF ))
    pkt3=$(( (dl3 >> 16) & 0xFFFF ))
    max_pkt=$pkt0; for v in $pkt1 $pkt2 $pkt3; do (( v > max_pkt )) && max_pkt=$v; done
    min_pkt=$pkt0; for v in $pkt1 $pkt2 $pkt3; do (( v < min_pkt )) && min_pkt=$v; done
    if (( max_pkt > 0 )); then
      skew_pct=$(( (max_pkt - min_pkt) * 100 / max_pkt ))
    else
      skew_pct=0
    fi
    if (( skew_pct > DPHY_SKEW_THRESHOLD )); then
      (( ERR_DET_VERBOSITY >= 2 )) &&
        log "[ERR-DET] WARN  ${link_name}: D-PHY lane PKT_CNT skew ${skew_pct}% (DL0=$pkt0 DL1=$pkt1 DL2=$pkt2 DL3=$pkt3) — possible deskew issue or counter wrap"
      has_warn=1
    fi

    warn_bits=$(( isr & CSI_WARN_MASK ))
    if (( warn_bits != 0 )); then
      (( ERR_DET_VERBOSITY >= 2 )) &&
        log "[ERR-DET] WARN  ${link_name}: CSI ISR=0x$(printf '%08X' "$isr") [$(_decode_isr_bits "$warn_bits" "$CSI_WARN_MASK")]"
      has_warn=1
    fi

    if (( (vc0_dt == 0) != (vc1_dt == 0) )); then
      (( ERR_DET_VERBOSITY >= 2 )) &&
        log "[ERR-DET] WARN  ${link_name}: partial link — VC0_DT=0x$(printf '%02X' "$vc0_dt") VC1_DT=0x$(printf '%02X' "$vc1_dt")"
      has_warn=1
    fi

    if (( ERR_DET_VERBOSITY >= 3 )); then
      local line_cnt=$(( (csr >> 16) & 0xFFFF ))
      log "[ERR-DET] INFO  ${link_name}: CSI CSR=0x$(printf '%08X' "$csr") line_cnt=$line_cnt ISR=0x$(printf '%08X' "$isr") VC0_DT=0x$(printf '%02X' "$vc0_dt") VC1_DT=0x$(printf '%02X' "$vc1_dt")"
      log "[ERR-DET] INFO  ${link_name}: D-PHY CL=0x$(printf '%08X' "$cl_status") DL0=0x$(printf '%08X' "$dl0") DL1=0x$(printf '%08X' "$dl1") DL2=0x$(printf '%08X' "$dl2") DL3=0x$(printf '%08X' "$dl3")"
      log "[ERR-DET] INFO  ${link_name}: D-PHY PKT_CNT DL0=$pkt0 DL1=$pkt1 DL2=$pkt2 DL3=$pkt3 skew=${skew_pct}%"
    fi
  done

  local visp_fusa visp_isp visp_isr visp_xmpu
  visp_fusa=$(_visp_irq_count "fusa_irq")
  visp_isp=$(_visp_irq_count "isp_irq")
  visp_isr=$(_visp_irq_count "isp_isr_irq")
  visp_xmpu=$(_visp_irq_count "xmpu_interrupt")

  if (( visp_xmpu > 0 )); then
    (( ERR_DET_VERBOSITY >= 1 )) &&
      log "[ERR-DET] FATAL VISP: XMPU protection violation (irq_count=$visp_xmpu)"
    has_fatal=1
  fi
  if (( visp_fusa > 0 )); then
    (( ERR_DET_VERBOSITY >= 1 )) &&
      log "[ERR-DET] FATAL VISP: FuSa (functional safety) error (irq_count=$visp_fusa)"
    has_fatal=1
  fi
  if (( visp_isr > 0 )); then
    (( ERR_DET_VERBOSITY >= 2 )) &&
      log "[ERR-DET] WARN  VISP: ISP interconnect interrupt (irq_count=$visp_isr)"
    has_warn=1
  fi
  if (( ERR_DET_VERBOSITY >= 3 )); then
    log "[ERR-DET] INFO  VISP: fusa=$visp_fusa isp=$visp_isp isr=$visp_isr xmpu=$visp_xmpu"
  fi

  if (( has_fatal || has_warn )); then
    err_det_reset
  fi

  if (( has_fatal )); then return 2; fi
  if (( has_warn ));  then return 1; fi
  return 0
}

# Background error detection loop
_err_det_loop() {
  local interval="$1"
  local verbosity="$2"

  local grace="${ERR_DET_GRACE:-3}"
  log "[ERR-DET] Background error detection started (grace=${grace}s, interval=${interval}s, verbosity=${verbosity})"
  sleep "$grace"

  while true; do
    err_det_poll || true
    sleep "$interval"
  done
}

err_det_start() {
  if (( ERR_DET_ENABLE != 1 )); then
    log "[ERR-DET] Error detection disabled (ERR_DET_ENABLE=$ERR_DET_ENABLE)"
    return 0
  fi

  err_det_discover_links

  if (( ${#MIPI_CSI_BASES[@]} == 0 )); then
    log "[ERR-DET] No MIPI links discovered — error detection not started"
    return 0
  fi

  # Monitor only the links that carry the selected cameras. Each ISP pair is wired to one
  # CSI-2 RX in device-tree order (ISP 0/1 -> link 0 = MIPI1, 2/3 -> link 1 = MIPI3,
  # 4/5 -> link 2 = MIPI5), so link = ISP index / 2.
  local -A want=()
  local ent idx sel_csi=() sel_phy=() sel_name=()
  for ent in "${ISP_ENTITIES[@]}"; do
    [[ "$ent" =~ \.([0-9]+)$ ]] && want[$(( BASH_REMATCH[1] / 2 ))]=1
  done
  if (( ${#want[@]} > 0 && ${#want[@]} < ${#MIPI_CSI_BASES[@]} )); then
    for idx in "${!MIPI_CSI_BASES[@]}"; do
      [[ -n "${want[$idx]:-}" ]] || continue
      sel_csi+=("${MIPI_CSI_BASES[$idx]}"); sel_phy+=("${MIPI_PHY_BASES[$idx]}"); sel_name+=("${MIPI_LINK_NAMES[$idx]}")
    done
    log "[ERR-DET] ${NUM_CAMERAS} camera(s) active — monitoring ${#sel_csi[@]} of ${#MIPI_CSI_BASES[@]} link(s): ${sel_name[*]}"
    MIPI_CSI_BASES=("${sel_csi[@]}")
    MIPI_PHY_BASES=("${sel_phy[@]}")
    MIPI_LINK_NAMES=("${sel_name[@]}")
  fi

  err_det_reset

  _err_det_loop "$ERR_DET_INTERVAL" "$ERR_DET_VERBOSITY" &
  ERR_DET_PID=$!
  log "[ERR-DET] Error detection PID=$ERR_DET_PID polling ${#MIPI_CSI_BASES[@]} link(s) every ${ERR_DET_INTERVAL}s"
}

err_det_stop() {
  if [[ -n "$ERR_DET_PID" ]] && kill -0 "$ERR_DET_PID" 2>/dev/null; then
    log "[ERR-DET] Stopping error detection PID=$ERR_DET_PID"
    kill "$ERR_DET_PID" 2>/dev/null || true
    wait "$ERR_DET_PID" 2>/dev/null || true
    ERR_DET_PID=""
  fi
}

# ---- 8. Pipeline — edit here to change the GStreamer graph ----
# vvas_xtilecompositor chooses its grid from the sink pads linked before the
# pipeline starts (1 -> 1x1, 2 -> 2x1, 3-4 -> 2x2, 5-6 -> 3x2 columns x rows).
# It splits the output into equal row-major tiles. Camera N (in ascending
# sensor ID order) feeds sink_N. The compositor centres each camera picture in
# its tile. A tile without a sink pad (the fourth with three cameras, or the
# sixth with five) is never written.
append_queue() {
  gst_args+=(
    ! queue max-size-buffers="$QUEUE_BUFFERS" max-size-bytes=0 max-size-time=0
  )
}

append_live_camera_branch() {
  local index="$1"
  local tensor_dev="${TENSOR_DEVICES[index]}"
  local display_dev="${DISPLAY_DEVICES[index]}"
  local ma="ma${index}"

  gst_args+=(
    v4l2src device="$tensor_dev" io-mode=dmabuf-import
  )
  gst_args+=("${SOURCE_LIMIT[@]}")
  gst_args+=(
    ! video/x-raw,format="$TENSOR_FORMAT",width="$TENSOR_WIDTH",height="$TENSOR_HEIGHT",framerate="${FPS}/1"
    ! vvas_xinfer name="infer${index}" config-file="${INFER_CFGS[index]}"
  )
  append_queue
  gst_args+=(
    ! "${ma}.sink_master"
    "${ma}.src_master" ! fakesink async=false
    v4l2src device="$display_dev" io-mode=dmabuf-import
  )
  gst_args+=("${SOURCE_LIMIT[@]}")
  gst_args+=(
    ! video/x-raw,format="$CAMERA_FORMAT",width="$CAMERA_WIDTH",height="$CAMERA_HEIGHT",framerate="${FPS}/1"
  )
  append_queue
  gst_args+=(
    ! "${ma}.sink_slave_0"
    "${ma}.src_slave_0"
  )
  append_queue
  gst_args+=(
    ! vvas_xmetaconvert config-location="$METACONVERT_CFG"
  )
  append_queue
  if (( DISPLAY_FPS != 0 )); then
    gst_args+=(
      ! perf name="CAM${SENSOR_IDS[index]}"
    )
  fi
  gst_args+=(
    ! "comp.sink_${index}"
  )
}

build_pipeline() {
  local index
  SOURCE_LIMIT=()
  if (( NUM_BUFFERS > 0 )); then
    SOURCE_LIMIT=("num-buffers=${NUM_BUFFERS}")
    log "Starting bounded ${MODEL_NAME} run: ${NUM_BUFFERS} buffers per source"
  else
    log "Starting continuous ${NUM_CAMERAS}-camera ${MODEL_NAME} run; Ctrl+C sends EOS"
  fi

  gst_args=(
    gst-launch-1.0 -e
    vvas_xtilecompositor name=comp probe-downstream-layout=true
      xclbin-location="$XCLBIN"
      ! video/x-raw,format="$CAMERA_FORMAT",width="$OUTPUT_WIDTH",height="$OUTPUT_HEIGHT",framerate="${FPS}/1"
      ! vvas_xoverlay
      ! kmssink driver-name="$DISPLAY_DRIVER"
          connector-id="$DP_CONNECTOR_ID" plane-id="$DP_PLANE_ID"
          force-modesetting=true restore-crtc=false
          show-preroll-frame=false sync=false
  )

  for ((index = 0; index < NUM_CAMERAS; index++)); do
    gst_args+=(vvas_xmetaaffixer name="ma${index}" sync=true timeout=-1)
  done
  for ((index = 0; index < NUM_CAMERAS; index++)); do
    append_live_camera_branch "$index"
  done
}

# ---- 9. Entry point ----
cleanup() {
  err_det_stop
}

main() {
  parse_args "$@"
  discover_cameras
  resolve_fps
  resolve_resolutions
  if (( DRY_RUN != 0 )); then
    build_pipeline
    log "Dry-run ${NUM_CAMERAS} camera(s), sensor IDs ${SENSOR_IDS[*]}:"
    printf '%s\n' "${gst_args[*]}"
    return 0
  fi
  require_root
  log "Starting ${MODEL_NAME} pipeline (sensor IDs ${SENSOR_IDS[*]}, camera=${CAMERA_WIDTH}x${CAMERA_HEIGHT}, tensor=${TENSOR_WIDTH}x${TENSOR_HEIGHT}, output=${OUTPUT_WIDTH}x${OUTPUT_HEIGHT}, requested fps=$FPS)"
  log "Runtime settings: buffers=$NUM_BUFFERS queue-buffers=$QUEUE_BUFFERS cooldown=${COOLDOWN_SECONDS}s"
  log "Display settings: driver=$DISPLAY_DRIVER connector=$DP_CONNECTOR_ID plane=$DP_PLANE_ID"
  run_preflight
  setup_runtime_env
  if (( SKIP_CAMERA_PROFILE == 0 )); then
    configure_camera_profile
  else
    log "Skipping camera profile because SKIP_CAMERA_PROFILE=$SKIP_CAMERA_PROFILE"
  fi

  trap cleanup EXIT INT TERM

  wait_cooldown
  err_det_start
  build_pipeline
  log "Launching composed output: ${OUTPUT_WIDTH}x${OUTPUT_HEIGHT} DisplayPort via $DISPLAY_DRIVER ($NUM_CAMERAS camera(s))"
  local rc=0
  "${gst_args[@]}" || rc=$?

  err_det_stop
  log "gst-launch exited with status $rc"
  return $rc
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
