# MACsec group keying: Phase 0 bench tests

`group.sh` brings up MACsec groups, each on its own VLAN of `bat0` (`bat0.300N`), with `wpa_supplicant_macsec` (MKA,
pre-shared key) and measures what the Phase 0 gate needs. It runs on each node as
root. Nodes are A, B and C on one mesh, each with a `10.41.x.y` address on
`br-ahwlan`.

Gate: T1 to T6 must pass. T7 to T10 are measurements.

## Setup (each node, root)

Install the two Phase 0 packages. Stock 1.8.1 has every library they need, and
its kernel differs from the build kernel only by `CONFIG_MACSEC=m`, so
`--force-depends` covers the kernel package hash:

```sh
opkg install --force-depends kmod-macsec_*.ipk wpa_supplicant_macsec_*.ipk
modprobe macsec
```

Copy `group.sh` to `/root/`. Override `MESH` or `BRIDGE` in the environment if a
node does not use `bat0` and `br-ahwlan`.

## Keys

Generate each group key once, on A. Keep key files in `/tmp`, which is RAM:
flash cannot be reliably erased, and bench keys should vanish on reboot.

```sh
sh group.sh keygen /tmp/macsec-grp1.key
sh group.sh keygen /tmp/macsec-grp2.key
```

Copy a key to another node over SSH without it touching that node's flash or a
command line. `rm -f` and `set -C` make sure the key lands in a new 0600 file,
never in an existing file or through a planted symlink:

```sh
ssh root@<node-b> 'umask 077 && rm -f /tmp/macsec-grp1.key && set -C && cat > /tmp/macsec-grp1.key' < /tmp/macsec-grp1.key
```

The key file holds `cak=` (32 bytes) and `ckn=` (16 bytes) as hex, both from
`/dev/urandom`. `group.sh` refuses a key file that is not root-owned with mode
0600, and never prints, logs or passes key values on a command line. The
supplicant runs with `-d` but without `-K`, so CAK, KEK, ICK and SAK show as
`[REMOVED]` in its log. The generated config is deleted as soon as the
supplicant has read it.

## Commands

| Command | Does |
|---|---|
| `up <group> <keyfile> [priority] [addr/prefix]` | Starts the group's supplicant (`macsec_port` = group, `mka_priority` default 255, lower wins key server). Waits up to 30 s for the MACsec device, then sets it up with `10.(41+group).x.y/16` from the node's mesh address. |
| `addr <group> [addr/prefix]` | Re-applies the address once a peer is up, or after the device was recreated. |
| `status <group>` | Supplicant MKA status (key server, live peers), the device name, `ip macsec show`, and the RX SC count. |
| `down <group>` | Stops the supplicant, keeps its log at `/var/run/openmanet-macsec/grp<group>/log`. |
| `watch <group> <peer>` | Pings the peer once a second over the group and prints each up/down change with the previous state's length, plus device changes. |
| `leak <group> [seconds]` | Captures on the group VLAN (`bat0.300N`, created if missing): MACsec frames for the group's SCI port must appear and no cleartext frame of the group subnet. |
| `mtu <group> <peer>` | MTUs of the mesh hard interfaces, `bat0` and the device, then the largest DF ICMP payload over the group (`fping -M`). |

Firewall: stock fw4 rejects input from interfaces outside a zone, and `macsecN`
is in none. While any group is up, `group.sh` inserts one rule in `inet fw4
input` accepting input on `macsec*`, tagged `openmanet-macsec-test`, and removes
it when the last group goes down. Only nodes holding a group's CAK can send on
those devices. A firewall reload drops the rule; `addr` puts it back.

## Tests

Record command output for the report. Give A the lowest priority number so it
starts as key server: A `up 1 ... 10`, B `up 1 ... 20`, C `up 1 ... 30`.

T1, three members. Run `up 1 /tmp/macsec-grp1.key <priority>` on A, B and C,
then `addr 1` on any node that printed "no MACsec device yet". Then run
`status 1` on each node. It passes when each node shows `rx_sc=2` and exactly
one node reports `is_key_server=Yes`.

