#!/bin/sh
# Mesh time sync: Phase 0 bench tests (T1-T6).
# Runs on each node as root (busybox ash) on a stock 1.8.1 image. It writes the
# same ntpd fragment openmanetd generates (internal/timesync), by hand, as the
# spec's Phase 0 asks, plus loopstats so offsets can be measured.
#
# The broadcast key is a random bench key, copied to every node. Key values are
# never printed, logged or passed on a command line; a key file must be a
# root-owned regular file with mode 0600.
#
#   bench.sh keygen  <keyfile>
#   bench.sh setup   gps|gps-pps|client <keyfile>
#   bench.sh status
#   bench.sh offsets [minutes]
#   bench.sh restore
set -eu
set -f

BRIDGE=${BRIDGE:-br-ahwlan}
FRAGMENT=/tmp/ntpd.d/openmanet.conf
KEYS=/var/etc/ntp.keys
DRIFT=/var/lib/ntp/ntp.drift
STATS=/tmp/ntpstats
SAVE=/tmp/timesync-bench
BOARD_CONF=/etc/ntpd.d/gps.conf

die() { echo "bench.sh: $*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "run as root"; }

check_keyfile() {
	f=$1
	if [ ! -f "$f" ] || [ -L "$f" ]; then die "$f: not a regular file"; fi
	# ls -ln: mode, links, uid, gid, ...
	# shellcheck disable=SC2046 # split on purpose (set -f is on)
	set -- $(ls -ln "$f")
	[ "$1" = "-rw-------" ] || die "$f: mode must be 0600"
	[ "$3" = 0 ] || die "$f: must be owned by root"
	grep -qE '^[0-9a-f]{32}$' "$f" || die "$f: expected 32 hex digits"
}

cmd_keygen() {
	f=${1:-}
	[ -n "$f" ] || die "keygen <keyfile>"
	[ ! -e "$f" ] || die "$f exists; remove it first"
	umask 077
	set -C
	head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$f"
	echo >> "$f"
	set +C
	echo "wrote $f (16 random bytes as hex, mode 0600)"
}

# mesh_subnet prints "<broadcast> <network> <netmask>" for the bridge's IPv4 address.
mesh_subnet() {
	cidr=$(ip -4 -o addr show dev "$BRIDGE" | awk '{print $4; exit}')
	[ -n "$cidr" ] || die "$BRIDGE has no IPv4 address"
	bcast=$(ip -4 -o addr show dev "$BRIDGE" | awk '{for (i = 1; i < NF; i++) if ($i == "brd") {print $(i + 1); exit}}')
	eval "$(ipcalc.sh "$cidr")"
	echo "${bcast:-$BROADCAST} $NETWORK $NETMASK"
}

write_fragment() {
	role=$1 pps=$2
	# shellcheck disable=SC2046 # split on purpose (set -f is on)
	set -- $(mesh_subnet)
	bcast=$1 net=$2 mask=$3
	mkdir -p /tmp/ntpd.d "$STATS"
	chown ntp:ntp "$STATS" 2>/dev/null || true
	{
		echo "# Phase 0 bench: openmanetd's fragment, written by bench.sh"
		echo "keys $KEYS"
		echo "trustedkey 1"
		if [ "$role" = gps ]; then
			if [ "$pps" = 1 ]; then
				echo "server 127.127.28.0 minpoll 4 maxpoll 4 noselect"
			else
				echo "server 127.127.28.0 minpoll 4 maxpoll 4"
			fi
			echo "fudge 127.127.28.0 time1 0.000 refid GPS"
			if [ "$pps" = 1 ]; then
				echo "server 127.127.28.1 minpoll 4 maxpoll 4 prefer"
				echo "fudge 127.127.28.1 refid PPS"
			fi
			echo "broadcast $bcast key 1 minpoll 6"
		fi
		echo "broadcastclient"
		echo "broadcastdelay -0.5"
		echo "tos orphan 10"
		echo "restrict default kod limited nomodify notrap nopeer noquery"
		echo "restrict -6 default kod limited nomodify notrap nopeer noquery"
		echo "restrict $net mask $mask kod limited nomodify notrap noquery"
		echo "# bench only: offset log for bench.sh offsets"
		echo "statsdir $STATS/"
		echo "filegen loopstats file loopstats type none enable"
		echo "filegen peerstats file peerstats type none enable"
	} > "$FRAGMENT"
	echo "fragment: role $role, pps $pps, broadcast $bcast, mesh $net/$mask"
}

cmd_setup() {
	role=${1:-} keyfile=${2:-}
	[ -n "$keyfile" ] || die "setup gps|gps-pps|client <keyfile>"
	check_keyfile "$keyfile"
	case $role in
		gps) r=gps pps=0 ;;
		gps-pps) r=gps pps=1 ;;
		client) r=client pps=0 ;;
		*) die "role must be gps, gps-pps or client" ;;
	esac

	mkdir -p "$SAVE"
	[ -f "$SAVE/system.uci" ] || uci export system > "$SAVE/system.uci"
	# The Raven and Venice gps.conf would duplicate the refclock lines.
	[ ! -f "$BOARD_CONF" ] || mv "$BOARD_CONF" "$SAVE/gps.conf"

	mkdir -p /var/etc
	rm -f "$KEYS"
	umask 027
	{ echo "1 AES128CMAC $(cat "$keyfile")"; } > "$KEYS.tmp"
	chown root:ntp "$KEYS.tmp" 2>/dev/null || chmod 600 "$KEYS.tmp"
	mv "$KEYS.tmp" "$KEYS"
	umask 022

	write_fragment "$r" "$pps"

	uci -q set system.ntp=timeserver
	uci set system.ntp.enabled=1
	uci set system.ntp.enable_server=1
	uci -q delete system.ntp.server || true
	uci commit system

	mkdir -p /var/lib/ntp
	[ -f "$DRIFT" ] || echo "0.000" > "$DRIFT"
	chown -R ntp:ntp /var/lib/ntp 2>/dev/null || true

	/etc/init.d/ntpd enable
	/etc/init.d/ntpd restart
	echo "ntpd restarted; check with: sh bench.sh status"
}

