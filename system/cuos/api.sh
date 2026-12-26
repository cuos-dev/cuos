#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR="$( cd -- "$( dirname -- "$( readlink -f "${BASH_SOURCE[0]}" )" )" &> /dev/null && pwd)"

set -uo pipefail
trap '' PIPE

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/utils.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/licenses.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-virt.sh"

export CONFIG_PATH="/system.json"
export NEXT_CONFIG_PATH="/system_next.json"

api_command_help() {
  cat <<EOF
USAGE: cuos ACTION

ACTIONS:
EOF

  grep -E "^##" "${BASH_SOURCE[0]}" | sed -e 's/^## //'
  echo
}

## state              - Show current OS system state
api_command_state() {
  local file_state="${T_FILE_STATE:-"/data/state.json"}"
  local file_slot="${T_FILE_SLOT:-"/etc/active_slot"}"
  local file_version="${T_FILE_VERSION:-"/etc/image"}"
  local virt_type
  virt_type="$(detect_virt)"

  local version
  version="$(cat "${file_version}")"
  version="${version/*\//}"
  version="${version/@*/}"
  local slot
  slot="$(cat "${file_slot}")"
  # The keys this device sets itself, over what came from outside.
  local overrides
  overrides="$(config_overrides "$(config_read "$(config_local_path "$(config_active_slot)")")")" || overrides="[]"
  jq \
    --arg slot "${slot}" \
    --arg version "${version}" \
    --arg virt_type "${virt_type}" \
    --argjson overrides "${overrides}" \
    '. + {"slot": $slot, "version": $version, "virt_type": $virt_type, "local_overrides": $overrides}' \
     "${file_state}"
}

## version            - Show current system version
api_command_version() {
  cat "/etc/image"
}
api_command_version_json() {
  jq -nc \
    --arg version "$(api_command_version)" \
    '{"version": $version}'
}

# $2 is the action, "update" if not given.
api_handle_code() {
  local exit_code="${1:-}"
  local action="${2:-update}"
  # we only report potential user errors:
  if [[ "${exit_code}" == "0" && "${action}" == "pull" ]]; then
    jq -nc \
      '{"err": 0, "message": "images fetched, an update installs them"}'
  elif [[ "${exit_code}" == "0" && "${action}" == "reset-local" ]]; then
    jq -nc \
      '{"err": 0, "message": "settings made on the device dropped"}'
  elif [[ "${exit_code}" == "0" ]]; then
    jq -nc \
      '{"err": 0, "message": "os update successful"}'
  elif [[ "${exit_code}" == "35" ]]; then
    jq -nc \
      --arg code "${exit_code}" \
      '{"err": $code, "message": "The updater of this configuration cannot pull"}'
  elif [[ "${exit_code}" == "60" ]]; then
    jq -nc \
      --arg code "${exit_code}" \
      '{"err": $code, "message": "Invalid configuration provided"}'
  elif [[ "${exit_code}" == "61" ]]; then
    jq -nc \
      --arg code "${exit_code}" \
      '{"err": $code, "message": "Invalid JSON provided"}'
  elif [[ "${exit_code}" == "101" || "${exit_code}" == "21" ]]; then
    jq -nc \
      --arg code "${exit_code}" \
      '{"err": $code, "message": "Not enough free disk space available"}'
  elif [[ "${exit_code}" == "102" || "${exit_code}" == "22" ]]; then
    jq -nc \
      '{"err": 0, "message": "No update available"}'
  else
    jq -nc \
      --arg code "${exit_code}" \
      '{"err": $code, "message": "OS update failed"}'
  fi
}

# Seams for the tests, which redefine them.
api_do_update() {
  "${SCRIPT_DIR}/do-update.sh" "$@"
}
api_reinit() {
  "${SCRIPT_DIR}/init.sh" --reinit "$@"
}

