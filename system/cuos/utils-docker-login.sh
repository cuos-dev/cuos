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

# $1 the configuration. Prints the "auths" it asks for: the update registry and
# docker_registries, which win for the same server. Entries without server, user
# or password are left out.
wanted_auths() {
  jq -c '
    def server: tostring | sub("^[a-z]+://"; "") | split("/")[0];
    [{server: ((.update_registry // "") | server),
      user: (.update_registry_user // .update_server_user),
      password: (.update_registry_password // .update_server_password)}]
    + (.docker_registries // [])
    | map(select(all(.server, .user, .password; . != null and . != "")))
    | map({key: .server, value: {auth: ("\(.user):\(.password)" | @base64)}})
    | from_entries' "$1"
}

# $1 the configuration. How many docker_registries wanted_auths leaves out.
incomplete_registries() {
  jq '[(.docker_registries // [])[]
    | select(any(.server, .user, .password; . == null or . == ""))] | length' "$1"
}

roll_out_logins() {
  local auths current incomplete
  auths="$(wanted_auths "${CONFIG_PATH}")" && [[ -n "${auths}" ]] || {
    report_err "cuos:docker:logins_failed" "Could not read the registry logins from the configuration"
    return 1
  }

  incomplete="$(incomplete_registries "${CONFIG_PATH}")"
  [[ "${incomplete}" == "0" ]] || report_warning "cuos:docker:incomplete_registry_entry" \
    "docker_registries: ${incomplete} incomplete, skipped"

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

# Main execution
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  init_docker_config "$DOCKER_CONFIG_FILE"
  roll_out_logins || exit 1
  exit 0
fi
