#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-virt.sh"
VIRT_TYPE="$(detect_virt)"
if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
  "${SCRIPT_DIR}/do-update-lxc.sh" "$@"
  exit "$?"
fi

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/utils.sh"
trace_to_journal

# $1 a pattern, $2 "errors" to pass on the indented lines that continue one as
# well. Passes on the lines a person is to read. The updater traces itself, and all it prints is in the
# journal already (--log-driver=journald). Not so what the docker client says:
# everything after its "docker: " is passed on, but for traced lines.
only_lines() {
  local line shown="" docker=""
  local -; set +x
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ $1 ]]; then
      shown=1
      [[ "${line}" != "docker: "* ]] || docker=1
    elif [[ "${line}" == "+"* ]]; then
      # What follows may continue the traced command.
      shown=""
      docker=""
    elif [[ "${2:-}" != "errors" ]]; then
      shown=""
    elif [[ -z "${docker}" && ( -z "${shown}" || "${line}" != " "* ) ]]; then
      shown=""
    else
      shown=1
    fi
    [[ -z "${shown}" ]] || printf '%s\n' "${line}"
  done
  return 0
}

# Runs "$@", a docker run of the updater, and returns its exit code. Its two
# streams are read apart, with "docker: ..." being the client's own failure: in one pipe a step line can land inside a traced one.
run_updater() {
  local errors_fd errors_pid rc
  exec {errors_fd}> >(only_lines '^(Error|Info|Warning|docker): ' errors >&2)
  errors_pid="$!"
  "$@" 2>&"${errors_fd}" | only_lines '^==> '
  rc="${PIPESTATUS[0]}"
  exec {errors_fd}>&-
  wait "${errors_pid}"
  return "${rc}"
}

# $1 is "update" or "pull", $2 the effective configuration to update to, $3
# the plan it comes from (lib-config.sh, config_plan_update). The configuration
# is a file of its own and not /system_next.json: that one is the standby
# slot's configuration, and it is only replaced - with its remote layer - once
# the slot holds the image this configuration names. A pull leaves both alone.
#
# CONFIG_PATH is that file from here on - image_url and the docker login read
# it -, so the running slot's own configuration is named apart.
ACTIVE_CONFIG_PATH="${T_ACTIVE_CONFIG_PATH:-"/system.json"}"
NEXT_CONFIG_PATH="${T_NEXT_CONFIG_PATH:-"/system_next.json"}"
FILE_IMAGE="${T_FILE_IMAGE:-"/etc/image"}"
ACTION="${1:-}"
export CONFIG_PATH="${2:-}"
PLAN_PATH="${3:-}"

case "${ACTION}" in
  update|pull) ;;
  *) raise 1 "Unknown action: ${ACTION}" ;;
esac
[[ -f "${CONFIG_PATH}" ]] \
  || raise 1 "No configuration to ${ACTION} to: ${CONFIG_PATH}"
[[ "${ACTION}" == "pull" || -f "${PLAN_PATH}" ]] \
  || raise 1 "No configuration plan: ${PLAN_PATH}"

SLOT="$(config_active_slot)"

UPDATE_IMAGE="$(image_url "updater")" || \
  raise 31 "Updater image not defined"
UPDATE_IMAGE_DIGEST="$(jq -r '.updater_image_digest // empty' "${CONFIG_PATH}")"

OS_ARCH="$(cat "${T_FILE_ARCH:-"/etc/cuos-arch"}" 2>/dev/null || arch)"

OS_IMAGE="$(image_url "${OS_ARCH}" || image_url "os")" || \
  raise 32 "OS image not defined"
OS_DIGEST="$(jq -r --arg arch "${OS_ARCH}" '.[$arch+"_image_digest"] // .os_image_digest // empty' "${CONFIG_PATH}")"

IMAGE_VERSION_STRING="${OS_IMAGE}@${OS_DIGEST}"

if [[ "${IMAGE_VERSION_STRING}" == "$(cat "${FILE_IMAGE}")" ]]; then
  report_info "cuos:update:not_needed" "The system is up-to-date"
  raise_info 22 "The system is up to date: ${OS_IMAGE}"
fi

if [[ "${ACTION}" == "update" ]]; then
  state jq '.last_update_check = (now | todate)'
fi

# The configuration to install can name other registry logins than the running
# one, whose containers go on being pulled meanwhile. So the update gets a docker
# config of its own, and the system's stays as it is.
UPDATE_DOCKER_CONFIG="$(mktemp -d "${T_RUN_DIR:-"/run"}/cuos-docker.XXXXXX")" \
  || raise 33 "Could not create a docker config for the update"
trap 'rm -rf -- "${UPDATE_DOCKER_CONFIG}"' EXIT
# Under the lock of the login script, which writes the file in place.
(
  flock -s 200
  cp -- "${T_DOCKER_CONFIG:-"/root/.docker/config.json"}" "${UPDATE_DOCKER_CONFIG}/config.json"
) 2>/dev/null 200>>"${T_DOCKER_CONFIG:-"/root/.docker/config.json"}.lock"
export DOCKER_CONFIG="${UPDATE_DOCKER_CONFIG}"
DOCKER_CONFIG_FILE="${UPDATE_DOCKER_CONFIG}/config.json" \
  "${T_DOCKER_LOGIN:-"${SCRIPT_DIR}/utils-docker-login.sh"}" || raise 33 "Docker login failed"