# $1 is "update" or "pull". Works out what the update changes in the
# configuration layers (lib-config.sh): the remote layer it leads to - the given
# config merged into this slot's remote layer, or, with "replace": true, the
# given config as it is - and the local keys that withdraws. The effective
# configuration that results goes to a file of its own for the updater, the plan
# beside it. /system_next.json is the standby slot's configuration, the one a
# rollback boots with, so nothing is written there before the slot holds the new
# image: do-update.sh commits the plan itself, right before it reboots. A pull
# only needs the configuration to know what to fetch, and drops it again.
api_update_func() {
  local action="$1"
  local label="Update"
  [[ "${action}" == "pull" ]] && label="Pull"
  local input
  input="$(cat)"

  report_info "cuos:${action}:start" "${label} process was triggered"
  local config replace
  config="$(echo "${input}" | jq -c '.config // {}')"
  replace="$(echo "${input}" | jq -c '.replace == true')"
  if ! echo "${config}" | check_config; then
    report_err "cuos:${action}:err_invalid_config" "${label}: Invalid configuration provided."
    echo "Invalid configuration provided."
    return 60
  fi
  # A replace without a config would leave a remote layer without images.
  if [[ "${replace}" == "true" ]] && ! echo "${input}" | jq -e '.config | type == "object" and length > 0' >/dev/null; then
    report_err "cuos:${action}:err_invalid_config" "${label}: replace needs a config."
    echo "replace needs a config."
    return 60
  fi

  config_migrate_if_needed "${CONFIG_PATH}" || return 61

  local remote plan
  remote="$(config_read "$(config_remote_path "$(config_active_slot)")")" || return 61
  plan="$(config_plan_update "${remote}" "${config}" "${replace}")" || return 61

  local config_file
  config_file="$(mktemp "${T_RUN_DIR:-"/run"}/cuos-${action}.XXXXXX")" || return 1

  if ! (umask 077 && echo "${plan}" >"${config_file}.plan") \
      || ! config_effective "$(jq -c .remote <<<"${plan}")" \
        "$(config_withdraw "$(config_read "$(config_local_path "$(config_active_slot)")")" \
          "$(jq -c .changed <<<"${plan}")" "$(jq -c .remote <<<"${plan}")")" \
        >"${config_file}"; then
    rm -f "${config_file}" "${config_file}.plan"
    return 61
  fi

  # perform update; on success it reboots and does not come back
  api_do_update "${action}" "${config_file}" "${config_file}.plan"
  local update_exit_code="$?"

  # if system container did not need an update, the plan is for this slot
  if [[ "${action}" == "update" && \
      ( "${update_exit_code}" = "22" || "${update_exit_code}" = "102" ) ]]; then
    rm -f "${config_file}" "${config_file}.plan"

    config_commit "${plan}" "$(config_active_slot)" "${CONFIG_PATH}"
    case "$?" in
      0) api_reinit ;;
      1) ;;
      *)
        report_err "cuos:update:failed" "The new configuration could not be written"
        return 62
        ;;
    esac

    # we need to check, if app container needs update
    touch "/data/run-update-app"
    systemctl restart cuos-app-init.service

    return "${update_exit_code}"
  fi

  rm -f "${config_file}" "${config_file}.plan"
  return "${update_exit_code}"
}

## update             - Perform OS update. Provide {"config": ...}; the config
##                      is merged into what came from outside before, or
##                      replaces it with "replace": true. Settings made on the
##                      device stay until the update changes the same key.
api_command_update() {
  api_update_func update
}
api_command_update_json() {
  api_command_update >&2
  api_handle_code "$?"
}

## pull               - Fetch the images of an update; installs nothing
##                      Same input as update, "replace" included. A later
##                      update with the same config then only installs.
api_command_pull() {
  api_update_func pull
}
api_command_pull_json() {
  api_command_pull >&2
  api_handle_code "$?" pull
}

api_command_trigger_update() {
  docker exec cuos-app /api/cuos-trigger-update
  R="$?"
  # if Container not started or API it not defined, perform cuos update
  if [[ "$R" == 1 || "$R" == "126" ]]; then
    cuos update
  fi
}

## patch              - Patch the current system. Provide config object.
##                      Kept as a setting of this device (the local layer).
##                      Without a config, it re-applies the configuration.
api_command_patch_func() {
  local input
  input="$(cat)"

  report_info "cuos:patch" "Patching the system"
  local config
  config="$(echo "${input}" | jq -c '.config // empty')"
  if [[ -z "${config}" ]]; then
    api_reinit
    return
  fi

  if ! echo "${config}" | check_config; then
    report_err "cuos:update:err_invalid_config" "Update: Invalid configuration provided."
    echo "Invalid configuration provided."
    return 60
  fi

  config_local_patch "${config}"
  case "$?" in
    0) api_reinit ;;
    1) ;;
    *) return 61 ;;
  esac
}
api_command_patch() {
  api_command_patch_func >&2
  api_handle_code "$?"
}

