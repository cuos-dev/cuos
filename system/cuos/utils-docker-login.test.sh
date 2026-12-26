#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

export HOME="$TEST_DIR"
export CONFIG_PATH="${TEST_DIR}/system.json"
export DOCKER_CONFIG_FILE="${TEST_DIR}/.docker/config.json"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-test.sh"

# $1 the configuration. Rolls it out over what is there.
roll_out() {
  echo "$1" >"${CONFIG_PATH}"
  "${SCRIPT_DIR}/utils-docker-login.sh" >"${TEST_DIR}/out" 2>&1
}
# The logins as "server=user:password", one per line.
logins() {
  jq -r '.auths | to_entries[] | "\(.key)=\(.value.auth | @base64d)"' "${DOCKER_CONFIG_FILE}"
}

FULL='{
  "update_registry": "ghcr.io/test",
  "update_registry_user": "testuser",
  "update_registry_password": "testpass",
  "docker_registries": [{"server": "quay.io", "user": "user1", "password": "p;a:s s"}]
}'

expect_rc "first run" 0 roll_out "${FULL}"
expect "first run: both logins" "ghcr.io=testuser:testpass
quay.io=user1:p;a:s s" logins
expect "only root reads it" "-rw-------" \
  bash -c 'ls -ld "$1" | cut -c1-10' _ "${DOCKER_CONFIG_FILE}"
expect "the output names no password" "0" grep -c "pass\|p;a" "${TEST_DIR}/out"

inode() { ls -i "${DOCKER_CONFIG_FILE}" | awk '{print $1}'; }
BEFORE="$(inode)"
jq '. + {proxies: {default: {}}} | .auths["old.example"] = {auth: "eDp5"}' \
  "${DOCKER_CONFIG_FILE}" >"${TEST_DIR}/new"
cat "${TEST_DIR}/new" >"${DOCKER_CONFIG_FILE}"
roll_out "$(jq 'del(.docker_registries)' <<<"${FULL}")"
expect "a login not in the configuration goes, by hand or not" \
  "ghcr.io=testuser:testpass" logins
expect "anything but the logins stays" '{"default":{}}' jq -c .proxies "${DOCKER_CONFIG_FILE}"
expect "written in place, for the containers that mount it" "${BEFORE}" inode

roll_out "$(jq '.update_registry_password = "changed"' <<<"${FULL}")"
expect "a changed password" "ghcr.io=testuser:changed" bash -c 'head -n 1 <<<"$1"' _ "$(logins)"

roll_out '{"update_registry": "ghcr.io/test"}'
expect "no credentials: no login left" "{}" jq -c .auths "${DOCKER_CONFIG_FILE}"

roll_out '{"update_registry": "https://r.example:5000/x", "update_registry_user": "u", "update_registry_password": "p"}'
expect "scheme and path are not part of the server" "r.example:5000=u:p" logins

roll_out '{"update_registry": "r.example", "update_registry_user": "u", "update_registry_password": "p",
  "docker_registries": [{"server": "r.example", "user": "own", "password": "p"}]}'
expect "docker_registries wins for the same server" "r.example=own:p" logins

roll_out '{"docker_registries": [{"server": "docker.io", "user": "u", "password": 123}]}'
expect "Docker Hub under the name docker looks for, a number as password" \
  "https://index.docker.io/v1/=u:123" logins

expect_rc "an incomplete entry is no failure" 0 roll_out \
  '{"docker_registries": [{"server": "a", "user": "", "password": "p"}, {"server": "b", "user": "u"}, {"server": "c", "user": "u", "password": "p"}]}'
expect "an incomplete entry is skipped" "c=u:p" logins
expect "and reported" "yes" bash -c 'grep -q "docker_registries: 2 without" "$1" && echo yes' _ "${TEST_DIR}/out"

for wrong in '{"server": "a"}' '"SECRET"' '["SECRET", 3, null]' '[{"server": ["a"], "user": "u", "password": "p"}]'; do
  expect_rc "docker_registries is ${wrong}: no failure" 0 roll_out \
    "$(jq --argjson wrong "${wrong}" '.docker_registries = $wrong' <<<"${FULL}")"
  expect "docker_registries is ${wrong}: the other login" "ghcr.io=testuser:testpass" logins
  expect "docker_registries is ${wrong}: not in the output" "0" grep -c SECRET "${TEST_DIR}/out"
done

# Twenty at a time, of two configurations: one of them is there afterwards,
# whole, and so is what is not theirs.
jq -n '{proxies: {default: {}}}' >"${DOCKER_CONFIG_FILE}"
echo "${FULL}" >"${TEST_DIR}/a.json"
jq 'del(.docker_registries)' <<<"${FULL}" >"${TEST_DIR}/b.json"
together() {
  local i pids=() failed=0
  for i in {1..10}; do
    CONFIG_PATH="${TEST_DIR}/a.json" "${SCRIPT_DIR}/utils-docker-login.sh" >/dev/null 2>&1 & pids+=("$!")
    CONFIG_PATH="${TEST_DIR}/b.json" "${SCRIPT_DIR}/utils-docker-login.sh" >/dev/null 2>&1 & pids+=("$!")
  done
  for i in "${pids[@]}"; do wait "${i}" || failed=$((failed + 1)); done
  echo "${failed} $(jq -c '.proxies, (.auths["ghcr.io"] != null)' "${DOCKER_CONFIG_FILE}" | xargs)"
}
if command -v flock >/dev/null 2>&1; then
  expect "at the same time: none fails, nothing is lost" "0 {default:{}} true" together
fi

roll_out '{"docker_registries": [{"server": "c", "user": "u", "password": "p"}]}'
expect_rc "an unreadable configuration fails" 1 roll_out '{broken'
expect "and leaves the logins" "c=u:p" logins

echo "garbage" >"${DOCKER_CONFIG_FILE}"
roll_out "${FULL}"
expect "a broken docker config is replaced" "ghcr.io=testuser:testpass" \
  bash -c 'head -n 1 <<<"$1"' _ "$(logins)"

summary