step "Fetching the updater ${UPDATE_IMAGE}"
docker image pull --quiet "${UPDATE_IMAGE}" >/dev/null || raise 34 "Failed to fetch image"
NEW_DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "${UPDATE_IMAGE}" 2>/dev/null | cut -d '@' -f 2)
if [[ -n "${UPDATE_IMAGE_DIGEST}" && "${UPDATE_IMAGE_DIGEST}" != "${NEW_DIGEST}" ]]; then
  raise 30 "Image digest mismatch: ${UPDATE_IMAGE_DIGEST} != ${NEW_DIGEST}"
fi

# Get Root Disk:
ROOT_DEV="$(findmnt -n -o SOURCE -T "/" | sed 's/\[.*\]//')"
ROOT_DISK="/dev/$(lsblk -no PKNAME "$ROOT_DEV" | head -n1)"

# An update runs the image's default entrypoint, because a downgrade runs an
# updater whose only one that is (updater.sh). Everything else is asked for by
# name, and an updater too old to have it is told apart by docker's 127.
ENTRYPOINT=()
if [[ "${ACTION}" == "pull" ]]; then
  ENTRYPOINT=(--entrypoint /api/pull)
fi

# The host's docker socket goes in under a name of its own, because
# /var/run/docker.sock inside the updater has to stay free: an updater that
# brings no daemon along starts a dockerd there, and a bind mount over that
# path cannot be unlinked, so the daemon never comes up. The updater of an
# older release - the one a downgrade runs - is such an updater.
run_updater docker run --rm \
  --pull=never \
  --log-driver=journald \
  --privileged \
  --device "${ROOT_DISK}" \
  -v "${UPDATE_DOCKER_CONFIG}/config.json:/root/.docker/config.json:ro" \
  -v "/var/run/docker.sock:/run/cuos-docker.sock:ro" \
  -v "/usr/local/share/ca-certificates/custom:/usr/local/share/ca-certificates/custom:ro" \
  -v "/etc/image:/etc/image:ro" \
  -v "${CONFIG_PATH}:/system.json:ro" \
  -e "TARGET_DEVICE=${ROOT_DISK}" \
  -e "OS_ARCH=${OS_ARCH}" \
  "${ENTRYPOINT[@]}" \
  "${UPDATE_IMAGE}" \
  "${SLOT}" "${OS_IMAGE}" "${OS_DIGEST}"

DOCKER_EXIT_CODE="$?"

[[ "${DOCKER_EXIT_CODE}" == "0" ]] || echo "Exit Code: ${DOCKER_EXIT_CODE}"

SLOT_NEXT="A"
[[ "${SLOT}" == "A" ]] && SLOT_NEXT="B"

if [[ "${ACTION}" == "pull" ]]; then
  if [[ "${DOCKER_EXIT_CODE}" = "0" ]]; then
    report_info "cuos:pull:done" "Fetched ${OS_IMAGE}; an update installs it without downloading"
  elif [[ "${DOCKER_EXIT_CODE}" = "127" ]]; then
    report_err "cuos:pull:not_supported" "The updater ${UPDATE_IMAGE} cannot pull"
    raise 35 "The updater ${UPDATE_IMAGE} cannot pull: it has no /api/pull"
  elif [[ "${DOCKER_EXIT_CODE}" = "102" ]]; then
    report_info "cuos:update:not_needed" "The system is up-to-date"
  else
    report_err "cuos:pull:failed" "Pull failed. Exit code ${DOCKER_EXIT_CODE}"
  fi
  exit "${DOCKER_EXIT_CODE}"
fi

if [[ "${DOCKER_EXIT_CODE}" = "0" ]]; then
  # The new slot is installed, and the boot chain points at it. Its
  # configuration is the one this update was given, and the reboot waits for it:
  # a slot that came up with the configuration of whatever image it held before
  # would be worse than none. config_commit writes the slot's two layers and
  # /system_next.json - through the symlink, not with mv. This slot's layers
  # stay as they are, for a rollback.
  CONFIG_PATH="${ACTIVE_CONFIG_PATH}" \
    config_commit_file "${PLAN_PATH}" "${SLOT_NEXT}" "${NEXT_CONFIG_PATH}"
  if [[ "$?" == "2" ]]; then
    state '.update_state' "update of slot ${SLOT_NEXT} to ${OS_IMAGE} failed: its configuration could not be written"
    report_err "cuos:update:failed" "Update installed, but the configuration of slot ${SLOT_NEXT} could not be written. Not rebooting"
    raise 36 "Failed to write /system_next.json; slot ${SLOT_NEXT} is installed and will boot next"
  fi

  touch "${T_DATA_DIR:-"/data"}/run-update"
  state '.state' 'updating'
  state jq '.last_update_date = (now | todate)'
  state '.update_state' 'updated slot '"${SLOT_NEXT}"' to '"${OS_IMAGE}"
  report_info "cuos:update:restart" "Update requires reboot. Rebooting"
  step "Update installed, rebooting into slot ${SLOT_NEXT}"

  sync
  reboot
elif [[ "${DOCKER_EXIT_CODE}" = "102" ]]; then
  echo "No new image version available."
  report_info "cuos:update:not_needed" "The system is up-to-date"

elif [[ "${DOCKER_EXIT_CODE}" = "101" ]]; then
  echo "Not enough free disk space available"
  report_info "cuos:update:no_space" "Not enough free disk space available"
else
  state '.update_state' "update of slot ${SLOT_NEXT} to ${OS_IMAGE} failed"
  report_err "cuos:update:failed" "Update failed. Exit code ${DOCKER_EXIT_CODE}"
fi

exit "${DOCKER_EXIT_CODE}"
