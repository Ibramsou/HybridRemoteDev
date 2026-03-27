#!/usr/bin/env bash
set -euo pipefail

MODE=""
MAIN_CLASS=""
JAR_PATH=""
PROGRAM_ARGS_RAW=""
VM_ARGS_RAW=""
DEBUG_PORT=""
VPS_PATH=""
PROJECT_SCOPE=""
GRADLE_TASKS_RAW=""
WORKING_DIR=""
LOCAL_PROJECT_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --main-class) MAIN_CLASS="$2"; shift 2 ;;
    --jar-path) JAR_PATH="$2"; shift 2 ;;
    --program-args) PROGRAM_ARGS_RAW="$2"; shift 2 ;;
    --vm-args) VM_ARGS_RAW="$2"; shift 2 ;;
    --debug-port) DEBUG_PORT="$2"; shift 2 ;;
    --vps-path) VPS_PATH="$2"; shift 2 ;;
    --project-scope) PROJECT_SCOPE="$2"; shift 2 ;;
    --gradle-tasks) GRADLE_TASKS_RAW="$2"; shift 2 ;;
    --working-dir) WORKING_DIR="$2"; shift 2 ;;
    --local-project-root) LOCAL_PROJECT_ROOT="$2"; shift 2 ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$MODE" || -z "$VPS_PATH" ]]; then
  echo "Missing required parameters: --mode and --vps-path are mandatory." >&2
  exit 2
fi

normalize_windows_path() {
  local p="$1"
  p="${p//\\//}"
  p="${p%/}"
  echo "$p"
}

translate_path_to_vps() {
  local original="$1"
  if [[ -z "$original" ]]; then
    echo ""
    return 0
  fi

  local p
  p="$(normalize_windows_path "$original")"

  local local_root="$(normalize_windows_path "$LOCAL_PROJECT_ROOT")"
  local lower_p="${p,,}"
  local lower_local_root="${local_root,,}"

  if [[ -n "$local_root" && "$lower_p" == "$lower_local_root"* ]]; then
    local rel="${p:${#local_root}}"
    rel="${rel#/}"
    echo "$VPS_PATH/${rel}"
    return 0
  fi

  if [[ -n "$PROJECT_SCOPE" ]]; then
    local marker="/${PROJECT_SCOPE}/"
    local lower_marker="${marker,,}"
    if [[ "$lower_p" == *"$lower_marker"* ]]; then
      local prefix_len
      prefix_len=$(awk -v a="$lower_p" -v b="$lower_marker" 'BEGIN{print index(a,b)}')
      if [[ "$prefix_len" -gt 0 ]]; then
        local start=$((prefix_len + ${#marker} - 1))
        local rel="${p:${start}}"
        rel="${rel#/}"
        echo "$VPS_PATH/${rel}"
        return 0
      fi
    fi
  fi

  # Already Linux-like or unknown; keep as-is.
  echo "$p"
}

build_debug_vm_arg() {
  if [[ -n "$DEBUG_PORT" ]]; then
    echo "-agentlib:jdwp=transport=dt_socket,server=y,suspend=n,address=*:${DEBUG_PORT}"
  fi
}

split_shell_words() {
  local raw="$1"
  if [[ -z "$raw" ]]; then
    return 0
  fi

  # xargs tokenization gives us shell-like quote handling without eval.
  printf '%s\n' "$raw" | xargs -n1 printf '%s\n'
}

translated_working_dir="$(translate_path_to_vps "$WORKING_DIR")"
translated_jar_path="$(translate_path_to_vps "$JAR_PATH")"

if [[ -n "$translated_working_dir" ]]; then
  mkdir -p "$translated_working_dir"
  cd "$translated_working_dir"
else
  mkdir -p "$VPS_PATH"
  cd "$VPS_PATH"
fi

debug_arg="$(build_debug_vm_arg)"

mapfile -t vm_parts < <(split_shell_words "$VM_ARGS_RAW")
mapfile -t prog_parts < <(split_shell_words "$PROGRAM_ARGS_RAW")
mapfile -t gradle_parts < <(split_shell_words "$GRADLE_TASKS_RAW")

case "$MODE" in
  java)
    if [[ -z "$MAIN_CLASS" ]]; then
      echo "Mode 'java' requires --main-class." >&2
      exit 2
    fi
    java_cmd=(java)
    if [[ ${#vm_parts[@]} -gt 0 ]]; then
      java_cmd+=("${vm_parts[@]}")
    fi
    if [[ -n "$debug_arg" ]]; then
      java_cmd+=("$debug_arg")
    fi
    java_cmd+=("$MAIN_CLASS")
    if [[ ${#prog_parts[@]} -gt 0 ]]; then
      java_cmd+=("${prog_parts[@]}")
    fi
    echo "[remote_wrapper] Executing Java main class: $MAIN_CLASS"
    "${java_cmd[@]}"
    ;;
  jar)
    if [[ -z "$translated_jar_path" ]]; then
      echo "Mode 'jar' requires --jar-path." >&2
      exit 2
    fi
    jar_cmd=(java)
    if [[ ${#vm_parts[@]} -gt 0 ]]; then
      jar_cmd+=("${vm_parts[@]}")
    fi
    if [[ -n "$debug_arg" ]]; then
      jar_cmd+=("$debug_arg")
    fi
    jar_cmd+=(-jar "$translated_jar_path")
    if [[ ${#prog_parts[@]} -gt 0 ]]; then
      jar_cmd+=("${prog_parts[@]}")
    fi
    echo "[remote_wrapper] Executing JAR: $translated_jar_path"
    "${jar_cmd[@]}"
    ;;
  gradle)
    if [[ ${#gradle_parts[@]} -eq 0 ]]; then
      echo "Mode 'gradle' requires --gradle-tasks." >&2
      exit 2
    fi
    gradle_cmd=()
    if [[ -x "./gradlew" ]]; then
      gradle_cmd=(./gradlew)
    else
      gradle_cmd=(gradle)
    fi
    gradle_cmd+=("${gradle_parts[@]}")
    echo "[remote_wrapper] Executing Gradle tasks: ${GRADLE_TASKS_RAW}"
    "${gradle_cmd[@]}"
    ;;
  *)
    echo "Unsupported mode: $MODE" >&2
    exit 2
    ;;
esac

