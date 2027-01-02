# SPDX-License-Identifier: Apache-2.0
FROM debian:13.8-slim

ENV DEBIAN_FRONTEND=noninteractive
ENV container=docker

LABEL dev.cuos.system=system
# CuOS's own files; the packages in the image carry their own licences.
LABEL org.opencontainers.image.licenses=Apache-2.0
# The boot chain, named once: image-factory reads the label to write the boot
# loader, install.sh picks the install-kernel script by it. The factory refuses
# an image without the label.
ARG CUOS_BOOT=grub
LABEL dev.cuos.boot=${CUOS_BOOT}

ENTRYPOINT ["sh", "-c", "rm -f /.dockerenv; trap 'echo Received SIGTERM; exit 0' TERM; sleep infinity & wait"]

COPY seccomp-default.json /etc/docker/

# Pre-install initramfs-tools
RUN echo "Cache buster: v2" \
  && apt-get update && apt-get install --no-install-recommends -y \
  initramfs-tools \
  zstd \
  && apt-get clean && rm -rf /var/lib/apt/lists/* \
  && echo "RESUME=none" >>/etc/initramfs-tools/conf.d/resume \
  && cat >> "/etc/initramfs-tools/modules" <<'EOF'
btrfs
ahci
nvme
sd_mod
sdhci
sdhci_pci
usb_storage
mmc_block
mmc_core
sr_mod
microcode
EOF

# Install required packages
# add non-free-firmware for the microcode packages
RUN sed -i 's/^Components: main$/Components: main non-free-firmware/' /etc/apt/sources.list.d/debian.sources \
  && apt-get update && apt-get install --no-install-recommends -y \
  ## cuos system dependencies (kernel) \
  linux-image-amd64 \
  ## hypervisor guest tools \
  qemu-guest-agent \
  open-vm-tools \
  hyperv-daemons \
  ## CPU support \
  intel-microcode \
  amd64-microcode \
  thermald \
  ## cuos os extra for wake on lan \
  ethtool \
  ## cuos os dependencies \
  apparmor \
  btrfs-progs \
  console-setup \
  dbus \
  dbus-broker \
  docker-cli \
  docker.io \
  kbd \
  kmod \
  lsb-release \
  systemd \
  systemd-sysv \
  systemd-timesyncd \
  ## network dependencies \
  hostname \
  ifupdown \
  iproute2 \
  iptables \
  isc-dhcp-client \
  isc-dhcp-common \
  openresolv \
  ## cuos service dependencies \
  ca-certificates \
  cloud-guest-utils \
  curl \
  dialog \
  inetutils-ping \
  jq \
  jsonschema-jv \
  less \
  sudo \
  yq \
  ## debugging tools \
  openssh-server \
  vim-tiny \
  && apt-get clean && rm -rf /var/lib/apt/lists/* \
  && systemctl disable qemu-guest-agent.service \
  && systemctl disable open-vm-tools.service \
  && systemctl disable hv-kvp-daemon.service \
  && systemctl disable hv-vss-daemon.service \
  && systemctl enable systemd-timesyncd.service \
  && systemctl enable apparmor.service \
  ## /var/lib/dhcp is a symlink into /data, and AppArmor sees the resolved path \
  && printf "/data/dhcp/ r,\n/data/dhcp/dhclient* lrw,\n" >>/etc/apparmor.d/local/usr.sbin.dhclient \
  && systemctl mask ssh.socket \
  && systemctl mask sshd-keygen.service \
  ## Booted with BIOS, gpt-auto automounts the ESP on /efi, and init.sh then \
  ## cannot mount it to read system.json. Everything is mounted by label. \
  && mkdir -p /etc/systemd/system-generators \
  && ln -s /dev/null /etc/systemd/system-generators/systemd-gpt-auto-generator \
  && printf "Port 4222\nPermitRootLogin yes\n" >/etc/ssh/sshd_config.d/cuos.conf \
  && rm -f /etc/ssh/ssh_host_* \
  && update-alternatives --install /usr/bin/vim vim /usr/bin/vim.tiny 100 \
  ## Ensure persistence in /data \
  && mkdir -p /data \
  && rm -f /etc/machine-id && ln -sf /data/machine-id /etc/machine-id \
  && rm -Rf /var/log && ln -sf /data/log /var/log \
  && rm -Rf /var/lib/dhcp && ln -sf /data/dhcp /var/lib/dhcp \
  && rm -Rf /var/lib/docker && ln -sf /data/docker /var/lib/docker \
  && rm -Rf /var/lib/containerd && ln -sf /data/containerd /var/lib/containerd \
  && rm -Rf /root && ln -sf /data/root /root \
  && mkdir -p /etc/systemd/journald.conf.d \
  && printf "[Journal]\nStorage=persistent\nSystemMaxUse=1G\nRuntimeMaxUse=50M\nCompress=yes\nSeal=yes\nSplitMode=uid\nSyncIntervalSec=5m\nRateLimitInterval=30s\nRateLimitBurst=1000\n" >/etc/systemd/journald.conf.d/99-cuos.conf \
  && rm /etc/network/interfaces

# Install CuOS scripts (systemd required)
# repo: the repository root, a named build context (--build-context repo=..)
COPY --from=repo LICENSE.txt NOTICE /usr/share/licenses/cuos/
COPY cuos/ /usr/local/cuos/
RUN /usr/local/cuos/install.sh "${CUOS_BOOT}"
