#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

set -o pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/utils.sh"
trace_to_journal


CURRENT_SLOT="$(cat "/etc/active_slot" 2>/dev/null || echo "A")"
SLOT="A"
if [[ "${CURRENT_SLOT}" == "A" ]]; then
  SLOT="B"
fi

# Same arguments as do-update.sh: "update" or "pull", the configuration to
# update to, and its plan. /system_next.json is the other slot's, and is
# written only once that slot holds the new image.
# CONFIG_PATH is that file from here on, so the running root's own
# configuration is named apart.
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

LXC_IMAGE="$(image_url "lxc")" || \
  raise 41 "LXC image not defined"
LXC_IMAGE_DIGEST="$(jq -r '.lxc_image_digest // empty' "${CONFIG_PATH}")"

IMAGE_VERSION="${LXC_IMAGE}"
IMAGE_VERSION_STRING="${LXC_IMAGE}@${LXC_IMAGE_DIGEST}"

if [[ "${IMAGE_VERSION_STRING}" == "$(cat /etc/image)" ]]; then
  report_info "cuos:update:not_needed" "The system is up-to-date"
  raise_info 22 "The system is up to date: ${LXC_IMAGE}"
fi

# -P: POSIX output, one line per filesystem. Without it df puts a device name
# that does not fit on a line of its own and the columns move.
AVAIL_BYTES=$(df -P -B1 "/" | awk 'NR == 2 { print $4 }')
if [[ ! "${AVAIL_BYTES}" =~ ^[0-9]+$ ]]; then
  raise 21 "Could not read the free space of /: df -P -B1 gave \"${AVAIL_BYTES}\""
fi
REQUIRED_BYTES=$((2 * 1024 * 1024 * 1024))
if [ "$AVAIL_BYTES" -le "$REQUIRED_BYTES" ]; then
  report_info "cuos:update:no_space" "Not enough free disk space available"
  raise 21 "Not enough free space in ${TARGET_ROOT} (required: >2GB, available: $((AVAIL_BYTES/1024/1024)) MB). Aborting update." >&2
fi

if [[ "${ACTION}" == "update" ]]; then
  state jq '.last_update_check = (now | todate)'
fi

# The configuration to install can name other registry logins than the running
# one, whose containers go on being pulled meanwhile. So the update gets a docker
# config of its own, and the system's stays as it is.
UPDATE_DOCKER_CONFIG="$(mktemp -d "${T_RUN_DIR:-"/run"}/cuos-docker.XXXXXX")" \
  || raise 42 "Could not create a docker config for the update"
trap 'rm -rf -- "${UPDATE_DOCKER_CONFIG}"' EXIT
# Under the lock of the login script, which writes the file in place.
(
  flock -s 200
  cp -- "${T_DOCKER_CONFIG:-"/root/.docker/config.json"}" "${UPDATE_DOCKER_CONFIG}/config.json"
) 2>/dev/null 200>>"${T_DOCKER_CONFIG:-"/root/.docker/config.json"}.lock"
export DOCKER_CONFIG="${UPDATE_DOCKER_CONFIG}"
DOCKER_CONFIG_FILE="${UPDATE_DOCKER_CONFIG}/config.json" \
  "${SCRIPT_DIR}/utils-docker-login.sh" || raise 42 "Docker login failed"

step "Fetching ${IMAGE_VERSION}"
docker image pull --quiet "${IMAGE_VERSION}" >/dev/null || raise 43 "Failed to fetch image"
NEW_DIGEST=$(docker inspect --format='{{index .RepoDigests 0}}' "${IMAGE_VERSION}" 2>/dev/null | cut -d '@' -f 2)
if [[ -n "${LXC_IMAGE_DIGEST}" && "${LXC_IMAGE_DIGEST}" != "${NEW_DIGEST}" ]]; then
  raise 30 "Image digest mismatch: ${LXC_IMAGE_DIGEST} != ${NEW_DIGEST}"
fi

if [[ "${IMAGE_VERSION}@${NEW_DIGEST}" == "$(cat /etc/image)" ]]; then
  report_info "cuos:update:not_needed" "The system is up-to-date"
  raise_info 22 "The system is up to date: ${LXC_IMAGE}"
fi

# There is no updater in a container: the image is fetched by the host's
# daemon, and that is all a pull is.
if [[ "${ACTION}" == "pull" ]]; then
  report_info "cuos:pull:done" "Fetched ${IMAGE_VERSION}; an update installs it without downloading"
  exit 0
fi

step "Unpacking the system into slot ${SLOT}"
rm -Rf /next /prev
mkdir -p /next

CONTAINER="$(docker create "${IMAGE_VERSION}")"
if ! docker export "${CONTAINER}" | (cd /next && tar xf -); then
  raise 44 "Failed to export the container"
fi
docker rm "${CONTAINER}" >/dev/null \
  || raise 45 "Failed to remove the container"

cd /next || exit 127
rm -Rf .dockerenv sys dev proc data
cd / || exit 127

step "Preparing the first boot"
chroot /next /usr/local/cuos/first-run.sh "${SLOT}" "${IMAGE_VERSION}" "${NEW_DIGEST}" \
  || raise 46 "Failed to run first-run script in container"

rm -Rf /swaproot
if [[ -d "/next${SCRIPT_DIR}/lxc-swaproot/" ]]; then
  cp -R "/next${SCRIPT_DIR}/lxc-swaproot/" /swaproot/ \
    || raise 47 "Failed to copy swaproot scripts"
else
  cp -R "${SCRIPT_DIR}/lxc-swaproot/" /swaproot/ \
    || raise 48 "Failed to copy swaproot scripts"
fi
if [[ -f "/next/bin/busybox" ]]; then
  cp /next/bin/busybox /swaproot/ \
    || raise 49 "Failed to copy busybox"
else
  cp /bin/busybox /swaproot/ \
    || raise 50 "Failed to copy busybox"
fi

# The last step that can still fail without consequence: from the init swap
# below on, the next start is the new root. config_commit writes the slot's
# two layers and /system_next.json - through the symlink, which the new root
# links as well. This root's layers stay as they are, for a rollback.
CONFIG_PATH="/system.json" \
  config_commit_file "${PLAN_PATH}" "${SLOT}" "/system_next.json"
if [[ "$?" == "2" ]]; then
  state '.update_state' "update of slot ${SLOT} to ${LXC_IMAGE} failed: its configuration could not be written"
  report_err "cuos:update:failed" "The configuration of slot ${SLOT} could not be written. Not rebooting"
  raise 51 "Failed to write /system_next.json"
fi

mv /sbin/init /sbin/init-old
cat <<EOF >/sbin/init
#!/swaproot/busybox sh

/swaproot/busybox sh /swaproot/swap_update.sh
cd /
exec /sbin/init
EOF
chmod a+x /sbin/init


touch "/data/run-update"
state '.state' 'updating'
state jq '.last_update_date = (now | todate)'
state '.update_state' 'updated slot '"${SLOT}"' to '"${LXC_IMAGE}"
sync
step "Update installed, rebooting into slot ${SLOT}"
reboot

