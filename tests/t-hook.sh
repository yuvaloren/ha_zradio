#!/usr/bin/env bash
# t-hook.sh — the radio VM's hookscript (host/hook.sh), as Proxmox runs it: zradio-hook.sh <vmid> <phase>.
# Real: the script. Fake: the node. Its USB tree is the reference pair's first node as its kernel logged it at boot
# (2026-11-18): a TI hub with two faces (1-3, USB 2; 2-4, USB 3), a Genesys hub in its port 2, the Z-Wave stick
# (10c4:ea70) and the Zigbee stick (10c4:ea60) in that. The kernel is `sleep`: at each one, what hangs off a port that
# is switched off leaves the bus, and what hangs off one that is on comes (back) after <dir>/appear seconds.
#   knobs, files in <dir>: appear (seconds, default 2) · stuck (the hub comes only after its port was off and on)
#   dead-<bus-port> (that stick never comes) · running (ids of the running VMs) · state (systemctl is-system-running)
. "$(dirname "$0")/lib.sh"
HOOK="$KIT/host/hook.sh"

world() { # world <dir> [dark]: the node, with zradio1 (100) on it; dark: the sticks' ports are off, as after a stop
  local d=$1
  rm -rf "$d"; mkdir -p "$d/bin" "$d/sys" "$d/snip" "$d/pve/nodes/nodea/qemu-server" "$d/sys/1-3:1.0/1-3-port2" "$d/sys/2-4:1.0/2-4-port2" "$d/sys/1-0:1.0/usb1-port4"
  : > "$d/calls"; : > "$d/journal"; : > "$d/running"
  usb() { mkdir -p "$d/sys/$1"; echo "$2" > "$d/sys/$1/idVendor"; echo "$3" > "$d/sys/$1/idProduct"; }
  usb usb1 1d6b 0002; usb 1-3 0451 8142; usb 2-4 0451 8140; usb 1-4 0557 9241
  for p in 1-3:1.0/1-3-port2 2-4:1.0/2-4-port2 1-0:1.0/usb1-port4; do echo 0 > "$d/sys/$p/disable"; done
  cat > "$d/bin/kernel" <<SH
#!/usr/bin/env bash
# one second of the fake kernel
d="$d"; usb() { mkdir -p "\$d/sys/\$1"; echo "\$2" > "\$d/sys/\$1/idVendor"; echo "\$3" > "\$d/sys/\$1/idProduct"; }
if [ "\$(cat "\$d/sys/1-3:1.0/1-3-port2/disable")" = 1 ]; then
  rm -rf "\$d/sys/1-3.2" "\$d/sys/1-3.2.1" "\$d/sys/1-3.2.4"; echo 0 > "\$d/on-for"; rm -f "\$d/stuck"
else
  n=\$(( \$(cat "\$d/on-for" 2>/dev/null || echo 0) + 1 )); echo \$n > "\$d/on-for"
  if [ ! -f "\$d/stuck" ] && [ \$n -ge "\$(cat "\$d/appear" 2>/dev/null || echo 2)" ]; then
    usb 1-3.2 05e3 0610
    [ -f "\$d/dead-1-3.2.1" ] || usb 1-3.2.1 10c4 ea70
    [ -f "\$d/dead-1-3.2.4" ] || usb 1-3.2.4 10c4 ea60
  fi
fi
SH
  chmod +x "$d/bin/kernel"
  fake "$d/bin" sleep "echo \"sleep \$*\" >> '$d/calls'; case \"\$1\" in 0.*) ;; *) i=0; while [ \$i -lt \"\$1\" ]; do '$d/bin/kernel'; i=\$((i + 1)); done;; esac"
  fake "$d/bin" hostname 'echo nodea'
  fake "$d/bin" logger "shift 2; [ \"\$1\" != -- ] || shift; echo \"\$*\" >> '$d/journal'"      # logger -t zradio -- <line>
  cat > "$d/bin/systemctl" <<SH
#!/usr/bin/env bash
case "\$1" in
  is-system-running) cat "$d/state" 2>/dev/null || echo running;;
  is-active) [ -e "$d/helper-active" ];;
  stop) echo "systemctl \$*" >> "$d/calls"; rm -f "$d/helper-active";;
esac
SH
  chmod +x "$d/bin/systemctl"
  fake "$d/bin" systemd-run "echo \"systemd-run \$*\" >> '$d/calls'; [ ! -e '$d/no-systemd-run' ] || exit 1; : > '$d/helper-active'"
  # qm status <id>; qm guest exec <id> --timeout 20 -- <command> <mode>: the guest's answer is <dir>/guest-<mode> (none: no
  # answer). The helper's look, `-- /bin/sh -c <script>`, gets @@power + guest-power-wanted and @@link + guest-link-status, as
  # its script asks them (neither file: no answer). `zradio-sync trust` in the VM: with <dir>/trust-fixes, the link works after.
  cat > "$d/bin/qm" <<SH
#!/usr/bin/env bash
echo "qm \$*" >> "$d/calls"
case "\$1" in
  status) grep -qx "\$2" "$d/running" && echo 'status: running' || echo 'status: stopped';;
  guest) while [ "\$1" != -- ]; do shift; done; shift
    if [ "\$1" = /bin/sh ]; then
      out=""; any=0
      case "\$3" in *power-wanted*) [ -f "$d/guest-power-wanted" ] && any=1; out="\$out@@power"\$'\n'"\$(cat "$d/guest-power-wanted" 2>/dev/null)"\$'\n';; esac
      case "\$3" in *link-status*) [ -f "$d/guest-link-status" ] && any=1; out="\$out@@link"\$'\n'"\$(cat "$d/guest-link-status" 2>/dev/null)"\$'\n';; esac
      [ \$any = 1 ] || exit 1
      printf '%s' "\$out" > "$d/guest-look"; m=look
    else m="\$2"; fi
    [ "\$m" != trust ] || { [ ! -f "$d/trust-fixes" ] || echo "LINK ok peer=10.99.0.8" > "$d/guest-link-status"; : > "$d/guest-trust"; }
    [ -f "$d/guest-\$m" ] || exit 1
    python3 -c 'import json, sys; print(json.dumps({"exitcode": 0, "exited": 1, "out-data": open(sys.argv[1]).read()}))' "$d/guest-\$m";;
esac
SH
  chmod +x "$d/bin/qm"
  # pvesh: the USB mappings, the cluster's VMs (<dir>/resources.json), and the guest agent of a VM on any node — its
  # answer to `zradio-sync <mode>` is <dir>/peer-<vmid>-<mode> (none: the script fails); peer-<vmid>-down: no agent
  cat > "$d/bin/pvesh" <<SH
#!/usr/bin/env python3
import json, os, re, sys
d = "$d"; a = sys.argv[1:]
open(d + "/calls", "a").write("pvesh " + " ".join(a) + "\\n")
def opt(k): return a[a.index(k) + 1] if k in a else ""
if a[1] == "/cluster/mapping/usb": sys.stdout.write(open(d + "/usbmap.json").read()); sys.exit(0)
if a[1] == "/cluster/resources": sys.stdout.write(open(d + "/resources.json").read() if os.path.exists(d + "/resources.json") else "[]"); sys.exit(0)
q = re.match(r"^/nodes/([^/]+)/qemu/(\\d+)/monitor$", a[1])
if q:      # QEMU's monitor: the ids of its USB devices are d/qemu-usb; its open file for the adapter is d/proc/<pid>/fd/33
    import glob
    ids = open(d + "/qemu-usb").read().split() if os.path.exists(d + "/qemu-usb") else []
    fds = glob.glob(d + "/proc/*/fd"); fd = fds[0] + "/33" if fds else ""
    def keep(): open(d + "/qemu-usb", "w").write("".join(i + "\\n" for i in ids))
    w = opt("--command").split(None, 1)
    if w == ["info", "usb"]:
        for k, i in enumerate(ids): print("  Device 2.%d, Port %d, Speed 12 Mb/s, Product a device, ID: %s" % (k + 1, k + 1, i))
    elif w[0] == "device_del":
        if w[1] not in ids: print("Error: Device '%s' not found" % w[1])
        elif not os.path.exists(d + "/del-stuck"):
            ids.remove(w[1]); keep()
            if fd and os.path.islink(fd): os.remove(fd)
    elif w[0] == "device_add":
        i = re.search(r"(?:^|,)id=([^,]+)", w[1]).group(1)
        if os.path.exists(d + "/add-fails") or i in ids: print("Error: the device was not added")
        else:
            ids.append(i); keep()
            if fd and not os.path.exists(d + "/qemu-blind"):
                if os.path.islink(fd): os.remove(fd)
                os.symlink(d + "/usbdev/001/%03d" % int(open(d + "/sys/1-3.2.3/devnum").read()), fd)
            if os.path.exists(d + "/bt-flaps"): open(d + "/flap-c", "w").write("0")
    sys.exit(0)