cmd_status() {
	command -v ntpq >/dev/null || die "ntpq missing: opkg install ntp-utils"
	ntpq -n -c "rv 0 leap,stratum,refid,offset,sys_jitter,rootdisp" 127.0.0.1
	ntpq -pn 127.0.0.1
	echo "--- last auth or broadcast events in the log"
	logread -e ntpd | grep -iE 'auth|broadcast|crypto|demobil|step' | tail -n 10 || true
}

# offsets: |offset| of each loopstats line in the last N minutes, in ms.
cmd_offsets() {
	minutes=${1:-30}
	f=$STATS/loopstats
	[ -s "$f" ] || die "no $f yet; loopstats starts after ntpd's first clock update"
	# loopstats: MJD seconds-of-day offset(s) freq(ppm) jitter(s) wander(ppm) poll
	tail -n 2000 "$f" | awk -v span=$((minutes * 60)) '
		{ t = $1 * 86400 + $2; off = $3 * 1000; if (off < 0) off = -off; T[NR] = t; O[NR] = off; last = t }
		END {
			n = 0
			for (i = 1; i <= NR; i++) if (T[i] >= last - span) V[++n] = O[i]
			if (n == 0) { print "no samples"; exit 1 }
			for (i = 2; i <= n; i++) { v = V[i]; j = i - 1; while (j > 0 && V[j] > v) { V[j + 1] = V[j]; j-- } V[j + 1] = v }
			p95 = V[int(0.95 * (n - 1)) + 1]; p50 = V[int(0.5 * (n - 1)) + 1]
			printf "samples %d over %d min: |offset| p50 %.3f ms, p95 %.3f ms, max %.3f ms\n", n, span / 60, p50, p95, V[n]
		}'
}

cmd_restore() {
	rm -f "$FRAGMENT" "$KEYS"
	[ ! -f "$SAVE/gps.conf" ] || mv "$SAVE/gps.conf" "$BOARD_CONF"
	if [ -f "$SAVE/system.uci" ]; then
		uci import system < "$SAVE/system.uci"
		uci commit system
	fi
	/etc/init.d/ntpd restart || true
	echo "restored the stock ntpd setup"
}

need_root
cmd=${1:-}
[ $# -gt 0 ] && shift
case $cmd in
	keygen) cmd_keygen "$@" ;;
	setup) cmd_setup "$@" ;;
	status) cmd_status ;;
	offsets) cmd_offsets "$@" ;;
	restore) cmd_restore ;;
	*) die "usage: keygen <keyfile> | setup gps|gps-pps|client <keyfile> | status | offsets [minutes] | restore" ;;
esac
