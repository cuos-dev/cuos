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
# In init.sh right after the call, in a rollback as its last command.
call_sites_without_reboot() {
  awk '
    /dialog-failed\.sh"/ { if (open) print open; open = FILENAME ":" FNR; left = 3; next }
    open && /^ *(\/sbin\/)?reboot$/ { open = "" }
    open && --left == 0 { print open; open = "" }
    END { if (open) print open }' "${1:-"${SCRIPT_DIR}/init.sh"}"
}
expect "init.sh reboots after every call" "" call_sites_without_reboot
awk '!gone && /^ *\/sbin\/reboot$/ { gone = 1; next } { print }' "${SCRIPT_DIR}/init.sh" >"${BIN}/init-broken.sh"
expect "and the check sees one that does not" "1" \
  bash -c 'grep -c . <<<"$1"' _ "$(call_sites_without_reboot "${BIN}/init-broken.sh")"
for file in do-rollback.sh do-rollback-lxc.sh; do
  expect "${file} ends with the reboot" "reboot" \
    bash -c 'grep . "$1" | tail -n 1' _ "${SCRIPT_DIR}/${file}"
done
expect "nobody else calls it" "do-rollback-lxc.sh do-rollback.sh init.sh" \
  bash -c 'cd "$1" && grep -l "dialog-failed\.sh\" " ./*.sh | grep -v "test\.sh" | sed "s|./||" | LC_ALL=C sort | xargs' _ "${SCRIPT_DIR}"

summary
