#!/bin/bash
########################################################################
# Copyright (C) 2026 Advanced Micro Devices, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
########################################################################
#
# N MIPI cameras encoded CONCURRENTLY with the VCU2 hardware encoder, one file
# per camera, each with YOLOX-M detections drawn into the picture.
#
#   per camera:  v4l2src (preprocess tensor) -> vvas_xinfer -\
#                                                             vvas_xmetaaffixer
#                v4l2src (ISP pad 1, BGR) -------------------/
#                -> vvas_xmetaconvert -> vvas_xoverlay -> videoconvert (NV12)
#                -> omxh26Xenc -> h26Xparse -> matroskamux
#                -> <output-dir>/vcu_camN.mkv
#                                  (vcu_sensorN.mkv when selected by --sensor)
#
# --codec selects H.265 (default) or H.264; both are carried in Matroska, which
# holds either codec. Only the encoder and parser elements change.
#
# TWO STREAMS PER CAMERA
#
# Inference does NOT run on the picture being encoded. The ISP emits a second,
# model-sized stream from pad 2 through the preprocess accelerator, which
# resizes and normalizes it in hardware. vvas_xinfer consumes that tensor; the
# detections are then scaled back onto the full-size picture by
# vvas_xmetaaffixer, which takes the tensor branch as its master and the
# picture as its slave. The master branch ends in a fakesink: only its metadata
# is wanted.
#
# The split is what makes several cameras viable: the resize and normalize
# happen in ISP hardware rather than in vvas_xinfer, and each camera gets its
# own four AIE columns.
#
# Unlike the inference examples, the cameras stay independent all the way to
# disk: N pipelines, N files, no compositor, no display and no xclbin.
#
# ONE PROCESS PER CAMERA, DELIBERATELY
#
# Each camera gets its own gst-launch, so one camera failing does not stop
# the others and the per-camera summary attributes the failure.
#
# Because the pipelines are independent, their stdout would interleave into
# unreadable mush. Each one is therefore redirected to its own log beside its
# output file, and this script prints a per-camera summary at the end. On
# failure it prints the tail of that camera's log, so the useful part is not
# buried.
#
# FORMAT
#
# Capture is BGR and is not selectable: vvas_xoverlay has to draw into the
# frame before the encoder sees it, and it does not accept NV16. BGR also keeps
# ISP pad 1 on the same RBG888_1X24 the inference path needs on pad 2, so one
# media-bus format covers the whole graph.
#
# The encoder needs 4:2:0, so one CPU videoconvert per camera sits after the
# overlay -- after, so the conversion carries pixels rather than metadata.
#
# NV12 cannot be captured: the ISP does not emit 4:2:0 and the frame buffer
# writer does not chroma-resample.
#
# PRE-REQUISITE
#
# camera_init.sh must have run once since boot. This script encodes only
# cameras that camera_init.sh has already initialized; it sets media pad
# formats and the preprocess normalization parameters, but does not initialize
# sensors or start isp_media_server.
#
# The VVAS runtime and the compiled YOLOX-M model under /etc/vai/models are
# also required, along with one infer config per camera position.
#
# EXAMPLES
#   # defaults: first four initialized cameras, 300 frames each, into /tmp
#   ./camera_run_yoloxm_encode.sh
#
#   # six cameras
#   ./camera_run_yoloxm_encode.sh --cameras=6
#
#   # exactly these cameras, by FMC camera channel ID
#   ./camera_run_yoloxm_encode.sh --sensor 4,5,8
#
#   # a longer recording -- 1500 frames is a minute per camera at 25 fps
#   ./camera_run_yoloxm_encode.sh --num-buffers=1500
#
#   # elsewhere on disk, higher bitrate, per-camera FPS logged
#   ./camera_run_yoloxm_encode.sh --output-dir=/run/media/sda1 --bitrate=20000 --display-fps
#
#   # H.264 instead of the default H.265
#   ./camera_run_yoloxm_encode.sh --codec=h264
#
#   # show the graphs without touching a camera
#   ./camera_run_yoloxm_encode.sh --cameras=6 --dry-run
#
# Every run is bounded by --num-buffers; there is no unbounded mode.
#
# Ctrl+C is still the documented way to stop one early. It reaches every
# pipeline, each flushes EOS, and every file stays playable. A run stopped that
# way is a completion, not a failure. Killing with SIGKILL leaves unplayable
# files.
#

set -euo pipefail

# Stopping cleanly. gst-launch-1.0 -e turns SIGINT into EOS, so the matroska
# trailer is written and the file stays playable. A SECOND SIGINT is treated as
# "stop now" and truncates it, so each pipeline must receive exactly one.
#
# Guaranteeing "exactly one" is why launch_all() runs under `set -m`: every
# pipeline gets its OWN process group, so a terminal Ctrl+C -- which goes to
# the terminal's foreground process group -- cannot reach them. This script is
# then the single source of their stop signal and forwards it once, from the
# handler itself. No guessing from the outside about whether a child already
# got a signal, and no dependence on a signal happening to interrupt a wait.
#
# SIGHUP is included: dropping an ssh session is the most likely way a long
# recording is interrupted, and without it every file is lost unfinalised.
INTERRUPTED=0
STOP_SENT=0
STOP_INDEX=0
STOP_WATCHDOG=""
# Seconds to wait after EOS before escalating to SIGKILL, so one wedged
# pipeline cannot hang the run for ever.
STOP_TIMEOUT="${STOP_TIMEOUT:-20}"

# Phase 1 -- before any pipeline exists. Nothing to keep playable, nothing to
# wait for, so just leave.
on_interrupt_setup() {
  echo "Interrupted during setup; no pipelines were started" >&2
  exit 130
}

# Phase 2 -- pipelines are running. Forward EOS once, then let wait_all()
# collect them.
on_interrupt() {
  INTERRUPTED=1
  stop_pipelines
}

on_sigpipe() {
  INTERRUPTED=1
  stop_pipelines
  exit 141
}

# Safety net: if the script leaves for any reason we did not plan for -- an
# unset variable, errexit, an untrapped signal -- the pipelines must not be
# left running. Orphans keep the capture nodes and the encoder busy and make
# every later run fail its conflicting-pipeline check.
on_exit() {
  local pid
  for pid in "${CAM_PIDS[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then
      # Pipelines are still up as the script leaves, so this is an exit we did
      # not plan for. Ask for EOS, then leave the escalation timer running
      # rather than block here: it is a separate process, it outlives us, and
      # it SIGKILLs whatever has not gone after the grace period.
      stop_pipelines
      return 0
    fi
  done
  # Normal path: everything was already collected by wait_all().
  cancel_stop_watchdog
  err_det_stop
  return 0
}

trap on_interrupt_setup INT TERM HUP

