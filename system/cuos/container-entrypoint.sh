#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# The entrypoint when CuOS runs as a Docker container ('tool.sh docker-create').
#
# On cgroup v2 with a private cgroup namespace the container starts in the root
# of its cgroup tree. systemd has to enable the controllers there, and the
# kernel refuses that while any process sits in the root ("no internal
# processes"). A 'docker exec' that attaches during the boot lands exactly
# there - Docker Desktop's Exec tab does so on every start. systemd then runs
# without controllers, and the docker inside cannot create a container with a
# pids limit. So everything moves into a child cgroup first, as kind and
# docker:dind do.

CGROUP=/sys/fs/cgroup

if [[ -f "${CGROUP}/cgroup.controllers" && "$(cat /proc/self/cgroup)" == "0::/" ]]; then
  mkdir -p "${CGROUP}/init"
  # An exec can land in the root between moving and enabling; then again.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    # One PID per write: cgroup.procs takes only one at a time.
    xargs -rn1 <"${CGROUP}/cgroup.procs" >"${CGROUP}/init/cgroup.procs" 2>/dev/null || :
    if sed -e 's/ / +/g' -e 's/^/+/' <"${CGROUP}/cgroup.controllers" \
      >"${CGROUP}/cgroup.subtree_control" 2>/dev/null; then
      break
    fi
  done
fi

exec /sbin/init "$@"