m = re.match(r"^/nodes/([^/]+)/qemu/(\\d+)/agent/(exec|exec-status)$", a[1])
if not m: sys.exit(2)
vmid = m.group(2); os.makedirs(d + "/execs", exist_ok=True)
if m.group(3) == "exec-status": sys.stdout.write(open(d + "/execs/" + opt("--pid")).read()); sys.exit(0)
if os.path.exists("%s/peer-%s-down" % (d, vmid)): print("QEMU guest agent is not running", file=sys.stderr); sys.exit(255)
script = opt("--input-data"); w = script.split()
mode = w[1] if len(w) > 1 and w[0].endswith("zradio-sync") else "?"
f = "%s/peer-%s-%s" % (d, vmid, mode)
r = {"exited": 1, "exitcode": 0, "out-data": open(f).read()} if os.path.exists(f) else {"exited": 1, "exitcode": 1, "out-data": ""}
pid = str(len(os.listdir(d + "/execs")) + 1); json.dump(r, open(d + "/execs/" + pid, "w")); print(json.dumps({"pid": int(pid)}))
SH
  chmod +x "$d/bin/pvesh"
  echo '[{"id":"zradio-10c4ea70","map":["node=nodea,id=10c4:ea70","node=nodeb,id=10c4:ea70,path=2-1"]},{"id":"zradio-10c4ea60","map":["node=nodea,id=10c4:ea60"]}]' > "$d/usbmap.json"
  printf '%s\n' "name: zradio1" "usb0: mapping=zradio-10c4ea70" "usb1: mapping=zradio-10c4ea60" "hookscript: local:snippets/zradio-hook.sh" "" "[before-update]" "usb2: host=0557:9241" > "$d/pve/nodes/nodea/qemu-server/100.conf"
  cp "$HOOK" "$d/snip/zradio-hook.sh"
  if [ "${2:-}" = dark ]; then echo 1 > "$d/sys/1-3:1.0/1-3-port2/disable"; echo 1 > "$d/sys/2-4:1.0/2-4-port2/disable"; else echo 99 > "$d/on-for"; fi
  "$d/bin/kernel"
}
power() { local d=$1; shift; printf '%s\n' "$@" > "$d/snip/zradio-hook-100.conf"; }      # power <dir> <the lines of zradio1's conf…>
hook() { local d=$1; shift; PATH="$d/bin:$PATH" ZRADIO_VM_SYS="$d/sys" ZRADIO_VM_PVE="$d/pve" bash "$d/snip/zradio-hook.sh" "$@" > "$d/out" 2>&1; RC=$?; }
ports() { echo "$(cat "$1/sys/1-3:1.0/1-3-port2/disable")$(cat "$1/sys/2-4:1.0/2-4-port2/disable")"; }      # 00: both faces on, 11: both off
slept() { grep -c '^sleep 1$' "$1/calls"; }
export -f ports slept

echo "-- pre-start without stick power: the start waits for the sticks"
world "$T/a"; hook "$T/a" 100 pre-start
check "both sticks on the bus: exit 0 at once, no wait" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 0 ] && grep -q "the sticks are on this node.s USB (after 0 s)" "$1/out"' _ "$T/a" "$RC"
check "…and one line in the journal: ok, 0 s" bash -c 'grep -qx "event=hook result=ok vm=zradio1 phase=pre-start waited_s=0 cycled=no" "$1/journal"' _ "$T/a"
world "$T/b"; rm -rf "$T/b/sys/1-3.2" "$T/b/sys/1-3.2.1" "$T/b/sys/1-3.2.4"; echo 0 > "$T/b/on-for"; echo 19 > "$T/b/appear"; hook "$T/b" 100 pre-start
check "a hub that comes 19 s late (the reference pair's cold boot of 2026-11-09): the start waits for it, exit 0" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 19 ] && grep -q "waited_s=19 cycled=no" "$1/journal"' _ "$T/b" "$RC"
world "$T/c"; rm -rf "$T/c/sys/1-3.2.4"; : > "$T/c/dead-1-3.2.4"; power "$T/c" "WAIT=6"; hook "$T/c" 100 pre-start
check "a stick that never comes: refused after WAIT seconds, exit 1, and the stick is named" bash -c '[ "$2" = 1 ] && [ "$(slept "$1")" = 6 ] && grep -q "REFUSED: not on this node.s USB after 6 s: 10c4:ea60\. zradio1 names a stick through a USB mapping, and Proxmox starts no VM whose mapped stick is absent\. Is it plugged in" "$1/out" && ! grep -q "ea70" "$1/out"' _ "$T/c" "$RC"
check "…in the journal too" bash -c 'grep -qx "event=hook result=refused vm=zradio1 phase=pre-start waited_s=6 cycled=no missing=10c4:ea60" "$1/journal"' _ "$T/c"
check "…and no port was touched: there is no stick power here" bash -c '[ "$(ports "$1")" = 00 ]' _ "$T/c"
world "$T/d"; echo '[{"id":"zradio-10c4ea70","map":["node=nodea,id=10c4:ea70,path=1-4"]},{"id":"zradio-10c4ea60","map":["node=nodea,id=10c4:ea60"]}]' > "$T/d/usbmap.json"; power "$T/d" "WAIT=1"; hook "$T/d" 100 pre-start
check "a mapping that names a port: the stick has to be at that port, as Proxmox wants it" bash -c '[ "$2" = 1 ] && grep -q "10c4:ea70 at 1-4" "$1/out"' _ "$T/d" "$RC"
world "$T/e"; printf '%s\n' "name: plain" "net0: virtio,bridge=vmbr0" > "$T/e/pve/nodes/nodea/qemu-server/100.conf"; rm -rf "$T/e/sys/1-3.2.1"; hook "$T/e" 100 pre-start
check "a VM without a stick in its config: exit 0, nothing waited for" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 0 ]' _ "$T/e" "$RC"
world "$T/f"; printf '%s\n' "name: zradio1" "usb0: host=1-3.2.1" "usb1: host=0x10c4:0xea60" > "$T/f/pve/nodes/nodea/qemu-server/100.conf"; hook "$T/f" 100 pre-start
check "sticks named without a mapping (host=<bus-port>, host=<vid:pid>): waited for the same way" bash -c '[ "$2" = 0 ] && ! grep -q REFUSED "$1/out"' _ "$T/f" "$RC"
rm -rf "$T/f/sys/1-3.2.1"; : > "$T/f/dead-1-3.2.1"; power "$T/f" "WAIT=1"; hook "$T/f" 100 pre-start
check "…and one of them never comes: after WAIT the VM starts without it (Proxmox passes a stick named by host= through when it appears)" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 1 ] && grep -q "not on this node.s USB after 1 s: the device at 1-3.2.1\. zradio1 starts without" "$1/out" && ! grep -q REFUSED "$1/out"' _ "$T/f" "$RC"
check "…said in the journal: started-without, and what is missing" bash -c 'grep -qx "event=hook result=started-without vm=zradio1 phase=pre-start waited_s=1 cycled=no missing=the_device_at_1-3.2.1" "$1/journal"' _ "$T/f"

world "$T/f2"; echo '[]' > "$T/f2/usbmap.json"; rm -rf "$T/f2/sys/1-3.2.1"; hook "$T/f2" 100 pre-start
check "Proxmox names no device for the VM's mappings on this node: said (task log and journal), not waited for, and the start is left to Proxmox" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 0 ] && grep -q "the USB mapping zradio-10c4ea70 names nothing on this node" "$1/out" && grep -q "result=fail vm=zradio1 phase=pre-start unresolved=zradio-10c4ea60" "$1/journal"' _ "$T/f2" "$RC"

