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

# One-time VEK385 camera/RPU initialization.
#
# This script deliberately stops after isp_media_server startup. Model-specific
# media formats, preprocessing controls, and GStreamer pipelines are owned by
# the camera_run_* scripts.
#
# --sensor selects a sensor type and explicit sensor IDs (FMC camera channel
# IDs). Every sensor type must be paired with one or more IDs; explicit
# TYPE:ID,... lists can select any supported camera, up to all six.
# The FMC sensor ID list maps each ID to an ISP; the loaded camera PDI device
# tree says which ISPs exist and which CSI-2 virtual channel each one
# receives. Do not configure absent cameras: that path can time out waiting
# for an RPU ACK.

set -euo pipefail

FMC_GIVEN=0
[[ -z "${FMC:-}" ]] || FMC_GIVEN=1
FMC="${FMC:-96716A}"
# Sensor types and IDs are selected only with --sensor TYPE:ID[,ID...].
SENSOR=""
DRY_RUN=0
LIST=0
readonly DT_ROOT="/sys/firmware/devicetree/base"
readonly ISP_COMPATIBLE="xlnx,visp-ss-lilo-1.0"
readonly MBOX_DRIVER_DIR="/sys/bus/platform/drivers/visp_mbox_driver"
readonly ISP_DRIVER_DIR="/sys/bus/platform/drivers/visp-isp-subdev-lilo"
TUNING_ROOT="/usr/share/Tuning_files"
SUPPORTED_CAMERAS_FILE="/usr/share/camera/supported_cameras.txt"
SUPPORTED_FMC_FILE="/usr/share/camera/supported_fmc.txt"
SUPPORTED_SENSOR_ID_FILE="/usr/share/camera/supported_sensorid.txt"
# Always supported; SUPPORTED_CAMERAS_FILE adds to them.
readonly DEFAULT_CAMERAS=(OX03F10 IMX728)

# Filled by load_supported_cameras(): the supported sensor types, built-in
# first, the TUNING_ROOT folder of each, and which ones are built in.
SUPPORTED_TYPES=()
declare -A CAMERA_DIR=()
declare -A CAMERA_BUILTIN=()

# Filled by load_supported_fmcs(): the FMC cards, built-in first, keyed by
# their lower-case name. FMC_SENSOR_IDS_OF holds the sensor IDs in ISP order
# of the built-in cards; cards from SUPPORTED_FMC_FILE share the sensor ID
# list of SUPPORTED_SENSOR_ID_FILE.
FMC_KEYS=()
declare -A FMC_NAME_OF=()
declare -A FMC_ID_OF=()
declare -A FMC_MCM_OF=()
declare -A FMC_SENSOR_IDS_OF=()
declare -A FMC_BUILTIN=()

# Filled by load_sensor_id_list() for cards from SUPPORTED_FMC_FILE:
# "list" with CUSTOM_SENSOR_IDS in ISP order, "any" when no list is given
# (CUSTOM_ANY_REASON says why), or "invalid" with CUSTOM_SENSOR_ID_ERROR.
CUSTOM_SENSOR_ID_MODE=""
CUSTOM_SENSOR_IDS=""
CUSTOM_ANY_REASON=""
CUSTOM_SENSOR_ID_ERROR=""

# Filled by resolve_fmc(): FMC_SENSOR_IDS[i] is the sensor ID wired to ISP i.
# SENSOR_ID_CHECK is 0 for a card without a sensor ID list; its sensor IDs
# then go to the ISPs in ascending order.
FMC_ID=""
HW_MCM=""
FMC_SENSOR_IDS=()
SENSOR_ID_CHECK=1
# Filled by discover_isps() for every ISP the PDI provides: its virtual
# channel, the RPU running its firmware, and its platform device name.
declare -A ISP_VC=()
declare -A ISP_RPU=()
declare -A ISP_DEVICE=()
# Filled by resolve_cameras(), one entry per selected camera in ISP order.
SEL_ISPS=()
SEL_IDS=()
SEL_TYPES=()
# Filled by resolve_cameras(): the sensor ID of each ISP, for messages.
declare -A ID_OF_ISP=()

log() {
  printf '[camera-init] %s\n' "$*"
}

die() {
  echo "ERROR: $*" >&2
  exit 2
}

