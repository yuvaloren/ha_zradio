#!/usr/bin/env bash
# host/hook.sh — a radio VM's hookscript on its Proxmox node. ./install.sh copies it into the node's snippets storage
# as zradio-hook.sh and attaches it (qm set <id> --hookscript); Proxmox runs it as `zradio-hook.sh <vmid> <phase>`.
#
#   pre-start   Gives the VM's USB sticks time to be on this node's bus, then lets the VM start, with them or without:
#               a stick that comes later is passed through by Proxmox when it appears (a stick named by host=, which is
#               how the kit names them), and the VM stays out of the pair until it has its sticks. With stick power
#               (below) the ports are switched on first; a stick still missing after CYCLE_AFTER seconds gets them
#               switched off and on once (a hub that hung needs that). After WAIT seconds the VM starts all the same.
#               REFUSED only: while another running VM of this node has one of the sticks; and after WAIT for a stick
#               the VM names through a USB mapping, because Proxmox itself refuses that start ("USB Mapping invalid").
#   post-start  The helper is started (below).
#   post-stop   The helper is stopped. With stick power the ports are switched off, so a stopped VM's sticks are
#               not on the air. Not while the node itself shuts down (the sticks are then there at its boot, with no
#               power-on to wait for), and not while another running VM of this node has one of the sticks.
#   any other phase of Proxmox: nothing.
#
# The helper (`zradio-hook.sh <vmid> heal`, a systemd unit zradio-heal-<vmid> that lives as long as the VM runs; no
# file of it is installed). Every 5 minutes it asks the VM two things, in one call through the guest agent:
#   - its sticks' power (with stick power only). A VM cannot switch it itself: `zradio-serve power-wanted` says
#     whether it wants that (a stick that stays silent or absent on a VM that does not serve). When it does, the ports
#     are switched off for 3 s and on again, and the VM is told (`zradio-serve power-done`): at most HEAL_MAX times in
#     24 hours, HEAL_GAP seconds apart, never while another running VM of this node has one of the sticks.
#   - its sync link (`zradio-sync link-status`). When the peer's host key is not the one pinned (host-key-changed:
#     cloud-init gives a VM new SSH host keys when it takes a boot for a new machine's) or the peer refuses this VM's
#     sync key (auth), the two VMs are paired again with the keys each gives of itself (`zradio-sync keys`), read
#     through Proxmox — the cluster's own channel, not the network the pin protects: `zradio-sync trust` in this VM
#     with the peer's, and in the peer (the running VM tagged zradio whose keys say SELF = this VM's PEER, and whose
#     PEER is this VM) with this VM's. Then the link is asked again. A peer that cannot be found, or whose addresses
#     do not match, is not paired: said once (result=repin-refused), until the link works.
# And it looks at one thing on this node, for a VM with a Bluetooth adapter (BLUETOOTH= below):
#   - the adapter is in the VM. It is not when it left the USB bus and came straight back, which a Realtek adapter
#     does whenever a kernel finds firmware in it that it did not load itself (Linux's btrtl tells it to drop that and
#     start over; it is a new USB device a second later). QEMU looks for its devices every 2 s and then often does not
#     take the new one [reference pair, 2026-12-20: at the first start, and again after three rounds]. So: the adapter
#     is on this node's bus and this VM's QEMU does not have its device file open -> QEMU's device for it is taken
#     out and put in again through QEMU's monitor (device_del, device_add), with the words QEMU was started with. At
#     most 3 times a look; a look that ends without the adapter in the VM says so once (result=bt-out) and the next
#     try is HEAL_GAP seconds later. The sticks are never touched: only the usb line that names BLUETOOTH. Nothing
#     is taken out either while this node's own driver has the adapter (bt-node: the two kernels' round would
#     start again), or where QEMU's files cannot be read this way at all (bt-blind: no USB file of QEMU's is seen
#     although a stick of the VM is on the bus).
# `heal-once` is one look. `bluetooth` is the Bluetooth look alone, for a person and for install.sh: it waits for a
# look that runs, says where the adapter is, and ends with 0 when it is in the VM.
#
# Stick power is per VM: zradio-hook-<vmid>.conf beside this script, KEY=value (./install.sh writes it):
#   POWER_PORTS=1-3:2 2-4:2      hub:port, as uhubctl names them. A USB 3 hub is two hubs: name the port on both.
#   WAIT=60                      seconds a start waits for the sticks
#   CYCLE_AFTER=25               seconds after which the ports are switched off and on
#   HEAL_MAX=3  HEAL_GAP=900     the helper's power cycles in 24 hours at most, and the seconds between two
#   BLUETOOTH=0b05:1d70          the VM's Bluetooth adapter, as its usb line names it (host=…). It is no stick: a start
#                                does not wait for it, and another VM that holds it refuses no start. The helper
#                                keeps it in the VM (above)
#   REPIN=1                      0: the helper never pairs the two VMs again (a person does: install.sh, or zradio-sync
#                                keys / trust by hand)
# A port is switched through the kernel's file for it (…/<hub>-port<n>/disable, Linux 6.0 and later), the one uhubctl
# writes. Whether that cuts the stick's power or only disconnects it is the hub's doing; the kit cannot see which.
# Every run leaves a line in the node's journal (journalctl -t zradio): event=hook result=… vm=… phase=…
# Tests: tests/t-hook.sh. Env for them, as install.sh's: ZRADIO_VM_SYS, ZRADIO_VM_PVE; ZRADIO_HOOK_RUN, ZRADIO_HOOK_QEMU;
# ZRADIO_HOOK_PROC and ZRADIO_HOOK_USBDEV (the kernel's /proc and /dev/bus/usb, for the Bluetooth look).
set -uo pipefail
VMID=${1:-}; PHASE=${2:-}
case "$PHASE" in pre-start|post-start|post-stop|heal|heal-once|bluetooth) ;; *) exit 0;; esac
[[ "$VMID" =~ ^[0-9]+$ ]] || exit 0
SYS=${ZRADIO_VM_SYS:-/sys/bus/usb/devices}
CONFS="${ZRADIO_VM_PVE:-/etc/pve}/nodes/$(hostname -s)/qemu-server"
HERE=$(cd "$(dirname "$0")" && pwd)
CONF="$HERE/zradio-hook-$VMID.conf"
HEAL_RUN=${ZRADIO_HOOK_RUN:-/run/zradio-hook}      # the helper's own notes (this boot's): the cycles it made, what it said
QRUN=${ZRADIO_HOOK_QEMU:-/run/qemu-server}      # <vmid>.pid: a running VM's QEMU process (Proxmox writes it)
PROC=${ZRADIO_HOOK_PROC:-/proc}; USBDEV=${ZRADIO_HOOK_USBDEV:-/dev/bus/usb}      # that process's open files; a USB device's file
conf() { local v; v=$(sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -1); echo "${v:-$2}"; }      # conf <KEY> <default>
num() { local v; v=$(conf "$1" "$2"); [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo "$2"; }         # num <KEY> <default>
POWER_PORTS=$(conf POWER_PORTS ""); BLUETOOTH=$(conf BLUETOOTH ""); BLUETOOTH=${BLUETOOTH,,}; WAIT=$(num WAIT 60); CYCLE_AFTER=$(num CYCLE_AFTER 25)
HEAL_MAX=$(num HEAL_MAX 3); HEAL_GAP=$(num HEAL_GAP 900); HEAL_EVERY=$(num HEAL_EVERY 300); REPIN=$(num REPIN 1)
vm_name() { local n; n=$(sed -n '/^\[/q; s/^name: *//p' "$CONFS/$1.conf" 2>/dev/null | head -1); echo "${n:-VM $1}"; }
NAME=$(vm_name "$VMID")
UNIT="zradio-heal-$VMID"
say() { echo "zradio-hook: $NAME, $PHASE: $*" >&2; }                      # the task's log
note() { logger -t zradio -- "event=hook result=$1 vm=$NAME phase=$PHASE ${*:2}" 2>/dev/null || true; }   # the journal

# The cluster's USB mappings for this node, "<mapping> <vid:pid> <bus-port or ->" each. Read once: pvesh takes a second.
MAPS=""
read_maps() {
  MAPS=$(pvesh get /cluster/mapping/usb --output-format json 2>/dev/null | python3 -c '
import json, sys
try: maps = json.load(sys.stdin)
except ValueError: maps = []
for m in maps:
    for e in m.get("map", []):
        f = dict(x.split("=", 1) for x in e.split(",") if "=" in x)
        if f.get("node") == sys.argv[1]: print(m["id"], f.get("id", "-").lower(), f.get("path", "-"))' "$(hostname -s)")
}
usb_lines() { sed -n '/^\[/q; /^usb[0-9]*:/p' "$CONFS/$1.conf" 2>/dev/null; }      # the current config, not its snapshots
devices_of() { # devices_of <vmid>: what its usb lines name on this node, "<vid:pid or -> <bus-port or ->" each
  local line v
  while read -r line; do
    case "$line" in
      *mapping=*) v=${line##*mapping=}; v=${v%%,*}; printf '%s\n' "$MAPS" | awk -v m="$v" '$1 == m { print $2, $3 }';;
      *host=*) v=${line##*host=}; v=${v%%,*}; v=${v//0x/}; if [[ "$v" == *:* ]]; then echo "${v,,} -"; else echo "- $v"; fi;;
    esac
  done < <(usb_lines "$1")
}
where() { # where <vid:pid or -> <bus-port or ->: "<bus-port> <vid:pid>" of that device on the bus; 1 when it is not there
  local d id
  for d in "$SYS"/*; do
    [ -r "$d/idVendor" ] || continue
    [ "$2" = - ] || [ "${d##*/}" = "$2" ] || continue
    id="$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)"; id=${id,,}
    [ "$1" = - ] || [ "$id" = "$1" ] || continue
    echo "${d##*/} $id"; return 0
  done
  return 1
}
DEVS=""
# (the USB side is read for a start and for stick power only: a helper without stick power asks Proxmox nothing here)
if [ "$PHASE" = pre-start ] || [ -n "$POWER_PORTS" ]; then read_maps; DEVS=$(devices_of "$VMID" | awk -v b="$BLUETOOTH" 'b == "" || ($1 != b && $2 != b)'); fi
all_there() { # 0 when every stick of this VM is on the bus; else 1, and what is missing is printed
  local id path out=""
  while read -r id path; do
    [ -z "$id" ] || where "$id" "$path" >/dev/null || out="$out${out:+, }$([ "$id" = - ] && echo "the device at $path" || echo "$id$([ "$path" = - ] || echo " at $path")")"
  done <<< "$DEVS"
  [ -z "$out" ] || { echo "$out"; return 1; }
}
other_vm() { # another VM of this node that runs and has one of this VM's sticks: its name is printed
  local f id oid opath at aid mid mpath
  for f in "$CONFS"/*.conf; do
    [ -f "$f" ] || continue
    id=$(basename "$f" .conf); [ "$id" != "$VMID" ] || continue
    while read -r oid opath; do
      # a running VM's stick is on the bus: where it is and what it is are read there, and compared with this VM's lines
      [ -n "$oid" ] && read -r at aid <<< "$(where "$oid" "$opath")" && [ -n "$at" ] || continue
      while read -r mid mpath; do
        [ -n "$mid" ] || continue
        { [ "$mid" = - ] || [ "$mid" = "$aid" ]; } && { [ "$mpath" = - ] || [ "$mpath" = "$at" ]; } || continue
        case "$(qm status "$id" 2>/dev/null)" in *running*) vm_name "$id"; return 0;; esac
      done <<< "$DEVS"
    done <<< "$(devices_of "$id")"
  done
  return 1
}
port_file() { # port_file <hub:port>: the kernel's switch for that port; 1 when there is none
  local h=${1%:*} p=${1##*:}
  if [[ "$h" == *-* ]]; then set -- "$SYS/$h":*/"$h-port$p"/disable; else set -- "$SYS/$h-0":*/"usb$h-port$p"/disable; fi
  [ -e "$1" ] && echo "$1"
}
power() { # power on|off: every port of POWER_PORTS, where it is not that way already; 1 when one could not be switched
  local want=0 p f rc=0
  [ "$1" = on ] || want=1
  for p in $POWER_PORTS; do
    f=$(port_file "$p") || { say "the port $p has no switch here (no $SYS/…-port${p##*:}/disable: a kernel before 6.0, or its hub is gone)"; rc=1; continue; }
    [ "$(cat "$f" 2>/dev/null)" = "$want" ] || echo "$want" 2>/dev/null > "$f" || { say "the port $p could not be switched $1 ($f)"; rc=1; }
  done
  [ "$1" = on ] || sleep 0.2      # a USB 3 hub takes a moment to switch off (uhubctl waits 150 ms)
  return $rc
}
vm_runs() { # this VM's QEMU process lives (its pid file, as Proxmox writes it). Not `qm status`: the helper looks for
  # as long as the VM runs, and every qm is a second of the node's CPU (2026-11-18: 59 s in 40 minutes, with two a look)
  local p; p=$(cat "$QRUN/$VMID.pid" 2>/dev/null) && [[ "$p" =~ ^[0-9]+$ ]] && [ -d "/proc/$p" ]
}
in_vm() { # in_vm <words of a command…>: its stdout, through the guest agent; 1 when it did not end with 0 in 20 s
  qm guest exec "$VMID" --timeout 20 -- "$@" 2>/dev/null | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except ValueError: sys.exit(1)
if d.get("exitcode") != 0: sys.exit(1)
sys.stdout.write(d.get("out-data", ""))'
}
pve_exec() { # pve_exec <node> <vmid> <script>: the script's stdout, run by bash in that VM through the cluster's API (a
  # VM on any node); 1 when the agent did not answer, or the script did not end with 0 in 30 s
  local pid t=0 out rc
  pid=$(pvesh create "/nodes/$1/qemu/$2/agent/exec" --command bash --input-data "$3" --output-format json 2>/dev/null | python3 -c '
import json, sys
try: print(int(json.load(sys.stdin)["pid"]))
except Exception: sys.exit(1)') || return 1
  while [ $t -lt 30 ]; do
    out=$(pvesh get "/nodes/$1/qemu/$2/agent/exec-status" --pid "$pid" --output-format json 2>/dev/null | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except ValueError: sys.exit(1)
if not d.get("exited"): sys.exit(99)
sys.stdout.write(d.get("out-data", "")); sys.exit(0 if d.get("exitcode") == 0 else 1)'); rc=$?
    [ $rc = 99 ] || { [ $rc = 0 ] && printf '%s\n' "$out"; return $rc; }
    sleep 1; t=$((t + 1))
  done
  return 1
}
key_of() { sed -n "s/^$1 //p" <<< "$2" | head -1; }     # key_of <SYNCKEY|HOSTKEY|SELF|PEER> <zradio-sync keys' lines>
repin() { # repin <why> <the peer's address>: pair this VM and its peer again with the keys each gives of itself
  local why=$1 peer=$2 mine theirs vms node vmid name k sk hk ps pp re='^ssh-ed25519 [A-Za-z0-9+/=]{60,80}$' seen="$HEAL_RUN/$VMID.repin"
  said() { [ "$(cat "$seen" 2>/dev/null)" = "$1" ] && return 1; mkdir -p "$HEAL_RUN" 2>/dev/null; echo "$1" > "$seen"; }
  refuse() { ! said "refused $why $1" || note repin-refused "why=$why peer=$peer — $2"; return 0; }
  mine=$(in_vm /usr/local/sbin/zradio-sync keys) || { refuse no-keys "this VM did not give its keys (zradio-sync keys)"; return 0; }
  [ "$(key_of SELF "$mine")" ] || { refuse old-kit "this VM's zradio-sync keys says no SELF (a kit before 2026-12-05)"; return 0; }
  vms=$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | python3 -c '
import json, sys
try: rs = json.load(sys.stdin)
except ValueError: rs = []
for r in rs:
    if r.get("type") == "qemu" and r.get("status") == "running" and str(r.get("vmid")) != sys.argv[1] \
            and "zradio" in str(r.get("tags", "")).replace(",", ";").split(";"):
        print(r.get("node"), r.get("vmid"), r.get("name", "?"))' "$VMID")
  theirs=""
  while read -r node vmid name; do
    [ -n "$vmid" ] || continue
    k=$(pve_exec "$node" "$vmid" "/usr/local/sbin/zradio-sync keys") || continue
    [ "$(key_of SELF "$k")" = "$peer" ] && { theirs=$k; break; }
  done <<< "$vms"
  [ -n "$theirs" ] || { refuse no-peer "no running radio VM (tag zradio) gives $peer as its address: not paired again"; return 0; }
  sk=$(key_of SYNCKEY "$theirs"); hk=$(key_of HOSTKEY "$theirs"); pp=$(key_of PEER "$theirs"); ps=$(key_of SELF "$mine")
  [ "$pp" = "$ps" ] || { refuse peer-mismatch "$name ($peer) names $pp as its peer, not this VM ($ps): not paired again"; return 0; }
  [[ "$sk" =~ $re ]] && [[ "$hk" =~ $re ]] && [[ "$(key_of SYNCKEY "$mine")" =~ $re ]] && [[ "$(key_of HOSTKEY "$mine")" =~ $re ]] \
    || { refuse bad-keys "a key is not one ed25519 public key: not paired again"; return 0; }
  in_vm /usr/local/sbin/zradio-sync trust --sync-key "$sk" --host-key "$hk" --peer "$peer" >/dev/null \
    || { refuse trust-here "zradio-sync trust in this VM failed"; return 0; }
  pve_exec "$node" "$vmid" "/usr/local/sbin/zradio-sync trust --sync-key '$(key_of SYNCKEY "$mine")' --host-key '$(key_of HOSTKEY "$mine")' --peer '$ps'" >/dev/null \
    || { refuse trust-there "zradio-sync trust in $name failed"; return 0; }
  if in_vm /usr/local/sbin/zradio-sync link-status | grep -q '^LINK ok '; then
    rm -f "$seen"; note repinned "why=$why peer=$peer peer_vm=$name — the two VMs are paired again with the keys each gave of itself through Proxmox (host key ${hk:12:16}…)"
  else refuse still-broken "paired again, but the link still does not work: $(in_vm /usr/local/sbin/zradio-sync link-status | head -1)"; fi
  return 0
}
bt_at() { # the bus-port of this VM's Bluetooth adapter on this node's bus; 1 when it is not there
  local at
  if [[ "$BLUETOOTH" == *:* ]]; then at=$(where "$BLUETOOTH" -); else at=$(where - "$BLUETOOTH"); fi || return 1
  echo "${at%% *}"
}
bt_in_vm() { # bt_in_vm <bus-port>: this VM's QEMU has that device open: its file in /dev/bus/usb is among the process's
  # open files. (A device QEMU lost stays open under its old number, which is no file any more: that is not this one.)
  local p b n node f
  p=$(cat "$QRUN/$VMID.pid" 2>/dev/null); b=$(cat "$SYS/$1/busnum" 2>/dev/null); n=$(cat "$SYS/$1/devnum" 2>/dev/null)
  [[ "$p" =~ ^[0-9]+$ ]] && [[ "$b" =~ ^[0-9]+$ ]] && [[ "$n" =~ ^[0-9]+$ ]] || return 1
  node=$(printf '%s/%03d/%03d' "$USBDEV" "$((10#$b))" "$((10#$n))")
  for f in "$PROC/$p/fd"/*; do [ "$(readlink "$f" 2>/dev/null)" != "$node" ] || return 0; done
  return 1
}
bt_blind() { # this look cannot tell here: this VM's QEMU has no USB device file open at all, although another USB device
  # of the VM (a stick its config names by host=) is on this node's bus, which QEMU holds whenever the VM runs. Then
  # QEMU's files are not to be read the way this script reads them, and "not open" says nothing about the adapter.
  local p f line v at
  p=$(cat "$QRUN/$VMID.pid" 2>/dev/null)
  for f in "$PROC/$p/fd"/*; do case "$(readlink "$f" 2>/dev/null)" in "$USBDEV"/*) return 1;; esac; done
  while read -r line; do
    case "$line" in *host=*) ;; *) continue;; esac
    v=${line##*host=}; v=${v%%,*}; v=${v//0x/}; v=${v,,}; [ "$v" != "$BLUETOOTH" ] || continue
    if [[ "$v" == *:* ]]; then at=$(where "$v" -); else at=$(where - "$v"); fi && [ -n "$at" ] && return 0
  done < <(usb_lines "$VMID")
  return 1
}
mon() { pvesh create "/nodes/$(hostname -s)/qemu/$VMID/monitor" --command "$1" 2>/dev/null; }      # mon <a line for QEMU's monitor>: its answer
bt_replug() { # QEMU's device for the adapter, taken out of this VM and put in again as QEMU was started with it. 1, and why
  # in BT_WHY, when that could not be done. Nothing else of the VM is touched: the device is the one usb line that names
  # BLUETOOTH, and the words are that line's own in QEMU's command line (usb-host,…,id=usbN).
  local n="" line v p args t=0
  while read -r line; do
    case "$line" in *host=*) v=${line##*host=}; v=${v%%,*}; v=${v//0x/}; [ "${v,,}" != "$BLUETOOTH" ] || n=${line%%:*};; esac
  done < <(usb_lines "$VMID")
  [[ "$n" =~ ^usb[0-9]+$ ]] || { BT_WHY="no usb line of $NAME names $BLUETOOTH"; return 1; }
  p=$(cat "$QRUN/$VMID.pid" 2>/dev/null)
  args=$(tr '\0' '\n' < "$PROC/$p/cmdline" 2>/dev/null | grep -E "^usb-host,(.*,)?id=$n(,.*)?\$" | head -1)
  [ -n "$args" ] || { BT_WHY="QEMU was not started with $n (the line was added to the running VM): a stop and a start of $NAME puts the adapter in"; return 1; }
  mon "device_del $n" >/dev/null
  while grep -qE "ID: ${n}[[:space:]]*\$" <<< "$(mon "info usb")"; do
    t=$((t + 1)); [ $t -lt 10 ] || { BT_WHY="QEMU did not let go of $n within 10 s (device_del)"; return 1; }; sleep 1
  done
  mon "device_add $args" >/dev/null
  grep -qE "ID: ${n}[[:space:]]*\$" <<< "$(mon "info usb")" || { BT_WHY="QEMU did not take $n again (device_add $args): the next look tries again"; return 1; }
}
bt_heal() { # bt_heal [wait]: the Bluetooth look. 0: the adapter is in the VM; 1: it is not, and BT_WHY says why; 2: nothing
  # to look at (no adapter in the conf, the VM does not run, or another look runs). wait: a person or install.sh asks:
  # a look that runs is waited for, and the pause after a look that gave up does not count.
  local rc
  BT_WHY=""
  [ -n "$BLUETOOTH" ] && vm_runs || return 2
  mkdir -p "$HEAL_RUN" 2>/dev/null || return 2
  exec 8> "$HEAL_RUN/$VMID.bt.lock" || return 2                # one look at a time: the helper's, and one that was asked for
  if [ "${1:-}" = wait ]; then flock -w 150 8 || { exec 8>&-; BT_WHY="another look ran for 150 s"; return 1; }
  else flock -n 8 || { exec 8>&-; return 2; }; fi
  bt_look "${1:-}"; rc=$?
  exec 8>&-
  return $rc
}
bt_look() { # bt_heal's look itself
  local at k=0 i=0 now last seen="$HEAL_RUN/$VMID.bt" gave="$HEAL_RUN/$VMID.bt-gave-up"
  bt_said() { [ "$(cat "$seen" 2>/dev/null)" = "$1" ] && return 1; echo "$1" > "$seen"; }      # one line in the journal per state
  bt_out() { date +%s > "$gave"; ! bt_said "out $1" || note bt-out "adapter=$BLUETOOTH at=$at replugs=$k — $BT_WHY: the next try is in $HEAL_GAP s"; }
  while :; do
    if ! at=$(bt_at); then
      BT_WHY="it is not on this node's USB"
      ! bt_said absent || note bt-absent "adapter=$BLUETOOTH — not on this node's USB: nothing to put into $NAME"
      return 1
    fi
    i=$((i + 1))
    if [ $i -gt 12 ]; then BT_WHY="it does not stay in $NAME (it came and went $i times in this look)"; bt_out flaps; return 1; fi
    if bt_in_vm "$at"; then
      [ $k -gt 0 ] || { rm -f "$seen" "$gave"; return 0; }
      # put in a moment ago. A VM's kernel that finds firmware in it makes it start over once more: one more look
      sleep 15
      if at=$(bt_at) && bt_in_vm "$at"; then
        rm -f "$seen" "$gave"; note bt-in "adapter=$BLUETOOTH at=$at replugs=$k — QEMU had let go of it: taken out of $NAME and put in again"
        return 0
      fi
      continue
    fi
    sleep 6                                                # QEMU looks for its devices every 2 s by itself
    at=$(bt_at) || continue
    ! bt_in_vm "$at" || continue
    # this node's own kernel drives it: putting it into the VM would start the two kernels' round again (the header)
    case "$(readlink "$SYS/$at:1.0/driver" 2>/dev/null)" in */btusb)
      BT_WHY="this node's own Bluetooth driver has it (btusb): install.sh keeps that driver off a node whose radio VM has the adapter (/etc/modprobe.d/zradio-bluetooth.conf)"
      ! bt_said node || note bt-node "adapter=$BLUETOOTH at=$at — $BT_WHY"
      return 1;; esac
    if bt_blind; then
      BT_WHY="this VM's QEMU shows no USB device file at all, though a stick of $NAME is on this node's USB: whether it has the adapter cannot be read here, and nothing is taken out"
      ! bt_said blind || note bt-blind "adapter=$BLUETOOTH at=$at — $BT_WHY"
      return 1
    fi
    if [ $k -ge 3 ]; then BT_WHY="on this node's USB and not in $NAME after $k tries"; bt_out tries; return 1; fi
    if [ $k = 0 ] && [ "$1" != wait ]; then
      now=$(date +%s); last=$(cat "$gave" 2>/dev/null)
      if [[ "$last" =~ ^[0-9]+$ ]] && [ $((now - last)) -lt "$HEAL_GAP" ]; then BT_WHY="a look gave up less than $HEAL_GAP s ago"; return 1; fi
    fi
    k=$((k + 1))
    if ! bt_replug; then
      ! bt_said "fail $BT_WHY" || note bt-fail "adapter=$BLUETOOTH at=$at — $BT_WHY"
      return 1
    fi
    sleep 3
  done
}
heal_once() { heal_vm; bt_heal; return 0; }      # one look of the helper
heal_vm() { # the sync link (re-paired when the peer's host key changed), and the sticks' power
  local out want kind since now last n o link seen="$HEAL_RUN/$VMID.said" log="$HEAL_RUN/$VMID.cycles" ask=""
  [ -z "$POWER_PORTS" ] || ask="echo @@power; /usr/local/sbin/zradio-serve power-wanted 2>/dev/null; "
  [ "$REPIN" = 0 ] || ask="${ask}echo @@link; /usr/local/sbin/zradio-sync link-status 2>/dev/null; "
  [ -n "$ask" ] || return 0
  out=$(in_vm /bin/sh -c "${ask}true") || return 0                       # one call, one qm: no answer = nothing to do
  link=$(printf '%s\n' "$out" | sed -n '/^@@link$/,/^@@/{/^LINK /p}' | head -1)
  case "$link" in
    "LINK host-key-changed "*|"LINK auth "*) repin "$(cut -d' ' -f2 <<< "$link")" "$(sed -n 's/.* peer=\([^ ]*\).*/\1/p' <<< "$link")";;
    "LINK ok "*) rm -f "$HEAL_RUN/$VMID.repin";;
  esac
  [ -n "$POWER_PORTS" ] || return 0
  want=$(printf '%s\n' "$out" | sed -n '/^@@power$/,/^@@/{s/^WANT //p}' | head -1)
  [ -n "$want" ] || return 0
  kind=$(printf '%s\n' "$want" | sed -n 's/.*stick=\([a-z,]*\).*/\1/p'); since=$(printf '%s\n' "$want" | sed -n 's/.*since=\([0-9]*\).*/\1/p')
  mkdir -p "$HEAL_RUN" 2>/dev/null || return 0
  once() { [ "$(cat "$seen" 2>/dev/null)" = "$1 $since" ] && return 1; echo "$1 $since" > "$seen"; }   # one line per request and reason
  if o=$(other_vm); then ! once other || note held "stick=${kind:-?} other=$o — $o runs on this node with one of these sticks"; return 0; fi
  now=$(date +%s); last=$(tail -n 1 "$log" 2>/dev/null); n=$(awk -v now="$now" 'now - $1 < 86400' "$log" 2>/dev/null | grep -c .)
  if [ "$n" -ge "$HEAL_MAX" ]; then ! once capped || note capped "stick=${kind:-?} cycles_24h=$n — the limit (HEAL_MAX=$HEAL_MAX): not switched again. The stick wants a look"; return 0; fi
  [[ "$last" =~ ^[0-9]+$ ]] && [ $((now - last)) -lt "$HEAL_GAP" ] && return 0      # the last cycle's sticks are still on their way
  echo "$now" >> "$log"
  if power off; then sleep 3; power on; fi
  note cycled "stick=${kind:-?} ports=${POWER_PORTS// /,} cycles_24h=$((n + 1)) — off for 3 s and on again, because $NAME asked"
  in_vm /usr/local/sbin/zradio-serve power-done >/dev/null || true
  return 0
}