echo "-- pre-start with stick power: the ports are switched on, and off and on once for a hub that hangs"
world "$T/g" dark; power "$T/g" "POWER_PORTS=1-3:2 2-4:2"; hook "$T/g" 100 pre-start
check "the ports were off: both faces are switched on, the sticks come, exit 0" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && grep -q "waited_s=2 cycled=no" "$1/journal"' _ "$T/g" "$RC"
world "$T/h" dark; : > "$T/h/stuck"; power "$T/h" "POWER_PORTS=1-3:2 2-4:2" "CYCLE_AFTER=5" "WAIT=30"; hook "$T/h" 100 pre-start
check "a hub that does not come: after CYCLE_AFTER seconds the ports are switched off and on once, it comes, exit 0" bash -c '[ "$2" = 0 ] && grep -q "not on the USB after 5 s: 10c4:ea70, 10c4:ea60. The ports 1-3:2 2-4:2 are switched off and on once" "$1/out" && grep -q "waited_s=7 cycled=yes" "$1/journal" && [ "$(ports "$1")" = 00 ]' _ "$T/h" "$RC"
check "…off for 3 s in between" bash -c 'grep -qx "sleep 3" "$1/calls" && [ "$(grep -c "^sleep 3$" "$1/calls")" = 1 ]' _ "$T/h"
world "$T/i" dark; : > "$T/i/dead-1-3.2.1"; power "$T/i" "POWER_PORTS=1-3:2 2-4:2" "CYCLE_AFTER=3" "WAIT=9"; hook "$T/i" 100 pre-start
check "a dead stick: switched off and on once, refused after WAIT, the stick named, exit 1" bash -c '[ "$2" = 1 ] && grep -q "REFUSED: not on this node.s USB after 9 s: 10c4:ea70 (ports 1-3:2 2-4:2, switched off and on once: yes)" "$1/out" && [ "$(grep -c "^sleep 3$" "$1/calls")" = 1 ]' _ "$T/i" "$RC"
check "…and the ports are off again: no stick stays powered without its VM" bash -c '[ "$(ports "$1")" = 11 ]' _ "$T/i"
world "$T/j"; power "$T/j" "POWER_PORTS=1-3:2 9-9:1"; hook "$T/j" 100 pre-start
check "a port of the conf that is not there (its hub is gone): said, and the start still goes by the sticks" bash -c '[ "$2" = 0 ] && grep -q "the port 9-9:1 has no switch here" "$1/out"' _ "$T/j" "$RC"
world "$T/k" dark; echo 1 > "$T/k/sys/1-0:1.0/usb1-port4/disable"; power "$T/k" "POWER_PORTS=1-3:2 2-4:2 1:4"; hook "$T/k" 100 pre-start
check "a port of a root hub (1:4): its switch is found too" bash -c '[ "$2" = 0 ] && [ "$(cat "$1/sys/1-0:1.0/usb1-port4/disable")" = 0 ]' _ "$T/k" "$RC"

echo "-- two VMs on one stick"
other() { printf '%s\n' "name: $2" "${@:3}" > "$1/pve/nodes/nodea/qemu-server/9001.conf"; }     # other <dir> <name> <conf lines…>
world "$T/m" dark; power "$T/m" "POWER_PORTS=1-3:2 2-4:2"; echo 0 > "$T/m/sys/1-3:1.0/1-3-port2/disable"; echo 99 > "$T/m/on-for"; "$T/m/bin/kernel"
other "$T/m" drill "usb0: mapping=zradio-10c4ea70"; echo 9001 > "$T/m/running"; hook "$T/m" 100 pre-start
check "another VM runs on this node with one of the sticks: the start is refused at once, and it is named" bash -c '[ "$2" = 1 ] && [ "$(slept "$1")" = 0 ] && grep -q "REFUSED: drill runs on this node with one of this VM.s sticks" "$1/out" && grep -qx "event=hook result=refused vm=zradio1 phase=pre-start other=drill" "$1/journal"' _ "$T/m" "$RC"
check "…and no port was switched under it" bash -c '[ "$(ports "$1")" = 01 ]' _ "$T/m"
: > "$T/m/running"; hook "$T/m" 100 pre-start
check "that VM is stopped: it is in nobody's way" eq "$RC" 0
world "$T/n"; other "$T/n" kvm "usb0: host=1-4"; echo 9001 > "$T/n/running"; hook "$T/n" 100 pre-start
check "a running VM with another USB device (a keyboard, by its port): not in the way" eq "$RC" 0
other "$T/n" clone "usb0: host=1-3.2.4"; hook "$T/n" 100 pre-start
check "a running VM that names the stick by its port: refused" bash -c '[ "$2" = 1 ] && grep -q "REFUSED: clone runs" "$1/out"' _ "$T/n" "$RC"

echo "-- post-stop: the ports go off, unless…"
world "$T/p"; power "$T/p" "POWER_PORTS=1-3:2 2-4:2"; hook "$T/p" 100 post-stop
check "both faces are switched off, exit 0, said in the journal" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 11 ] && grep -qx "event=hook result=ok vm=zradio1 phase=post-stop ports=off" "$1/journal"' _ "$T/p" "$RC"
world "$T/q"; power "$T/q" "POWER_PORTS=1-3:2 2-4:2"; echo stopping > "$T/q/state"; hook "$T/q" 100 post-stop
check "the node is shutting down: the ports stay on (the sticks are there at its boot)" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && grep -qx "event=hook result=left-on vm=zradio1 phase=post-stop why=node-stopping" "$1/journal"' _ "$T/q" "$RC"
world "$T/r"; power "$T/r" "POWER_PORTS=1-3:2 2-4:2"; other "$T/r" zradio1b "usb0: mapping=zradio-10c4ea60"; echo 9001 > "$T/r/running"; hook "$T/r" 100 post-stop
check "another running VM has one of the sticks (a backup that started a stopped copy and stops it again): the ports stay on" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && grep -q "result=left-on vm=zradio1 phase=post-stop other=zradio1b" "$1/journal"' _ "$T/r" "$RC"
world "$T/s"; hook "$T/s" 100 post-stop
check "no stick power: the helper is stopped, nothing is switched, and Proxmox is asked nothing" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && [ ! -s "$1/journal" ] && [ "$(cat "$1/calls")" = "systemctl stop zradio-heal-100.service" ]' _ "$T/s" "$RC"
world "$T/t"; power "$T/t" "POWER_PORTS=1-3:2 9-9:1"; hook "$T/t" 100 post-stop
check "a port that cannot be switched: said in the journal, the others are off, and the stop is not failed over it" bash -c '[ "$2" = 0 ] && [ "$(cat "$1/sys/1-3:1.0/1-3-port2/disable")" = 1 ] && grep -q "result=fail vm=zradio1 phase=post-stop" "$1/journal"' _ "$T/t" "$RC"

echo "-- the phases it has nothing to do in"
world "$T/u" dark; power "$T/u" "POWER_PORTS=1-3:2 2-4:2"
# shellcheck disable=SC2086  # no phase at all is one of the cases
for ph in pre-stop "" nonsense; do hook "$T/u" 100 $ph; [ "$RC" = 0 ] || break; done
check "pre-stop, no phase, an unknown one: exit 0, nothing read, nothing switched" bash -c '[ "$2" = 0 ] && [ ! -s "$1/calls" ] && [ "$(ports "$1")" = 11 ]' _ "$T/u" "$RC"
hook "$T/u" "" pre-start
check "no VM id: exit 0" eq "$RC" 0
echo "-- a start without the sticks (the kit's own lines, host=): never refused for a stick"
hostvm() { printf '%s\n' "name: zradio1" "usb0: host=10c4:ea70" "usb1: host=10c4:ea60" "hookscript: local:snippets/zradio-hook.sh" > "$1/pve/nodes/nodea/qemu-server/100.conf"; }
world "$T/v" dark; hostvm "$T/v"; : > "$T/v/dead-1-3.2.1"; power "$T/v" "POWER_PORTS=1-3:2 2-4:2" "CYCLE_AFTER=3" "WAIT=9"; hook "$T/v" 100 pre-start
check "a dead stick: the ports switched off and on once, and after WAIT the VM starts all the same, exit 0" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 9 ] && grep -q "zradio1 starts without" "$1/out" && grep -qx "event=hook result=started-without vm=zradio1 phase=pre-start waited_s=9 cycled=yes missing=10c4:ea70" "$1/journal"' _ "$T/v" "$RC"
check "…and the ports stay on: the stick is passed through when it comes" bash -c '[ "$(ports "$1")" = 00 ]' _ "$T/v"
world "$T/w"; hostvm "$T/w"; rm -rf "$T/w/sys/1-3.2" "$T/w/sys/1-3.2.1" "$T/w/sys/1-3.2.4"; echo 0 > "$T/w/on-for"; : > "$T/w/stuck"; hook "$T/w" 100 pre-start
check "no stick power and a hub that never comes: the wait is 60 s, then the VM starts without its sticks" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 60 ] && grep -q "result=started-without .*waited_s=60 cycled=no missing=10c4:ea70,_10c4:ea60" "$1/journal"' _ "$T/w" "$RC"
world "$T/x" dark; hostvm "$T/x"; power "$T/x" "POWER_PORTS=1-3:2 2-4:2"; echo 0 > "$T/x/sys/1-3:1.0/1-3-port2/disable"; echo 99 > "$T/x/on-for"; "$T/x/bin/kernel"
other "$T/x" drill "usb0: host=10c4:ea70"; echo 9001 > "$T/x/running"; hook "$T/x" 100 pre-start
check "another running VM with one of the sticks: still refused" bash -c '[ "$2" = 1 ] && grep -q "REFUSED: drill runs" "$1/out"' _ "$T/x" "$RC"

