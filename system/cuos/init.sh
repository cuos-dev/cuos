#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

export CONFIG_PATH="/system.json"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/lib-virt.sh"
VIRT_TYPE="$(detect_virt)"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/utils.sh"

ensure_docker_config_json() {
  mkdir -p /data/root/
  rm -Rf /root
  ln -sf /data/root /root

  mkdir -p /data/.docker
  ln -sf /data/.docker /root/.docker
  rmdir /root/.docker/config.json 2>/dev/null && \
    echo "Warning: deleted config.json as dir"
  if [[ ! -f "/root/.docker/config.json" ]]; then
    echo "{}" >"/root/.docker/config.json"
  fi
}

wait_for_lxc_system_init() {
  while [[ ! -f "/system_init.json" ]]; do
    echo "waiting for /system_init.json"
    sleep 1
  done
}

patch_system_config() {
  :
}

ensure_system_config() {
  # Exec first-run if not yet started: a container run straight from the image
  # rather than from a tarball the image factory built. Who starts it can name
  # the image in CUOS_IMAGE and CUOS_IMAGE_DIGEST ('tool.sh docker-create'
  # does); without them /etc/image reads unknown@unknown.
  if [[ ! -f "/etc/active_slot" ]]; then
    local image digest
    image="$(container_env CUOS_IMAGE)"
    digest="$(container_env CUOS_IMAGE_DIGEST)"
    "${SCRIPT_DIR}/first-run.sh" "A" "${image:-unknown}" "${digest:-unknown}"
  fi

  # A device that has run before: its layers - from before them, made from
  # what it has -, and the effective configuration rebuilt from them. Every
  # write of the layers writes the effective file too, so the rebuild normally
  # finds nothing to do. It is there for an update whose commit wrote the new
  # slot's layers but not its /system_next.json: the boot chain points at the
  # slot already, and it must not come up with the configuration of the
  # system it held before.
  if [[ -f "${CONFIG_PATH}" ]]; then
    if ! config_migrate_if_needed "${CONFIG_PATH}"; then
      report_alert "cuos:init:config_layers" "Could not split /system.json into its layers"
    fi
    config_rebuild
    if [[ "$?" == "2" ]]; then
      report_alert "cuos:init:config_layers" "Could not rebuild /system.json from its layers"
    fi
    return
  fi

  # The first start. What comes with the system - the boot partition's
  # system.json, which the installer writes, or a container's
  # /system_init.json - is the remote layer: it comes from the same
  # system.json a repository holds, and only as remote can the repository take
  # a key of it back. cloud-init is per instance (hostname, network, ssh keys)
  # and the local layer.
  local remote="{}"
  local local_layer="{}"
  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    wait_for_lxc_system_init
    remote="$(jq -c . "/system_init.json")"
  else
    local boot_mounted="" config_found=""
    mkdir -p "/mnt/boot"
    mount -o ro -t vfat LABEL=boot "/mnt/boot" && boot_mounted=1
    if [[ -f "/mnt/boot/system.json" ]]; then
      config_found=1
      report_info "cuos:init:system-json" "Found system.json for system configuration"
      if ! remote="$(jq -c . "/mnt/boot/system.json" 2>/dev/null)"; then
        report_alert "cuos:init:invalid_system_json" "Provided system.json file is invalid. System will reboot in 30sec"
        "${SCRIPT_DIR}/dialog-failed.sh" "Provided system.json file is invalid"
        sync
        /sbin/reboot
      fi
    else
      remote="$(jq -c . "${SCRIPT_DIR}/system-default.json")"
    fi

    # Grab Cloud Init data from boot dir
    if [[ -f "/mnt/boot/user-data" ]]; then
      config_found=1
      report_info "cuos:init:cloud-init" "Found Cloud Init user-data on boot, merging with system.json"
      if ! NEW_CONFIG="$("${SCRIPT_DIR}/cloud-init-to-system-json.sh" "/mnt/boot/user-data" "/mnt/boot/network-config" | \
        jq -c --argjson local "${local_layer}" '$local + .')"; then

        report_alert "cuos:init:invalid_cloud_init" "Provided cloud-init file is invalid. System will reboot in 30sec"
        "${SCRIPT_DIR}/dialog-failed.sh" "Provided cloud-init file is invalid"
        sync
        /sbin/reboot

      fi
      local_layer="${NEW_CONFIG}"
    fi
    umount "/mnt/boot"

    # Grab Cloud Init data if available
    mkdir -p "/mnt/cidata"
    mount -o ro LABEL=cidata "/mnt/cidata/"
    if [[ -f "/mnt/cidata/user-data" ]]; then
      config_found=1
      report_info "cuos:init:cloud-init" "Found Cloud Init user-data, merging with system.json"
      if ! NEW_CONFIG="$("${SCRIPT_DIR}/cloud-init-to-system-json.sh" "/mnt/cidata/user-data" "/mnt/cidata/network-config" | \
        jq -c --argjson local "${local_layer}" '$local + .')"; then

        report_alert "cuos:init:invalid_cloud_init" "Provided cloud-init file is invalid. System will reboot in 30sec"
        "${SCRIPT_DIR}/dialog-failed.sh" "Provided cloud-init file is invalid"
        sync
        /sbin/reboot

      fi
      local_layer="${NEW_CONFIG}"
    fi
    umount "/mnt/cidata"

    # Without its boot partition the system would come up on the defaults, as
    # a device nobody configured - and say nothing. A cloud-init drive may
    # stand in for it.
    if [[ -z "${boot_mounted}" && -z "${config_found}" ]]; then
      report_alert "cuos:init:boot_partition_unreadable" "Boot partition could not be mounted and no other configuration was found. System will reboot in 30sec"
      "${SCRIPT_DIR}/dialog-failed.sh" "Boot partition could not be mounted, no configuration found"
      sync
      /sbin/reboot
    fi
  fi

  config_first_layers "${remote}" "${local_layer}"

  if [[ "${VIRT_TYPE}" != "lxc" && "${VIRT_TYPE}" != "docker" ]] \
      && ! check_schema_system_json; then
    report_alert "cuos:init:invalid_system_json" "Provided system.json file is invalid. System will reboot in 30sec"
    "${SCRIPT_DIR}/dialog-failed.sh" "Provided system.json file is invalid"
    sync
    /sbin/reboot
  fi
  patch_system_config "${CONFIG_PATH}"
}