# ---- 1. RUNTIME OPTIONS — override from the environment ----
# Which cameras to encode. Either a count ("4" = cameras 1..4) or an explicit
# list ("1,3,4"). Resolved into CAMERA_LIST by validate_settings().
CAMERAS="${CAMERAS:-4}"
CAMERA_RESOLUTION="${CAMERA_RESOLUTION:-1920x1080}"
DRY_RUN="${DRY_RUN:-0}"
# Named to match the inference runners; NUM_FRAMES is still honoured. Unlike
# them, this defaults to a bounded run rather than to zero.
NUM_BUFFERS="${NUM_BUFFERS:-${NUM_FRAMES:-300}}"
QUEUE_BUFFERS="${QUEUE_BUFFERS:-5}"
FPS="${FPS:-25}"
SKIP_CAMERA_PROFILE="${SKIP_CAMERA_PROFILE:-0}"
# Named to match the inference runners. SHOW_FPS is still honoured so existing
# invocations keep working.
DISPLAY_FPS="${DISPLAY_FPS:-${SHOW_FPS:-0}}"
# One file per camera: ${OUTPUT_DIR}/${OUTPUT_PREFIX}<N>.mkv
#
# The default prefix depends on how the cameras were selected: vcu_cam<pos>
# for --cameras, vcu_sensor<id> for --sensor. They are deliberately different
# words, because the numbers overlap but mean different things -- vcu_cam4 is
# the 4th initialized camera, vcu_sensor4 is sensor ID 4, and on a board that
# comes up 0,1,4,5 those are not the same camera. A prefix set in the
# environment always wins over both.
OUTPUT_DIR="${OUTPUT_DIR:-/tmp}"
OUTPUT_PREFIX_EXPLICIT=0
[[ -n "${OUTPUT_PREFIX:-}" ]] && OUTPUT_PREFIX_EXPLICIT=1
OUTPUT_PREFIX="${OUTPUT_PREFIX:-vcu_cam}"
SENSOR_OUTPUT_PREFIX="vcu_sensor"
ENCODE_BITRATE="${ENCODE_BITRATE:-10000}"
CONVERT_THREADS="${CONVERT_THREADS:-4}"
# LEAKY=0 (default) applies backpressure, so a bounded run encodes exactly
# NUM_BUFFERS per camera and output sizes are reproducible. LEAKY=1 lets each
# encoder queue drop old frames under load, which keeps a live pipeline from
# stalling but makes frame counts -- and sizes -- vary, and hides an overload.
LEAKY="${LEAKY:-0}"
# v4l2src io-mode for the picture capture. "auto" resolves to mmap, which is
# the only mode that negotiates here: dmabuf-import needs a downstream element
# exporting a dmabuf pool, and the picture runs into vvas_xmetaaffixer and
# videoconvert, both software.
#
# The tensor capture is always dmabuf-import -- it feeds vvas_xinfer directly.
IO_MODE="${IO_MODE:-auto}"
# vvas_xmetaaffixer timeout in milliseconds, for a slave buffer waiting on its
# master. Must stay finite: -1 disables it, and a starved affixer then blocks
# for ever, so the pipeline never reaches EOS and cannot be drained.
#
# Raise it if frames are legitimately slow to arrive, e.g. with GST_DEBUG
# raised, which the element's own documentation calls out.
METAAFFIXER_TIMEOUT="${METAAFFIXER_TIMEOUT:-2000}"

# ---- MIPI link error detection ----
# ERR_DET_ENABLE    : 1=enable the background link poller, 0=disable (default 1)
# ERR_DET_INTERVAL  : polling interval in seconds (default 1)
# ERR_DET_VERBOSITY : 0=silent, 1=errors only, 2=errors+warnings, 3=all (default 1)
# ERR_DET_GRACE     : delay before the first poll, to let D-PHY init and the
#                     link lock settle (default 3)
ERR_DET_ENABLE="${ERR_DET_ENABLE:-1}"
ERR_DET_INTERVAL="${ERR_DET_INTERVAL:-1}"
ERR_DET_VERBOSITY="${ERR_DET_VERBOSITY:-1}"
ERR_DET_GRACE="${ERR_DET_GRACE:-3}"
ERR_DET_PID=""

# ---- 2. VEK385 PLATFORM LAYOUT — change only if the board changes ----
# The maximum this script accepts, not what any given board has wired up.
# The request is validated against the cameras actually discovered, so asking
# for more fails with a count rather than being silently clamped.
readonly MAX_SUPPORTED_CAMERAS=6
readonly ISP_WIDTH=1920
readonly ISP_HEIGHT=1080
CAMERA_WIDTH=1920
CAMERA_HEIGHT=1080
# ISP pad 2 and the preprocess input carry the INFERENCE path. They must stay
# mutually consistent at the sensor-native RGB format: a mismatch across an
# enabled link fails media_pipeline_start() validation, which surfaces only as
# "STREAMON 32 (Broken pipe)" from v4l2src. Do not retarget pad 2.
readonly ISP_PATH2_MEDIA_FORMAT=RBG888_1X24
# Not selectable: vvas_xoverlay has to draw into this frame and does not accept
# NV16, and BGR keeps pad 1 on the same media-bus format the inference path
# already pins pad 2 to. See FORMAT at the top.
readonly CAMERA_FORMAT=BGR
readonly CAMERA_MEDIA_FORMAT=RBG888_1X24
# Video coding standard. Both are the same VCU2 tile and the same /dev node;
# only the GStreamer encoder and parser elements differ, and Matroska carries
# either. Resolved into ENCODER_ELEMENT/PARSER_ELEMENT by resolve_codec().
CODEC="${CODEC:-h265}"
ENCODER_ELEMENT=""
PARSER_ELEMENT=""
readonly VCU_ENCODER_NODE=/dev/al_e2xx
LOG_TAG="camera-yoloxm-encode"

# ---- 2a. MODEL — YOLOX-M, fixed ----
# The model is not selectable. Changing it means changing the tensor size, the
# normalization profile and the infer configs together, which is what the
# dedicated camera_run_<model>.sh runners are for.
MODEL_NAME="YOLOX-M"
readonly TENSOR_WIDTH=640
readonly TENSOR_HEIGHT=640
readonly TENSOR_FORMAT=RGBx
readonly TENSOR_MEDIA_FORMAT=RGBA8888_1X32
# Model profile values are RGB; the helper maps them to GBR hardware slots.
readonly MEAN_R=0
readonly MEAN_G=0
readonly MEAN_B=0
readonly SCALE_R=1
readonly SCALE_G=1
readonly SCALE_B=1
readonly QUANT_SCALE_FACTOR=0.5
readonly PREPROCESS_HELPER="/etc/vvas/examples/camera/compute_preprocess_params.sh"
INFER_DIR="${INFER_DIR:-/etc/vvas/configs/infer}"
METACONVERT_CFG="${METACONVERT_CFG:-/etc/vvas/configs/metaconvert/metaconvert_config.json}"
# One config per camera POSITION, not per sensor ID: each model instance owns
# four exclusive AIE columns, so position N starts at column 4N. Two cameras
# sharing a config would contend for the same columns.
INFER_CFGS=(
  "$INFER_DIR/yoloxm_int8_vart_extppe_column0.json"
  "$INFER_DIR/yoloxm_int8_vart_extppe_column4.json"
  "$INFER_DIR/yoloxm_int8_vart_extppe_column8.json"
  "$INFER_DIR/yoloxm_int8_vart_extppe_column12.json"
  "$INFER_DIR/yoloxm_int8_vart_extppe_column16.json"
  "$INFER_DIR/yoloxm_int8_vart_extppe_column20.json"
)

MEDIA_NODE_IDS=()
ISP_ENTITIES=()
PREPROCESS_ENTITIES=()
PREPROCESS_SUBDEVS=()
TENSOR_DEVICES=()
DISPLAY_DEVICES=()
SENSOR_IDS=()
# Sensor IDs requested with --sensor, resolved against the initialized cameras
# once discover_cameras() has run. Empty means "use the --cameras count".
SENSOR_REQUEST=()
CAMERAS_EXPLICIT=0
# Resolved run state, index-aligned across all four.
CAMERA_LIST=()
CAM_PIDS=()
CAM_LOGS=()
CAM_FILES=()
CAM_STATUS=()

# ---- 3. Helpers ----
log() {
  printf '[%s] %s\n' "$LOG_TAG" "$*"
}