echo "-- the helper: started with the VM, stopped with it"
world "$T/y"; hostvm "$T/y"; power "$T/y" "POWER_PORTS=1-3:2 2-4:2"; hook "$T/y" 100 post-start
check "post-start with stick power: the helper is started as a unit of its own, zradio-heal-<vmid>, running this script's heal" bash -c '[ "$2" = 0 ] && grep -q "^systemd-run --quiet --collect --unit zradio-heal-100 .*/snip/zradio-hook.sh 100 heal$" "$1/calls" && grep -qx "event=hook result=ok vm=zradio1 phase=post-start helper=zradio-heal-100" "$1/journal"' _ "$T/y" "$RC"
hook "$T/y" 100 post-start
check "…once: a second post-start finds it running" bash -c '[ "$(grep -c "^systemd-run" "$1/calls")" = 1 ]' _ "$T/y"
hook "$T/y" 100 post-stop
check "post-stop: the helper is stopped, and the ports go off" bash -c 'grep -qx "systemctl stop zradio-heal-100.service" "$1/calls" && [ "$(ports "$1")" = 11 ]' _ "$T/y"
world "$T/z"; hostvm "$T/z"; hook "$T/z" 100 post-start
check "post-start without stick power: the helper all the same (the sync link), and the USB side is not read" bash -c '[ "$2" = 0 ] && grep -q "^systemd-run --quiet --collect --unit zradio-heal-100 " "$1/calls" && ! grep -q "^pvesh" "$1/calls" && grep -qx "event=hook result=ok vm=zradio1 phase=post-start helper=zradio-heal-100" "$1/journal"' _ "$T/z" "$RC"
hook "$T/z" 100 post-stop
check "…post-stop: the helper is stopped, no port is touched" bash -c 'grep -qx "systemctl stop zradio-heal-100.service" "$1/calls" && [ "$(ports "$1")" = 00 ]' _ "$T/z"
world "$T/z2"; hostvm "$T/z2"; power "$T/z2" "POWER_PORTS=1-3:2 2-4:2"; : > "$T/z2/no-systemd-run"; hook "$T/z2" 100 post-start
check "the helper does not start: said, and the start is not failed over it" bash -c '[ "$2" = 0 ] && grep -q "the helper zradio-heal-100 did not start" "$1/out" && grep -q "result=fail .*helper=not-started" "$1/journal"' _ "$T/z2" "$RC"

echo "-- the helper's look: the VM asks, the node switches its sticks' power off and on"
heal() { local d=$1; shift; ZRADIO_HOOK_RUN="$d/run" ZRADIO_HOOK_QEMU="$d/qrun" hook "$d" 100 "${1:-heal-once}"; }      # heal <dir> [phase]
asks() { echo "WANT stick=zwave since=1795000000" > "$1/guest-power-wanted"; : > "$1/guest-power-done"; }
helper() { world "$1"; hostvm "$1"; power "$1" "POWER_PORTS=1-3:2 2-4:2" "${@:2}"; echo 100 > "$1/running"; mkdir -p "$1/qrun"; echo $$ > "$1/qrun/100.pid"; }      # helper <dir> [conf lines…]: zradio1 runs (its QEMU's pid file: a process that lives, this one)
helper "$T/h1"; echo "NO" > "$T/h1/guest-power-wanted"; heal "$T/h1"
check "the VM does not ask: nothing is switched, nothing said" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && [ ! -s "$1/journal" ] && ! grep -q "^sleep" "$1/calls"' _ "$T/h1" "$RC"
helper "$T/h2"; heal "$T/h2"
check "the VM does not answer (its agent, or a kit without the question): nothing" bash -c '[ "$2" = 0 ] && [ "$(ports "$1")" = 00 ] && [ ! -s "$1/journal" ]' _ "$T/h2" "$RC"
helper "$T/h4"; asks "$T/h4"; heal "$T/h4"
check "it asks: both faces off for 3 s and on again, said, and the VM is told" bash -c 'grep -qx "sleep 3" "$1/calls" && [ "$(ports "$1")" = 00 ] && grep -q "^event=hook result=cycled vm=zradio1 phase=heal-once stick=zwave ports=1-3:2,2-4:2 cycles_24h=1 " "$1/journal" && grep -q "^qm guest exec 100 --timeout 20 -- /usr/local/sbin/zradio-serve power-done$" "$1/calls"' _ "$T/h4"
check "…the sticks really left the bus in between (the fake kernel saw the ports off)" bash -c '[ "$(cat "$1/on-for")" -le 3 ]' _ "$T/h4"
heal "$T/h4"
check "…a second look right after: not again (HEAL_GAP: the sticks are still on their way)" bash -c '[ "$(grep -c "result=cycled" "$1/journal")" = 1 ] && [ "$(grep -c "^sleep 3$" "$1/calls")" = 1 ]' _ "$T/h4"
helper "$T/h5" "HEAL_GAP=0" "HEAL_MAX=2"; asks "$T/h5"; heal "$T/h5"; heal "$T/h5"; heal "$T/h5"; heal "$T/h5"
check "HEAL_MAX cycles in 24 hours, then no more: capped, said once" bash -c '[ "$(grep -c "result=cycled" "$1/journal")" = 2 ] && [ "$(grep -c "result=capped" "$1/journal")" = 1 ] && grep -q "result=capped .*cycles_24h=2" "$1/journal"' _ "$T/h5"
helper "$T/h5b" "HEAL_GAP=0"; asks "$T/h5b"; for _ in 1 2 3 4 5; do heal "$T/h5b"; done
check "…three a day where the conf says nothing" bash -c '[ "$(grep -c "result=cycled" "$1/journal")" = 3 ]' _ "$T/h5b"
helper "$T/h5c"; asks "$T/h5c"; mkdir -p "$T/h5c/run"; echo $(( $(date +%s) - 890 )) > "$T/h5c/run/100.cycles"; heal "$T/h5c"
check "…and 15 minutes apart: a cycle 890 s ago holds the next one back" bash -c '! grep -q "result=cycled" "$1/journal" && [ "$(ports "$1")" = 00 ] && ! grep -q "^sleep 3" "$1/calls"' _ "$T/h5c"
echo $(( $(date +%s) - 901 )) > "$T/h5c/run/100.cycles"; heal "$T/h5c"
check "…one 901 s ago does not" bash -c 'grep -q "result=cycled .*cycles_24h=2" "$1/journal"' _ "$T/h5c"
helper "$T/h6" "HEAL_MAX=1"; asks "$T/h6"; mkdir -p "$T/h6/run"; echo $(( $(date +%s) - 90000 )) > "$T/h6/run/100.cycles"; heal "$T/h6"
check "a cycle more than 24 hours ago does not count" bash -c 'grep -q "result=cycled .*cycles_24h=1" "$1/journal"' _ "$T/h6"
helper "$T/h7"; asks "$T/h7"; other "$T/h7" drill "usb0: host=10c4:ea60"; echo 9001 >> "$T/h7/running"; heal "$T/h7"
check "another running VM of the node has one of the sticks: held, nothing switched under it" bash -c '[ "$(ports "$1")" = 00 ] && ! grep -q "^sleep 3" "$1/calls" && grep -q "result=held .*other=drill" "$1/journal"' _ "$T/h7"
# (the loop's own tests: `sleep` there ends the VM at the helper's pause, and ends a loop that will not end by itself)
looping() { fake "$1/bin" sleep "echo \"sleep \$*\" >> '$1/calls'; [ \"\$1\" != 300 ] || rm -f '$1/qrun/100.pid'; [ \$(grep -c '^sleep' '$1/calls') -lt 8 ] || kill \$PPID"; }
helper "$T/h8"; asks "$T/h8"; looping "$T/h8"; rm -f "$T/h8/qrun/100.pid"; heal "$T/h8" heal
check "the loop (heal): a VM that does not run (no pid file of its QEMU) ends it at once, and nobody is asked" bash -c '[ "$2" = 0 ] && ! grep -q "guest exec" "$1/calls"' _ "$T/h8" "$RC"
helper "$T/h8b"; asks "$T/h8b"; looping "$T/h8b"; echo 4194399 > "$T/h8b/qrun/100.pid"; heal "$T/h8b" heal      # (above the kernel's highest pid)
check "…and a pid file whose process is gone (a QEMU that died): the same" bash -c '[ "$2" = 0 ] && ! grep -q "guest exec" "$1/calls"' _ "$T/h8b" "$RC"
helper "$T/h9"; asks "$T/h9"; looping "$T/h9"; heal "$T/h9" heal
check "…while it runs: a look, 5 minutes, and again; it ends with the VM" bash -c '[ "$2" = 0 ] && [ "$(grep -c "power-wanted" "$1/calls")" = 1 ] && grep -qx "sleep 300" "$1/calls"' _ "$T/h9" "$RC"
helper "$T/h10"; echo "NO" > "$T/h10/guest-power-wanted"; looping "$T/h10"; heal "$T/h10" heal
check "…and a look that finds nothing to do costs the node one qm, both questions to the VM in it: no qm status (every qm is a second of CPU)" bash -c '[ "$2" = 0 ] && [ "$(grep -c "^qm " "$1/calls")" = 1 ] && grep -q "^qm guest exec 100 --timeout 20 -- /bin/sh -c echo @@power; /usr/local/sbin/zradio-serve power-wanted 2>/dev/null; echo @@link; /usr/local/sbin/zradio-sync link-status 2>/dev/null; true$" "$1/calls"' _ "$T/h10" "$RC"