T2, traffic is encrypted. Ping B's group address from A
(`ping 10.42.<B host part>`) and, at the same time, run `leak 1 10` on A and B.
It passes with `PASS`: group-port MACsec frames are seen and no cleartext frame
of `10.42.0.0/16` is on `bat0.3001`.

T3, multicast over the group. Run the multicast probe from
`tests/hardware/multicast` (firmware branch `review/1.9-multicast`) with
`--bridge` set to each node's group device (the name `status 1` prints). It
passes when both receivers get the probe.

T4, key server failover. On B, run `watch 1 <C group address>`. On the key
server A, run `down 1`. It passes when B and C elect a new key server
(`status 1`) and the ping comes back. Record the down time `watch` prints, and
whether the device changed; if it did, run `addr 1` and record that too.

T5, split and merge. With A, B and C up and `watch 1 <A group address>` on C,
cut C off the mesh for 30 s. Run the cut detached on C, because an SSH session
over the mesh dies with the link and could not bring it back:
`(ip link set <mesh hard interface> down; sleep 30; ip link set <mesh hard interface> up) </dev/null >/dev/null 2>&1 &`.
A console or wired management link also works. It passes when, after the merge, all three
`status 1` show the same key server and one TX SA key. Record the recovery time
from `watch`.

T6, two groups on one node. Bring group 2 up on A and C only
(`up 2 /tmp/macsec-grp2.key`). Ping between A and C on `10.43.0.0/16`. It passes
when B shows no group 2 device, B cannot reach `10.43.x.y`, and `leak 2 10` on
A passes. A non-member only sees flooded frames on its `bat0.3002`, so for `leak 2` on B
send broadcast or multicast inside group 2 (the T3 probe on group 2). Stronger
check: on B, make a different key (`keygen /tmp/wrong.key`) and
`up 2 /tmp/wrong.key`. B must stay at zero live peers.

T7, MTU. Run `mtu 1 <peer group address>`. Record all MTUs and the largest
payload. If it is below 1472, Phase 1 adjusts the mesh MTU.

T8, throughput and CPU. Stock 1.8.1 ships `iperf` (version 2), not `iperf3`.
Install `iperf3` from the feed, or use `iperf` on both paths and say so in the
report. Measure over the group address and over the clear mesh address, and
watch CPU with `top -d 1` on both ends.

T9, naming. Record the device name from `status` for each group, on each node,
across `down`/`up` and the order groups came up. The kernel assigns `macsecN`,
so the script finds a group's device by the SCI port.

T10, non-member relay. Only if a two-hop path can be forced: put C between A and
B with C not in group 1, then repeat T2 between A and B.

## Cleanup

```sh
sh group.sh down 1; sh group.sh down 2
rm -f /tmp/macsec-grp*.key /tmp/wrong.key
```

## Why a VLAN

MACsec cannot sit on `bat0` itself. `bat0` is a port of `br-ahwlan`, the bridge
owns `bat0`'s receive handler, and `macsec_newlink` refuses a parent whose handler
is not MACsec's (`-EBUSY`, `drivers/net/macsec.c` in kernel 6.6). An 802.1Q device
takes no receive handler, and the kernel hands tagged frames to it before the
bridge sees them, so each group runs on VLAN 3000+N of `bat0`.

## Data path emulation (no radios)

`emulate-datapath.sh` checks the kernel side of the design on any Linux host with
the `macsec`, `8021q` and `bridge` modules, as root. It builds three node
namespaces where `bat0` is a port of `br-ahwlan`, as on a radio, and uses static
SAKs from `/dev/urandom` instead of MKA. It covers the `-EBUSY` refusal on a
bridged `bat0`, the VLAN data path, T2, T3, T6 (including a wrong-key intruder) and
the T7 MTU, and removes everything it creates. It does not test MKA (T1 election,
T4 failover, T5 split and merge); those need `wpa_supplicant_macsec` and the bench.

First run, 2026-12-05, Debian 13 kernel 6.12.118: 13 of 13 checks passed; the group
MTU is 1468 on a 1500-byte `bat0`.