usage() {
  cat <<EOF
Usage: $(basename "$0") --sensor TYPE:ID[,ID...] [--sensor TYPE:ID[,ID...]]... [--fmc=NAME] [--dry-run]
       $(basename "$0") --list [--fmc=NAME]

Initializes the selected cameras and starts isp_media_server. Unused ISPs are
left unconfigured. Model-specific media formats and preprocessing controls
are configured later by the camera_run_* scripts.

SENSOR (required for initialization; sensor type names are case-insensitive):
  TYPE:ID[,ID...]           Exactly these sensor IDs, all of sensor type TYPE;
                            explicit lists can include all six supported IDs

  TYPE is a supported camera; ID is the camera channel ID from the FMC wiring.
  The supported cameras are ${DEFAULT_CAMERAS[*]} and the cameras listed in
  ${SUPPORTED_CAMERAS_FILE}, each with a tuning folder in ${TUNING_ROOT}.
  The FMC cards are 96716A, 9296A, and the cards listed in
  ${SUPPORTED_FMC_FILE}. Those cards use the sensor IDs in
  ${SUPPORTED_SENSOR_ID_FILE}; with no IDs there, they accept any explicitly
  supplied sensor IDs and give them to the ISPs in ascending order. --list
  prints all of them.

Examples:
  $(basename "$0") --list
  $(basename "$0") --sensor Ox03F10:0,1,4,5,8,9
  $(basename "$0") --sensor ox03f10:0,1 --sensor IMX728:4,5,8,9

Options:
  --sensor TYPE:ID[,ID...], --sensor=TYPE:ID[,ID...], -s TYPE:ID[,ID...]
                            Select a sensor type and explicit sensor IDs;
                            required for initialization
  --list                    Print the supported cameras, every FMC card with
                            the sensor IDs that can be initialized now, and
                            exit
  --fmc=NAME                FMC card, any letter case (default: 96716A)
  --dry-run                 Print the resolved cameras and exit; requires --sensor
  -h, --help                Show this help message

Select each camera explicitly by its FMC channel ID. On a board with fewer
sensors connected than selected, configuring an absent sensor can time out
waiting for the RPU.

Environment:
  FMC=NAME                  Same as --fmc; the option overrides it
EOF
}