echo "-- the helper's look at the sync link: a peer whose host key changed is paired again, with the keys each VM gives of itself"
KZ1S="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISyncKeyOfZradio1xxxxxxxxxxxxxxxxxxxxxxxxxxxxx"; KZ1H="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfZradio1xxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
KZ2S="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISyncKeyOfZradio2xxxxxxxxxxxxxxxxxxxxxxxxxxxxx"; KZ2H="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfZradio2NEWxxxxxxxxxxxxxxxxxxxxxxxxxx"
linked() { # linked <dir> [conf lines…]: zradio1 (100, nodea) runs without stick power; zradio2 (101, nodeb) runs; haos too
  world "$1"; hostvm "$1"; power "$1" "${@:2}"; echo 100 > "$1/running"; mkdir -p "$1/qrun"; echo $$ > "$1/qrun/100.pid"
  echo 'LINK host-key-changed peer=10.99.0.8 pinned=ssh-ed25519_AAAAC3NzaC1lZDI1NTE5AAAAIOLD' > "$1/guest-link-status"
  printf 'SYNCKEY %s\nHOSTKEY %s\nSELF 10.99.0.7\nPEER 10.99.0.8\n' "$KZ1S" "$KZ1H" > "$1/guest-keys"
  printf 'SYNCKEY %s\nHOSTKEY %s\nSELF 10.99.0.8\nPEER 10.99.0.7\n' "$KZ2S" "$KZ2H" > "$1/peer-101-keys"; echo trusted > "$1/peer-101-trust"
  : > "$1/trust-fixes"
  echo '[{"type":"qemu","vmid":100,"node":"nodea","name":"zradio1","status":"running","tags":"zradio"},{"type":"qemu","vmid":102,"node":"nodea","name":"haos","status":"running","tags":"ha"},{"type":"qemu","vmid":101,"node":"nodeb","name":"zradio2","status":"running","tags":"zradio"},{"type":"lxc","vmid":200,"node":"nodea","name":"ct","status":"running"}]' > "$1/resources.json"; }