# $1 remote, $2 local layer of a first start. Writes both - the local one
# normalised against the remote - and the effective configuration.
config_first_layers() {
  local remote="$1"
  local local_layer

  local_layer="$(config_normalise "$2" "${remote}")" || local_layer="{}"
  config_write "$(config_remote_path "$(config_active_slot)")" "${remote}"
  config_write "$(config_local_path "$(config_active_slot)")" "${local_layer}"
  config_rebuild
  if [[ "$?" == "2" ]]; then
    report_alert "cuos:init:config_layers" "Could not write /system.json from its layers"
  fi
}

check_schema_system_json() {
  jv "${SCRIPT_DIR}/system-schema.json" "/system.json"
}

prepare_data_volume() {
  if mount | grep -q "/data/machine-id"; then
    umount /data/machine-id
    rm -f /data/machine-id
    systemd-machine-id-setup --commit
  fi
  systemd-machine-id-setup
  mkdir -p /data/{docker,containerd,dhcp,log,.docker}
  mkdir -p /data/log/journal
  chattr -R +C /data/log/journal
  chown -R root:systemd-journal /data/log/journal
  chmod 2755 /data/log/journal
  journalctl --flush
  if [[ ! -f /data/log/lastlog ]]; then
    touch /data/log/lastlog
    chgrp utmp /data/log/lastlog
    chmod 664 /data/log/lastlog
  fi
}

set_hostname() {
  OLD_HOSTNAME="$(cat /etc/hostname 2>/dev/null)"

  SYSTEM_HOSTNAME="$(jq_config '.hostname // empty')"
  if [[ -z "${SYSTEM_HOSTNAME}" && -z "${OLD_HOSTNAME}" ]]; then
      local r1 r2
      r1=$(printf "%02X" $(( RANDOM % 256 )))
      r2=$(printf "%02X" $(( RANDOM % 256 )))
      SYSTEM_HOSTNAME="device-${r1}${r2}"
      # The device's own name, so the local layer's.
      config_local_patch "$(jq -nc --arg hn "${SYSTEM_HOSTNAME}" '{hostname: $hn}')"
      hostname "$SYSTEM_HOSTNAME"
  elif [[ -n "${SYSTEM_HOSTNAME}" ]]; then
    echo "Setting hostname to $SYSTEM_HOSTNAME"
    echo "$SYSTEM_HOSTNAME" > "/etc/hostname"
    hostname "$SYSTEM_HOSTNAME"
  elif [[ -n "${OLD_HOSTNAME}" ]]; then
      config_local_patch "$(jq -nc --arg hn "${OLD_HOSTNAME}" '{hostname: $hn}')"
  fi
  write_etc_hosts "$(hostname)"
  if [[ -n "${REINIT:-}" && "${OLD_HOSTNAME}" != "${SYSTEM_HOSTNAME}" ]]; then
    systemctl restart networking
  fi
}

# The rootfs comes out of "docker export", which leaves /etc/hosts as the empty
# placeholder docker mounts its own over - so nothing resolves localhost. In a
# container, docker or Proxmox writes the file.
write_etc_hosts() {
  local fqdn="$1" file="${T_FILE_ETC_HOSTS:-"/etc/hosts"}" names
  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    return
  fi
  names="${fqdn}"
  [[ "${fqdn%%.*}" == "${fqdn}" ]] || names+=" ${fqdn%%.*}"
  cat >"${file}" <<EOF_HOSTS
127.0.0.1	localhost
127.0.1.1	${names}
::1	localhost ip6-localhost ip6-loopback
ff02::1	ip6-allnodes
ff02::2	ip6-allrouters
EOF_HOSTS
}

# Helper to convert dotted netmask to prefix length (e.g. 255.255.255.0 -> 24)
mask_to_prefix() {
  local m="$1"
  if [ -z "$m" ] || [ "$m" == "null" ]; then
    echo ""
    return
  fi
  # If already numeric return
  if [[ "$m" =~ ^[0-9]+$ ]]; then
    echo "$m"
    return
  fi
  # Validate dotted mask
  IFS='.' read -r o1 o2 o3 o4 <<< "$m"
  if [[ -z "$o1" || -z "$o2" || -z "$o3" || -z "$o4" ]]; then
    echo ""
    return
  fi
  local -i bits=0
  for oct in "$o1" "$o2" "$o3" "$o4"; do
    if ! [[ "$oct" =~ ^[0-9]+$ ]] || [ "$oct" -lt 0 ] || [ "$oct" -gt 255 ]; then
      echo ""
      return
    fi
    if [[ "$bits" != 0 && "$bits" != 8 && "$bits" != 16 && "$bits" != 24 && $oct != 0 ]]; then
        # invalid/non-contiguous octet (e.g., 127, 3, 31)
        echo ""
        return
    fi
    # count ones in the octet
    case $oct in
      0)  bits=$((bits+0)) ;;
      128) bits=$((bits+1)) ;;
      192) bits=$((bits+2)) ;;
      224) bits=$((bits+3)) ;;
      240) bits=$((bits+4)) ;;
      248) bits=$((bits+5)) ;;
      252) bits=$((bits+6)) ;;
      254) bits=$((bits+7)) ;;
      255) bits=$((bits+8)) ;;
      *)
        # invalid/non-contiguous octet (e.g., 127, 3, 31)
        echo ""
        return
        ;;
    esac
  done
  echo "$bits"
}