case "$PHASE" in
  pre-start)
    # a mapping of the VM that has no entry for this node in Proxmox's answer: not waited for, and said. Proxmox decides.
    for m in $(sed -n '/^\[/q; s/^usb[0-9]*:.*mapping=\([^,]*\).*/\1/p' "$CONFS/$VMID.conf" 2>/dev/null); do
      printf '%s\n' "$MAPS" | awk -v m="$m" '$1 == m { f = 1 } END { exit !f }' || { say "the USB mapping $m names nothing on this node (pvesh get /cluster/mapping/usb): not waited for"; note fail "unresolved=$m"; }
    done
    [ -n "$DEVS" ] || exit 0          # no stick in its config: nothing to wait for
    if o=$(other_vm); then
      say "REFUSED: $o runs on this node with one of this VM's sticks. Two VMs on one stick: stop $o first"
      note refused "other=$o"; exit 1
    fi
    [ -z "$POWER_PORTS" ] || power on
    t=0; cycled=no
    until m=$(all_there); do
      if [ "$t" -ge "$WAIT" ]; then
        if usb_lines "$VMID" | grep -q 'mapping='; then      # Proxmox checks a mapping itself and would end this start
          [ -z "$POWER_PORTS" ] || power off
          say "REFUSED: not on this node's USB after $WAIT s: $m$([ -n "$POWER_PORTS" ] && echo " (ports $POWER_PORTS, switched off and on once: $cycled)"). $NAME names a stick through a USB mapping, and Proxmox starts no VM whose mapped stick is absent. Is it plugged in? lsusb on the node; then qm start $VMID. The kit's ./install.sh on this node, with $NAME stopped, names its sticks so that it starts without them"
          note refused "waited_s=$t cycled=$cycled missing=${m// /_}"; exit 1
        fi
        say "not on this node's USB after $WAIT s: $m$([ -n "$POWER_PORTS" ] && echo " (ports $POWER_PORTS, switched off and on once: $cycled)"). $NAME starts without: Proxmox passes a stick through when it appears, and until then $NAME stays out of the pair"
        note started-without "waited_s=$t cycled=$cycled missing=${m// /_}"; exit 0
      fi
      if [ -n "$POWER_PORTS" ] && [ $cycled = no ] && [ "$t" -ge "$CYCLE_AFTER" ]; then
        say "not on the USB after $t s: $m. The ports $POWER_PORTS are switched off and on once"
        power off; sleep 3; power on; cycled=yes
      fi
      sleep 1; t=$((t + 1))
    done
    say "the sticks are on this node's USB (after $t s$([ $cycled = no ] || echo ", and the ports switched off and on"))"
    note ok "waited_s=$t cycled=$cycled"
    exit 0;;
  post-start)
    if systemctl is-active --quiet "$UNIT.service" 2>/dev/null; then exit 0; fi
    if systemd-run --quiet --collect --unit "$UNIT" --description "zradio: $NAME's sync link, and its sticks' power when it asks (ha_zradio)" \
         -p Restart=on-failure -p RestartSec=60 "$HERE/$(basename "$0")" "$VMID" heal 2>/dev/null; then note ok "helper=$UNIT"
    else say "the helper $UNIT did not start (systemd-run): $NAME's sync link is not re-paired$([ -z "$POWER_PORTS" ] || echo ", and its sticks are not power-cycled when it asks")"; note fail "helper=not-started"; fi
    exit 0;;                          # a start is never failed over the helper
  heal)
    while :; do
      vm_runs || exit 0
      heal_once
      sleep "$HEAL_EVERY"
    done;;
  heal-once) heal_once; exit 0;;
  bluetooth)
    [ -n "$BLUETOOTH" ] || { say "no Bluetooth adapter is $NAME's (no BLUETOOTH= in $CONF)"; exit 0; }
    vm_runs || { say "$NAME does not run: its adapter is looked at when it does"; exit 1; }
    bt_heal wait; rc=$?
    if [ $rc = 0 ]; then say "the Bluetooth adapter $BLUETOOTH is in $NAME"; else say "the Bluetooth adapter $BLUETOOTH is NOT in $NAME: ${BT_WHY:-the look could not be made}"; fi
    exit $rc;;
  post-stop)
    systemctl stop "$UNIT.service" 2>/dev/null || true
    [ -n "$POWER_PORTS" ] || exit 0
    if [ "$(systemctl is-system-running 2>/dev/null)" = stopping ]; then
      say "the ports $POWER_PORTS stay on: the node is shutting down"; note left-on "why=node-stopping"
    elif o=$(other_vm); then
      say "the ports $POWER_PORTS stay on: $o runs on this node with one of these sticks"; note left-on "other=$o"
    elif power off; then say "the ports $POWER_PORTS are off"; note ok "ports=off"
    else note fail "ports=not-switched"; fi
    exit 0;;                          # a stop is never failed over a port
esac