export -f linked 2>/dev/null || true
linked "$T/l0"; echo "LINK ok peer=10.99.0.8" > "$T/l0/guest-link-status"; heal "$T/l0"
check "the link works: one qm (the link asked alone — no stick power), nothing else, nothing said" bash -c '[ "$2" = 0 ] && [ "$(grep -c . "$1/calls")" = 1 ] && grep -q "^qm guest exec 100 --timeout 20 -- /bin/sh -c echo @@link; /usr/local/sbin/zradio-sync link-status 2>/dev/null; true$" "$1/calls" && [ ! -s "$1/journal" ]' _ "$T/l0" "$RC"
linked "$T/l1"; heal "$T/l1"
check "host-key-changed: the peer is the running zradio VM whose keys say SELF 10.99.0.8 — asked through the cluster API (its node)" bash -c 'grep -q "^pvesh create /nodes/nodeb/qemu/101/agent/exec --command bash --input-data /usr/local/sbin/zradio-sync keys" "$1/calls" && ! grep -q "qemu/102/" "$1/calls"' _ "$T/l1"
check "…this VM trusts the peer's keys, as the peer gave them" bash -c 'grep -qF "qm guest exec 100 --timeout 20 -- /usr/local/sbin/zradio-sync trust --sync-key $2 --host-key $3 --peer 10.99.0.8" "$1/calls"' _ "$T/l1" "$KZ2S" "$KZ2H"
check "…the peer trusts this VM's, in it" bash -c 'grep -qF "pvesh create /nodes/nodeb/qemu/101/agent/exec --command bash --input-data /usr/local/sbin/zradio-sync trust --sync-key '"'"'$2'"'"' --host-key '"'"'$3'"'"' --peer '"'"'10.99.0.7'"'"'" "$1/calls"' _ "$T/l1" "$KZ1S" "$KZ1H"
check "…the link asked again, it works: repinned in the journal, with the peer VM and the new host key's start" bash -c 'grep -q "^event=hook result=repinned vm=zradio1 phase=heal-once why=host-key-changed peer=10.99.0.8 peer_vm=zradio2 — the two VMs are paired again .*through Proxmox (host key AAAAC3NzaC1lZDI1" "$1/journal" && [ "$(grep -c "link-status" "$1/calls")" = 2 ]' _ "$T/l1"
heal "$T/l1"
check "…the next look: the link works, nothing more" bash -c '[ "$(grep -c "zradio-sync keys" "$1/calls")" = 2 ] && [ "$(grep -c "result=repinned" "$1/journal")" = 1 ]' _ "$T/l1"
linked "$T/l2"; echo 'LINK auth peer=10.99.0.8 pinned=x' > "$T/l2/guest-link-status"; heal "$T/l2"
check "auth (the peer refuses this VM's sync key): paired again the same way" bash -c 'grep -q "result=repinned .*why=auth" "$1/journal"' _ "$T/l2"
linked "$T/l3"; sed -i 's/^PEER .*/PEER 10.99.0.9/' "$T/l3/peer-101-keys"; heal "$T/l3"; heal "$T/l3"
check "the peer VM names another VM as its peer: not paired, said ONCE over two looks, nothing trusted anywhere" bash -c '[ "$(grep -c "result=repin-refused .*zradio2 (10.99.0.8) names 10.99.0.9 as its peer, not this VM (10.99.0.7)" "$1/journal")" = 1 ] && ! grep -q "trust" "$1/calls"' _ "$T/l3"
linked "$T/l4"; sed -i 's/^SELF .*/SELF 10.99.0.18/' "$T/l4/peer-101-keys"; heal "$T/l4"
check "no running zradio VM gives the peer's address: not paired (no-peer)" bash -c 'grep -q "result=repin-refused vm=zradio1 phase=heal-once why=host-key-changed peer=10.99.0.8 — no running radio VM (tag zradio) gives 10.99.0.8 as its address" "$1/journal" && ! grep -q "trust" "$1/calls"' _ "$T/l4"
linked "$T/l5"; : > "$T/l5/peer-101-down"; heal "$T/l5"
check "…the same when the peer's agent does not answer" bash -c 'grep -q "result=repin-refused .*no running radio VM" "$1/journal"' _ "$T/l5"
linked "$T/l6"; rm -f "$T/l6/trust-fixes"; heal "$T/l6"
check "paired, and the link still fails: said (still-broken), with what the link says" bash -c 'grep -q "result=repin-refused .*paired again, but the link still does not work: LINK host-key-changed" "$1/journal"' _ "$T/l6"
linked "$T/l7"; sed -i 's/^HOSTKEY .*/HOSTKEY ssh-rsa AAAAB3Nza/' "$T/l7/peer-101-keys"; heal "$T/l7"
check "a key that is not one ed25519 public key: not paired" bash -c 'grep -q "result=repin-refused .*not one ed25519 public key" "$1/journal" && ! grep -q "trust" "$1/calls"' _ "$T/l7"
linked "$T/l8"; sed -i '/^SELF/d' "$T/l8/guest-keys"; heal "$T/l8"
check "this VM's kit gives no SELF (a kit before 2026-12-05): not paired, said" bash -c 'grep -q "result=repin-refused .*says no SELF" "$1/journal"' _ "$T/l8"
linked "$T/l9"; echo 'LINK timeout peer=10.99.0.8 pinned=x' > "$T/l9/guest-link-status"; heal "$T/l9"
check "a link that fails for another reason (timeout, refused, unreachable: the peer or the network is down): nothing is paired, nothing asked" bash -c '! grep -qE "zradio-sync keys|^pvesh" "$1/calls" && [ ! -s "$1/journal" ]' _ "$T/l9"
linked "$T/l10" "REPIN=0"; heal "$T/l10"
check "REPIN=0 and no stick power: the helper asks the VM nothing" bash -c '[ ! -s "$1/calls" ]' _ "$T/l10"
linked "$T/l11" "POWER_PORTS=1-3:2 2-4:2" "REPIN=0"; echo NO > "$T/l11/guest-power-wanted"; heal "$T/l11"
check "REPIN=0 with stick power: only the power question" bash -c 'grep -q "^qm guest exec 100 --timeout 20 -- /bin/sh -c echo @@power; /usr/local/sbin/zradio-serve power-wanted 2>/dev/null; true$" "$1/calls" && ! grep -q link-status "$1/calls"' _ "$T/l11"
linked "$T/l12" "POWER_PORTS=1-3:2 2-4:2"; asks "$T/l12"; heal "$T/l12"
check "both in one look: re-paired AND the power cycled" bash -c 'grep -q "result=repinned" "$1/journal" && grep -q "result=cycled" "$1/journal"' _ "$T/l12"
echo "-- the VM's Bluetooth adapter (BLUETOOTH= in its conf) is no stick"
btvm() { # btvm <dir>: zradio1 names its two sticks and, third, a Bluetooth adapter by its id
  printf '%s\n' "name: zradio1" "usb0: host=10c4:ea70" "usb1: host=10c4:ea60" "usb2: host=0b05:1d70" "hookscript: local:snippets/zradio-hook.sh" > "$1/pve/nodes/nodea/qemu-server/100.conf"
}
world "$T/bt1"; btvm "$T/bt1"; power "$T/bt1" "BLUETOOTH=0b05:1d70"; hook "$T/bt1" 100 pre-start
check "the adapter is not on the node: the start does not wait for it" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 0 ] && grep -qx "event=hook result=ok vm=zradio1 phase=pre-start waited_s=0 cycled=no" "$1/journal"' _ "$T/bt1" "$RC"; [ "$FAIL" = 0 ] || cat "$T/bt1/out"
world "$T/bt2"; btvm "$T/bt2"; power "$T/bt2" "WAIT=4"; hook "$T/bt2" 100 pre-start
check "…without that line it would be a stick like the others, and waited for" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 4 ] && grep -q "result=started-without .*missing=0b05:1d70" "$1/journal"' _ "$T/bt2" "$RC"; [ "$FAIL" = 0 ] || cat "$T/bt2/out" "$T/bt2/journal"
world "$T/bt3"; btvm "$T/bt3"; power "$T/bt3" "BLUETOOTH=0B05:1D70" "WAIT=4"; rm -rf "$T/bt3/sys/1-3.2.4"; : > "$T/bt3/dead-1-3.2.4"; hook "$T/bt3" 100 pre-start
check "a stick that is missing is still waited for, and named alone" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 4 ] && grep -q "missing=10c4:ea60$" "$1/journal"' _ "$T/bt3" "$RC"; [ "$FAIL" = 0 ] || cat "$T/bt3/out" "$T/bt3/journal"
onbus() { mkdir -p "$1/sys/1-5"; echo 0b05 > "$1/sys/1-5/idVendor"; echo 1d70 > "$1/sys/1-5/idProduct"; }      # the adapter, on the node's bus
world "$T/bt4"; btvm "$T/bt4"; onbus "$T/bt4"; power "$T/bt4" "BLUETOOTH=0b05:1d70"; other "$T/bt4" lodger "usb0: host=0b05:1d70"; echo 9001 > "$T/bt4/running"; hook "$T/bt4" 100 pre-start
check "another running VM holds the adapter: this VM's start is not refused over it" bash -c '[ "$2" = 0 ] && ! grep -q REFUSED "$1/out" && grep -q "result=ok" "$1/journal"' _ "$T/bt4" "$RC"; [ "$FAIL" = 0 ] || cat "$T/bt4/out"
world "$T/bt4b"; btvm "$T/bt4b"; onbus "$T/bt4b"; other "$T/bt4b" lodger "usb0: host=0b05:1d70"; echo 9001 > "$T/bt4b/running"; hook "$T/bt4b" 100 pre-start
check "…(without the line: refused, as for a stick)" bash -c '[ "$2" = 1 ] && grep -q "REFUSED: lodger runs on this node" "$1/out"' _ "$T/bt4b" "$RC"; [ "$FAIL" = 0 ] || cat "$T/bt4b/out"
world "$T/bt5"; btvm "$T/bt5"; sed -i "s/host=0b05:1d70/host=1-3.2.3/" "$T/bt5/pve/nodes/nodea/qemu-server/100.conf"; power "$T/bt5" "BLUETOOTH=1-3.2.3"; hook "$T/bt5" 100 pre-start
check "an adapter named by its socket: not waited for either" bash -c '[ "$2" = 0 ] && [ "$(slept "$1")" = 0 ]' _ "$T/bt5" "$RC"
echo "-- the helper keeps the VM's Bluetooth adapter in the VM (QEMU loses an adapter that leaves the bus and comes straight back)"
# The fake, on top of world's: the adapter at 1-3.2.3 (bus 1, device <dir>/sys/1-3.2.3/devnum); QEMU is this test's own
# process (its pid file), whose open files and command line are <dir>/proc/<pid>; QEMU's monitor is pvesh's
# (device_del, device_add, info usb: <dir>/qemu-usb holds the ids QEMU has). device_add makes QEMU open the adapter as
# it is on the bus then. The kernel, one `sleep` second each:
#   bt-patched     firmware is in the adapter that the VM's kernel did not load: one second after QEMU has it (or as
#                  many as the file says), the VM's kernel makes it start over. It is a new device (devnum + 1)
#                  without that firmware, and QEMU still holds the old one, unless
#   qemu-retakes   QEMU takes the new device by itself
#   bt-flaps       QEMU has the adapter for 10 s after it was put in, loses it for 11 s, has it again for 10 s, and so on
# knobs of the monitor: qemu-blind (device_add does not open the adapter) · del-stuck (device_del does nothing) ·
#   add-fails (device_add adds nothing)
btnode() { # btnode <dir> [conf lines…]: zradio1 runs with its sticks and the adapter (usb2); QEMU has all three open
  local d=$1 q; shift
  world "$d"; btvm "$d"; power "$d" "BLUETOOTH=0b05:1d70" "$@"; echo 100 > "$d/running"; mkdir -p "$d/qrun" "$d/proc/$$/fd" "$d/usbdev"; echo $$ > "$d/qrun/100.pid"
  mkdir -p "$d/sys/1-3.2.3" "$d/sys/1-3.2.3:1.0"; echo 0b05 > "$d/sys/1-3.2.3/idVendor"; echo 1d70 > "$d/sys/1-3.2.3/idProduct"; echo 1 > "$d/sys/1-3.2.3/busnum"; echo 14 > "$d/sys/1-3.2.3/devnum"
  printf '%s\0' /usr/bin/kvm -id 100 -name zradio1 -device qemu-xhci,id=xhci -device usb-host,bus=xhci.0,port=1,vendorid=0x10c4,productid=0xea70,id=usb0 \
    -device usb-host,bus=xhci.0,port=2,vendorid=0x10c4,productid=0xea60,id=usb1 -device usb-host,bus=xhci.0,port=3,vendorid=0x0b05,productid=0x1d70,id=usb2 > "$d/proc/$$/cmdline"
  ln -s "$d/usbdev/001/008" "$d/proc/$$/fd/31"; ln -s "$d/usbdev/001/010" "$d/proc/$$/fd/32"; ln -s "$d/usbdev/001/014" "$d/proc/$$/fd/33"
  ln -s /dev/null "$d/proc/$$/fd/0"
  printf '%s\n' usb0 usb1 usb2 > "$d/qemu-usb"
  q="$d/proc/$$/fd/33"
  cat >> "$d/bin/kernel" <<SH
# the Bluetooth adapter's second
n=\$(cat "\$d/sys/1-3.2.3/devnum" 2>/dev/null) || exit 0
has() { [ "\$(readlink "$q" 2>/dev/null)" = "\$d/usbdev/001/\$(printf %03d "\$n")" ]; }
if [ -f "\$d/bt-flaps" ]; then
  c=\$(( \$(cat "\$d/flap-c" 2>/dev/null || echo 10) + 1 )); echo \$c > "\$d/flap-c"
  if [ \$((c % 21)) -lt 10 ]; then ln -sfn "\$d/usbdev/001/\$(printf %03d "\$n")" "$q"; else ln -sfn "\$d/usbdev/001/000" "$q"; fi
  exit 0
fi
if has && [ -f "\$d/bt-patched" ]; then
  w=\$(( \$(cat "\$d/bt-seen" 2>/dev/null || echo 0) + 1 )); echo \$w > "\$d/bt-seen"; after=\$(cat "\$d/bt-patched"); [ \$w -ge "\${after:-1}" ] || exit 0
  rm -f "\$d/bt-patched" "\$d/bt-seen"; n=\$((n + 1)); echo \$n > "\$d/sys/1-3.2.3/devnum"; echo "starts-over \$n" >> "\$d/calls"
  [ ! -f "\$d/qemu-retakes" ] || ln -sfn "\$d/usbdev/001/\$(printf %03d "\$n")" "$q"
fi
SH
}
lost() { ln -sfn "$1/usbdev/001/013" "$1/proc/$$/fd/33"; }      # QEMU holds the adapter under its old number: the new device is not its
btheal() { local d=$1; shift; ZRADIO_HOOK_PROC="$d/proc" ZRADIO_HOOK_USBDEV="$d/usbdev" heal "$d" "$@"; }      # btheal <dir> [phase]
mons() { grep -c "monitor --command $2" "$1/calls"; }      # mons <dir> <the monitor line's start>: how often QEMU's monitor got it
export -f mons