## MKA emulation (no radios)

`emulate-mka.sh <bindir>` runs three `wpa_supplicant_macsec` instances in network
namespaces, laid out as openmanetd builds a group on a radio: `bat0` in
`br-ahwlan`, VLAN `bat0.3001`, a pre-created `macsec-grp1` in `br-grp1`, and a
supplicant config in openmanetd's `RenderConfig` format. `<bindir>` holds
`wpa_supplicant`, `wpa_cli` and any libraries the host lacks (`LD_LIBRARY_PATH`).
A host binary can be built from the package's extracted source in the firmware
`build_dir` with `files/wpa_supplicant-macsec.config` and
`CFLAGS=-I/usr/include/libnl3`. The emulated switch sets `group_fwd_mask 8` so it
forwards MKA's link-local `01:80:c2:00:00:03` frames as batman-adv would.

Runs on 2026-12-05, Debian 13 kernel 6.12.118, hostap 2024.09.15 (`5ace39b0`),
3 runs, same result each time:

| Test | Result |
|------|--------|
| T1 | PASS: all three Secured with 2 live peers in 3-4 s, one key server |
| T2 | PASS: data over the MKA SAK, 106-132 MACsec frames, 0 cleartext |
| T4 | PASS: key server killed, the other two re-elect, traffic back in 12-15 s; the killed node rejoins in 3-4 s |
| T5 split | PASS: the other two drop the isolated node in 8 s |
| T5 merge | **FAIL**: MKA reports one Secured group with 2 live peers everywhere, but the key server never installs an RX SA for the rejoined member's SC, so traffic between the key server and that member stays down (other pairs work) |
| T9 | PASS: hostap adopts the pre-created `macsec-grpN`; no extra `macsecN` appears |

Workaround probe after a failed merge: restarting the rejoined member's
supplicant does not help; restarting the key server's supplicant restores the
pair in about 8 s.

`Is Key Server` in `wpa_cli status` reads `No` on every node, including the
elected key server; compare `key_server_sci` with `actor_sci` instead.

### With the openmanetd watchdog

openmanetd now runs a watchdog (`internal/macsecgroup/watchdog.go`): every 5 s, a
node restarts its own group supplicant when, for 20 s, it is key server with
fewer keyed RX SCs than MKA live peers, or it is Secured with peers stuck as
potential (a second failure seen here: members that never see each other after
a merge). Restarts are at least 30 s apart. `emulate-mka.sh` runs the same rule in
a loop for the whole test, as the daemon does.

| Batch | Runs fully passing | Notes |
|-------|--------------------|-------|
| Rule after merge only, key server check | 11 of 12 | one miss before diagnostics existed |
| Rule run throughout, both checks | 35 of 36 | T5 recovered in 4-91 s (most 31-43 s, usually one key server restart; the slowest also restarted members stuck with potential peers); T2 needed one restart in 1 run (data at 15 s); one T5 miss with no restart, cause not captured, not seen again in the following 30 runs |

The initial group can hit the same missing-RX-SA state as a merge, so T2 now
allows 90 s and reports how long the data path took.

### With the hostap patch

The root cause is in hostap: `ieee802_1x_kay_install_sak()` creates receive SAs
only on the receive SCs that exist when it runs, so a peer that becomes live
later gets no receive SA on the key server. `wpa_supplicant_macsec` now carries
`patches/100-kay-add-rx-sa-to-late-receive-sc.patch` (packages branch
`feat/macsec-supplicant`), which adds the latest SAK's receive SA when a live
peer's receive SC is created. `WATCHDOG=0` turns the emulated watchdog off.

| Batch (patched hostap) | Runs fully passing | Notes |
|------------------------|--------------------|-------|
| Watchdog off | 8 of 8 | T2 data at 0 s after Secured in every run; T5 merges recover in 10-13 s with no restart |
| Watchdog on | 8 of 8 | the watchdog never fired; T5 merges in 10-12 s |

The watchdog stays in openmanetd as a safety net.
