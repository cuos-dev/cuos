#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-test.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-virt.sh"

T_FILE_PID1_ENVIRON="$(mktemp)"
export T_FILE_PID1_ENVIRON
trap 'rm -f "${T_FILE_PID1_ENVIRON}"' EXIT

printf 'container=docker\0CUOS_IMAGE=ghcr.io/cuos-dev/cuos-system-lxc:v1\0CUOS_IMAGE_DIGEST=sha256:abc\0' \
  >"${T_FILE_PID1_ENVIRON}"
expect "container_env: image" "ghcr.io/cuos-dev/cuos-system-lxc:v1" container_env CUOS_IMAGE
expect "container_env: digest" "sha256:abc" container_env CUOS_IMAGE_DIGEST
expect "container_env: a prefix is not the name" "" container_env CUOS_IMAGE_DIG
expect "container_env: absent" "" container_env MISSING

MOCK_VIRT=""
systemd-detect-virt() {
  echo "${MOCK_VIRT}"
  [[ "${MOCK_VIRT}" != "none" ]]
}

MOCK_VIRT="wsl"
expect "detect_virt: wsl with container=docker is docker" "docker" detect_virt
printf 'container=lxc\0' >"${T_FILE_PID1_ENVIRON}"
expect "detect_virt: wsl with container=lxc is lxc" "lxc" detect_virt
printf 'PATH=/usr/bin\0' >"${T_FILE_PID1_ENVIRON}"
expect "detect_virt: wsl without a marker stays wsl" "wsl" detect_virt

printf 'container=docker\0' >"${T_FILE_PID1_ENVIRON}"
for MOCK_VIRT in docker lxc kvm microsoft none; do
  expect "detect_virt: ${MOCK_VIRT} passes through" "${MOCK_VIRT}" detect_virt
done
MOCK_VIRT=""
expect "detect_virt: no answer is none" "none" detect_virt

rm -f "${T_FILE_PID1_ENVIRON}"
expect "container_env: no environ" "" container_env CUOS_IMAGE
MOCK_VIRT="wsl"
expect "detect_virt: wsl, environ unreadable, stays wsl" "wsl" detect_virt

summary