parse_args() {
  local -a sensors=()
  local value
  while (( $# > 0 )); do
    case "$1" in
      -s|--sensor)
        if (( $# < 2 )) || [[ "$2" == -* ]]; then
          die "$1 requires explicit sensor IDs (use TYPE:ID[,ID...])"
        fi
        sensors+=("$2")
        shift
        ;;
      --sensor=*) sensors+=("${1#--sensor=}") ;;
      -sensor) die "use --sensor (two dashes) or -s" ;;
      --cameras=*) die "--cameras was removed; select cameras with --sensor TYPE:ID[,ID...] (see --help)" ;;
      --fmc=*) FMC="${1#--fmc=}"; FMC_GIVEN=1 ;;
      --list) LIST=1 ;;
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  for value in "${sensors[@]}"; do
    [[ -n "${value// /}" ]] || die "empty --sensor value"
    if [[ "${value,,}" =~ ^[a-z][a-z0-9]*$ ]]; then
      die "sensor type '$value' requires explicit sensor IDs; use --sensor TYPE:ID[,ID...]"
    fi
    [[ "${value,,}" =~ ^[a-z][a-z0-9]*:[0-9]+(,[0-9]+)*$ ]] ||
      die "bad --sensor value '$value' (use TYPE:ID[,ID...])"
  done
  if (( ${#sensors[@]} > 0 )); then
    SENSOR="${sensors[*]}"
  fi
  (( LIST )) || [[ -n "${SENSOR// /}" ]] || die "--sensor is required: provide --sensor TYPE:ID[,ID...] (see --help)"
}

add_fmc() {
  local key="${1,,}"
  FMC_KEYS+=("$key")
  FMC_NAME_OF[$key]="$1"
  FMC_ID_OF[$key]="$2"
  FMC_MCM_OF[$key]="$3"
}

fmc_names() {
  local key
  local -a names=()
  for key in "${FMC_KEYS[@]}"; do names+=("${FMC_NAME_OF[$key]}"); done
  echo "${names[*]}"
}

# Fills the FMC tables with the built-in cards, then adds the cards of
# SUPPORTED_FMC_FILE, one per line as NAME FMC_ID HW_MCM; blank lines and
# # comments are ignored. A bad line, or one naming a built-in card, is
# skipped with a warning: built-in cards keep their values.
load_supported_fmcs() {
  local line name fmc_id hw_mcm extra key
  FMC_KEYS=() FMC_NAME_OF=() FMC_ID_OF=() FMC_MCM_OF=() FMC_SENSOR_IDS_OF=() FMC_BUILTIN=()
  add_fmc 96716A 1 1
  # Deserializer 1 -> 0,1 (ISP 0,1); deserializer 3 -> 4,5 (ISP 2,3);
  # deserializer 5 -> 8,9 (ISP 4,5).
  FMC_SENSOR_IDS_OF[96716a]="0 1 4 5 8 9"
  add_fmc 9296A 0 0
  FMC_SENSOR_IDS_OF[9296a]="2 3 6 7"
  for key in "${FMC_KEYS[@]}"; do FMC_BUILTIN[$key]=1; done

  if [[ ! -r "$SUPPORTED_FMC_FILE" ]]; then
    log "INFO: $SUPPORTED_FMC_FILE not found; using the built-in FMC cards $(fmc_names)"
    return 0
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line//$'\r'/}"
    name="" fmc_id="" hw_mcm="" extra=""
    read -r name fmc_id hw_mcm extra <<< "$line" || true
    [[ -n "$name" ]] || continue
    if [[ -n "$extra" || ! "$name" =~ ^[A-Za-z0-9]+$ || ! "$fmc_id" =~ ^[0-9]+$ ||
          ! "$hw_mcm" =~ ^[01]$ ]]; then
      echo "WARNING: bad line '$name${fmc_id:+ $fmc_id}${hw_mcm:+ $hw_mcm}${extra:+ $extra}' in $SUPPORTED_FMC_FILE (use NAME FMC_ID HW_MCM); skipped" >&2
      continue
    fi
    key="${name,,}"
    if [[ -n "${FMC_BUILTIN[$key]:-}" ]]; then
      echo "WARNING: FMC '$name' in $SUPPORTED_FMC_FILE is a built-in card; line ignored" >&2
      continue
    fi
    if [[ -n "${FMC_NAME_OF[$key]:-}" ]]; then
      echo "WARNING: FMC '$name' is listed more than once in $SUPPORTED_FMC_FILE; the first line is used" >&2
      continue
    fi
    add_fmc "$name" "$((10#$fmc_id))" "$hw_mcm"
  done < "$SUPPORTED_FMC_FILE"
}

# Sets the CUSTOM_SENSOR_ID_* state from SUPPORTED_SENSOR_ID_FILE, which
# holds one line SENSOR_ID : ID ID ... (spaces or commas between IDs);
# blank lines and # comments are ignored. No IDs, or no file, means no
# sensor ID list.
load_sensor_id_list() {
  local line found=0 token
  local -a tokens=()
  local -A seen=()
  CUSTOM_SENSOR_ID_MODE="any" CUSTOM_SENSOR_IDS="" CUSTOM_SENSOR_ID_ERROR=""
  if [[ ! -r "$SUPPORTED_SENSOR_ID_FILE" ]]; then
    CUSTOM_ANY_REASON="${SUPPORTED_SENSOR_ID_FILE##*/} not found"
    return 0
  fi
  CUSTOM_ANY_REASON="SENSOR_ID is empty"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line//$'\r'/}"
    [[ -n "${line//[[:space:]]/}" ]] || continue
    if [[ ! "$line" =~ ^[[:space:]]*[Ss][Ee][Nn][Ss][Oo][Rr]_[Ii][Dd][[:space:]]*:(.*)$ ]]; then
      CUSTOM_SENSOR_ID_ERROR="has a bad line '$line'"
      break
    fi
    if (( found )); then
      CUSTOM_SENSOR_ID_ERROR="has more than one SENSOR_ID line"
      break
    fi
    found=1
    read -r -a tokens <<< "${BASH_REMATCH[1]//,/ }" || true
    for token in "${tokens[@]}"; do
      if [[ ! "$token" =~ ^[0-9]+$ ]]; then
        CUSTOM_SENSOR_ID_ERROR="has '$token', which is not a sensor ID"
        break 2
      fi
      token=$((10#$token))
      if [[ -n "${seen[$token]:-}" ]]; then
        CUSTOM_SENSOR_ID_ERROR="lists sensor ID $token more than once"
        break 2
      fi
      seen[$token]=1
      CUSTOM_SENSOR_IDS+="${CUSTOM_SENSOR_IDS:+ }$token"
    done
  done < "$SUPPORTED_SENSOR_ID_FILE"
  (( found )) || [[ -n "$CUSTOM_SENSOR_ID_ERROR" ]] || CUSTOM_SENSOR_ID_ERROR="has no SENSOR_ID line"
  if [[ -n "$CUSTOM_SENSOR_ID_ERROR" ]]; then
    CUSTOM_SENSOR_ID_MODE="invalid"
    CUSTOM_SENSOR_IDS=""
  elif [[ -n "$CUSTOM_SENSOR_IDS" ]]; then
    CUSTOM_SENSOR_ID_MODE="list"
  fi
}

# Sets FMC, FMC_ID, HW_MCM, FMC_SENSOR_IDS and SENSOR_ID_CHECK for the
# selected card. A bad SUPPORTED_SENSOR_ID_FILE stops only a card that uses
# it; with a built-in card it is a warning.
resolve_fmc() {
  local key="${FMC,,}"
  [[ -n "${FMC_NAME_OF[$key]:-}" ]] ||
    die "unsupported FMC '$FMC' (supported: $(fmc_names))"
  FMC="${FMC_NAME_OF[$key]}"
  FMC_ID="${FMC_ID_OF[$key]}"
  HW_MCM="${FMC_MCM_OF[$key]}"
  if [[ -n "${FMC_BUILTIN[$key]:-}" ]]; then
    read -r -a FMC_SENSOR_IDS <<< "${FMC_SENSOR_IDS_OF[$key]}"
    if [[ "$CUSTOM_SENSOR_ID_MODE" == invalid ]]; then
      echo "WARNING: $SUPPORTED_SENSOR_ID_FILE $CUSTOM_SENSOR_ID_ERROR; built-in cards use their built-in sensor IDs" >&2
    fi
    return 0
  fi
  case "$CUSTOM_SENSOR_ID_MODE" in
    list) read -r -a FMC_SENSOR_IDS <<< "$CUSTOM_SENSOR_IDS" ;;
    any) SENSOR_ID_CHECK=0 ;;
    *) die "$SUPPORTED_SENSOR_ID_FILE $CUSTOM_SENSOR_ID_ERROR (use 'SENSOR_ID : ID ID ...', or 'SENSOR_ID :' for no sensor ID check)" ;;
  esac
}

# Sets TUNING_DIR, CALIB_FILE, AUTO_FILE and MANU_FILE from one sensor tuning
# folder: a calibration file X.json with auto_X.json and manual_X.json next to
# it, in the folder or in one subfolder (a per-resolution folder). Fails
# unless exactly one such set exists.
find_tuning() {
  local dir="$1" calib base
  local -a found=()
  for calib in "$dir"/*.json "$dir"/*/*.json; do
    [[ -f "$calib" ]] || continue
    base="${calib##*/}"
    [[ "$base" != auto_* && "$base" != manual_* ]] || continue
    [[ -f "${calib%/*}/auto_$base" && -f "${calib%/*}/manual_$base" ]] || continue
    found+=("$calib")
  done
  (( ${#found[@]} == 1 )) || return 1
  TUNING_DIR="${found[0]%/*}"
  CALIB_FILE="${found[0]##*/}"
  AUTO_FILE="auto_$CALIB_FILE"
  MANU_FILE="manual_$CALIB_FILE"
}

# Prints the TUNING_ROOT folder of a camera name: the folder of exactly that
# name, or else the only folder whose name matches it ignoring case.
camera_folder() {
  local name="$1" dir
  local -a found=()
  if [[ -d "$TUNING_ROOT/$name" ]]; then
    echo "$name"
    return 0
  fi
  for dir in "$TUNING_ROOT"/*/; do
    dir="${dir%/}"
    dir="${dir##*/}"
    [[ "${dir,,}" != "${name,,}" ]] || found+=("$dir")
  done
  (( ${#found[@]} == 1 )) || return 1
  echo "${found[0]}"
}

# Fills SUPPORTED_TYPES, CAMERA_DIR and CAMERA_BUILTIN from DEFAULT_CAMERAS
# and then SUPPORTED_CAMERAS_FILE, which adds one camera per line, named
# like its TUNING_ROOT folder in any letter case; blank lines and # comments
# are ignored. The sensor type is the name in lower case. A camera without a
# complete tuning set is skipped with a warning.
load_supported_cameras() {
  local -a names=("${DEFAULT_CAMERAS[@]}")
  local -A seen=()
  local line name type folder
  for name in "${DEFAULT_CAMERAS[@]}"; do CAMERA_BUILTIN[${name,,}]=1; done
  if [[ -r "$SUPPORTED_CAMERAS_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%%#*}"
      line="${line//[$' \t\r']/}"
      [[ -z "$line" ]] || names+=("$line")
    done < "$SUPPORTED_CAMERAS_FILE"
  else
    log "INFO: $SUPPORTED_CAMERAS_FILE not found; using the built-in cameras ${DEFAULT_CAMERAS[*]}"
  fi
  for name in "${names[@]}"; do
    type="${name,,}"
    if [[ ! "$type" =~ ^[a-z][a-z0-9]*$ ]]; then
      echo "WARNING: camera '$name' in $SUPPORTED_CAMERAS_FILE is not a plain sensor name; skipped" >&2
      continue
    fi
    [[ -z "${seen[$type]:-}" ]] || continue
    seen[$type]=1
    if ! folder="$(camera_folder "$name")"; then
      echo "WARNING: camera '$name' has no tuning folder in $TUNING_ROOT (or several that differ only in letter case); skipped" >&2
      continue
    fi
    if ! find_tuning "$TUNING_ROOT/$folder"; then
      echo "WARNING: camera '$name' has no single complete tuning set (X.json, auto_X.json, manual_X.json) in $TUNING_ROOT/$folder; skipped" >&2
      continue
    fi
    SUPPORTED_TYPES+=("$type")
    CAMERA_DIR[$type]="$folder"
  done
}

# Sets TUNING_DIR, CALIB_FILE, AUTO_FILE and MANU_FILE for one supported
# sensor type, or dies naming the supported ones.
sensor_tuning() {
  [[ -n "${CAMERA_DIR[$1]:-}" ]] && find_tuning "$TUNING_ROOT/${CAMERA_DIR[$1]}" ||
    die "unsupported sensor type '$1' (supported: ${SUPPORTED_TYPES[*]:-none}; see --list)"
}

dt_u32() {
  od -An -tu4 --endian=big "$1" | tr -d ' \n'
}

# Fills ISP_VC, ISP_RPU and ISP_DEVICE from the camera ISP nodes of the loaded
# device tree. A node named visp_ss@b0014000 is platform device
# b0014000.visp_ss.
discover_isps() {
  local compat node name isp vc_file
  while IFS= read -r compat; do
    tr '\0' '\n' < "$compat" | grep -qx "$ISP_COMPATIBLE" || continue
    node="${compat%/compatible}"
    isp="$(dt_u32 "$node/isp_id")"
    for vc_file in "$node"/xlnx,iba*_vcid; do
      [[ -e "$vc_file" ]] && ISP_VC[$isp]="$(dt_u32 "$vc_file")"
    done
    [[ -n "${ISP_VC[$isp]:-}" ]] || die "ISP $isp in the device tree has no xlnx,iba*_vcid property"
    ISP_RPU[$isp]="$(dt_u32 "$node/xlnx,rpu")"
    name="$(basename "$node")"
    ISP_DEVICE[$isp]="${name#*@}.${name%%@*}"
  done < <(find "$DT_ROOT" -maxdepth 3 -name compatible 2>/dev/null)
}

require_isps() {
  (( ${#ISP_VC[@]} > 0 )) ||
    die "no camera ISP ($ISP_COMPATIBLE) in the device tree; load the camera PDI overlay first"
}

# Prints the ISPs of the loaded camera PDI in ascending order.
pdi_isps() {
  (( ${#ISP_VC[@]} > 0 )) || return 0
  printf '%s\n' "${!ISP_VC[@]}" | sort -n | tr '\n' ' ' | sed 's/ $//'
}

# Prints the state of an ISP: ready, failed (its firmware or driver did not
# start), absent (not in the loaded camera PDI), or nopdi.
isp_state() {
  if (( ${#ISP_VC[@]} == 0 )); then
    echo nopdi
  elif [[ -z "${ISP_VC[$1]:-}" ]]; then
    echo absent
  elif ! mbox_bound "${ISP_RPU[$1]}" || ! isp_bound "${ISP_DEVICE[$1]}"; then
    echo failed
  else
    echo ready
  fi
}

# Prints one FMC card for --list: its values, then its sensor IDs grouped by
# the state of the ISP each one feeds.
list_fmc() {
  local key="$1" mark="" ids isp state isps
  local -a list=()
  local -A ids_in=()
  if [[ "$key" == "${FMC,,}" ]]; then
    if (( FMC_GIVEN )); then mark=" (selected)"; else mark=" (default)"; fi
  fi
  local head="  ${FMC_NAME_OF[$key]}$mark  fmc_id ${FMC_ID_OF[$key]}  hw_mcm ${FMC_MCM_OF[$key]}"
  if [[ -n "${FMC_BUILTIN[$key]:-}" ]]; then
    ids="${FMC_SENSOR_IDS_OF[$key]}"
  elif [[ "$CUSTOM_SENSOR_ID_MODE" == list ]]; then
    ids="$CUSTOM_SENSOR_IDS"
  elif [[ "$CUSTOM_SENSOR_ID_MODE" == any ]]; then
    isps="$(pdi_isps)"
    echo "$head  sensor IDs any ($CUSTOM_ANY_REASON)"
    if [[ -n "$isps" ]]; then
      echo "    any IDs assigned in ascending order to ISPs $isps"
    else
      echo "    any IDs assigned in ascending order to ISPs: none (no camera PDI loaded)"
    fi
    return 0
  else
    echo "$head"
    echo "    unusable: ${SUPPORTED_SENSOR_ID_FILE##*/} $CUSTOM_SENSOR_ID_ERROR"
    return 0
  fi
  echo "$head  sensor IDs $ids"
  read -r -a list <<< "$ids"
  for isp in "${!list[@]}"; do
    state="$(isp_state "$isp")"
    ids_in[$state]+="${ids_in[$state]:+ }${list[isp]}"
  done
  [[ -z "${ids_in[ready]:-}" ]] || echo "    ready: ${ids_in[ready]}"
  [[ -z "${ids_in[failed]:-}" ]] || echo "    firmware or driver did not start: ${ids_in[failed]}"
  [[ -z "${ids_in[absent]:-}" ]] || echo "    not in the loaded PDI: ${ids_in[absent]}"
  [[ -z "${ids_in[nopdi]:-}" ]] || echo "    no camera PDI loaded: ${ids_in[nopdi]}"
}

# Prints the supported cameras, the ISPs of the loaded camera PDI, and every
# FMC card with the sensor IDs that can be initialized now, for --list.
list_cameras() {
  local type isp key isps failed=""
  echo "Cameras:"
  for type in "${SUPPORTED_TYPES[@]}"; do
    echo "  $type${CAMERA_BUILTIN[$type]:+ (built-in)}"
  done
  (( ${#SUPPORTED_TYPES[@]} > 0 )) || echo "  none"
  echo
  isps="$(pdi_isps)"
  if [[ -z "$isps" ]]; then
    echo "Camera ISPs in the loaded PDI: none (no camera PDI loaded)"
  else
    for isp in $isps; do
      [[ "$(isp_state "$isp")" == ready ]] || failed+="${failed:+ }$isp"
    done
    if [[ "$failed" == *" "* ]]; then
      echo "Camera ISPs in the loaded PDI: $isps (ISPs $failed: firmware or driver did not start)"
    elif [[ -n "$failed" ]]; then
      echo "Camera ISPs in the loaded PDI: $isps (ISP $failed: firmware or driver did not start)"
    else
      echo "Camera ISPs in the loaded PDI: $isps"
    fi
  fi
  echo
  echo "FMC cards:"
  for key in "${FMC_KEYS[@]}"; do
    list_fmc "$key"
  done
}

usable_ids() {
  local isp
  local -a ids=()
  for isp in "${!FMC_SENSOR_IDS[@]}"; do
    [[ -n "${ISP_VC[$isp]:-}" ]] && ids+=("${FMC_SENSOR_IDS[isp]}")
  done
  echo "${ids[*]}"
}

# Prints the FMC ISP for a sensor ID, or nothing when the FMC has no such port.
fmc_isp_of_id() {
  local id="$1" isp
  for isp in "${!FMC_SENSOR_IDS[@]}"; do
    if [[ "${FMC_SENSOR_IDS[isp]}" == "$id" ]]; then
      echo "$isp"
      return 0
    fi
  done
}

# Dies with every requested sensor ID that cannot be used, so one run shows
# them all. Arguments are space-separated lists.
report_unusable_ids() {
  local off_fmc="$1" no_isp_ids="$2" no_isps="$3"
  local -a off=($off_fmc) ids=($no_isp_ids) isps=($no_isps) reasons=()
  if (( ${#off[@]} == 1 )); then
    reasons+=("sensor ID ${off[0]} is not on FMC $FMC (valid: ${FMC_SENSOR_IDS[*]})")
  elif (( ${#off[@]} > 1 )); then
    reasons+=("sensor IDs ${off[*]} are not on FMC $FMC (valid: ${FMC_SENSOR_IDS[*]})")
  fi
  if (( ${#ids[@]} == 1 )); then
    reasons+=("sensor ID ${ids[0]} needs ISP ${isps[0]}, which the loaded camera PDI does not have (usable: $(usable_ids))")
  elif (( ${#ids[@]} > 1 )); then
    reasons+=("sensor IDs ${ids[*]} need ISPs ${isps[*]}, which the loaded camera PDI does not have (usable: $(usable_ids))")
  fi
  (( ${#reasons[@]} == 0 )) && return 0
  printf 'ERROR: %s\n' "${reasons[@]}" >&2
  exit 2
}

# Gives sensor IDs, without a sensor ID list for the FMC, to the ISPs of the
# loaded camera PDI in ascending order. Arguments are the type_of_id entries
# as ID=TYPE words; fills type_of_isp and id_of_isp of resolve_cameras().
assign_ids_in_order() {
  local -a ids=() isps=() extra=()
  local -A type_of=()
  local word i
  for word in "$@"; do type_of[${word%%=*}]="${word#*=}"; done
  read -r -a ids <<< "$(printf '%s\n' "${!type_of[@]}" | sort -n | tr '\n' ' ')"
  read -r -a isps <<< "$(pdi_isps)"
  for i in "${!ids[@]}"; do
    if (( i >= ${#isps[@]} )); then
      extra+=("${ids[i]}")
      continue
    fi
    type_of_isp[${isps[i]}]="${type_of[${ids[i]}]}"
    id_of_isp[${isps[i]}]="${ids[i]}"
  done
  (( ${#extra[@]} == 0 )) && return 0
  local what="sensor ID ${extra[0]} has"
  (( ${#extra[@]} == 1 )) || what="sensor IDs ${extra[*]} have"
  die "$what no ISP: FMC $FMC has no sensor ID list, so sensor IDs go in ascending order to ISPs ${isps[*]} of the loaded camera PDI"
}

# Resolves the validated TYPE:ID[,ID...] groups in SENSOR into SEL_ISPS,
# SEL_IDS and SEL_TYPES, sorted by ISP.
resolve_cameras() {
  local -A type_of_isp=() id_of_isp=() seen=()
  local -a groups=() ids=() type_of_id=()
  local group type id isp off_fmc="" no_isp_ids="" no_isps=""

  read -r -a groups <<< "$SENSOR"
  (( ${#groups[@]} > 0 )) || die "--sensor is required (see --help)"
  for group in "${groups[@]}"; do
    group="${group,,}"
    type="${group%%:*}"
    IFS=',' read -r -a ids <<< "${group#*:}"
    sensor_tuning "$type"
    for id in "${ids[@]}"; do
      id=$((10#$id))
      [[ -z "${seen[$id]:-}" ]] || die "sensor ID $id is listed more than once"
      seen[$id]=1
      if (( ! SENSOR_ID_CHECK )); then
        type_of_id+=("$id=$type")
        continue
      fi
      isp="$(fmc_isp_of_id "$id")"
      if [[ -z "$isp" ]]; then
        off_fmc+="$id "
        continue
      fi
      if [[ -z "${ISP_VC[$isp]:-}" ]]; then
        no_isp_ids+="$id "
        no_isps+="$isp "
        continue
      fi
      type_of_isp[$isp]="$type"
      id_of_isp[$isp]="$id"
    done
  done
  report_unusable_ids "$off_fmc" "$no_isp_ids" "$no_isps"
  (( SENSOR_ID_CHECK )) || assign_ids_in_order "${type_of_id[@]}"

  (( ${#type_of_isp[@]} > 0 )) || die "no usable camera for FMC $FMC on the loaded camera PDI"
  for isp in $(printf '%s\n' "${!type_of_isp[@]}" | sort -n); do
    SEL_ISPS+=("$isp")
    SEL_IDS+=("${id_of_isp[$isp]}")
    SEL_TYPES+=("${type_of_isp[$isp]}")
  done
  if (( SENSOR_ID_CHECK )); then
    for isp in "${!FMC_SENSOR_IDS[@]}"; do ID_OF_ISP[$isp]="${FMC_SENSOR_IDS[isp]}"; done
  else
    for isp in "${!id_of_isp[@]}"; do ID_OF_ISP[$isp]="${id_of_isp[$isp]}"; done
  fi
}

mbox_bound() {
  compgen -G "${MBOX_DRIVER_DIR}/*visp_mbox_rpu_$1" >/dev/null
}

isp_bound() {
  [[ -e "${ISP_DRIVER_DIR}/$1" ]]
}

rpu_kernel_error() {
  dmesg 2>/dev/null | grep -m1 -E "visp_mbox_rpu_$1: INIT_FIRMWARE sync failed" || true
}

# Reports ISPs whose RPU firmware or driver failed to start. The RPU firmware
# can miss its INIT_FIRMWARE handshake at PDI load; the remoteproc then still
# reports "running", so the driver bindings are the reliable signal. Stops
# when a selected camera is affected and warns otherwise.
check_isp_health() {
  local -A failed_isps_of_rpu=() selected=()
  local isp rpu id fatal=0 available="" line reason kernel
  for isp in "${SEL_ISPS[@]}"; do selected[$isp]=1; done

  for isp in $(printf '%s\n' "${!ISP_VC[@]}" | sort -n); do
    if ! mbox_bound "${ISP_RPU[$isp]}" || ! isp_bound "${ISP_DEVICE[$isp]}"; then
      failed_isps_of_rpu[${ISP_RPU[$isp]}]+="$isp "
    elif [[ -n "${ID_OF_ISP[$isp]:-}" ]]; then
      available+="${ID_OF_ISP[$isp]} "
    fi
  done
  (( ${#failed_isps_of_rpu[@]} > 0 )) || return 0

  for rpu in $(printf '%s\n' "${!failed_isps_of_rpu[@]}" | sort -n); do
    local isps="${failed_isps_of_rpu[$rpu]% }" ids="" affected=0
    for isp in $isps; do
      [[ -n "${ID_OF_ISP[$isp]:-}" ]] && ids+="${ID_OF_ISP[$isp]} "
      [[ -n "${selected[$isp]:-}" ]] && affected=1
    done
    if mbox_bound "$rpu"; then
      reason="the ISP driver did not probe"
    else
      reason="the RPU $rpu ISP firmware did not complete INIT_FIRMWARE"
    fi
    ids="${ids% }"
    if (( SENSOR_ID_CHECK )); then
      line="ISPs ${isps// /, } (sensor IDs ${ids:-none on FMC $FMC}) are unavailable: $reason"
    else
      line="ISPs ${isps// /, } (sensor IDs ${ids:-none selected}) are unavailable: $reason"
    fi
    kernel="$(rpu_kernel_error "$rpu")"
    if (( affected )); then
      fatal=1
      echo "ERROR: $line" >&2
      [[ -z "$kernel" ]] || echo "ERROR: kernel: ${kernel#*] }" >&2
    else
      log "WARNING: $line; not selected, continuing"
    fi
  done
  if (( fatal && SENSOR_ID_CHECK )); then
    echo "ERROR: reload the camera PDI before isp_media_server starts, or select only available sensor IDs: ${available:-none}" >&2
    exit 1
  elif (( fatal )); then
    echo "ERROR: reload the camera PDI before isp_media_server starts; FMC $FMC has no sensor ID list, so its sensor IDs always go to ISPs $(pdi_isps) in order" >&2
    exit 1
  fi
}

print_cameras() {
  local i isp
  log "FMC=$FMC (fmc_id=$FMC_ID, hw_mcm=$HW_MCM), $(( ${#SEL_ISPS[@]} )) camera(s):"
  for i in "${!SEL_ISPS[@]}"; do
    isp="${SEL_ISPS[i]}"
    log "  sensor ID ${SEL_IDS[i]} -> ISP $isp, vc_id ${ISP_VC[$isp]}, sensor ${SEL_TYPES[i]}"
  done
}

check_prerequisites() {
  local cmd type isp file
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "ERROR: run as root" >&2
    exit 1
  fi
  log "Checking required camera initialization commands"
  for cmd in isp_media_server pgrep setsid; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "ERROR: required command not found: $cmd" >&2
      exit 1
    fi
  done
  for type in $(printf '%s\n' "${SEL_TYPES[@]}" | sort -u); do
    sensor_tuning "$type"
    for file in "$CALIB_FILE" "$AUTO_FILE" "$MANU_FILE"; do
      if [[ ! -r "$TUNING_DIR/$file" ]]; then
        echo "ERROR: missing or unreadable tuning file: $TUNING_DIR/$file" >&2
        exit 1
      fi
    done
  done
  if [[ ! -w /sys/module/visp_lilo/parameters/fmc_id ]]; then
    echo "ERROR: missing or unwritable visp_lilo FMC control; load the camera PDI overlay first" >&2
    exit 1
  fi
  for isp in "${SEL_ISPS[@]}"; do
    if [[ ! -w "/proc/vsi/isp_subdev${isp}" ]]; then
      echo "ERROR: missing or unwritable /proc/vsi/isp_subdev${isp}: ISP ${isp} is in the device tree but its driver did not probe" >&2
      echo "ERROR: check dmesg for visp and RPU firmware errors" >&2
      exit 1
    fi
  done
}

# Apply one sensor's identity, virtual channel, and tuning files.
configure_sensor() {
  local isp="$1" sensor_id="$2" type="$3"
  local node="/proc/vsi/isp_subdev${isp}"

  sensor_tuning "$type"
  log "Configuring ISP $isp (sensor=$type, sensor_id=$sensor_id, vc_id=${ISP_VC[$isp]})"
  echo 0 sensor_id="$sensor_id" > "$node"
  echo 0 sensor="$type" > "$node"
  if [[ "$HW_MCM" -eq 1 ]]; then
    echo 0 hw_mcm=1 > "$node"
  fi
  echo 0 vc_id="${ISP_VC[$isp]}" > "$node"
  echo 0 calib="${TUNING_DIR}/${CALIB_FILE}" > "$node"
  echo 0 auto_json="${TUNING_DIR}/${AUTO_FILE}" > "$node"
  echo 0 manu_json="${TUNING_DIR}/${MANU_FILE}" > "$node"
  sleep 1
}

start_media_server() {
  local pid
  log "Checking whether isp_media_server is already running"
  # Linux truncates the process comm name to 15 characters.
  if pid="$(pgrep -xo isp_media_serve)"; then
    log "isp_media_server is already running (pid=$pid)"
  else
    # Keep stdout/stderr attached to the invoking terminal for live diagnostics
    # while starting a new session so the server survives terminal hangup.
    log "Starting isp_media_server with terminal-visible diagnostics"
    setsid isp_media_server &
  fi

  sleep 5

  # Re-discover the process after startup so a failed launch is reported.
  if ! pid="$(pgrep -xo isp_media_serve)" || ! kill -0 "$pid" 2>/dev/null; then
    echo "ERROR: isp_media_server is not running; see terminal output" >&2
    exit 1
  fi
  log "isp_media_server is alive (pid=$pid)"
}

main() {
  local i
  parse_args "$@"
  load_supported_cameras
  load_supported_fmcs
  load_sensor_id_list
  resolve_fmc
  discover_isps
  if (( LIST )); then
    list_cameras
    return 0
  fi
  require_isps
  resolve_cameras
  print_cameras
  check_isp_health
  if (( DRY_RUN != 0 )); then
    return 0
  fi
  check_prerequisites
  log "Selecting FMC through visp_lilo"
  echo "$FMC_ID" > /sys/module/visp_lilo/parameters/fmc_id
  for i in "${!SEL_ISPS[@]}"; do
    configure_sensor "${SEL_ISPS[i]}" "${SEL_IDS[i]}" "${SEL_TYPES[i]}"
  done
  start_media_server
  log "Camera initialization complete"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