btnode "$T/b1"; btheal "$T/b1"
check "QEMU has the adapter open: nothing is done, nothing said, no wait" bash -c '[ "$2" = 0 ] && ! grep -q "monitor" "$1/calls" && ! grep -q "^sleep" "$1/calls" && [ ! -s "$1/journal" ]' _ "$T/b1" "$RC"
btnode "$T/b2"; lost "$T/b2"; btheal "$T/b2"
check "QEMU holds it under its old number: after 6 s it is taken out of the VM and put in again, with the words QEMU was started with" bash -c 'grep -qx "sleep 6" "$1/calls" && grep -qx "pvesh create /nodes/nodea/qemu/100/monitor --command device_del usb2" "$1/calls" && grep -qx "pvesh create /nodes/nodea/qemu/100/monitor --command device_add usb-host,bus=xhci.0,port=3,vendorid=0x0b05,productid=0x1d70,id=usb2" "$1/calls"' _ "$T/b2"; [ "$FAIL" = 0 ] || cat "$T/b2/out" "$T/b2/calls"
check "…it is looked at once more 15 s later, and said: bt-in, one re-plug" bash -c 'grep -qx "sleep 15" "$1/calls" && grep -q "^event=hook result=bt-in vm=zradio1 phase=heal-once adapter=0b05:1d70 at=1-3.2.3 replugs=1 " "$1/journal" && [ "$(wc -l < "$1/journal")" = 1 ]' _ "$T/b2"
check "…QEMU has it open now" bash -c '[ "$(readlink "$1/proc/$2/fd/33")" = "$1/usbdev/001/014" ]' _ "$T/b2" "$$"
check "…and no stick's device was touched: the only device_del and device_add are usb2's" bash -c '[ "$(mons "$1" device_del)" = 1 ] && [ "$(mons "$1" device_add)" = 1 ] && ! grep -qE "monitor --command device_(del|add) .*usb[01]( |,|$)" "$1/calls"' _ "$T/b2"
btheal "$T/b2"
check "…the next look finds it in the VM: nothing more" bash -c '[ "$(mons "$1" device_del)" = 1 ] && [ "$(wc -l < "$1/journal")" = 1 ]' _ "$T/b2"

btnode "$T/b3"; lost "$T/b3"; : > "$T/b3/bt-patched"; btheal "$T/b3"
check "firmware in the adapter that the VM's kernel did not load (the reference pair, 2026-12-20): put in, the VM's kernel makes it start over, QEMU loses it again, and it is put in a second time" bash -c '[ "$(mons "$1" device_add)" = 2 ] && grep -q "^starts-over 15$" "$1/calls" && grep -q "result=bt-in .*replugs=2 " "$1/journal"' _ "$T/b3"; [ "$FAIL" = 0 ] || cat "$T/b3/out" "$T/b3/calls" "$T/b3/journal"
check "…and it is the new device that QEMU has" bash -c '[ "$(readlink "$1/proc/$2/fd/33")" = "$1/usbdev/001/015" ]' _ "$T/b3" "$$"
btnode "$T/b3b"; lost "$T/b3b"; echo 10 > "$T/b3b/bt-patched"; btheal "$T/b3b"
check "…a VM whose kernel takes 10 s to get to the adapter (it was busy with the device before): the look 15 s after the first re-plug sees that the adapter left again, and it is put in a second time" bash -c '[ "$(mons "$1" device_add)" = 2 ] && grep -q "result=bt-in .*replugs=2 " "$1/journal" && [ "$(readlink "$1/proc/$2/fd/33")" = "$1/usbdev/001/015" ]' _ "$T/b3b" "$$"; [ "$FAIL" = 0 ] || cat "$T/b3b/out" "$T/b3b/calls" "$T/b3b/journal"
btnode "$T/b4"; lost "$T/b4"; : > "$T/b4/bt-patched"; : > "$T/b4/qemu-retakes"; btheal "$T/b4"
check "…where QEMU takes the new device by itself, once is enough: the second look, 15 s later, sees it" bash -c '[ "$(mons "$1" device_add)" = 1 ] && grep -q "result=bt-in .*replugs=1 " "$1/journal" && [ "$(readlink "$1/proc/$2/fd/33")" = "$1/usbdev/001/015" ]' _ "$T/b4" "$$"