## patch-network      - Patch the network. Provide config object.
api_command_patch_network_func() {
  local input
  input="$(cat)"

  report_info "cuos:patch:network" "Patching the network"
  local config
  config="$(echo "${input}" | jq -c '.config // empty')"
  local network_id
  network_id="$(echo "${input}" | jq -r '.network_id // 0')"
  if [[ -n "${config}" ]]; then
    # "network" is one key: the whole list becomes this device's own.
    local network
    network="$(jq -c \
      --argjson config "${config}" \
      --arg network_id "${network_id}" \
      '(.network // []) | .[$network_id | tonumber] = $config' \
      "${CONFIG_PATH}")" || return 61

    config_local_patch "$(jq -nc --argjson network "${network}" '{network: $network}')"
    case "$?" in
      0) api_reinit configure_network ;;
      1) ;;
      *) return 61 ;;
    esac
  fi
}
api_command_patch_network() {
  api_command_patch_network_func >&2
  api_handle_code "$?"
}

## patch-hostname     - Patch the hostname. Provide config object.
api_command_patch_hostname_func() {
  local input
  input="$(cat)"

  report_info "cuos:patch:hostname" "Patching the hostname"
  local config
  config="$(echo "${input}" | jq -c '.config // empty')"
  if [[ -n "${config}" ]]; then
    config_local_patch "$(jq -nc --argjson hostname "${config}" '{hostname: $hostname}')"
    case "$?" in
      0) api_reinit set_hostname ;;
      1) ;;
      *) return 61 ;;
    esac
  fi
}
api_command_patch_hostname() {
  api_command_patch_hostname_func >&2
  api_handle_code "$?"
}

## config             - Show the configuration: {local, remote, effective}
##                      local is what was set on this device, remote what
##                      came from outside, effective what is in use.
api_command_config() {
  jq -n \
    --argjson local "$(config_read "$(config_local_path "$(config_active_slot)")")" \
    --argjson remote "$(config_read "$(config_remote_path "$(config_active_slot)")")" \
    --argjson effective "$(config_read "${CONFIG_PATH}")" \
    '{local: $local, remote: $remote, effective: $effective}'
}
api_command_config_json() {
  api_command_config | jq -c .
}

## reset-local        - Drop every setting made on this device; what came
##                      from outside applies again.
api_command_reset_local_func() {
  report_notice "cuos:useraction:reset-local" "Settings made on the device dropped"
  config_local_reset
  case "$?" in
    0) api_reinit ;;
    1) ;;
    *) return 61 ;;
  esac
}
api_command_reset_local() {
  api_command_reset_local_func >&2
  api_handle_code "$?" reset-local
}

## rollback           - Rollback last OS update
api_command_rollback() {
  report_notice "cuos:useraction:rollback" "Manual rollback triggered by the user"
  "${SCRIPT_DIR}/do-rollback.sh" "Manual rollback triggered by the user"
}

## factory-reset      - Factory reset
api_command_factory_reset() {
  report_notice "cuos:useraction:factory-reset" "Factory reset triggered by the user"
  setsid "${SCRIPT_DIR}/do-factory-reset.sh" >/data/log/factory-reset.log 2>&1 &
  tail -f /data/log/factory-reset.log
}

## reboot             - Reboot the system
api_command_reboot() {
  report_notice "cuos:useraction:reboot" "Manual reboot triggered by the user"
  state '.state' 'starting'

  # disable live-restore for proper stop of all containers
  jq_replace '."live-restore" = false' /etc/docker/daemon.json
  systemctl reload docker

  sync

  echo "Rebooting ..."
  reboot
}

## shutdown           - Shutdown the system
api_command_shutdown() {
  report_notice "cuos:useraction:shutdown" "Manual shutdown triggered by the user"
  state '.state' 'starting'

  # disable live-restore for proper stop of all containers
  jq_replace '."live-restore" = false' /etc/docker/daemon.json
  systemctl reload docker

  sync

  echo "Shutting down ..."
  shutdown -h now
}

