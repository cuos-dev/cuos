#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

# Makes the registry logins of docker what the configuration says: the "auths"
# of the docker config are written anew each time, so a login that is gone from
# the configuration is gone from the device. A leftover one would be sent, and
# rejected, even for a public image. Nothing else in the docker config is
# touched.

SCRIPT_DIR="$( cd -- "$( dirname -- "$( readlink -f "${BASH_SOURCE[0]}" )" )" &> /dev/null && pwd)"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/utils.sh"

HOME="${HOME:-/root}"
CONFIG_PATH="${CONFIG_PATH:-"/system.json"}"
DOCKER_CONFIG_FILE="${DOCKER_CONFIG_FILE:-"${HOME}/.docker/config.json"}"

init_docker_config() {
  local config_file="$1"
  local docker_dir
  docker_dir="$(dirname "$config_file")"

  # Remove config.json if it is a directory (legacy bugfix)
  rmdir "$config_file" 2>/dev/null && echo "Warning: deleted config.json as dir"

  mkdir -p "$docker_dir"

  if ! jq -e 'type == "object"' "$config_file" >/dev/null 2>&1; then
    printf '%s\n' '{}' > "$config_file"
  fi
  chmod 600 "$config_file"

  if [[ "${docker_dir}" == "/root/.docker" ]]; then
    chmod 700 "$docker_dir"
  fi
}

# What both filters below read: every login the configuration names, usable or
# not. Whatever has the wrong type counts as unusable instead of failing: the
# app does not start before this script succeeds.
JQ_LOGINS='
  def server: tostring | sub("^[a-z]+://"; "") | split("/")[0];
  def usable: type == "object" and all(.server, .user, .password;
    (type == "string" and . != "") or type == "number");
  # Docker looks its Hub up under this name only.
  def docker_key: tostring
    | if IN("docker.io", "index.docker.io") then "https://index.docker.io/v1/" else . end;
  def registries: .docker_registries // [] | if type == "array" then .[] else . end;
'

# $1 the configuration. Prints the "auths" it asks for: the update registry and
# docker_registries, which win for the same server.
wanted_auths() {
  jq -c "${JQ_LOGINS}"'
    [{server: ((.update_registry // "") | server),
      user: (.update_registry_user // .update_server_user),
      password: (.update_registry_password // .update_server_password)},
     registries]
    | map(select(usable))
    | map({key: (.server | docker_key),
           value: {auth: ("\(.user):\(.password)" | @base64)}})
    | from_entries' "$1" 2>/dev/null
}

# $1 the configuration. How many docker_registries wanted_auths leaves out.
incomplete_registries() {
  jq "${JQ_LOGINS}"'[registries | select(usable | not)] | length' "$1" 2>/dev/null
}

roll_out_logins() {
  local auths current incomplete
  auths="$(wanted_auths "${CONFIG_PATH}")" && [[ -n "${auths}" ]] || {
    report_err "cuos:docker:logins_failed" "Could not read the registry logins from the configuration"
    return 1
  }

  incomplete="$(incomplete_registries "${CONFIG_PATH}")"
  [[ "${incomplete}" == "0" ]] || report_warning "cuos:docker:incomplete_registry_entry" \
    "docker_registries: ${incomplete} without server, user and password, skipped"

  current="$(jq -c '.auths // {}' "${DOCKER_CONFIG_FILE}")"
  if jq -en --argjson a "${auths}" --argjson b "${current}" '$a == $b' >/dev/null; then
    return 0
  fi

  # In place: containers have the file bind-mounted.
  jq --argjson auths "${auths}" '.auths = $auths' "${DOCKER_CONFIG_FILE}" \
    | replace_file_content "${DOCKER_CONFIG_FILE}"
  if [[ "${PIPESTATUS[*]}" != "0 0" ]]; then
    report_err "cuos:docker:write_failed" "Cannot write ${DOCKER_CONFIG_FILE}"
    return 1
  fi
  echo "Registry logins: $(jq -r 'keys | if length == 0 then "none" else join(", ") end' <<<"${auths}")"
}

# Main execution. One at a time: the app start, an update and a patch can meet.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  mkdir -p "$(dirname "${DOCKER_CONFIG_FILE}")"
  (
    if command -v flock >/dev/null 2>&1; then
      flock -x 200
    fi
    init_docker_config "$DOCKER_CONFIG_FILE"
    roll_out_logins
  ) 200>"${DOCKER_CONFIG_FILE}.lock" || exit 1
  exit 0
fi
