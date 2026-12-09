#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# What CuOS runs on: the answer of systemd-detect-virt, corrected where it is
# wrong for CuOS. Every script asks here instead of calling it directly.

# A variable from the container's own environment - the one docker or LXC gave
# PID 1. systemd hands none of it on to a service, so it is read from there.
container_env() {
  local environ="${T_FILE_PID1_ENVIRON:-/proc/1/environ}"
  { tr '\0' '\n' <"${environ}"; } 2>/dev/null | sed -n "s/^$1=//p" | head -n 1
}

# systemd recognises WSL by the kernel's release string before it looks for a
# container, so every container on Docker Desktop for Windows reads "wsl",
# even with --container. The container's own marker says what it really is.
detect_virt() {
  local virt container
  virt="$(systemd-detect-virt 2>/dev/null)"
  if [[ "${virt}" == "wsl" ]]; then
    container="$(container_env container)"
    [[ -n "${container}" ]] && virt="${container}"
  fi
  echo "${virt:-none}"
}