## log                - Get reports
api_command_log() {
  journalctl -t cuos -n 100 -o json | jq -c '
    (.MESSAGE | capture("^(?<type>.*?): (?<message>.*)$") // {type: null, message: .}) as $m
    | {
      date: (.["__REALTIME_TIMESTAMP"] | tonumber / 1000000 | strftime("%Y-%m-%dT%H:%M:%S")),
      level: ({"0":"emergency","1":"alert","2":"critical","3":"error","4":"warning","5":"notice","6":"info","7":"debug"}[.PRIORITY] // "info"),
      type: $m.type,
      message: $m.message
    }' | jq -s .
}

api_command_log_follow() {
  local input
  input="$(cat)"
  local since
  since="$(echo "${input}" | jq -r '.since // ""')"
  local journalctl_args=(-t cuos -n 100 -o json -f)
  if [ -n "$since" ]; then
    journalctl_args+=(--since "$since")
  fi

  journalctl "${journalctl_args[@]}" | jq --unbuffered -c '
    (.MESSAGE | capture("^(?<type>.*?): (?<message>.*)$") // {type: null, message: .}) as $m
    | {
      date: (.["__REALTIME_TIMESTAMP"] | tonumber / 1000000 | strftime("%Y-%m-%dT%H:%M:%S")),
      level: ({"0":"emergency","1":"alert","2":"critical","3":"error","4":"warning","5":"notice","6":"info","7":"debug"}[.PRIORITY] // "info"),
      type: $m.type,
      message: $m.message
    }'
}

## report_app_ready   - App announces itself as ready.
api_command_report_app_ready() {
  local input
  input="$(cat)"

  if [[ "$(state '.starting')" == "true" ]]; then
    local message
    message="$(echo "${input}" | jq -r '.message // ""')"

    report_info "cuos:startup:done" "Startup complete${message+" - ${message}"}"
    state jq '.starting = false'
  fi
}

## report             - Write a report
api_command_report() {
  local input
  input="$(cat)"

  local id
  id="$(echo "${input}" | jq -r '.id // "cuos:userreport:other"')"
  local message
  message="$(echo "${input}" | jq -r '.message // ""')"
  local level
  level="$(echo "${input}" | jq -r '.level // ""')"

  logger -t cuos -p "daemon.${level}" "${id}" "${message}"
}

## app                - Call app API
api_command_app() {
  local input
  input="$(cat)"

  echo "${input}" | docker exec -i cuos-app /api/trigger "$@"
}

## resources          - Get resources
api_command_resources() {
  "${SCRIPT_DIR}/resources.sh"
}

## selftest           - Check the invariants of this system
##                      Reports {"ok": bool, "checks": [...]}. Note that the
##                      exit code is always 0 - read "ok" from the output.
api_command_selftest() {
  "${SCRIPT_DIR}/selftest.sh"
}

## netcheck           - Check the connection to the update registry
##                      Text report; the exit code is always 0 here, read
##                      the "Result:" line.
api_command_netcheck() {
  "${SCRIPT_DIR}/netcheck.sh"
}

## licenses           - Licences of the system and of every image that offers
##                      its own (label dev.cuos.licenses). No source: the
##                      sources. A source: its components with version and
##                      licence. A component too: that one with its text.
##                      cuos licenses [SOURCE [COMPONENT]], or over the socket
##                      {"command": "licenses", "source": .., "component": ..}
api_command_licenses() {
  [[ "${1:-}" == "-" ]] && shift
  local input source component
  input="$(cat)"
  source="${1:-"$(jq -r '.source // empty' <<<"${input}" 2>/dev/null)"}"
  component="${2:-"$(jq -r '.component // empty' <<<"${input}" 2>/dev/null)"}"

  if [[ -z "${source}" ]]; then
    licenses_sources
  elif [[ -z "${component}" ]]; then
    licenses_index "${source}" \
      || jq -nc --arg source "${source}" '{"err": 1, "message": ("No licences from source " + $source)}'
  else
    licenses_text "${source}" "${component}"
    case "$?" in
      0) ;;
      2) jq -nc --arg source "${source}" --arg component "${component}" \
        '{"err": 2, "message": ("No component " + $component + " in source " + $source)}' ;;
      *) jq -nc --arg source "${source}" '{"err": 1, "message": ("No licences from source " + $source)}' ;;
    esac
  fi
}

api_main() {
  local input="{}"
  local command="${1:-""}"
  shift

  if [[ "${command}" = "input" ]]; then
    read -r input
    command="$(jq -r '.command // empty' <<< "${input}")"
  elif [[ "${1:-}" == "-" ]]; then
    input="$(cat)"
  fi

  case "${command}" in
    ""|"help"|"--help") command=help ;;
  esac

  local fcommand
  fcommand="$(echo "api_command_${command}" | sed -e 's/[:-]/_/g')"
  if [[ "$(type -t "${fcommand}")" != "function" ]]; then
    echo "No valid command provided. Exiting."
    return 0
  fi

  echo "${input}" | "${fcommand}" "$@"
  # exit with 0, because systemd socket activation otherwise stop working
  return 0
}

if [[ -f "${SCRIPT_DIR}/custom-api.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/custom-api.sh"
fi

# Execute main only if script is run, not sourced
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  api_main "$@"
fi
