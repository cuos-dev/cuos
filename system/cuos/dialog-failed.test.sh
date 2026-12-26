#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR="$( cd -- "$( dirname -- "$( readlink -f "${BASH_SOURCE[0]}" )" )" &> /dev/null && pwd)"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-test.sh"

BIN="$(mktemp -d)"
trap 'rm -rf "${BIN}"' EXIT
export CALLS="${BIN}/calls"
for command in chvt dialog sleep sync reboot; do
  printf '#!/bin/bash\necho %s >>"${CALLS}"\n' "${command}" >"${BIN}/${command}"
done
printf '#!/bin/bash\necho none\n' >"${BIN}/systemd-detect-virt"
chmod +x "${BIN}"/*

PATH="${BIN}:${PATH}" bash "${SCRIPT_DIR}/dialog-failed.sh" "message" >/dev/null 2>&1
expect "it ran to the end of its 30 seconds" "3" grep -c "^sleep" "${CALLS}"
expect "the reboot is the caller's: a rollback is not done yet" "0" grep -c "^reboot" "${CALLS}"

# Every caller has to do it, then.
callers_without_reboot() {
  local file
  for file in $(grep -l 'dialog-failed.sh"' "${SCRIPT_DIR}"/*.sh | grep -v '\.test\.sh$'); do
    grep -qE '^ *(/sbin/)?reboot$' "${file}" || echo "${file##*/}"
  done
}
expect "every caller reboots itself" "" callers_without_reboot

summary