configure_network_interface() {
  local iface="$1"
  local network_interface_id="$2"

  local config
  config="$(cat)"
  local dhcp
  dhcp=$(echo "$config" | jq -r '.dhcp // empty')
  local ip
  ip=$(echo "$config" | jq -r '."ip-address" // empty')
  local mask
  mask=$(echo "$config" | jq -r '."network-mask" // empty')
  local gw
  gw=$(echo "$config" | jq -r '.gateway // empty')
  local dns
  dns=$(echo "$config" | jq -r '
    if (."dns-server" | type == "array") then
      ."dns-server" | join(" ")
    else
      ."dns-server" // empty
    end')
  local ntp
  ntp=$(echo "$config" | jq -r '
    if (."ntp-server" | type == "array") then
      ."ntp-server" | join(" ")
    else
      ."ntp-server" // empty
    end')
  local metric
  metric="$(echo "$config" | jq -r '.metric // empty')"
  metric="${metric:-"$((100 * network_interface_id))"}"

  if [ -z "$dhcp" ] && [ -z "$ip" ] && [ -z "$mask" ]; then
    # No config for this interface, skip it
    echo "iface $iface inet manual"
  elif [ "$dhcp" = "true" ]; then
    # DHCP configuration with metric
    echo "iface $iface inet dhcp"
  else
    # Static configuration
    echo "iface $iface inet static"
    [ -n "$ip" ] && echo "    address $ip"
    [ -n "$mask" ] && echo "    netmask $mask"
    [ -n "$gw" ] && echo "    gateway $gw"
  fi
  [ -n "$dns" ] && echo "    dns-nameservers $dns"
  [ -n "$ntp" ] && echo "    ntp-servers $ntp"
  echo "    metric $metric"
  # Static routes
  if echo "$config" | jq -e 'has("routes")' >/dev/null 2>&1; then
    echo "$config" | jq -r '
      .routes // empty |
      (if type=="array" then .[] else . end) |
      (.network // "") as $d |
      (."network-mask" // "") as $m |
      (.gateway // "") as $g |
      [$d, $g, $m] | @tsv' |
    while IFS=$'\t' read -r RDEST RGW RMASK; do
      if [ -z "$RDEST" ] || [ -z "$RGW" ]; then
        echo "IGNORE: invalid route with empty destination or gateway" >&2
      else
        PREFIX=$(mask_to_prefix "$RMASK")
        RDEST="$RDEST${PREFIX:+"/$PREFIX"}"
        echo "    up ip route add $RDEST via $RGW dev $iface"
        echo "    down ip route del $RDEST via $RGW dev $iface"
      fi
    done
  fi
  echo

}

# We are using /etc/network/interfaces over other tools like netplan,
# because the support for unknown network names is better and simpler.
configure_network() {
  local interfaces_file="${T_FILE_INTERFACES:-"/etc/network/interfaces"}"
  local interfaces_file_new="${T_FILE_INTERFACES_NEW:-"${interfaces_file}.new"}"

  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    # For lxc the network is configured from outside
    return
  fi

  # Gather all non-lo, non-docker0 interfaces and sort them alphabetically
  shopt -s nullglob
  iid=0
  declare -a interfaces=()
  declare -A interfaces_mac=()

  local netdir="${T_DIR_SYS_CLASS_NET:-/sys/class/net}"

  # only ethernet interfaces, so not lo, docker0, wlan, bonds, br, veth, etc.
  for interface in "$netdir"/e*; do
    local name
    name="$(basename "$interface")"
    interfaces+=("$name")
    if [[ -r "$interface/address" ]]; then
      mac=$(<"$interface/address")
      interfaces_mac["$name"]=$(echo "$mac" | tr '[:upper:]' '[:lower:]')
    else
      interfaces_mac["$name"]=""
    fi

    if command -v ethtool >/dev/null; then
      ethtool -s "$name" wol g || true
    fi
  done


  # Read network config array from system.json using jq_config
  local configs_length
  configs_length="$(jq_config '.network | length')"
  configs_length="${configs_length:-0}"

  declare -A used_json=()            # json_index → 1 when already assigned
  declare -A iface_to_json=()        # interface name → json_index
  declare -a remaining_json=()       # indices that are still free (preserve order)
  declare -a pending_ifaces=()       # interfaces that did NOT match name/MAC

  for ((i=0; i<${#interfaces[@]}; i++)); do
    local iface="${interfaces[$i]}"
    local match_idx=-1

    for ((j=0; j<configs_length; j++)); do
      (( used_json[$j] )) && continue   # already taken

      local entry entry_name entry_mac
      entry=$(jq_config -r ".network[$j]")
      entry_name=$(echo "$entry" | jq -r '.name // empty')
      entry_mac=$(echo "$entry" | jq -r '."mac-address" // empty' | tr '[:upper:]' '[:lower:]')

      if [[ -n "$entry_mac" && "$entry_mac" == "${interfaces_mac[$iface]}" ]]; then
        match_idx=$j; break
      elif [[ -z "$entry_mac" && -n "$entry_name" && "$entry_name" == "$iface" ]]; then
        match_idx=$j; break
      fi
    done

    if (( match_idx != -1 )); then
      used_json[$match_idx]=1
      # store the association for later stanza generation
      iface_to_json["$iface"]=$match_idx
    else
      # remember that this iface still needs a config (positional fallback)
      pending_ifaces+=("$iface")
    fi
  done

  # collect the indices that were not used
  for ((j=0; j<configs_length; j++)); do
    local entry entry_name entry_mac
    entry=$(jq_config -r ".network[$j]")
    entry_name=$(echo "$entry" | jq -r '.name // empty')
    entry_mac=$(echo "$entry" | jq -r '."mac-address" // empty' | tr '[:upper:]' '[:lower:]')

    if [[ -z "$entry_mac" && -z "$entry_name" ]]; then
      (( used_json[$j] )) || remaining_json+=("$j")
    fi
  done

  # assign them in order
  for ((k=0; k<${#pending_ifaces[@]}; k++)); do
    local iface="${pending_ifaces[$k]}"
    local idx="${remaining_json[$k]:-}"   # may be empty if JSON shorter
    if [[ -n "${idx}" ]]; then
      iface_to_json["$iface"]=$idx
      used_json[$idx]=1
    fi
  done

  {
    echo "auto lo"
    echo "iface lo inet loopback"
    echo

    # Configure each interface with corresponding config if present
    for ((i=0; i<${#interfaces[@]}; i++)); do
      local iface="${interfaces[$i]}"
      local json_idx="${iface_to_json[$iface]:-}"

      # No JSON entry at all → original defaults (first iface DHCP, rest manual)
      if [[ -z "$json_idx" ]]; then
        if [[ -z "${!used_json[*]}" && "$i" == "0" ]]; then
          echo "auto $iface"
          iid=$((iid+1))
	  echo '{"dhcp":true}' | configure_network_interface "${iface}" "${iid}"
	else
          echo "auto $iface"
          iid=$((iid+1))
	  echo '{}' | configure_network_interface "${iface}" "${iid}"
        fi
      else
        # Extract config for this interface
        local entry
        entry=$(jq_config -r ".network[$json_idx]")

        echo "auto $iface"
        iid=$((iid+1))
        echo "$entry" | configure_network_interface "$iface" "${iid}"
      fi

    done
    # unused configs:
    i=0
    for ((j=0; j<configs_length; j++)); do
      if ! (( used_json[$j] )); then
        local entry entry_name entry_alias entry_mac
        entry=$(jq_config -r ".network[$j]")
        entry_name=$(echo "$entry" | jq -r '.name // empty')
        entry_alias=$(echo "$entry" | jq -r '.alias // empty')
        entry_mac=$(echo "$entry" | jq -r '."mac-address" // empty' | tr '[:upper:]' '[:lower:]')
        if [[ -n "$entry_name" ]]; then
          local iface="${entry_name}"
          echo "allow-hotplug ${iface}"
          iid=$((iid+1))
          echo "$entry" | configure_network_interface "${iface}" "${iid}"
        elif [[ -n "$entry_mac" ]]; then
          local ialias="${entry_alias:-"ethhotplug$j"}"
          #  "mac*" is the variable
          #  =ethhotplugmac0 is the alias/logical
          echo "allow-hotplug mac/${entry_mac}=${ialias}"
          iid=$((iid+1))
          echo "$entry" | configure_network_interface "${ialias}" "${iid}"
        else
	  # Debian allows interface wildcards
	  # see https://manpages.debian.org/trixie/ifupdown/interfaces.5.en.html
	  #  "/e*" is the wildcard
	  #  "/1" means, that it applies only to the first interface.
	  #  =ethhotplug0 is the alias/logical
	  i=$((i+1))
          local ialias="${entry_alias:-"ethhotplug$j"}"
          echo "allow-hotplug /e*/$i=${ialias}"
          iid=$((iid+1))
          echo "$entry" | configure_network_interface "${ialias}" "${iid}"
        fi
      fi
    done

    if [[ "${configs_length}" == 0 && "${#interfaces[@]}" == 0 ]]; then
        echo "allow-hotplug /e*/1=eth"
        iid=$((iid+1))
	echo '{"dhcp":true}' | configure_network_interface "eth" "${iid}"
    fi
  } > "${interfaces_file_new}"

  if [[ -n "${TEST:-}" ]]; then return; fi

  if [[ -n "${REINIT:-}" && "$(sha256sum "${interfaces_file}" | cut -d ' ' -f1)" != "$(sha256sum "${interfaces_file_new}" | cut -d ' ' -f1)" ]]; then
    systemctl stop networking
    mv "${interfaces_file_new}" "${interfaces_file}"
    systemctl start networking
  else
    mv "${interfaces_file_new}" "${interfaces_file}"
  fi

}

# The ntp-server entries of all network entries, for systemd-timesyncd. The
# ntp-servers line in /etc/network/interfaces is not enough: no ifupdown hook in
# the image hands it on, so timesyncd gets its servers from a drop-in of its
# own. Without any ntp-server the drop-in is removed, and timesyncd uses what
# DHCP offers, or Debian's pool. Configured servers are meant to win over the
# ones DHCP offers - "cuos.conf" sorts after a "01-..." drop-in from the
# dhclient hook - which has not been checked on a device yet.
configure_ntp() {
  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    # The clock belongs to the host
    return
  fi
  local conf="${T_FILE_TIMESYNCD:-"/etc/systemd/timesyncd.conf.d/cuos.conf"}"
  local servers old=""
  servers="$(jq_config '
    [ .network[]? | ."ntp-server" // empty
      | if type == "array" then .[] else split(" ")[] end
      | select(. != "") ]
    | reduce .[] as $s ([]; if index([$s]) then . else . + [$s] end)
    | join(" ")')"
  [[ -f "${conf}" ]] && old="$(cat "${conf}")"

  if [[ -z "${servers}" ]]; then
    rm -f "${conf}"
  else
    mkdir -p "$(dirname "${conf}")"
    printf '# Managed by cuos/init.sh\n[Time]\nNTP=%s\n' "${servers}" >"${conf}"
  fi

  if [[ -n "${TEST:-}" ]]; then return; fi
  if [[ "${old}" != "$(cat "${conf}" 2>/dev/null)" ]]; then
    systemctl try-restart systemd-timesyncd.service || true
  fi
}

configure_udev() {
  local rules_file="${T_FILE_UDEV_RULES:-/etc/udev/rules.d/99-cuos.rules}"
  local rules_file_new="${T_FILE_UDEV_RULES_NEW:-"${rules_file}.new"}"

  local count
  count="$(jq_config '.udev | length')"

  {
    echo "# Managed automatically"
    echo

    for ((i=0; i<count; i++)); do
      local entry
      entry="$(jq_config -c ".udev[$i]")"

      # --- unified field extraction (old + new schema) ---
      local subsystem vendor product serial mac symlink

      subsystem="$(echo "$entry" | jq -r '.subsystem // .match.subsystem // empty')"
      symlink="$(echo "$entry"   | jq -r '.symlink // empty')"

      vendor="$(echo "$entry"  | jq -r '.vendor // .match.vendor // empty')"
      product="$(echo "$entry" | jq -r '.product // .match.product // empty')"
      serial="$(echo "$entry"  | jq -r '.serial // .match.serial // empty')"
      mac="$(echo "$entry"     | jq -r '."mac-address" // .match."mac-address" // empty' | tr '[:upper:]' '[:lower:]')"

      mode="$(echo "$entry" | jq -r '.mode // empty')"
      tag="$(echo "$entry" | jq -r '.tag // empty')"

      # skip invalid entries
      [[ -z "$subsystem" || -z "$symlink" ]] && continue

      local rule=""
      rule+="SUBSYSTEM==\"${subsystem}\""

      case "$subsystem" in
        tty)
          [[ -n "$serial" ]]  && rule+=", ATTRS{serial}==\"${serial}\""
          [[ -n "$vendor" ]]  && rule+=", ATTRS{idVendor}==\"${vendor}\""
          [[ -n "$product" ]] && rule+=", ATTRS{idProduct}==\"${product}\""
          ;;

        hidraw)
          [[ -n "$vendor" ]]  && rule+=", ATTRS{idVendor}==\"${vendor}\""
          [[ -n "$product" ]] && rule+=", ATTRS{idProduct}==\"${product}\""
          [[ -n "$serial" ]]  && rule+=", ATTRS{serial}==\"${serial}\""
          ;;

        sound)
          [[ -n "$vendor" ]]  && rule+=", ATTRS{idVendor}==\"${vendor}\""
          [[ -n "$product" ]] && rule+=", ATTRS{idProduct}==\"${product}\""
          ;;

        block)
          [[ -n "$serial" ]] && rule+=", ATTRS{serial}==\"${serial}\""
          [[ -n "$vendor" ]] && rule+=", ATTRS{idVendor}==\"${vendor}\""
          [[ -n "$product" ]] && rule+=", ATTRS{idProduct}==\"${product}\""
          ;;

        net)
          [[ -n "$mac" ]] && rule+=", ATTR{address}==\"${mac}\""
          ;;
      esac

      [[ -n "$mode" ]] && rule+=", MODE=\"${mode}\""
      [[ -n "$tag" ]] && rule+=", TAG+=\"${tag}\""

      rule+=", SYMLINK+=\"${symlink}\""

      echo "$rule"
    done
  } > "${rules_file_new}"

  # --- atomic replace ---
  if [[ -n "${TEST:-}" ]]; then
    return
  fi

  local changed=1

  if [[ -f "${rules_file}" ]]; then
    if [[ "$(sha256sum "${rules_file}" | cut -d ' ' -f1)" == \
          "$(sha256sum "${rules_file_new}" | cut -d ' ' -f1)" ]]; then
      changed=0
    fi
  fi

  mv "${rules_file_new}" "${rules_file}"

  if (( changed )); then
    udevadm control --reload-rules
    udevadm trigger
  fi
}

configure_keyboard() {
  # For lxc we do not configure the keyboard
  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    return
  fi
  local keyboard_config_file="${T_FILE_KEYBOARD:-"/etc/default/keyboard"}"

  local model
  model=$(jq_config -r '.keyboard_model // "pc105"')
  local layout
  layout=$(jq_config -r '.keyboard_layout // "us"')
  local variant
  variant=$(jq_config -r '.keyboard_variant // "AUTODETECT"')

  if [[ "${variant}" == "AUTODETECT" ]]; then
    variant=""
    if [[ "${layout}" == "us" ]]; then
      variant="intl"
    fi
    if [[ "${layout}" == "de" ]]; then
      variant="nodeadkeys"
    fi
    if [[ "${layout}" == "fr" ]]; then
      variant="oss"
    fi
  fi

  cat > "${keyboard_config_file}" <<EOF
# Managed by cuos/init.sh
XKBMODEL="$model"
XKBLAYOUT="$layout"
XKBVARIANT="$variant"
XKBOPTIONS=""
BACKSPACE="guess"
EOF

  DEBIAN_FRONTEND=noninteractive \
    dpkg-reconfigure -f noninteractive keyboard-configuration || true
  setupcon || true
}

set_root_password() {
  # Add ssh keys:
  mkdir -p /root/.ssh
  chmod 700 /root/.ssh
  jq -r '.["os_root_authorized_keys"][]?' "/system.json" >/root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys

  local root_password
  root_password="$(jq_config -r '.os_root_password // empty')"

  if [[ -z "${root_password}" ]]; then
    usermod -L root
    return
  fi

  # Check if password looks like a hash (contains typical hash delimiters or is too long for a plain password)
  # Common hash formats: $1$ (MD5), $2a/$2y/$2b (bcrypt), $5$ (SHA-256), $6$ (SHA-512)
  if [[ "${root_password}" =~ ^\$[0-9a-z]+\$ ]] || [[ ${#root_password} -gt 50 ]]; then
    # Treat as hash - use chpasswd with -e flag for encrypted passwords
    echo "root:${root_password}" | chpasswd -e
  else
    # Treat as plain password - use chpasswd without -e flag
    echo "root:${root_password}" | chpasswd
  fi

  usermod -U root

  if [[ -z "${REINIT:-}" ]]; then
    report_info "cuos:init:root_access" "Root access is enabled"
  fi
}

create_ssh_hostkey() {
  local SSH_PERSIST_DIR="/data/ssh-hostkeys"
  local SSH_CONFIG_DIR="/etc/ssh"

  mkdir -p "${SSH_PERSIST_DIR}"
  mkdir -p "${SSH_CONFIG_DIR}"
  chmod 700 "${SSH_CONFIG_DIR}"

  shopt -s nullglob
  local persisted_keys=("${SSH_PERSIST_DIR}"/ssh_host_*_key)

  if [ ${#persisted_keys[@]} -gt 0 ]; then
    # Restore keys from persistent storage
    echo "Restoring SSH host keys from ${SSH_PERSIST_DIR}"
    cp "${SSH_PERSIST_DIR}"/ssh_host_*_key "${SSH_CONFIG_DIR}/" 2>/dev/null || true
    cp "${SSH_PERSIST_DIR}"/ssh_host_*_key.pub "${SSH_CONFIG_DIR}/" 2>/dev/null || true
    chmod 600 "${SSH_CONFIG_DIR}"/ssh_host_*_key
    chmod 644 "${SSH_CONFIG_DIR}"/ssh_host_*_key.pub
  else
    # Generate new keys
    echo "Generating SSH host keys"
    ssh-keygen -A

    # Persist the newly generated keys
    cp "${SSH_CONFIG_DIR}"/ssh_host_*_key "${SSH_PERSIST_DIR}/" 2>/dev/null || true
    cp "${SSH_CONFIG_DIR}"/ssh_host_*_key.pub "${SSH_PERSIST_DIR}/" 2>/dev/null || true
    chmod 600 "${SSH_PERSIST_DIR}"/ssh_host_*_key
    chmod 644 "${SSH_PERSIST_DIR}"/ssh_host_*_key.pub
  fi
}

configure_ssh_server() {
  local ssh_enabled
  ssh_enabled="$(jq_config -r '.os_ssh_server // false')"

  local ssh_enabled_before="true"
  [[ -f "/etc/ssh/sshd_not_to_be_run" ]] && ssh_enabled_before="false"
  if [[ "${ssh_enabled}" == "true" ]]; then
    [[ -z "${REINIT:-}" ]] && report_info "cuos:init:ssh_server" "Start SSH server"
    rm -f /etc/ssh/sshd_not_to_be_run
    iptables -I INPUT -p tcp --dport 4222 -j ACCEPT 2>/dev/null || true
  else
    touch /etc/ssh/sshd_not_to_be_run
    iptables -D INPUT -p tcp --dport 4222 -j ACCEPT 2>/dev/null || true
  fi
  if [[ -n "${REINIT:-}" && "${ssh_enabled}" != "${ssh_enabled_before}" ]]; then
    systemctl restart ssh.service
  fi
}

# The resolvers of the containers inside, when CuOS runs as a docker container
# for testing (cuos-release docker-create), as a JSON list;
# empty, and docker decides, everywhere else. Docker gives the container its
# embedded resolver, 127.0.0.11, which only answers inside the container's own
# network namespace; the docker inside drops it and falls back to 8.8.8.8, which
# networks that block public DNS never answer. The dns-servers of the
# configuration come first. Without any, the address of docker0 is forwarded to
# the embedded resolver, so that the containers inside resolve what the
# container itself resolves - the other services of the compose project too.
docker_dns() {
  local bridge_address="$1"
  local resolv_conf="${T_FILE_RESOLV_CONF:-"/etc/resolv.conf"}"
  if [[ "${VIRT_TYPE}" != "docker" ]]; then
    echo '[]'
    return
  fi
  local servers
  servers="$(jq -c '[(.network // [])[]["dns-server"] // empty
    | if type == "array" then .[] else splits("[ ,]+") end
    | select(. != "")]
    | reduce .[] as $s ([]; if any(.[]; . == $s) then . else . + [$s] end)' "${CONFIG_PATH}")"
  if [[ "${servers}" != "[]" ]]; then
    echo "${servers}"
  elif grep -qE '^nameserver[[:space:]]+127\.0\.0\.11([[:space:]]|$)' "${resolv_conf}" 2>/dev/null \
      && forward_embedded_dns "${bridge_address}"; then
    jq -nc --arg a "${bridge_address}" '[$a]'
  else
    echo '[]'
  fi
}

# Docker's embedded resolver listens on 127.0.0.11, on ports it picks per start,
# and only connections made inside the namespace are redirected there (nat
# DOCKER_OUTPUT). Queries coming in from the docker inside are redirected the
# same way; route_localnet lets them reach a loopback address at all.
forward_embedded_dns() {
  local address="$1" rules proto
  local -A port=()
  rules="$(iptables -t nat -S DOCKER_OUTPUT 2>/dev/null)" || return 1
  for proto in udp tcp; do
    port[${proto}]="$(echo "${rules}" \
      | sed -n "s/.*-p ${proto} .*--to-destination 127\\.0\\.0\\.11:\\([0-9]*\\).*/\\1/p" | head -n 1)"
    [[ -n "${port[${proto}]}" ]] || return 1
  done
  sysctl -qw net.ipv4.conf.all.route_localnet=1 || return 1
  for proto in udp tcp; do
    set -- -d "${address}" -p "${proto}" --dport 53 -j DNAT --to-destination "127.0.0.11:${port[${proto}]}"
    iptables -t nat -C PREROUTING "$@" 2>/dev/null || iptables -t nat -I PREROUTING "$@" || return 1
  done
}

configure_docker() {
  local file_docker_daemon="${T_FILE_DOCKER_DAEMON:-"/etc/docker/daemon.json"}"
  # When CuOS runs as a docker container for testing (cuos-release
  # docker-create), the networks of the docker outside - on a CuOS host,
  # from 10.235.240.0/20 - are where this system is; the docker inside takes
  # the /20 before it. A default and not a value in the configuration, which an
  # IaC repository's system.json replaces.
  local default_net_space="10.235.240.0/20"
  [[ "${VIRT_TYPE}" == "docker" ]] && default_net_space="10.235.224.0/20"
  local docker_net_space
  docker_net_space="$(jq -r --arg default "${default_net_space}" \
    '.docker_net_space // $default' "${CONFIG_PATH}")"
  local docker_net_space_size
  docker_net_space_size="$(jq -r '.docker_net_space_size // 26' "${CONFIG_PATH}")"
  # /20 with /26 networks: 60 networks a 62 hosts

  # docker0 gets the first network of the space; "bip" makes sure of it where
  # its address is the resolver of the containers.
  local base="${docker_net_space%/*}"
  local bridge_address="${base%.*}.$(( ${base##*.} + 1 ))"
  local dns
  dns="$(docker_dns "${bridge_address}")"

  # 1 network a 254 hosts
  jq -n \
    --arg docker_net_space "${docker_net_space}" \
    --arg docker_net_space_size "${docker_net_space_size}" \
    --arg bip "${bridge_address}/${docker_net_space_size}" \
    --arg bridge_address "${bridge_address}" \
    --argjson dns "${dns}" \
    '{
      "log-driver": "journald",
      "log-opts": {
        "tag": "{{.Name}}"
      },
      "storage-driver": "overlay2",
      "data-root": "/data/docker",
      "default-address-pools": [
        {
          "base": $docker_net_space,
          "size": $docker_net_space_size | tonumber
        }
      ],
      "max-concurrent-downloads": 3,
      "max-concurrent-uploads": 3,
      "no-new-privileges": true,
      "live-restore": true,
      "userland-proxy": false,
      "default-ulimits": {
        "nofile": {
          "Hard": 20000,
          "Name": "nofile",
          "Soft": 20000
        }
      },
      "seccomp-profile": "/etc/docker/seccomp-default.json"
  }
  + (if ($dns | length) > 0 then {dns: $dns} else {} end)
  + (if $dns == [$bridge_address] then {bip: $bip} else {} end)' >"${file_docker_daemon}"
}

# Import custom CA certificates from system.json (if present)
import_custom_ca_certs() {
  # Extract CA certs from system.json (should be a list of PEM strings or a single PEM string)
  CA_CERTS=$(jq_config -r '.custom_ca_certs // empty')
  if [ -z "$CA_CERTS" ] || [ "$CA_CERTS" = "null" ]; then
    return
  fi

  CERT_DIR="/usr/local/share/ca-certificates/custom"
  mkdir -p "$CERT_DIR"

  # If it's a string, treat as single cert; if array, iterate
  TYPE=$(jq_config -r 'if (.custom_ca_certs | type) then .custom_ca_certs | type else "null" end')
  if [ "$TYPE" = "array" ]; then
    COUNT=$(jq_config -r '.custom_ca_certs | length')
    for ((j=0; j<COUNT; j++)); do
      jq_config -r ".custom_ca_certs[$j]" > "$CERT_DIR/custom_ca_cert_$j.crt"
    done
  elif [ "$TYPE" = "string" ]; then
    jq_config -r '.custom_ca_certs' > "$CERT_DIR/custom_ca_cert_0.crt"
  fi

  # Update CA certificates (Debian/Ubuntu)
  if command -v update-ca-certificates >/dev/null 2>&1; then
    update-ca-certificates
  # For Alpine
  elif command -v update-ca-certificates >/dev/null 2>&1 && [ -d /etc/ssl/certs ]; then
    update-ca-certificates
  # For RedHat/CentOS
  elif command -v update-ca-trust >/dev/null 2>&1; then
    update-ca-trust extract
  fi
}

create_swap_and_resize_fs() {
  if [[ "${VIRT_TYPE}" == "lxc" || "${VIRT_TYPE}" == "docker" ]]; then
    # For lxc we do not manage disks or swap
    return
  fi
  # --- Btrfs Root & Swap ---
  SWAP_SUBVOL="@swap"
  SWAP_MOUNTPOINT="/swap"
  SWAPFILE="$SWAP_MOUNTPOINT/swapfile"
  SWAP_SIZE_GB="$(jq_config ".swap_size // empty")"
  ROOT_MOUNT="/"
  ROOT_DEV=$(findmnt -n -o SOURCE --target "$ROOT_MOUNT")

  # If it's a Btrfs subvolume, resolve the actual device
  if [[ "$ROOT_DEV" == */@* || "$ROOT_DEV" == */subvol=* ]]; then
    ROOT_DEV=$(findmnt -n -o SOURCE -T "$ROOT_MOUNT" | sed 's/\[.*\]//')
  fi

  if [[ "$ROOT_DEV" =~ \/dev\/mapper\/ ]]; then
    ROOT_PART=$(lsblk -no PKNAME "$ROOT_DEV" | head -n1)
    ROOT_PART="/dev/$ROOT_PART"
  else
    ROOT_PART="$ROOT_DEV"
  fi

  # Extract Partition NUmber
  if [[ "$ROOT_PART" =~ [^0-9]*([0-9]+)$ ]]; then
    PART_NUM="${BASH_REMATCH[1]}"
  else
    PART_NUM=""
  fi
  DISK=$(lsblk -no PKNAME "$ROOT_PART" | head -n1)
  DISK="/dev/$DISK"
  if [ -n "$PART_NUM" ]; then
    echo "Growing partition $DISK partition number $PART_NUM"
    growpart "$DISK" "$PART_NUM" || true
  fi


  btrfs filesystem resize max "$ROOT_MOUNT" || true

  if ! mountpoint -q "$SWAP_MOUNTPOINT"; then
    mkdir -p "$SWAP_MOUNTPOINT"
    mount -o "compress=no,noatime,subvol=$SWAP_SUBVOL" "$ROOT_DEV" "$SWAP_MOUNTPOINT"
  fi

  if [[ -z "${SWAP_SIZE_GB}" ]]; then
    SWAP_SIZE_GB=8
    TARGET_SIZE="$((SWAP_SIZE_GB*1024*1024*1024))"
    FS_SIZE="$(df --output=size -B1 "$(dirname "$SWAPFILE")" | tail -n1)"
    MAX_SIZE="$((FS_SIZE / 8 / 1024 / 1024 * 1024 * 1024))"
    if [ "${TARGET_SIZE}" -gt "${MAX_SIZE}" ]; then
      TARGET_SIZE="${MAX_SIZE}"
    fi
  else
    TARGET_SIZE="$((SWAP_SIZE_GB*1024*1024*1024))"
  fi

  RECREATE_SWAPFILE=false
  if [ ! -f "$SWAPFILE" ]; then
    RECREATE_SWAPFILE=true
  elif [ "$(stat -c%s "$SWAPFILE")" -lt "${TARGET_SIZE}" ]; then
    RECREATE_SWAPFILE=true
  fi

  if $RECREATE_SWAPFILE; then

    # Get available space in bytes on the filesystem containing the swap file
    AVAIL_BYTES="$(df --output=avail -B1 "$(dirname "$SWAPFILE")" | tail -n1)"

    # Check if available space is at least 1.5x the desired swap size (for safety)
    REQUIRED_BYTES=$((TARGET_SIZE * 3 / 2))

    if [ "$AVAIL_BYTES" -ge "$REQUIRED_BYTES" ]; then
      swapoff "$SWAPFILE" 2>/dev/null || true
      rm -f "$SWAPFILE"
      chattr +C "$SWAP_MOUNTPOINT"

      if [[ "${TARGET_SIZE}" == "0" ]]; then return; fi

      dd if=/dev/zero of="$SWAPFILE" bs=1M count="$((TARGET_SIZE/1024/1024))" status=progress
      chmod 600 "$SWAPFILE"
      mkswap "$SWAPFILE"

    fi
  elif [[ -n "${REINIT:-}" ]]; then
    return
  fi
  if [[ -f "${SWAPFILE}" ]]; then
    swapon "$SWAPFILE"
  fi
}

start_guest_tools() {
  if [[ -n "${REINIT:-}" ]]; then return; fi

  case "${VIRT_TYPE}" in
    vmware)
      systemctl enable open-vm-tools.service
      ;;
    kvm|qemu|bochs)
      systemctl enable qemu-guest-agent.service
      ;;
    microsoft|hyperv)
      systemctl enable hv-kvp-daemon.service
      systemctl enable hv-vss-daemon.service
      ;;
  esac
}

init_pre() {
  :
}

init_post() {
  :
}

# $1 what is being done, then the function that does it. With no trace in the
# journal, this is what says how far init came and which step went wrong.
init_step() {
  local label="$1" rc
  shift
  step "${label}"
  "$@"
  rc="$?"
  [[ "${rc}" == "0" ]] || echo "$1 returned ${rc}"
  return "${rc}"
}

main() {
  if [[ "${1:-}" = "--reinit" ]]; then
    # Of its own name, or every "cuos patch" would take the boot's trace away.
    trace_on_request cuos-reinit
    export REINIT=1

    if [[ -n "${2:-}" && "$(type -t "${2}")" == "function" ]]; then
      init_step "Applying the configuration" "${2}"
      exit "$?"
    fi
  else
    trace_on_request cuos-init
    report_info "cuos:startup:start" "System starting up ..."
    state jq '.start_date = (now | todate)'
    state jq '.starting = true'
  fi

  init_pre

  init_step "Preparing the data volume" prepare_data_volume

  init_step "Preparing the docker configuration" ensure_docker_config_json

  init_step "Reading the configuration" ensure_system_config

  init_step "Configuring udev" configure_udev

  init_step "Setting the hostname" set_hostname

  init_step "Configuring the network" configure_network

  init_step "Configuring the time servers" configure_ntp

  init_step "Importing CA certificates" import_custom_ca_certs

  init_step "Configuring the keyboard" configure_keyboard

  init_step "Setting the root login" set_root_password

  init_step "Checking the ssh host keys" create_ssh_hostkey

  init_step "Configuring the ssh server" configure_ssh_server

  init_step "Configuring docker" configure_docker

  # At boot app-init.sh does it, before it pulls the app.
  if [[ -n "${REINIT:-}" ]]; then
    init_step "Rolling out the registry logins" "${SCRIPT_DIR}/utils-docker-login.sh"
  fi

  init_step "Checking swap and the size of the filesystem" create_swap_and_resize_fs

  init_step "Starting the guest tools" start_guest_tools

  init_post

  exit 0
}

if [[ -f "${SCRIPT_DIR}/custom-init.sh" ]]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/custom-init.sh"
fi

# Execute main only if script is run, not sourced
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
