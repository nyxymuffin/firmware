# Mesh time sync: Phase 0 bench tests

`bench.sh` sets up the ntpd configuration openmanetd generates for mesh time
sync (the GPS node broadcasts authenticated NTP to the mesh, other nodes
follow), written by hand on a stock 1.8.1 image as the spec's Phase 0 asks,
and measures what the Phase 0 gate needs. It runs on each node as root.

Nodes: **G** has a GPS receiver with PPS (Raven, or a Venice with
`PPS_CLIENT_GPIO`). **A** and **B** have no GPS. All three are on one mesh,
each with a `10.41.x.y` address on `br-ahwlan`. **G** needs a GPS fix: an
antenna with a sky view.

Gate: T1 to T4 must pass. T5 and T6 are measurements; the spec's target for
T5 is a 95th-percentile offset of 50 ms or better at 2 hops.

## Before you start

Run everything below as root on the node named in each step. Copy
`bench.sh` to `/root/` on all three nodes, from the workstation:

```sh
scp tests/hardware/timesync/bench.sh root@<node>:/root/
```

`bench.sh status` needs `ntpq`, which is in the `ntp-utils` package and not in
the 1.8.1 image. On each node with internet access:

```sh
opkg update && opkg install ntp-utils
```

Without internet, build it in the firmware buildroot (`make package/feeds/packages/ntpd/compile`
with `CONFIG_PACKAGE_ntp-utils=m`) and copy the ipk over.

## Keys

Make the bench key on **G**. Keep it in `/tmp`, which is RAM, so it is gone
after a reboot:

```sh
sh /root/bench.sh keygen /tmp/ntp-bench.key
```

Copy it to **A** and **B** without it touching their flash or a command line.
`rm -f` and `set -C` make sure it lands in a new 0600 file, never in an
existing file or through a planted symlink:

```sh
ssh root@<node-a> 'umask 077 && rm -f /tmp/ntp-bench.key && set -C && cat > /tmp/ntp-bench.key' < /tmp/ntp-bench.key
ssh root@<node-b> 'umask 077 && rm -f /tmp/ntp-bench.key && set -C && cat > /tmp/ntp-bench.key' < /tmp/ntp-bench.key
```

For T4, make a second, different key on **B**:

```sh
sh /root/bench.sh keygen /tmp/ntp-wrong.key
```

## Setup

`setup` saves the node's `system` UCI config and the board's
`/etc/ntpd.d/gps.conf` (if any) under `/tmp/timesync-bench/`, writes
`/tmp/ntpd.d/openmanet.conf` and `/var/etc/ntp.keys`, sets `system.ntp` to
serve with no internet servers, seeds the drift file at 0 ppm and restarts
ntpd. `restore` puts everything back.

On **G**:

```sh
sh /root/bench.sh setup gps-pps /tmp/ntp-bench.key
```

On **A** and **B**:

```sh
sh /root/bench.sh setup client /tmp/ntp-bench.key
```

## T1: the GPS node syncs to PPS

On **G**, after 2 minutes with a fix:

```sh
sh /root/bench.sh status
```

Pass: `leap=00`, `stratum=1`, `refid=PPS`, and the `127.127.28.1` line has
`o` in front (PPS peer). The `127.127.28.0` (NMEA) line is reachable but not
selected (`noselect`).

## T2: a client one hop away syncs within one broadcast

Restart ntpd on **A** and time it:

```sh
/etc/init.d/ntpd restart; date
```

Then run `sh /root/bench.sh status` every 15 s. Pass: within 70 s of the
restart, `leap=00`, `stratum=2`, `refid=` G's mesh address, and G's line has
`*` in front.

## T3: a client two hops away syncs

Make **B** reach **G** only through **A**. Move B out of G's radio range, or
block the direct mesh peering on both ends (`<mesh-if>` is the HaLow mesh
interface, for example `wlan0`; get the MAC addresses from `iw dev <mesh-if> station dump`):

```sh
# on B
iw dev <mesh-if> station set <G-mesh-mac> plink_action block
# on G
iw dev <mesh-if> station set <B-mesh-mac> plink_action block
```

Check on **B** that the route goes through A: `batctl o` lists G's originator
with A as next hop. Then restart ntpd on **B** and repeat T2's check on B.

Pass: B shows `stratum=2` and `refid=` G's address within 70 s.

## T4: a wrong key is rejected

On **B**:

```sh
sh /root/bench.sh setup client /tmp/ntp-wrong.key
```

Wait 3 minutes, then `sh /root/bench.sh status`. Pass: B never selects G (no
`*` on G's line, `refid` is not G's address). B ends in orphan mode
(`stratum=10`) or unsynchronized. Then put the right key back:

```sh
sh /root/bench.sh setup client /tmp/ntp-bench.key
```

## T5: offset at two hops

With B still two hops from G (T3), leave it running for at least 30 minutes,
then on **B**:

```sh
sh /root/bench.sh offsets 30
```

It prints the 50th and 95th percentile and the maximum of `|offset|` from
ntpd's loopstats over the last 30 minutes. Record all three. Target: p95 at
50 ms or better.

This is the offset ntpd measures against G, which does not include any path
asymmetry. For a check against real time, compare B's clock to a second GPS
receiver's PPS on a scope, if one is available.

## T6: broadcast rate

On **A**, for 5 minutes:

```sh
tcpdump -ni br-ahwlan -c 10 'udp port 123 and src host <G-address>'
```

Pass: one packet from G about every 64 s, and nothing more.

## Afterwards

On every node:

```sh
sh /root/bench.sh restore
rm -f /tmp/ntp-bench.key /tmp/ntp-wrong.key
```

On **G** and **B**, if you blocked peering for T3:

```sh
iw dev <mesh-if> station set <other-mesh-mac> plink_action open
```

Send back the output of `status` from T1 to T4, `offsets` from T5 and the
`tcpdump` lines from T6.