# Outputs are named by whatever the caller selected with: the position for
# --cameras=N, the sensor ID for --sensor. The initialized sensor IDs are not
# always 0..N-1 -- a 96716A board commonly comes up as 0,1,4,5 -- so naming a
# --sensor run by position puts sensor 4 in ${OUTPUT_PREFIX}3.mkv and leaves
# ${OUTPUT_PREFIX}4.mkv holding sensor 5. That name is wrong in a way that
# looks right, and the mapping that would correct it exists only in the
# console log.
camera_label() {
  if (( ${#SENSOR_REQUEST[@]} > 0 )); then
    printf '%s' "${SENSOR_IDS[$(($1 - 1))]}"
  else
    printf '%s' "$1"
  fi
}

# For messages: the position, plus the sensor ID when the two can differ.
camera_desc() {
  local id="${SENSOR_IDS[$(($1 - 1))]:-}"
  # Both numbers, in either selection mode. The position is what names the ISP
  # entity and the /dev node; the sensor ID is what the FMC channel and
  # camera_init.sh call it. Which one a reader needs depends on what they are
  # chasing, and printing it once in the discovery banner is not enough.
  # Placeholder IDs from an off-board dry run are skipped.
  if [[ -n "$id" && "$id" != '<'* ]]; then
    printf '%s (sensor %s)' "$1" "$id"
  else
    printf '%s' "$1"
  fi
}

encode_file_for() {
  printf '%s/%s%s.mkv' "$OUTPUT_DIR" "$OUTPUT_PREFIX" "$(camera_label "$1")"
}

encode_log_for() {
  printf '%s/%s%s.log' "$OUTPUT_DIR" "$OUTPUT_PREFIX" "$(camera_label "$1")"
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [--cameras=N | --sensor ID[,ID...]]
                        [--camera-resolution=WxH] [--output-dir=DIR]
                        [--bitrate=KBPS] [--num-buffers=N]
                        [--codec=CODEC] [--leaky|--no-leaky] [--display-fps]
                        [--no-err-det] [--err-det-verbosity=N] [--dry-run]

Encodes N MIPI cameras concurrently with the VCU2 hardware encoder, one .mkv
per camera, with ${MODEL_NAME} detections drawn into every frame before it is
encoded. The cameras stay independent to disk: no compositor, no display.

Inference always runs and is not optional. Capture is BGR and is not
selectable -- the overlay cannot draw into NV16. Each camera costs one CPU
videoconvert to NV12 for the encoder.

Options:
  --codec=CODEC             Video coding standard: h265 (default) or h264.
                            Aliases hevc and avc are accepted, and the value
                            is case-insensitive. Selects omxh265enc/h265parse
                            or omxh264enc/h264parse; everything else in the
                            pipeline, including the Matroska container, is
                            unchanged. Both are the same VCU2 encoder tile.
  --cameras=N               Encode the first N initialized cameras,
                            1-${MAX_SUPPORTED_CAMERAS} (default ${CAMERAS}). Use this when the
                            count is what matters and any N cameras will do.
  --sensor ID[,ID...], --sensor=ID[,ID...], -s ID[,ID...]
                            Encode exactly these cameras, by FMC camera
                            channel ID -- the same IDs camera_init.sh takes
                            (0,1,4,5,8,9 on 96716A; 2,3,6,7 on 9296A).
                            May be repeated; the IDs add up. Mutually
                            exclusive with --cameras.
  --camera-resolution=WxH   ISP output picture, same for every camera (default ${CAMERA_RESOLUTION})
                            Only the encoded picture scales with this. The
                            inference tensor stays ${TENSOR_WIDTH}x${TENSOR_HEIGHT}, fed from
                            ISP pad 2 at ${ISP_WIDTH}x${ISP_HEIGHT}.
  --output-dir=DIR          Where the per-camera files go (default ${OUTPUT_DIR})
                            Named for how the cameras were selected, so a
                            filename always means one thing:
                              --cameras  ${OUTPUT_PREFIX}<position>.mkv
                              --sensor   ${SENSOR_OUTPUT_PREFIX}<sensor-id>.mkv
                            with a matching .log beside each. Setting
                            OUTPUT_PREFIX in the environment overrides both.
  --bitrate=KBPS            Encoder target-bitrate, per camera (default ${ENCODE_BITRATE})
  --num-buffers=N           Frames per camera, at least 1 (default ${NUM_BUFFERS}).
                            --num-frames is accepted as an alias. There is no
                            unbounded mode; at ${FPS} fps, N frames is N/${FPS}
                            seconds per camera.
  --leaky                   Drop frames under load instead of applying
                            backpressure. Keeps a live pipeline from stalling,
                            but frame counts and sizes vary and an overload is
                            hidden.
  --no-leaky                Backpressure, so a bounded run encodes exactly N
                            frames per camera and sizes are reproducible
                            (default).
  --display-fps             Insert a perf element per camera and log FPS.
                            --show-fps is accepted as an alias.
  --no-err-det              Do not poll the MIPI links while recording. The
                            poller is on by default: a degraded camera link
                            otherwise shows up as missing detections or a
                            stalled pipeline, which is debugged nowhere near
                            where the fault is.
  --err-det-verbosity=N     0 silent, 1 errors (default), 2 +warnings, 3 all
  --dry-run                 Print the gst-launch graphs and exit
  -h, --help                Show this help message

Environment: CAMERAS, CAMERA_RESOLUTION, OUTPUT_DIR, OUTPUT_PREFIX, CODEC,
ENCODE_BITRATE, NUM_BUFFERS, QUEUE_BUFFERS, FPS, CONVERT_THREADS, DISPLAY_FPS
(SHOW_FPS is still honoured), LEAKY, INFER_DIR (default ${INFER_DIR}),
METACONVERT_CFG, ERR_DET_ENABLE, ERR_DET_INTERVAL, ERR_DET_VERBOSITY,
ERR_DET_GRACE, METAAFFIXER_TIMEOUT (default ${METAAFFIXER_TIMEOUT}ms; -1 disables it,
which risks an unrecoverable hang),
SKIP_CAMERA_PROFILE=1 (do not touch the media graph or the preprocess
parameters; use when another script has already configured the cameras),
IO_MODE (default auto, which resolves to mmap; valid: auto, dmabuf-import,
dmabuf, mmap. The picture branch has no downstream dmabuf pool to import
from, so mmap is the only mode that negotiates).

Inference needs more teardown than a plain encode, so a slow Ctrl+C is normal.
Raise STOP_TIMEOUT (default ${STOP_TIMEOUT}s) if pipelines are being killed before they
finish flushing.

Exit status is 0 only if EVERY camera produced a usable file. A per-camera
summary is printed either way; a clean exit on one camera says nothing about
the others, which is why the summary exists.

Ramp the camera count upwards rather than starting at the maximum.
EOF
}

# Collect one --sensor value. Repeated options add up, as in the other
# camera_run_* scripts.
add_sensor_request() {
  local value="$1" token
  if ! [[ "$value" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
    echo "ERROR: --sensor takes a sensor ID or a comma-separated list (got $value)" >&2
    exit 2
  fi
  local IFS=','
  for token in $value; do
    SENSOR_REQUEST+=("$((10#$token))")
  done
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --cameras=*) CAMERAS="${1#--cameras=}"; CAMERAS_EXPLICIT=1 ;;
      --sensor=*)  add_sensor_request "${1#--sensor=}" ;;
      --sensor|-s)
        # Guard against the value being the next option: "--sensor --dry-run"
        # must not silently consume the flag as a sensor list.
        if (( $# < 2 )) || [[ "$2" == -* ]]; then
          echo "ERROR: $1 needs a sensor ID or list" >&2
          exit 2
        fi
        shift
        add_sensor_request "$1"
        ;;
      --camera-resolution=*) CAMERA_RESOLUTION="${1#--camera-resolution=}" ;;
      --output-dir=*) OUTPUT_DIR="${1#--output-dir=}" ;;
      --bitrate=*) ENCODE_BITRATE="${1#--bitrate=}" ;;
      --num-buffers=*) NUM_BUFFERS="${1#--num-buffers=}" ;;
      --num-frames=*) NUM_BUFFERS="${1#--num-frames=}" ;;
      --format=*)
        echo "ERROR: --format was removed: capture is BGR and is not selectable" >&2
        echo "ERROR: vvas_xoverlay has to draw into the frame before the encoder" >&2
        echo "ERROR: sees it, and it does not accept NV16 -- so the zero-copy" >&2
        echo "ERROR: 4:2:2 path cannot carry an overlay. Drop the option." >&2
        exit 2
        ;;
      --codec=*) CODEC="${1#--codec=}" ;;
      --leaky) LEAKY=1 ;;
      --no-leaky) LEAKY=0 ;;
      --display-fps|--show-fps) DISPLAY_FPS=1 ;;
      --no-err-det) ERR_DET_ENABLE=0 ;;
      --err-det-verbosity=*) ERR_DET_VERBOSITY="${1#--err-det-verbosity=}" ;;
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  if (( CAMERAS_EXPLICIT != 0 )) && (( ${#SENSOR_REQUEST[@]} > 0 )); then
    echo "ERROR: --cameras and --sensor select cameras two different ways; use one" >&2
    exit 2
  fi
}

# ---- 4. Validation ----
parse_resolution() {
  local name="$1" value="$2"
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

# "4" means cameras 1..4; "1,3,4" means exactly those. Rejects duplicates,
# because two pipelines on one capture node fail in a way that looks like a
# codec problem rather than an argument problem.
parse_camera_selection() {
  local value="$1" token n
  CAMERA_LIST=()
  # --sensor resolves later, against the cameras discovery actually found.
  (( ${#SENSOR_REQUEST[@]} == 0 )) || return 0
  if ! [[ "$value" =~ ^[0-9]+$ ]]; then
    echo "ERROR: CAMERAS/--cameras takes a count (e.g. 4)" >&2
    echo "ERROR: to pick particular cameras use --sensor ID[,ID...]" >&2
    exit 2
  fi
  n=$((10#$value))
  if (( n < 1 || n > MAX_SUPPORTED_CAMERAS )); then
    echo "ERROR: CAMERAS/--cameras must be between 1 and ${MAX_SUPPORTED_CAMERAS} (got $value)" >&2
    exit 2
  fi
  for ((token = 1; token <= n; token++)); do
    CAMERA_LIST+=("$token")
  done
}

# One infer config per camera position, each owning four exclusive AIE columns.
# More cameras than configs would make two contend for the same columns.
check_infer_config_capacity() {
  if (( MAX_SUPPORTED_CAMERAS > ${#INFER_CFGS[@]} )); then
    echo "ERROR: MAX_SUPPORTED_CAMERAS is ${MAX_SUPPORTED_CAMERAS} but only ${#INFER_CFGS[@]} infer config(s)" >&2
    echo "ERROR: are listed; each camera position needs its own AIE columns." >&2
    exit 1
  fi
}

# Coding standard -> GStreamer encoder and parser elements.
#
# The two differ only in those elements: same VCU2 tile, same /dev/al_e2xx,
# same encoder properties, and Matroska carries either codec. Resolving both
# names here keeps build_pipeline() and the plugin preflight from each
# repeating the mapping.
resolve_codec() {
  case "${CODEC,,}" in
    h265|hevc) ENCODER_ELEMENT=omxh265enc; PARSER_ELEMENT=h265parse ;;
    h264|avc)  ENCODER_ELEMENT=omxh264enc; PARSER_ELEMENT=h264parse ;;
    *)
      echo "ERROR: CODEC/--codec must be h265 or h264 (got $CODEC)" >&2
      echo "ERROR:   h265, hevc  -> omxh265enc + h265parse (default)" >&2
      echo "ERROR:   h264, avc   -> omxh264enc + h264parse" >&2
      exit 2
      ;;
  esac
}

validate_settings() {
  parse_camera_selection "$CAMERAS"
  # Zero is not "run for ever": every run is bounded, so the output size is
  # known before it starts.
  if ! [[ "$NUM_BUFFERS" =~ ^[0-9]+$ ]] || (( NUM_BUFFERS < 1 )); then
    echo "ERROR: NUM_BUFFERS/--num-buffers must be a positive integer (got $NUM_BUFFERS)" >&2
    echo "ERROR: there is no unbounded mode; ${FPS} frames is one second per camera" >&2
    exit 2
  fi
  if ! [[ "$ENCODE_BITRATE" =~ ^[0-9]+$ ]] || (( ENCODE_BITRATE < 1 )); then
    echo "ERROR: ENCODE_BITRATE/--bitrate must be a positive integer (got $ENCODE_BITRATE)" >&2
    exit 2
  fi
  # FPS reaches the caps as framerate=${FPS}/1 and divides the expected-size
  # estimate in report_results(), so zero is both an invalid cap and a
  # division by zero.
  if ! [[ "$FPS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: FPS must be a positive integer (got $FPS)" >&2
    exit 2
  fi
  parse_resolution CAMERA_RESOLUTION/--camera-resolution "$CAMERA_RESOLUTION"
  CAMERA_WIDTH="$PARSED_WIDTH"
  CAMERA_HEIGHT="$PARSED_HEIGHT"
  check_infer_config_capacity
  resolve_codec
  case "$IO_MODE" in
    auto|dmabuf-import|dmabuf|mmap) ;;
    *)
      echo "ERROR: IO_MODE must be auto, dmabuf-import, dmabuf or mmap (got $IO_MODE)" >&2
      exit 2
      ;;
  esac
  # mmap: the elements below the picture source are software and export no
  # dmabuf pool, so dmabuf-import fails to activate.
  if [[ "$IO_MODE" == "auto" ]]; then
    IO_MODE=mmap
  fi
}

# ---- 5. Topology ----
# Prints the value of one field ("sensor_id", "calib", ...) from a
# /proc/vsi/isp_subdevN configuration dump.
vsi_field() {
  awk -v key="$2" '
    { field = $1 }
    field == key && $2 == ":" { $1 = ""; $2 = ""; sub(/^ +/, ""); print; exit }
  ' "$1"
}

# Reads `media-ctl --print-dot` for one media node and prints
# "<isp entity> <preprocess entity> <preprocess subdev N> <tensor video>
# <display video>". The picture node is fed by ISP pad 1 and the model-sized
# tensor by preprocess pad 1, which ISP pad 2 feeds. A node without all five is
# not a camera and is skipped, which keeps --cameras=N selecting the same
# cameras the inference runners do.
#
# DOT rather than `-p`: `-p` enumerates pad formats, and querying those goes to
# the ISP firmware over the APU mailbox, where a wedged firmware leaves
# media-ctl blocked uninterruptibly. DOT reads the graph without touching pad
# formats.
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
        if (names[id] ~ /^visp-isp-subdev/) isp = id
      }
      subdev = nodes[preprocess]
      sub(/^\/dev\/v4l-subdev/, "", subdev)
      tensor = nodes[fed_by[preprocess ":port1"]]
      display = nodes[fed_by[isp ":port1"]]
      if (isp == "" || preprocess == "" || subdev !~ /^[0-9]+$/ ||
          tensor !~ /^\/dev\/video[0-9]+$/ ||
          display !~ /^\/dev\/video[0-9]+$/) exit 1
      print names[isp], names[preprocess], subdev, tensor, display
    }'
}

discover_cameras() {
  local node media topology isp preprocess subdev tensor display highest cam vsi_node

  log "Discovering camera media topology"
  if command -v media-ctl >/dev/null 2>&1; then
    for media in $(for node in /dev/media*; do
                     [[ -e "$node" ]] && echo "${node#/dev/media}"
                   done | sort -n); do
      # Logged before the probe so a blocked node is named by the last line.
      log "Probing /dev/media${media}"
      topology="$(media-ctl -d "/dev/media${media}" --print-dot 2>/dev/null |
                  parse_media_topology)" || continue
      read -r isp preprocess subdev tensor display <<< "$topology"
      # Every media node presents the same entities whether or not camera_init.sh
      # programmed a sensor behind it, so topology alone cannot tell a live
      # camera from an unconfigured ISP. The driver reports default sensor
      # values for an ISP that was never configured, so only one with a
      # calibration file counts. Without this, --cameras=N silently selects
      # dead ISPs and the pipelines block forever on frames that never come.
      vsi_node="/proc/vsi/isp_subdev${isp##*.}"
      [[ -r "$vsi_node" ]] || continue
      [[ -n "$(vsi_field "$vsi_node" calib)" ]] || continue
      MEDIA_NODE_IDS+=("$media")
      ISP_ENTITIES+=("$isp")
      PREPROCESS_ENTITIES+=("$preprocess")
      PREPROCESS_SUBDEVS+=("$subdev")
      TENSOR_DEVICES+=("$tensor")
      DISPLAY_DEVICES+=("$display")
      SENSOR_IDS+=("$(vsi_field "$vsi_node" sensor_id)")
      log "Found camera ${#MEDIA_NODE_IDS[@]}: sensor ID ${SENSOR_IDS[-1]} media=/dev/media${media} isp=${isp} display=${display} tensor=${tensor}"
    done
  fi

  highest=0
  for cam in "${CAMERA_LIST[@]}"; do
    (( cam > highest )) && highest="$cam"
  done

  if (( ${#MEDIA_NODE_IDS[@]} == 0 && DRY_RUN != 0 )); then
    local placeholder
    log "No camera media nodes found; dry run uses placeholder devices"
    for ((placeholder = 1; placeholder <= highest; placeholder++)); do
      MEDIA_NODE_IDS+=("<media${placeholder}>")
      ISP_ENTITIES+=("<isp-entity${placeholder}>")
      PREPROCESS_ENTITIES+=("<preprocess${placeholder}>")
      PREPROCESS_SUBDEVS+=("<subdev${placeholder}>")
      TENSOR_DEVICES+=("<camera${placeholder}-tensor-video>")
      DISPLAY_DEVICES+=("<camera${placeholder}-display-video>")
      SENSOR_IDS+=("<sensor${placeholder}>")
    done
    return 0
  fi

  # The request is checked against the cameras actually present rather than
  # against MAX_SUPPORTED_CAMERAS, and is never quietly reduced: encoding
  # fewer cameras than asked for would misrepresent the result.
  if (( ${#MEDIA_NODE_IDS[@]} < highest )); then
    echo "ERROR: camera ${highest} was requested but only ${#MEDIA_NODE_IDS[@]} initialized camera(s) were found" >&2
    echo "ERROR: --cameras=${CAMERAS} needs at least ${highest}" >&2
    echo "ERROR: run camera_init.sh for the cameras you want, then retry" >&2
    exit 1
  fi
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "ERROR: run as root" >&2
    exit 1
  fi
}

# ---- 6. Preflight ----
check_required_commands() {
  local cmd
  log "Checking required commands"
  for cmd in gst-launch-1.0 gst-inspect-1.0 media-ctl v4l2-ctl awk sed grep pgrep stat tail; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "ERROR: required command not found: $cmd" >&2
      exit 1
    fi
  done
  log "All required commands present"
}

check_video_devices() {
  local cam device
  log "Checking camera capture devices"
  for cam in "${CAMERA_LIST[@]}"; do
    for device in "${DISPLAY_DEVICES[$((cam - 1))]}" "${TENSOR_DEVICES[$((cam - 1))]}"; do
      if [[ ! -e "$device" ]]; then
        echo "ERROR: camera ${cam}: required device is missing: $device" >&2
        exit 1
      fi
      log "Camera ${cam}: found device $device"
    done
  done
}

# The infer configs, the metaconvert config and the preprocess helper are all
# consumed deep inside a pipeline, where a missing file surfaces as a caps
# failure rather than as a missing file. Check them once, by name, up front.
check_required_files() {
  local cam cfg
  log "Checking inference configuration"
  for cam in "${CAMERA_LIST[@]}"; do
    cfg="${INFER_CFGS[$((cam - 1))]}"
    if [[ ! -r "$cfg" ]]; then
      echo "ERROR: camera ${cam}: infer config not readable: $cfg" >&2
      echo "ERROR: one config per camera position is required, each pinning its" >&2
      echo "ERROR: own four AIE columns. Check INFER_DIR=${INFER_DIR}." >&2
      exit 1
    fi
    log "Camera ${cam}: infer config $(basename "$cfg")"
  done
  if [[ ! -r "$METACONVERT_CFG" ]]; then
    echo "ERROR: metaconvert config not readable: $METACONVERT_CFG" >&2
    exit 1
  fi
  if [[ ! -x "$PREPROCESS_HELPER" ]]; then
    echo "ERROR: preprocess helper not executable: $PREPROCESS_HELPER" >&2
    echo "ERROR: it sets the ISP normalization parameters; without it the tensor" >&2
    echo "ERROR: stream is unnormalized and detections are meaningless." >&2
    exit 1
  fi
  log "Inference configuration present"
}

# The preprocess accelerator does the INT8 normalization in hardware, which
# needs the kernel control the helper writes. Without it the helper fails
# per-camera, well after the run has started touching the media graph.
check_preprocess_controls() {
  local cam subdev
  for cam in "${CAMERA_LIST[@]}"; do
    subdev="${PREPROCESS_SUBDEVS[$((cam - 1))]}"
    if ! v4l2-ctl -d "/dev/v4l-subdev${subdev}" --list-ctrls 2>/dev/null |
        awk '$1 == "preprocess_int8_out_ibits" { found=1 }
             END { exit !found }'; then
      echo "ERROR: /dev/v4l-subdev${subdev} lacks preprocess_int8_out_ibits" >&2
      echo "ERROR: target kernel must include the INT8 preprocess control patch" >&2
      exit 1
    fi
  done
  log "Preprocess controls validated"
}

# The encoder node only appears after ale2_riscv probes AND its MCU firmware
# starts. Checking here turns a silent caps-negotiation failure deep in N
# pipelines into one line at preflight.
check_vcu_encoder() {
  log "Checking VCU2 encoder node $VCU_ENCODER_NODE"
  if [[ ! -e "$VCU_ENCODER_NODE" ]]; then
    echo "ERROR: VCU2 encoder node $VCU_ENCODER_NODE is missing; ale2_riscv did not probe" >&2
    echo "ERROR: check dmesg for 'MCU 0 (MCU0): Started' and for al_common DMA errors" >&2
    exit 1
  fi
  log "Found VCU2 encoder node: $VCU_ENCODER_NODE"
}

check_output_path() {
  if [[ -e "$OUTPUT_DIR" && ! -d "$OUTPUT_DIR" ]]; then
    echo "ERROR: output path exists and is not a directory: $OUTPUT_DIR" >&2
    exit 1
  fi
  if [[ ! -d "$OUTPUT_DIR" ]]; then
    if ! mkdir -p "$OUTPUT_DIR" 2>/dev/null; then
      echo "ERROR: cannot create output directory: $OUTPUT_DIR" >&2
      exit 1
    fi
    log "Created output directory: $OUTPUT_DIR"
  fi
  if [[ ! -w "$OUTPUT_DIR" ]]; then
    echo "ERROR: output directory is not writable: $OUTPUT_DIR" >&2
    exit 1
  fi
  log "Output directory: $OUTPUT_DIR"
}

check_gst_plugins() {
  local plugin
  log "Checking required GStreamer plugins"
  local plugins=(v4l2src vvas_xinfer vvas_xmetaaffixer vvas_xmetaconvert
                 vvas_xoverlay videoconvert "$ENCODER_ELEMENT" "$PARSER_ELEMENT"
                 matroskamux filesink)
  if (( DISPLAY_FPS != 0 )); then
    plugins+=(perf)
  fi
  for plugin in "${plugins[@]}"; do
    if ! gst-inspect-1.0 "$plugin" >/dev/null 2>&1; then
      echo "ERROR: failed to load GStreamer plugin: $plugin" >&2
      exit 1
    fi
  done
  log "All required plugins loaded"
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
  check_video_devices
  check_vcu_encoder
  check_output_path
  check_gst_plugins
  check_required_files
  check_preprocess_controls
}

# ---- 7. Camera setup ----
# Both paths are configured: ISP pad 1 for the picture that gets encoded, and
# ISP pad 2 -> preprocess for the tensor that gets inferred on. The preprocess
# output pad and its normalization parameters are set too, so this script now
# requires a kernel with the INT8 preprocess control.
# Set one subdev pad format and verify the driver applied it.
#
# media-ctl -V exits 0 even when the driver silently refuses part of a format.
# The ISP pad frame rate in particular only ever decreases: a request above the
# pad's current rate is accepted, discarded, and leaves the pad unchanged.
# Unverified, the requested value still reaches the GStreamer caps, so the
# recording is declared at a rate its frames do not have while every element
# reports success.
set_pad_format() {
  local media="$1" entity="$2" pad="$3" want="$4" got
  media-ctl -d "/dev/media${media}" -V "\"${entity}\":${pad} [fmt:${want} field:none]"
  # `|| got=""` is load-bearing: this is a plain assignment, so under
  # `set -e` with pipefail a failing media-ctl would take its exit status and
  # end the script here -- silently, because stderr is discarded. An
  # unreadable pad must fall through to the diagnostic below instead.
  got="$(media-ctl -d "/dev/media${media}" --get-v4l2 "\"${entity}\":${pad}" 2>/dev/null |
         sed -n 's/.*fmt:\([^ ]*\).*/\1/p')" || got=""
  if [[ "$got" != "$want" ]]; then
    echo "ERROR: ${entity} pad ${pad}: requested ${want}, device reports ${got:-<unreadable>}" >&2
    echo "ERROR: media-ctl accepted the request without applying it. An ISP pad" >&2
    echo "ERROR: rate can only be lowered; re-run camera_init.sh to reset it." >&2
    exit 1
  fi
}

configure_camera_profile() {
  local cam="$1"
  local index=$((cam - 1))
  local media="${MEDIA_NODE_IDS[$index]}"
  local isp="${ISP_ENTITIES[$index]}"
  local preprocess="${PREPROCESS_ENTITIES[$index]}"
  local subdev="${PREPROCESS_SUBDEVS[$index]}"

  log "Configuring camera ${cam}: ${CAMERA_WIDTH}x${CAMERA_HEIGHT} ${CAMERA_FORMAT} picture, ${TENSOR_WIDTH}x${TENSOR_HEIGHT} ${TENSOR_FORMAT} tensor on ${isp}"
  # pad0 is the sensor Bayer input configured via /proc/vsi -- do NOT set it
  # with media-ctl. pad1 feeds the capture node that gets encoded.
  set_pad_format "$media" "$isp" 1 \
    "${CAMERA_MEDIA_FORMAT}/${CAMERA_WIDTH}x${CAMERA_HEIGHT}@1/${FPS}"
  # pad2 -> preprocess is the inference branch. It stays at the ISP picture
  # size regardless of --camera-resolution: the preprocess accelerator resizes
  # to the tensor, so the model input does not follow the encoded picture.
  set_pad_format "$media" "$isp" 2 \
    "${ISP_PATH2_MEDIA_FORMAT}/${ISP_WIDTH}x${ISP_HEIGHT}@1/${FPS}"
  set_pad_format "$media" "$preprocess" 0 \
    "${ISP_PATH2_MEDIA_FORMAT}/${ISP_WIDTH}x${ISP_HEIGHT}"
  # The preprocess output is the tensor vvas_xinfer reads. No frame rate on
  # this pad: it follows its input.
  set_pad_format "$media" "$preprocess" 1 \
    "${TENSOR_MEDIA_FORMAT}/${TENSOR_WIDTH}x${TENSOR_HEIGHT}"

  # Mean/scale normalization in ISP hardware. Skipping it fails nothing and
  # silently makes every detection wrong.
  "$PREPROCESS_HELPER" \
    --mean-r="$MEAN_R" \
    --mean-g="$MEAN_G" \
    --mean-b="$MEAN_B" \
    --scale-r="$SCALE_R" \
    --scale-g="$SCALE_G" \
    --scale-b="$SCALE_B" \
    --quant-scale-factor="$QUANT_SCALE_FACTOR" \
    --v4l-subdev="$subdev"
  log "Camera ${cam}: pad1=${CAMERA_MEDIA_FORMAT} pad2/preprocess=${ISP_PATH2_MEDIA_FORMAT} tensor=${TENSOR_MEDIA_FORMAT} subdev=/dev/v4l-subdev${subdev}"
}


setup_runtime_env() {
  export GST_DEBUG="${GST_DEBUG:-1}"
  export GST_DEBUG_NO_COLOR="${GST_DEBUG_NO_COLOR:-1}"
}

# ---- 7b. MIPI link error detection ----
# A background poller reads the CSI-2 RX and D-PHY status registers while the
# pipelines run, so a degraded camera link is reported as a link fault rather
# than as missing detections or a stalled pipeline.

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
  local cam
  for cam in "${CAMERA_LIST[@]}"; do
    ent="${ISP_ENTITIES[$((cam - 1))]}"
    [[ "$ent" =~ \.([0-9]+)$ ]] && want[$(( BASH_REMATCH[1] / 2 ))]=1
  done
  if (( ${#want[@]} > 0 && ${#want[@]} < ${#MIPI_CSI_BASES[@]} )); then
    for idx in "${!MIPI_CSI_BASES[@]}"; do
      [[ -n "${want[$idx]:-}" ]] || continue
      sel_csi+=("${MIPI_CSI_BASES[$idx]}"); sel_phy+=("${MIPI_PHY_BASES[$idx]}"); sel_name+=("${MIPI_LINK_NAMES[$idx]}")
    done
    log "[ERR-DET] ${#CAMERA_LIST[@]} camera(s) active — monitoring ${#sel_csi[@]} of ${#MIPI_CSI_BASES[@]} link(s): ${sel_name[*]}"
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
# Fills the global array gst_args for one camera.
#
# Two sources converge on one vvas_xmetaaffixer:
#
#   master  the tensor node -> vvas_xinfer. Only the detections are wanted, so
#           the frames themselves end in a fakesink.
#   slave   the ISP picture, which carries on to the encoder wearing the
#           detections the master produced.
#
# videoconvert sits after vvas_xoverlay: by then the boxes are pixels, so the
# conversion has no metadata to carry across the buffer transform.
append_queue() {
  gst_args+=(
    ! queue max-size-buffers="$QUEUE_BUFFERS" max-size-bytes=0 max-size-time=0
  )
}

build_pipeline() {
  local cam="$1"
  local index=$((cam - 1))
  local display_dev="${DISPLAY_DEVICES[$index]}"
  local tensor_dev="${TENSOR_DEVICES[$index]}"
  local infer_cfg="${INFER_CFGS[$index]}"
  local encode_file
  encode_file="$(encode_file_for "$cam")"

  # Both sources stop at the same frame; validate_settings() rejects below 1.
  local source_limit=("num-buffers=${NUM_BUFFERS}")

  local leak=()
  if (( LEAKY != 0 )); then
    leak=(leaky=downstream)
  fi

  gst_args=(
    gst-launch-1.0 -e
    vvas_xmetaaffixer name=ma sync=true timeout="$METAAFFIXER_TIMEOUT"
  )

  # Master: tensor -> inference. Always dmabuf-import; nothing software sits
  # between this node and vvas_xinfer.
  gst_args+=(
    v4l2src device="$tensor_dev" io-mode=dmabuf-import
  )
  gst_args+=("${source_limit[@]}")
  gst_args+=(
    ! video/x-raw,format="$TENSOR_FORMAT",width="$TENSOR_WIDTH",height="$TENSOR_HEIGHT",framerate="${FPS}/1"
    ! vvas_xinfer name="infer${cam}" config-file="$infer_cfg"
  )
  append_queue
  gst_args+=(
    ! ma.sink_master
    ma.src_master ! fakesink async=false
  )

  # Slave: the picture that gets encoded.
  gst_args+=(
    v4l2src device="$display_dev" io-mode="$IO_MODE"
  )
  gst_args+=("${source_limit[@]}")
  gst_args+=(
    ! video/x-raw,format="$CAMERA_FORMAT",width="$CAMERA_WIDTH",height="$CAMERA_HEIGHT",framerate="${FPS}/1"
    ! queue "${leak[@]}" max-size-buffers="$QUEUE_BUFFERS" max-size-bytes=0 max-size-time=0
    ! ma.sink_slave_0
    ma.src_slave_0
  )
  append_queue
  gst_args+=(
    ! vvas_xmetaconvert config-location="$METACONVERT_CFG"
  )
  append_queue
  gst_args+=(
    ! vvas_xoverlay
  )
  append_queue
  if (( DISPLAY_FPS != 0 )); then
    gst_args+=(! perf name="CAM${cam}")
  fi
  # The encoder needs 4:2:0 and the ISP cannot emit it, so one CPU conversion
  # per camera -- and with N cameras, N concurrent conversions.
  gst_args+=(
    ! videoconvert n-threads="$CONVERT_THREADS"
    ! video/x-raw,format=NV12
    ! "$ENCODER_ELEMENT" target-bitrate="$ENCODE_BITRATE" control-rate=2
        periodicity-idr=30 b-frames=0
    ! "$PARSER_ELEMENT" config-interval=-1
    ! matroskamux
    ! filesink location="$encode_file"
  )
}

# ---- 9. Run ----
launch_all() {
  local cam encode_file encode_log
  # Job control gives each background pipeline its own process group, so a
  # terminal Ctrl+C reaches this script only -- see the stop-handling note at
  # the top. $! remains the pipeline's own pid.
  set -m
  for cam in "${CAMERA_LIST[@]}"; do
    encode_file="$(encode_file_for "$cam")"
    encode_log="$(encode_log_for "$cam")"
    build_pipeline "$cam"
    # Checked here rather than at the top of the loop so a stop that arrives
    # while this pipeline was being built still prevents it from starting.
    # Starting a pipeline only to signal it milliseconds later would claim a
    # capture node and an encoder slot for no reason.
    if (( INTERRUPTED != 0 )); then
      log "Interrupted during launch; starting no further pipelines"
      break
    fi
    # Each pipeline owns its stdout. N pipelines writing to one terminal
    # interleave into something unreadable, and the per-camera log is what
    # makes a single camera's failure diagnosable afterwards.
    "${gst_args[@]}" >"$encode_log" 2>&1 &
    CAM_PIDS+=("$!")
    CAM_LOGS+=("$encode_log")
    CAM_FILES+=("$encode_file")
    log "Camera $(camera_desc "$cam"): pid $! -> ${encode_file} (log ${encode_log})"
  done
  set +m
  # Catches a signal that arrived before any pid was recorded, or in the
  # window between starting a pipeline and appending it to CAM_PIDS: either
  # way the handler's stop covered an incomplete list.
  (( INTERRUPTED == 0 )) || stop_pipelines
}

# wait(1) returns >128 when interrupted by a trapped signal rather than
# because the child exited, so a bare `wait` would report every pipeline as
# failed the moment Ctrl+C arrives. Re-wait while the child is still alive.
#
# That still leaves a race: the signal can interrupt wait at the same moment
# the child exits, and once a child is reaped its real status cannot be
# recovered. So normalise here instead of guessing later --
#
#   130 (128+SIGINT) and 143 (128+SIGTERM) are the documented stop path and
#   are recorded as 0; whether those pipelines produced anything usable is
#   then decided by the output floor, which is the better evidence anyway.
#
#   Any OTHER status above 128 -- 139 SIGSEGV, 137 SIGKILL -- is a pipeline
#   that died, and stays a failure. Collapsing all of >128 into "fine" would
#   hide real crashes.
# A pipeline wedged in the driver may never act on EOS. Escalate in the
# background so wait_all() cannot block for ever.
#
# The timer works from a snapshot of the pid list, so it is restarted if a
# late pipeline joins -- see stop_pipelines().
start_stop_watchdog() {
  local pid pids=("${CAM_PIDS[@]}") job_control=0
  cancel_stop_watchdog
  # The timer has to outlast the signal that started it. Without its own
  # process group, a second Ctrl+C -- which goes to this script's group --
  # kills the sleep below, the timer falls straight through to the escalation
  # loop, and pipelines that were still flushing get SIGKILLed almost
  # immediately. That is the truncation this whole path exists to prevent.
  case "$-" in *m*) job_control=1 ;; esac
  set -m
  (
    trap '' INT TERM HUP
    sleep "$STOP_TIMEOUT"
    for pid in "${pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        echo "[${LOG_TAG}] pipeline $pid did not stop within ${STOP_TIMEOUT}s; killing" >&2
        kill -KILL "$pid" 2>/dev/null || true
      fi
    done
  ) &
  STOP_WATCHDOG=$!
  (( job_control )) || set +m
}

cancel_stop_watchdog() {
  [[ -n "$STOP_WATCHDOG" ]] || return 0
  kill "$STOP_WATCHDOG" 2>/dev/null || true
  STOP_WATCHDOG=""
}

# Send EOS to every pipeline exactly once, and guarantee the run ends.
#
# Safe to call repeatedly and from a signal handler. The stop is incremental
# rather than one-shot because CAM_PIDS is still growing during launch and a
# signal can land anywhere in that window -- including between starting a
# pipeline and recording its pid. Each call signals only the pipelines that
# have appeared since the last one, so every pipeline gets exactly one SIGINT
# and none is left behind. A second SIGINT would truncate the file being
# finalised, which is the whole thing this is avoiding.
#
# Because the pipelines are in their own process groups they have received
# nothing until this point, so this is their first and only SIGINT.
stop_pipelines() {
  local i
  (( ${#CAM_PIDS[@]} > STOP_INDEX )) || return 0
  if (( STOP_SENT == 0 )); then
    STOP_SENT=1
    log "Stopping: flushing EOS -- this can take a few seconds"
  fi
  for (( i = STOP_INDEX; i < ${#CAM_PIDS[@]}; i++ )); do
    kill -INT "${CAM_PIDS[i]}" 2>/dev/null || true
  done
  STOP_INDEX=${#CAM_PIDS[@]}
  start_stop_watchdog
}

wait_all() {
  local i pid status
  log "Waiting for ${#CAM_PIDS[@]} pipeline(s)"
  for i in "${!CAM_PIDS[@]}"; do
    pid="${CAM_PIDS[$i]}"
    status=0
    wait "$pid" || status=$?
    while (( status > 128 )) && kill -0 "$pid" 2>/dev/null; do
      # A trapped signal cut the wait short; the handler has already sent EOS.
      status=0
      wait "$pid" || status=$?
    done
    if (( status == 130 || status == 143 )); then
      status=0
    fi
    CAM_STATUS+=("$status")
  done
  # Every pipeline is collected; the escalation timer is no longer needed.
  cancel_stop_watchdog
}

# A gst-launch that reaches EOS exits 0 even when it encoded nothing at all,
# and matroskamux still writes its header, so a dead camera leaves a
# plausible-looking file next to a clean exit status. With N cameras that is
# worse than with one: a single silently dead camera among six is easy to miss.
#
# So require the output to be big enough to plausibly hold the frames asked
# for. This is a floor, not a frame count: it catches "encoded nothing", not
# "dropped a few". Scale it from bitrate and frame count with a wide margin,
# because a static scene compresses far below its target bitrate.
readonly MIN_BYTES_FLOOR=16384
output_floor() {
  local floor="$MIN_BYTES_FLOOR" expected
  # A run stopped with Ctrl+C is finished, not failed -- fewer frames than
  # requested is then expected, so only the fixed floor applies.
  #
  # FPS is validated in validate_settings(), so the re-check here is belt and
  # braces: a zero would divide by zero and fail pipelines that had encoded
  # perfectly well. Falling back to the fixed floor is cheaper than letting
  # the check break the thing it is checking.
  if (( INTERRUPTED == 0 )) && (( NUM_BUFFERS > 0 )) \
     && [[ "$FPS" =~ ^[0-9]+$ ]] && (( FPS > 0 )); then
    expected=$(( ENCODE_BITRATE * 1000 / 8 * NUM_BUFFERS / FPS ))
    (( floor = expected / 50 ))
    (( floor < MIN_BYTES_FLOOR )) && floor="$MIN_BYTES_FLOOR"
  fi
  printf '%s' "$floor"
}

report_results() {
  local i cam status file logf actual floor failures=0 not_negotiated=0
  floor="$(output_floor)"

  log "---- per-camera results ----"
  for i in "${!CAMERA_LIST[@]}"; do
    cam="${CAMERA_LIST[$i]}"
    status="${CAM_STATUS[$i]}"
    file="${CAM_FILES[$i]}"
    logf="${CAM_LOGS[$i]}"
    actual=0
    [[ -f "$file" ]] && actual="$(stat -c %s "$file")"

    if (( status != 0 )); then
      log "camera $(camera_desc "$cam"): FAILED (gst-launch exit ${status}), ${actual} bytes"
      failures=$((failures + 1))
    elif (( actual < floor )); then
      log "camera $(camera_desc "$cam"): FAILED (${actual} bytes, below ${floor} byte floor -- encoded nothing usable)"
      failures=$((failures + 1))
    elif (( INTERRUPTED != 0 )); then
      log "camera $(camera_desc "$cam"): stopped on signal, ${actual} bytes -> ${file}"
    else
      log "camera $(camera_desc "$cam"): ok, ${actual} bytes -> ${file}"
    fi
  done

  if (( failures > 0 )); then
    log "---- logs from failed cameras ----"
    for i in "${!CAMERA_LIST[@]}"; do
      cam="${CAMERA_LIST[$i]}"
      status="${CAM_STATUS[$i]}"
      file="${CAM_FILES[$i]}"
      logf="${CAM_LOGS[$i]}"
      actual=0
      [[ -f "$file" ]] && actual="$(stat -c %s "$file")"
      if (( status != 0 )) || (( actual < floor )); then
        echo "----- camera $(camera_desc "$cam"): ${logf} (last 15 lines) -----" >&2
        tail -15 "$logf" >&2 2>/dev/null || echo "  (no log)" >&2
        if grep -q 'not-negotiated' "$logf" 2>/dev/null; then
          not_negotiated=1
        fi
      fi
    done
    echo "ERROR: ${failures} of ${#CAMERA_LIST[@]} camera(s) failed" >&2
    # Only when a pipeline actually failed to negotiate. Offering this on any
    # failure -- a wedged camera, a full disk -- sends the reader after a
    # format problem they do not have.
    if (( not_negotiated != 0 )); then
      echo "ERROR: a pipeline failed to negotiate. Check that the preprocess" >&2
      echo "ERROR: pads carry ${TENSOR_MEDIA_FORMAT}/${TENSOR_WIDTH}x${TENSOR_HEIGHT} and that the tensor" >&2
      echo "ERROR: node offers ${TENSOR_FORMAT}." >&2
      echo "ERROR: 'cannot import buffers from downstream pool' on the second" >&2
      echo "ERROR: v4l2src means IO_MODE was forced to a dmabuf mode; the" >&2
      echo "ERROR: picture branch is software downstream and needs mmap." >&2
    fi
    if (( INTERRUPTED == 0 )) && (( NUM_BUFFERS > 0 )); then
      echo "ERROR: expected roughly $(( ENCODE_BITRATE * 1000 / 8 * NUM_BUFFERS / ${FPS:-25} )) bytes per camera" >&2
      echo "ERROR: at ${ENCODE_BITRATE}kbps / ${FPS}fps for ${NUM_BUFFERS} frames" >&2
    fi
    exit 1
  fi

  if (( INTERRUPTED != 0 )); then
    log "Stopped on signal. All ${#CAMERA_LIST[@]} camera(s) produced usable files."
  else
    log "All ${#CAMERA_LIST[@]} camera(s) encoded successfully."
  fi
}

# ---- 10. Entry point ----
# Turn --sensor IDs into positions in the discovered camera list. Must run
# after discover_cameras(), which is what fills SENSOR_IDS from /proc/vsi.
# A sensor that camera_init.sh did not initialize is an error rather than a
# silent omission: encoding fewer cameras than asked for misrepresents the run.
resolve_sensor_selection() {
  local want i found
  (( ${#SENSOR_REQUEST[@]} > 0 )) || return 0

  if (( ${#SENSOR_IDS[@]} == 0 )); then
    echo "ERROR: --sensor needs initialized cameras to resolve against, and none" >&2
    echo "ERROR: were found. Run camera_init.sh first, or use --cameras=N for an" >&2
    echo "ERROR: off-board --dry-run." >&2
    exit 1
  fi

  CAMERA_LIST=()
  for want in "${SENSOR_REQUEST[@]}"; do
    found=""
    for i in "${!SENSOR_IDS[@]}"; do
      if [[ "${SENSOR_IDS[$i]}" == "$want" ]]; then
        found=$((i + 1))
        break
      fi
    done
    if [[ -z "$found" ]]; then
      echo "ERROR: sensor ID ${want} is not among the initialized cameras (${SENSOR_IDS[*]})" >&2
      echo "ERROR: run camera_init.sh for it, then retry" >&2
      exit 1
    fi
    for i in "${CAMERA_LIST[@]}"; do
      if (( i == found )); then
        echo "ERROR: sensor ID ${want} requested more than once" >&2
        exit 2
      fi
    done
    CAMERA_LIST+=("$found")
  done
  if (( OUTPUT_PREFIX_EXPLICIT == 0 )); then
    OUTPUT_PREFIX="$SENSOR_OUTPUT_PREFIX"
  fi
  log "Selected by sensor ID: ${SENSOR_REQUEST[*]} (files named ${OUTPUT_PREFIX}<id>)"
}

main() {
  parse_args "$@"
  validate_settings
  # Before discovery: another pipeline holding the media devices makes
  # discovery hang rather than fail. See parse_media_topology().
  check_no_conflicting_pipeline
  discover_cameras
  resolve_sensor_selection

  if (( DRY_RUN != 0 )); then
    local cam
    for cam in "${CAMERA_LIST[@]}"; do
      build_pipeline "$cam"
      log "Dry-run camera ${cam}:"
      printf '%s\n' "${gst_args[*]}"
    done
    return 0
  fi

  require_root
  log "Starting ${#CAMERA_LIST[@]}-camera VCU2 encode with ${MODEL_NAME} (cameras=${CAMERA_LIST[*]}, ${CAMERA_WIDTH}x${CAMERA_HEIGHT}, fps=$FPS)"
  log "Encode settings: codec=${CODEC,,} (${ENCODER_ELEMENT}) dir=$OUTPUT_DIR bitrate=${ENCODE_BITRATE}kbps/camera convert-threads=$CONVERT_THREADS"
  log "Capture: format=$CAMERA_FORMAT mbus=$CAMERA_MEDIA_FORMAT io-mode=$IO_MODE"
  log "Inference: ${MODEL_NAME} on a ${TENSOR_WIDTH}x${TENSOR_HEIGHT} ${TENSOR_FORMAT} tensor, overlay drawn before encode"
  log "Bounded run: ${NUM_BUFFERS} frames per camera ($(( NUM_BUFFERS / FPS ))s at ${FPS}fps); Ctrl+C stops early"
  if (( LEAKY != 0 )); then
    log "Encoder queues are leaky: frames may be dropped and sizes will vary."
    log "Use --no-leaky when the point is to detect overload."
  else
    log "Encoder queues apply backpressure: no frames dropped, sizes reproducible"
  fi

  run_preflight
  setup_runtime_env

  local cam
  if (( SKIP_CAMERA_PROFILE == 0 )); then
    for cam in "${CAMERA_LIST[@]}"; do
      configure_camera_profile "$cam"
    done
  else
    log "Skipping camera profiles because SKIP_CAMERA_PROFILE=$SKIP_CAMERA_PROFILE"
  fi
  # From here a signal must not kill the script outright: the pipelines need
  # their EOS so the files stay playable. Switch to the record-only handler.
  trap on_interrupt INT TERM HUP
  trap on_sigpipe PIPE
  trap on_exit EXIT

  err_det_start
  launch_all
  if (( ${#CAM_PIDS[@]} == 0 )); then
    log "Interrupted before any pipeline started; nothing was recorded"
    err_det_stop
    exit 130
  fi
  wait_all
  err_det_stop
  report_results
}

main "$@"