btnode "$T/b5"; rm -rf "$T/b5/sys/1-3.2.3"; btheal "$T/b5"; btheal "$T/b5"
check "the adapter is not on the node's USB: nothing to put in, said once (bt-absent)" bash -c '! grep -q "monitor" "$1/calls" && [ "$(grep -c "result=bt-absent .*adapter=0b05:1d70" "$1/journal")" = 1 ] && [ "$(wc -l < "$1/journal")" = 1 ]' _ "$T/b5"
btnode "$T/b6"; lost "$T/b6"; : > "$T/b6/qemu-blind"; btheal "$T/b6"
check "QEMU does not keep it: three tries in a look, then said (bt-out) with when the next try is" bash -c '[ "$(mons "$1" device_add)" = 3 ] && grep -q "^event=hook result=bt-out vm=zradio1 phase=heal-once adapter=0b05:1d70 at=1-3.2.3 replugs=3 .*after 3 tries: the next try is in 900 s" "$1/journal"' _ "$T/b6"; [ "$FAIL" = 0 ] || cat "$T/b6/out" "$T/b6/journal"
btheal "$T/b6"
check "…the next look, 5 minutes later, does not try (HEAL_GAP), and says nothing new" bash -c '[ "$(mons "$1" device_add)" = 3 ] && [ "$(wc -l < "$1/journal")" = 1 ]' _ "$T/b6"
echo $(( $(date +%s) - 901 )) > "$T/b6/run/100.bt-gave-up"; rm -f "$T/b6/qemu-blind"; btheal "$T/b6"
check "…a look after HEAL_GAP tries again, and this time QEMU keeps it" bash -c '[ "$(mons "$1" device_add)" = 4 ] && grep -q "result=bt-in .*replugs=1 " "$1/journal" && [ ! -e "$1/run/100.bt-gave-up" ]' _ "$T/b6"
btnode "$T/b7"; lost "$T/b7"; mkdir -p "$T/b7/drivers/btusb"; ln -s "$T/b7/drivers/btusb" "$T/b7/sys/1-3.2.3:1.0/driver"; btheal "$T/b7"; btheal "$T/b7"
check "this node's own Bluetooth driver has the adapter: it is NOT put into the VM (the two kernels' round would start again), said once (bt-node) with the file that keeps the driver off" bash -c '! grep -q "monitor" "$1/calls" && [ "$(grep -c "result=bt-node .*btusb.*/etc/modprobe.d/zradio-bluetooth.conf" "$1/journal")" = 1 ]' _ "$T/b7"; [ "$FAIL" = 0 ] || cat "$T/b7/out" "$T/b7/journal"
btnode "$T/b7b"; lost "$T/b7b"; rm -f "$T/b7b/proc/$$/fd/31" "$T/b7b/proc/$$/fd/32" "$T/b7b/proc/$$/fd/33"; btheal "$T/b7b"; btheal "$T/b7b"
check "QEMU shows no USB device file at all although the VM's sticks are on the bus (its files cannot be read this way here): nothing is taken out, said once (bt-blind)" bash -c '! grep -q "monitor" "$1/calls" && [ "$(grep -c "result=bt-blind .*shows no USB device file at all" "$1/journal")" = 1 ] && [ "$(wc -l < "$1/journal")" = 1 ]' _ "$T/b7b"; [ "$FAIL" = 0 ] || cat "$T/b7b/out" "$T/b7b/journal"
btnode "$T/b7c"; lost "$T/b7c"; rm -f "$T/b7c/proc/$$/fd/31" "$T/b7c/proc/$$/fd/32" "$T/b7c/proc/$$/fd/33"; rm -rf "$T/b7c/sys/1-3.2.1" "$T/b7c/sys/1-3.2.4"; : > "$T/b7c/dead-1-3.2.1"; : > "$T/b7c/dead-1-3.2.4"; btheal "$T/b7c"
check "...with no stick of the VM on the bus there is nothing to tell it by: the adapter is put in" bash -c '[ "$(mons "$1" device_add)" = 1 ] && grep -q "result=bt-in " "$1/journal"' _ "$T/b7c"; [ "$FAIL" = 0 ] || cat "$T/b7c/out" "$T/b7c/journal"
btnode "$T/b8"; lost "$T/b8"; printf '%s\0' /usr/bin/kvm -id 100 -device usb-host,bus=xhci.0,port=3,vendorid=0x0b05,productid=0x1d70,id=usb20 > "$T/b8/proc/$$/cmdline"; btheal "$T/b8"
check "QEMU was not started with the adapter's line (usb20 is not usb2): nothing is taken out, said (bt-fail)" bash -c '! grep -q "monitor" "$1/calls" && grep -q "result=bt-fail .*QEMU was not started with usb2" "$1/journal"' _ "$T/b8"; [ "$FAIL" = 0 ] || cat "$T/b8/out" "$T/b8/journal"
btnode "$T/b9"; lost "$T/b9"; : > "$T/b9/del-stuck"; btheal "$T/b9"
check "QEMU does not let go of the device: nothing is added on top of it, said" bash -c '[ "$(mons "$1" device_add)" = 0 ] && grep -q "result=bt-fail .*did not let go of usb2 within 10 s" "$1/journal"' _ "$T/b9"
btnode "$T/b10"; lost "$T/b10"; : > "$T/b10/add-fails"; btheal "$T/b10"
check "QEMU does not take the device again: said" bash -c 'grep -q "result=bt-fail .*did not take usb2 again" "$1/journal" && ! grep -qx usb2 "$1/qemu-usb"' _ "$T/b10"
rm -f "$T/b10/add-fails"; btheal "$T/b10"
check "…and the next look puts it in (QEMU has no usb2 then: the device_del finds nothing, the device_add does it)" bash -c 'grep -qx usb2 "$1/qemu-usb" && grep -q "result=bt-in " "$1/journal" && [ "$(readlink "$1/proc/$2/fd/33")" = "$1/usbdev/001/014" ]' _ "$T/b10" "$$"
btnode "$T/b11"; lost "$T/b11"; sed -i "s/host=0b05:1d70/host=1-3.2.3/" "$T/b11/pve/nodes/nodea/qemu-server/100.conf"; power "$T/b11" "BLUETOOTH=1-3.2.3"; btheal "$T/b11"
check "an adapter named by its socket (host=1-3.2.3): the same" bash -c '[ "$(mons "$1" device_add)" = 1 ] && grep -q "result=bt-in .*adapter=1-3.2.3 at=1-3.2.3 replugs=1 " "$1/journal"' _ "$T/b11"; [ "$FAIL" = 0 ] || cat "$T/b11/out" "$T/b11/journal"
btnode "$T/b12"; lost "$T/b12"; rm -f "$T/b12/qrun/100.pid"; btheal "$T/b12"
check "a VM that does not run: its adapter is not looked at" bash -c '! grep -q "monitor" "$1/calls" && ! grep -q "result=bt-" "$1/journal"' _ "$T/b12"
btnode "$T/b13"; lost "$T/b13"; : > "$T/b13/bt-flaps"; btheal "$T/b13"
check "an adapter that QEMU keeps losing and taking again by itself: the look ends (it does not go on for ever), said: it does not stay" bash -c '[ "$2" = 0 ] && grep -q "result=bt-out .*replugs=1 .*does not stay in zradio1" "$1/journal" && [ "$(mons "$1" device_add)" = 1 ] && [ "$(grep -c "^sleep" "$1/calls")" -lt 40 ]' _ "$T/b13" "$RC"; [ "$FAIL" = 0 ] || cat "$T/b13/out" "$T/b13/journal"
btnode "$T/b14"; lost "$T/b14"; mkdir -p "$T/b14/run"; ( exec 8> "$T/b14/run/100.bt.lock"; flock 8; : > "$T/b14/held"; command sleep 3 ) & while [ ! -e "$T/b14/held" ]; do command sleep 0.1; done; btheal "$T/b14"
check "a look that runs already: the helper's own does not wait for it and does nothing" bash -c '! grep -q "monitor" "$1/calls" && [ ! -s "$1/journal" ]' _ "$T/b14"
btheal "$T/b14" bluetooth; wait
check "…the look a person or install.sh asks for (bluetooth) waits for it and then looks itself" bash -c '[ "$2" = 0 ] && [ "$(mons "$1" device_add)" = 1 ] && grep -q "the Bluetooth adapter 0b05:1d70 is in zradio1" "$1/out"' _ "$T/b14" "$RC"; [ "$FAIL" = 0 ] || cat "$T/b14/out"

echo "-- zradio-hook.sh <vmid> bluetooth: the look alone, with its answer"
btnode "$T/c1"; btheal "$T/c1" bluetooth
check "the adapter is in the VM: exit 0, and said" bash -c '[ "$2" = 0 ] && grep -q "zradio-hook: zradio1, bluetooth: the Bluetooth adapter 0b05:1d70 is in zradio1$" "$1/out" && ! grep -q "guest exec" "$1/calls"' _ "$T/c1" "$RC"
btnode "$T/c2"; rm -rf "$T/c2/sys/1-3.2.3"; btheal "$T/c2" bluetooth
check "it is not on the node: exit 1, with why" bash -c '[ "$2" = 1 ] && grep -q "the Bluetooth adapter 0b05:1d70 is NOT in zradio1: it is not on this node.s USB" "$1/out"' _ "$T/c2" "$RC"
btnode "$T/c3"; lost "$T/c3"; : > "$T/c3/qemu-blind"; mkdir -p "$T/c3/run"; date +%s > "$T/c3/run/100.bt-gave-up"; btheal "$T/c3" bluetooth
check "a look that was asked for does not hold back after one that gave up: it tries, and says what it found (exit 1)" bash -c '[ "$2" = 1 ] && [ "$(mons "$1" device_add)" = 3 ] && grep -q "is NOT in zradio1: on this node.s USB and not in zradio1 after 3 tries" "$1/out"' _ "$T/c3" "$RC"; [ "$FAIL" = 0 ] || cat "$T/c3/out"
btnode "$T/c4"; rm -f "$T/c4/qrun/100.pid"; btheal "$T/c4" bluetooth
check "the VM does not run: exit 1, said" bash -c '[ "$2" = 1 ] && grep -q "zradio1 does not run" "$1/out"' _ "$T/c4" "$RC"
btnode "$T/c5"; power "$T/c5" "POWER_PORTS=1-3:2 2-4:2"; btheal "$T/c5" bluetooth
check "a VM without an adapter in its conf: exit 0, said, nothing looked at" bash -c '[ "$2" = 0 ] && grep -q "no Bluetooth adapter is zradio1.s" "$1/out" && ! grep -q "monitor" "$1/calls"' _ "$T/c5" "$RC"
btnode "$T/c6"; lost "$T/c6"; echo "NO" > "$T/c6/guest-power-wanted"; btheal "$T/c6"
check "the helper's look does both: the VM is asked its questions, and the adapter is put in" bash -c 'grep -q "^qm guest exec 100 " "$1/calls" && grep -q "result=bt-in " "$1/journal"' _ "$T/c6"
finish
