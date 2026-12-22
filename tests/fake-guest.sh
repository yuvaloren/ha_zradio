# shellcheck shell=bash
# tests/fake-guest.sh — a fake radio VM for guest/install.sh: every path it writes is under <dir>/root
# (ZRADIO_INSTALL_ROOT); systemctl, apt-get, dpkg-query, keepalived, podman, networkctl, id and ip are fakes in <dir>/bin
# (recorded in <dir>/calls); zradio-detect is a fake that writes the radios.conf / radios.json a detection would.
# For Bluetooth also journalctl, curl, dpkg and modprobe; the kernel's adapters are <dir>/hci (hci0 is there).
# Used by t-install.sh (the installer alone) and t-e2e.sh (the installer run from the node, through the guest agent).
vm() { # vm <dir> [radios: both|zwave-only|served|blank] [ser2net active: 0|1]
  local d=$1 radios=${2:-both} s=${3:-0}
  rm -rf "$d"; mkdir -p "$d/bin" "$d/root/etc/ssh"; : > "$d/calls"; : > "$d/pkgs"; echo "$s" > "$d/ser2net"; echo 0 > "$d/keepalived"
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeHostKeyFakeHostKeyFakeHostKeyFakeHostKey12 root@x" > "$d/root/etc/ssh/ssh_host_ed25519_key.pub"
  echo "# the package's file" > "$d/root/etc/ser2net.yaml"
  printf '%s\n' "# the pair" NAME=radio2 SELF=10.20.30.6 PEER=10.20.30.5 VIP=10.20.30.50/24 VRID=50 PRIORITY=100 > "$d/my.conf"
  local rec; rec="echo \"\$(basename \$0) \$*\" >> '$d/calls'"
  fake "$d/bin" id 'case "${1:-}" in -u) echo 0;; *) command -p id "$@";; esac'
  fake "$d/bin" ip 'printf "2: eth0    inet 192.168.1.44/24 scope global eth0\n3: eth1    inet 10.20.30.6/24 scope global eth1\n"'
  # (a stop of the nightly timer: the timer's file as it is at that moment is kept as <dir>/timer-at-stop; <dir>/stop-fail: it fails)
  fake "$d/bin" systemctl "$rec; case \"\$1\" in is-active) u=\${*: -1}; [ \"\$(cat '$d/'\$u 2>/dev/null)\" = 1 ];; disable) case \" \$* \" in *' --now '*) echo 0 > '$d/'\${*: -1};; esac;; stop) [ ! -f '$d/stop-fail' ] || exit 1; [ \"\$2\" != zradio-sync.timer ] || cp '$d/root/etc/systemd/system/zradio-sync.timer' '$d/timer-at-stop';; *) exit 0;; esac"
  fake "$d/bin" dpkg-query "grep -qx \"\${*: -1}\" '$d/pkgs' && { case \"\$*\" in *Status*) printf 'install ok installed';; *) cat '$d/ver-'\${*: -1} 2>/dev/null || printf '1.2.3-1';; esac; exit 0; }; exit 1"
  # Bluetooth (BLUETOOTH=yes): the kernel's log is <dir>/klog, btproxy's own <dir>/btlog; curl gives <dir>/web.deb (curl-fail: nothing); dpkg -i
  # "installs" btproxy at the version in <dir>/deb-version, with the package's own settings file (dpkg-fail: it fails)
  fake "$d/bin" journalctl "case \" \$* \" in *' -u '*) cat '$d/btlog' 2>/dev/null;; *) cat '$d/klog' 2>/dev/null;; esac; exit 0"
  fake "$d/bin" modprobe "$rec; [ ! -f '$d/modprobe-fail' ]"
  fake "$d/bin" curl "$rec; [ ! -f '$d/curl-fail' ] || exit 22; while [ \$# -gt 0 ]; do [ \"\$1\" != -o ] || out=\$2; shift; done; cp '$d/web.deb' \"\$out\""
  fake "$d/bin" dpkg "$rec; [ ! -f '$d/dpkg-fail' ] || exit 1; grep -qx btproxy '$d/pkgs' || echo btproxy >> '$d/pkgs'; cp '$d/deb-version' '$d/ver-btproxy'; mkdir -p '$d/root/etc/btproxy'; [ -f '$d/root/etc/btproxy/config.json' ] || echo '{}' > '$d/root/etc/btproxy/config.json'"
  echo "a package of btproxy" > "$d/web.deb"; printf 9.9.9 > "$d/deb-version"; mkdir -p "$d/hci/hci0"
  fake "$d/bin" apt-get "$rec; [ -f '$d/apt-fail' ] && exit 100; echo \"\${*: -1}\" >> '$d/pkgs'; case \"\${*: -1}\" in keepalived|ser2net) echo 1 > '$d/'\${*: -1};; esac; exit 0"
  # systemd-networkd as on the kit's Ubuntu VM [V networkctl 259.9, 2026-12-21: its words, its exit codes, the shape of `cat`]:
  # `networkctl cat @IF` prints the interface's .network file as networkd has it LOADED: "# <path>", the file (<dir>/net-file),
  # then each drop-in it loaded ("", "# <path>", the text). A drop-in written since is not shown until `networkctl reload`
  # (recorded; <dir>/reload-fail: it fails as without a system bus). No <dir>/networkd: networkd does not run.
  # <dir>/net-unmanaged: no .network file matches the interface.
  echo on > "$d/networkd"; printf '[Match]\nName=eth1\n\n[Network]\nLinkLocalAddressing=ipv6\nAddress=10.20.30.6/24\n' > "$d/net-file"
  fake "$d/bin" networkctl "$rec; d='$d'
case \"\$1\" in
cat) ifc=\${2#@}
  [ -f \"\$d/networkd\" ] || { echo 'Cannot get network/netdev file for link if systemd-networkd is not running.' >&2; exit 1; }
  [ ! -f \"\$d/net-unmanaged\" ] || { echo \"Link '\$ifc' has no associated network file.\" >&2; exit 1; }
  echo \"# /run/systemd/network/10-netplan-\$ifc.network\"; cat \"\$d/net-file\"
  for f in \"\$d/net-loaded\"/*.conf; do [ -f \"\$f\" ] || continue; echo; echo \"# /etc/systemd/network/10-netplan-\$ifc.network.d/\${f##*/}\"; cat \"\$f\"; done;;
reload) [ ! -f \"\$d/reload-fail\" ] || { echo 'Failed to connect to system bus: No such file or directory' >&2; exit 1; }
  rm -rf \"\$d/net-loaded\"; mkdir -p \"\$d/net-loaded\"; cp \"\$d\"/root/etc/systemd/network/*.network.d/*.conf \"\$d/net-loaded/\" 2>/dev/null; exit 0;;
esac"
  fake "$d/bin" keepalived "$rec; [ -f '$d/kt-fail' ] && { echo 'Unknown keyword'; exit 1; }; [ -f '$d/kt-warn' ] && echo \"(x: Line 31) Unknown keyword 'check_unicast_srcx'\"; exit 0"
  fake "$d/bin" podman "$rec; case \"\$1 \$2\" in 'image exists') [ -f '$d/have-image' ];; 'pull -q') : > '$d/have-image';; 'images --noheading') cat '$d/images' 2>/dev/null;; 'image inspect') echo 714decaa608057df637641ce2da9e6325654639ae67ca606fc35113c45957a66;; 'run --rm') [ ! -f '$d/start-fail' ] || { echo 'Error: crun: exec container process: Operation not permitted' >&2; exit 126; }; echo v24.22.1;; rmi\ *) [ ! -f '$d/rmi-fail' ];; esac"
  cat > "$d/detect" <<SH
#!/usr/bin/env bash
echo "zradio-detect \$*" >> "$d/calls"
[ -f "$d/detect-fail" ] && { echo "FAIL  no Z-Wave or Zigbee stick found on this VM"; exit 1; }
mkdir -p "\$ZRADIO_DETECT_ETC"
case "$radios" in
  both|blank) printf 'ZWAVE=synced\nZWAVE_FAMILY=zwave-800\nZIGBEE=synced\nZIGBEE_FAMILY=znp\n' > "\$ZRADIO_DETECT_ETC/radios.conf";;
  zwave-only) printf 'ZWAVE=synced\nZWAVE_FAMILY=zwave-800\nZIGBEE=none\n' > "\$ZRADIO_DETECT_ETC/radios.conf";;
  served) printf 'ZWAVE=served\nZWAVE_FAMILY=zwave-500\nZIGBEE=served\nZIGBEE_FAMILY=ezsp\nZIGBEE_BAUD=115200\n' > "\$ZRADIO_DETECT_ETC/radios.conf";;
