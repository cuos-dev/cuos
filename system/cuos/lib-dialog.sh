#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

export DIALOGRC="${SCRIPT_DIR}/dialog.rc"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-virt.sh"
VIRT_TYPE="$(detect_virt)"
if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
  exit 0
fi

cuos() {
  [[ -n "${TEST:-}" ]] && return
  "${SCRIPT_DIR}/api.sh" "$@"
}
export -f cuos

CUOS_VERSION="$(cuos version)"
CUOS_VERSION="${CUOS_VERSION/*\//}"

term() {
  if [[ -n "${TEST:-}" ]]; then "$@"; return; fi
  LANG=C TERM=linux "$@" >/dev/tty42 </dev/tty42
}
term_all() {
  if [[ -n "${TEST:-}" ]]; then "$@"; return; fi
  LANG=C TERM=linux "$@" >/dev/tty42 2>/dev/tty42 </dev/tty42
}
term_output() {
  if [[ -n "${TEST:-}" ]]; then "$@"; return; fi
  LANG=C TERM=linux "$@" >/dev/tty42
}

cuos_dialog() {
  dialog \
    --colors \
    --no-trim \
    --no-collapse \
    --erase-on-exit \
    --cursor-off-label \
    --cr-wrap \
    --backtitle "Version: ${CUOS_VERSION}" \
    "$@"
}


change_vt() {
  #alternative: TERM=linux setsid -w openvt -s -e -w -- dialog --clear --yesno Hi 6 40
  if [[ -z "${TEST:-}" && -z "${DIALOG_SUB:-}" ]]; then
    export DIALOG_SUB=1

    VT_OLD="$(fgconsole)"
    chvt 42

    # shellcheck disable=SC2317,SC2329
    function finish {
      chvt "${VT_OLD}"
      deallocvt 42
    }
    trap finish EXIT
  fi
}

input_term_dialog() {
  change_stdout_stderr term cuos_dialog "$@"
}

change_stdout_stderr() {
  "$@" 3>&1 1>&2 2>&3
}

fmenu() {
  input_term_dialog \
    --clear \
    --no-cancel \
    --cancel-label "Back" \
    --no-hot-list \
    --no-tags \
    --title "$1" \
    --cancel-label "Back" \
    --menu "$2" "${3:-15}" "${4:-72}" "${5:-8}" \
    "${@:6}"
}
msg() {
  term cuos_dialog \
    --title "${2:-Info}" \
    --msgbox "$1" "${3:-9}" "${4:-70}"
}
input() {
  choose_kb input_term_dialog \
    --title "${3:-Input}" \
    --inputbox "$1" "${4:-9}" "${5:-70}" "${2:-}"
}
prgbox(){
  term cuos_dialog \
    --title "${2:-}" \
    --scrollbar \
    --prgbox "" "$1" "${3:-22}" "${4:-90}"
}
pwbox() {
  choose_kb input_term_dialog \
    --title "${2:-Password}" \
    --insecure \
    --passwordbox "$1" "${3:-9}" "${4:-70}"
}
choose_kb() {
  if [[ "$(type -t "get_keyboard")" != "function" || \
    "$(type -t "choose_keyboard")" != "function" ]]; then "$@"; return "$?"; fi

  local keyboard
  keyboard="Keyboard: $(get_keyboard | tr '[:lower:]' '[:upper:]')"
  local dialog_cmd="$1"
  shift
  local output
  output="$("${dialog_cmd}" \
    --help-button \
    --help-label "${keyboard}" \
    "$@")"
  R="$?"
  if [[ "$R" == "2" ]]; then
    choose_keyboard
    choose_kb "${dialog_cmd}" "$@"
    return "$?"
  fi
  echo "${output}"
  return "${R}"
}

api_stream() {
  # Stream API output in prgbox
  # Usage: api_stream <title> <action> [args...]
  local title="$1"; shift
  prgbox "$*" "$title" 22 90
}

api_stream_size() {
  # Stream API output in prgbox
  # Usage: api_stream <title> <h> <w> <action> [args...]
  local title="$1"; shift
  local h="$1"; shift
  local w="$1"; shift
  prgbox "$*" "$title" "$h" "$w"
}

api_stream_background() {
  local title="$1"; shift

  # open subshell for own trap
  (
    local tmpfile

    # shellcheck disable=SC2317,SC2329
    cleanup() {
      [[ -n "${tmpfile}" ]] && rm -f "$tmpfile"
    }
    trap cleanup EXIT

    tmpfile=$(mktemp)
    echo -n "${DIALOG_HEADER:-""}" >"$tmpfile"

    "$@" >> "$tmpfile" 2>&1 &
    local command_pid=$!

    term cuos_dialog \
      --exit-label "OK" \
      --title "$title" \
      --tailbox "$tmpfile" 22 90

    kill "$command_pid" >/dev/null 2>&1
    rm -f "$tmpfile"
  )
}

yesno() {
  term cuos_dialog \
    --title "${2:-Confirm}" \
    --yesno "$1" "${3:-9}" "${4:-70}"
}

valid_hostname() {
  local h="$1"
  [[ -n "$h" && ${#h} -le 253 ]] || return 1
  IFS='.' read -ra labels <<< "$h"
  [[ ${#labels[@]} -ge 1 ]] || return 1
  for lbl in "${labels[@]}"; do
    [[ ${#lbl} -ge 1 && ${#lbl} -le 63 ]] || return 1
    [[ "$lbl" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  done
  return 0
}

valid_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r a b c d <<<"$ip"
  for n in $a $b $c $d; do
    (( n >= 0 && n <= 255 )) || return 1
  done
  return 0
}



if [[ -n "${TEST:-}" && "$(uname)" = "Darwin" ]]; then
  sed() {
    gsed "$@"
  }
fi