esac
net=true; [ "$radios" = blank ] && net=false; [ -f "$d/detect-unknown" ] && net=null
printf '{"radios": {"zwave": {"level": "%s", "holds_network": %s}, "zigbee": {"level": "%s", "holds_network": %s}}}\n' "\$(sed -n 's/^ZWAVE=//p' "\$ZRADIO_DETECT_ETC/radios.conf")" \$net "\$(sed -n 's/^ZIGBEE=//p' "\$ZRADIO_DETECT_ETC/radios.conf")" \$net > "\$ZRADIO_DETECT_ETC/radios.json"
echo "Z-Wave: found"; exit 0
SH
  chmod +x "$d/detect"
  # the venv's maker: zigpy, and a pip that answers `show` (the release: <dir>/zigpy-has, else 2.0.0) and `freeze` (<dir>/zigpy-freeze)
  cat > "$d/zigpy-setup" <<SH
#!/usr/bin/env bash
echo "zigpy-setup \$*" >> "$d/calls"
[ ! -f "$d/zigpy-fail" ] || exit 1
mkdir -p "\$1/bin" && printf '#!/bin/sh\n' > "\$1/bin/zigpy" && chmod +x "\$1/bin/zigpy"
printf '#!/bin/sh\ncase "\$1" in show) echo "Version: \$(cat %s/zigpy-has 2>/dev/null || echo 2.0.0)";; freeze) cat %s/zigpy-freeze 2>/dev/null;; esac\n' "$d" "$d" > "\$1/bin/pip" && chmod +x "\$1/bin/pip"
SH
  chmod +x "$d/zigpy-setup"
}
