#!/bin/sh
# MACsec group bring-up for the Phase 0 bench tests (T1-T10).
# Runs on each node as root (busybox ash). One wpa_supplicant_macsec per group,
# keyed by MKA in pre-shared-key mode; macsec_port is the group number.
#
# Each group runs on its own 802.1Q VLAN of bat0 (bat0.300N), not on bat0:
# bat0 is a port of br-ahwlan, the bridge owns its rx_handler, and the kernel
# refuses a MACsec link on such a parent (-EBUSY, drivers/net/macsec.c).
#
# Keys come only from the kernel RNG (keygen) or a copied key file. A key file
# must be a root-owned regular file with mode 0600; key values are never
# printed, logged or passed on a command line.
#
#   group.sh keygen <keyfile>
#   group.sh up     <group> <keyfile> [priority] [address/prefix]
#   group.sh addr   <group> [address/prefix]
#   group.sh status <group>
#   group.sh down   <group>
#   group.sh watch  <group> <peer-address>
#   group.sh leak   <group> [seconds]
#   group.sh mtu    <group> <peer-address>
set -eu
set -f

MESH=${MESH:-bat0}
BRIDGE=${BRIDGE:-br-ahwlan}
RUN=/var/run/openmanet-macsec
SUPPLICANT=/usr/sbin/wpa_supplicant_macsec
CLI=/usr/sbin/wpa_cli_macsec
MAX_GROUP=8
# Tag on the one fw4 input rule this script adds; see fw_open.
FW_TAG=openmanet-macsec-test

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

usage() {
    sed -n 's/^#   \(group\.sh .*\)/  \1/p' "$0" >&2
    exit 2
}

check_ifname() {
    case $1 in
        '' | *[!A-Za-z0-9_.-]*) die "invalid interface name: $1" ;;
    esac
}

check_group() {
    case $1 in
        [1-9]) [ "$1" -le "$MAX_GROUP" ] || die "group must be 1-$MAX_GROUP" ;;
        *) die "group must be 1-$MAX_GROUP" ;;
    esac
}

check_number() { # value min max name
    case $1 in
        '' | *[!0-9]*) die "$4 must be a number" ;;
    esac
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] || die "$4 must be $2-$3"
}

check_ipv4() {
    case $1 in
        '' | *[!0-9.]*) die "invalid IPv4 address: $1" ;;
    esac
}

check_prefix() {
    case $1 in
        */*) check_ipv4 "${1%/*}"; check_number "${1#*/}" 8 30 "prefix length" ;;
        *) die "address must be address/prefix, e.g. 10.42.1.2/16" ;;
    esac
}

group_dir() { printf '%s/grp%s\n' "$RUN" "$1"; }

# --- keys -------------------------------------------------------------------

# Key values reach files only through printf; as an ash builtin it never
# shows them in /proc/<pid>/cmdline. Refuse to run if it is an external applet.
require_builtin_printf() {
    case $(type printf) in
        *builtin*) ;;
        *) die "printf is not a shell builtin; refusing to handle keys" ;;
    esac
}

# Opens the key file once on fd 3 and checks the open file itself, so a rename
# or symlink swap after the check cannot change what is read.
open_keyfile() {
    [ -f "$1" ] && [ ! -L "$1" ] || die "$1: not a regular file"
    exec 3<"$1"
    # shellcheck disable=SC2046 # fields of ls -lnL: mode links uid gid ...
    set -- $(ls -lnL "/proc/$$/fd/3")
    [ "$1" = "-rw-------" ] && [ "$3" = 0 ] ||
        die "key file must be owned by root with mode 0600"
}

# Sets $key_value to the hex value of field $1 in $key_text.
key_field() {
    [ "$(printf '%s\n' "$key_text" | grep -c "^$1=")" = 1 ] ||
        die "key file: need exactly one $1= line"
    key_value=$(printf '%s\n' "$key_text" | sed -n "s/^$1=//p")
    case $key_value in
        '' | *[!0-9a-f]*) die "key file: $1 must be lowercase hex" ;;
    esac
}

# Sets $cak and $ckn from a checked key file, read once.
load_keys() {
    require_builtin_printf
    open_keyfile "$1"
    key_text=$(cat <&3)
    exec 3<&-
    key_field cak
    cak=$key_value
    key_field ckn
    ckn=$key_value
    unset key_value key_text
    [ ${#cak} -eq 32 ] || [ ${#cak} -eq 64 ] || die "key file: cak must be 16 or 32 bytes"
    [ $((${#ckn} % 2)) -eq 0 ] && [ ${#ckn} -ge 2 ] && [ ${#ckn} -le 64 ] ||
        die "key file: ckn must be 1-32 bytes"
}

random_hex() { hexdump -v -n "$1" -e '/1 "%02x"' /dev/urandom; }

cmd_keygen() {
    [ $# -eq 1 ] || usage
    [ ! -e "$1" ] && [ ! -L "$1" ] || die "$1 exists; refusing to overwrite"
    require_builtin_printf
    umask 077
    cak=$(random_hex 32)
    ckn=$(random_hex 16)
    [ ${#cak} -eq 64 ] && [ ${#ckn} -eq 32 ] || die "short read from /dev/urandom"
    # printf is an ash builtin: the values never appear in a process list.
    (set -C && printf 'cak=%s\nckn=%s\n' "$cak" "$ckn" >"$1")
    unset cak ckn
    printf 'wrote %s (mode 0600)\n' "$1"
}

# --- supplicant -------------------------------------------------------------

supplicant_pid() { # prints the group's live pid, or nothing
    pidfile=$(group_dir "$1")/pid
    [ -f "$pidfile" ] || return 0
    pid=$(cat "$pidfile")
    case $pid in
        '' | *[!0-9]*) return 0 ;;
    esac
    # A crashed supplicant's pid can be reused, even by another group's
    # supplicant. Trust it only if argv[0] is our binary and one argument is
    # this group's own -P path. cmdline is NUL-separated.
    cmdline=$(tr '\000' '\n' <"/proc/$pid/cmdline" 2>/dev/null) || return 0
    [ "$(printf '%s\n' "$cmdline" | head -n 1)" = "$SUPPLICANT" ] || return 0
    printf '%s\n' "$cmdline" | grep -qxF "$pidfile" && printf '%s\n' "$pid"
    return 0
}

write_conf() { # group priority file; uses $cak $ckn
    (set -C && printf '%s\n' \
        "ctrl_interface=$(group_dir "$1")/ctrl" \
        'ap_scan=0' \
        'eapol_version=3' \
        'network={' \
        '	key_mgmt=NONE' \
        '	eapol_flags=0' \
        '	macsec_policy=1' \
        '	macsec_integ_only=0' \
        '	macsec_replay_protect=1' \
        "	macsec_port=$1" \
        "	mka_cak=$cak" \
        "	mka_ckn=$ckn" \
        "	mka_priority=$2" \
        '}' >"$3")
}

cmd_up() {
    [ $# -ge 2 ] && [ $# -le 4 ] || usage
    group=$1 keyfile=$2 priority=${3:-255} address=${4:-}
    check_group "$group"
    check_number "$priority" 0 255 priority
    [ -z "$address" ] || check_prefix "$address"
    [ -z "$(supplicant_pid "$group")" ] || die "group $group is already up"
    load_keys "$keyfile"
    dir=$(group_dir "$group")
    umask 077
    mkdir -p "$dir"
    rm -f "$dir/pid" "$dir/wpa.conf"
    [ ! -f "$dir/log" ] || mv -f "$dir/log" "$dir/log.1"
    # Never leave the CAK-bearing config behind on a signal or failure.
    trap 'rm -f "$dir/wpa.conf"' EXIT
    trap 'exit 130' HUP INT TERM
    write_conf "$group" "$priority" "$dir/wpa.conf"
    unset cak ckn
    # -d without -K: wpa_hexdump_key hides CAK, KEK, ICK and SAK in the log.
    # The config is parsed before -B forks, so the file can go right after.
    status=0
    vlan_up "$group"
    "$SUPPLICANT" -B -t -d -D macsec_linux -i "$(group_if "$group")" -c "$dir/wpa.conf" \
        -P "$dir/pid" -f "$dir/log" || status=$?
    rm -f "$dir/wpa.conf"
    trap - EXIT HUP INT TERM
    [ "$status" -eq 0 ] || die "wpa_supplicant_macsec failed (status $status); see $dir/log"
    # The forked child writes the pid file.
    i=0
    while [ -z "$(supplicant_pid "$group")" ] && [ "$i" -lt 5 ]; do
        sleep 1
        i=$((i + 1))
    done
    [ -n "$(supplicant_pid "$group")" ] || die "supplicant did not stay up; see $dir/log"
    rm -f "$dir/address"
    [ -z "$address" ] || printf '%s\n' "$address" >"$dir/address"
    printf 'group %s: supplicant started, priority %s, log %s\n' "$group" "$priority" "$dir/log"
    cmd_addr "$group" || :
}

cmd_down() {
    [ $# -eq 1 ] || usage
    check_group "$1"
    dir=$(group_dir "$1")
    pid=$(supplicant_pid "$1")
    if [ -n "$pid" ]; then
        # It may exit between the check and the kill; the loop below still
        # catches one that survives.
        kill "$pid" 2>/dev/null || :
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 10 ]; do
            sleep 1
            i=$((i + 1))
        done
        ! kill -0 "$pid" 2>/dev/null || die "pid $pid did not exit"
    fi
    rm -rf "$dir/pid" "$dir/ctrl" "$dir/wpa.conf"
    # A leftover device would make the next up's identical SCI fail.
    dev=$(macsec_dev "$1")
    if [ -n "$dev" ]; then
        printf 'note: %s still present after stop; deleting it\n' "$dev"
        ip link del "$dev" || die "could not delete $dev"
    fi
    vlan=$(group_if "$1")
    if ip link show "$vlan" >/dev/null 2>&1; then
        ip link del "$vlan" || die "could not delete $vlan"
    fi
    printf 'group %s: down (log kept at %s/log)\n' "$1" "$dir"
    any_group_up || fw_close
}

any_group_up() {
    g=1
    while [ "$g" -le "$MAX_GROUP" ]; do
        [ -z "$(supplicant_pid "$g")" ] || return 0
        g=$((g + 1))
    done
    return 1
}

# --- MACsec device and addressing -------------------------------------------

# Group N's VLAN of $MESH: 802.1Q id 3000+N (bat0.3001 for group 1).
group_if() {
    printf '%s.%s\n' "$MESH" $((3000 + $1))
}

# Creates and raises group N's VLAN if it is not there yet.
vlan_up() {
    vlan=$(group_if "$1")
    if ! ip link show "$vlan" >/dev/null 2>&1; then
        ip link add link "$MESH" name "$vlan" type vlan id $((3000 + $1)) ||
            die "could not create $vlan"
    fi
    ip link set "$vlan" up || die "could not raise $vlan"
}

# Prints the MACsec device on group N's VLAN whose SCI port is the group
# number. The kernel names the device (macsecN), so the name alone does not
# say the group.
macsec_dev() {
    ip -d -o link show type macsec 2>/dev/null | awk -v port="$(printf '%04x' "$1")" -v mesh="$(group_if "$1")" '
        index($2, "@" mesh ":") {
            for (i = 3; i < NF; i++) {
                if ($i != "sci") continue
                s = tolower($(i + 1)); gsub(/[^0-9a-f]/, "", s)
                if (length(s) == 16 && substr(s, 13, 4) == port) {
                    name = $2; sub(/@.*/, "", name); print name; exit
                }
            }
        }'
}

# Group N reuses the node's host part of its 10.41.x.y mesh address: 10.(41+N).x.y/16.
default_address() {
    mesh=$(ip -4 -o addr show dev "$BRIDGE" | awk '$3 == "inet" && $4 ~ /^10\.41\./ { print $4; exit }')
    [ -n "$mesh" ] || die "no 10.41.x.y address on $BRIDGE; pass address/prefix"
    host=${mesh#10.41.}
    printf '10.%s.%s/16\n' $((41 + $1)) "${host%/*}"
}

cmd_addr() {
    [ $# -ge 1 ] && [ $# -le 2 ] || usage
    check_group "$1"
    dir=$(group_dir "$1")
    [ -n "$(supplicant_pid "$1")" ] || die "group $1 is not up"
    if [ $# -eq 2 ]; then
        check_prefix "$2"
        printf '%s\n' "$2" >"$dir/address"
    fi
    if [ -f "$dir/address" ]; then address=$(cat "$dir/address"); else address=$(default_address "$1"); fi
    check_prefix "$address"
    # MKA creates the device once a live peer is found and a SAK is installed.
    i=0
    while dev=$(macsec_dev "$1") && [ -z "$dev" ] && [ "$i" -lt 30 ]; do
        sleep 1
        i=$((i + 1))
    done
    if [ -z "$dev" ]; then
        printf 'group %s: no MACsec device yet (needs a live peer); run "%s addr %s" once one is up\n' \
            "$1" "$0" "$1" >&2
        return 1
    fi
    # Explicit checks: up calls this as "cmd_addr || :", which turns off set -e.
    ip link set dev "$dev" up || die "could not set $dev up"
    ip addr replace "$address" dev "$dev" || die "could not add $address to $dev"
    fw_open || die "could not add the fw4 input rule"
    printf 'group %s: %s ifindex %s mtu %s address %s\n' "$1" "$dev" \
        "$(cat "/sys/class/net/$dev/ifindex")" "$(cat "/sys/class/net/$dev/mtu")" "$address"
}

# Stock fw4 rejects input from interfaces outside a zone, and macsecN is in
# none. While any group is up, one tagged rule accepts input on macsec*. Only
# holders of a group CAK can send on those devices. fw4 reloads drop it.
fw_rule_handles() {
    nft -a list chain inet fw4 input 2>/dev/null |
        awk -v tag="comment \"$FW_TAG\"" 'index($0, tag) { print $NF }'
}

fw_open() {
    [ -z "$(fw_rule_handles)" ] || return 0
    nft insert rule inet fw4 input iifname '"macsec*"' counter accept comment "\"$FW_TAG\"" ||
        return 1
    printf 'fw4: added input accept on macsec* (removed when the last group goes down)\n'
}

fw_close() {
    for handle in $(fw_rule_handles); do
        nft delete rule inet fw4 input handle "$handle"
    done
}

# --- tests ------------------------------------------------------------------

cmd_status() {
    [ $# -eq 1 ] || usage
    check_group "$1"
    dir=$(group_dir "$1")
    pid=$(supplicant_pid "$1")
    [ -n "$pid" ] || die "group $1 is not up"
    printf '== group %s supplicant pid %s\n' "$1" "$pid"
    "$CLI" -p "$dir/ctrl" -i "$(group_if "$1")" status
    dev=$(macsec_dev "$1")
    if [ -z "$dev" ]; then
        printf '== no MACsec device for group %s\n' "$1"
        return 0
    fi
    printf '== %s (ifindex %s, mtu %s)\n' "$dev" \
        "$(cat "/sys/class/net/$dev/ifindex")" "$(cat "/sys/class/net/$dev/mtu")"
    ip macsec show "$dev"
    printf '== T1: rx_sc=%s (want 2 with three members)\n' "$(ip macsec show "$dev" | grep -c 'RXSC:')"
}

# T4/T5: one ping per second over the group; prints each up/down change with
# how long the previous state lasted, and any change of MACsec device.
cmd_watch() {
    [ $# -eq 2 ] || usage
    check_group "$1"
    check_ipv4 "$2"
    state=start since=$(date +%s) last_dev=
    printf 'watching %s over group %s; Ctrl-C to stop\n' "$2" "$1"
    while :; do
        if ping -c 1 -W 1 "$2" >/dev/null 2>&1; then now=up; else now=down; fi
        dev=$(macsec_dev "$1")
        # The device can vanish between lookup and read during failover.
        [ -z "$dev" ] || dev="$dev/$(cat "/sys/class/net/$dev/ifindex" 2>/dev/null || :)"
        t=$(date +%s)
        if [ "$now" != "$state" ] || [ "$dev" != "$last_dev" ]; then
            printf '%s %s (previous state %ss) dev=%s\n' "$(date '+%H:%M:%S')" "$now" \
                $((t - since)) "${dev:-none}"
            [ "$now" = "$state" ] || since=$t
            state=$now last_dev=$dev
        fi
        # With no route, ping fails at once; never spin faster than 1 Hz.
        [ $(($(date +%s) - t)) -ge 1 ] || sleep 1
    done
}

# Count frames captured on $capif (the group's VLAN, where frames arrive
# untagged so the SecTAG offsets below hold) by a tcpdump filter.
start_capture() { # name filter
    LC_ALL=C tcpdump -n -i "$capif" -w /dev/null "$2" 2>"$tmp/$1" &
    eval "pid_$1=\$!"
}

wait_listening() { # name...
    for name in "$@"; do
        i=0
        until grep -q 'listening on' "$tmp/$name"; do
            i=$((i + 1))
            [ "$i" -lt 5 ] || { cat "$tmp/$name" >&2; die "tcpdump ($name) did not start"; }
            sleep 1
        done
    done
}

captured() { awk '/packets captured/ { print $1 }' "$tmp/$1"; }

# T2/T6: run while group traffic flows. MACsec frames for the group (SecTAG SC
# bit set, SCI port = group) must be seen, and no cleartext group-subnet frame.
cmd_leak() {
    [ $# -ge 1 ] && [ $# -le 2 ] || usage
    check_group "$1"
    seconds=${2:-10}
    check_number "$seconds" 1 120 seconds
    net="10.$((41 + $1)).0.0/16"
    capif=$(group_if "$1")
    # A non-member (T6 node B) has no group VLAN yet; tagged frames reach
    # the VLAN device only once it exists. It carries no MACsec link.
    vlan_up "$1"
    tmp=$(mktemp -d)
    pid_macsec= pid_port= pid_clear=
    trap 'kill $pid_macsec $pid_port $pid_clear 2>/dev/null; rm -rf "$tmp"' EXIT
    # Ctrl-C or a dropped SSH session would otherwise kill the shell without
    # running the EXIT trap.
    trap 'exit 130' HUP INT TERM
    start_capture macsec 'ether proto 0x88e5'
    start_capture port "ether proto 0x88e5 and ether[14] & 0x20 != 0 and ether[26:2] = $1"
    start_capture clear "not ether proto 0x88e5 and net $net"
    wait_listening macsec port clear
    sleep "$seconds"
    # SIGTERM, not SIGINT: a non-interactive shell starts & jobs with SIGINT
    # ignored. tcpdump prints its counts on either.
    kill "$pid_macsec" "$pid_port" "$pid_clear"
    wait "$pid_macsec" "$pid_port" "$pid_clear" || :
    trap - EXIT HUP INT TERM
    m=$(captured macsec) p=$(captured port) c=$(captured clear)
    rm -rf "$tmp"
    printf 'group %s on %s over %ss: macsec_frames=%s group_port_frames=%s cleartext_%s=%s\n' \
        "$1" "$capif" "$seconds" "${m:-?}" "${p:-?}" "$net" "${c:-?}"
    if [ "${p:-0}" -gt 0 ] && [ "${c:-1}" -eq 0 ]; then echo PASS; else echo FAIL; return 1; fi
}

# T7: MTUs of the mesh hard interfaces, $MESH and the group device, then the
# largest ICMP payload that crosses the group with DF set (busybox ping has no
# -M do; fping -M sets DF).
cmd_mtu() {
    [ $# -eq 2 ] || usage
    check_group "$1"
    check_ipv4 "$2"
    dev=$(macsec_dev "$1")
    [ -n "$dev" ] || die "no MACsec device for group $1"
    for hardif in $(batctl meshif "$MESH" interface | awk '{ sub(/:$/, "", $1); print $1 }'); do
        printf '%s mtu %s\n' "$hardif" "$(cat "/sys/class/net/$hardif/mtu")"
    done
    printf '%s mtu %s\n%s mtu %s\n' "$MESH" "$(cat "/sys/class/net/$MESH/mtu")" \
        "$dev" "$(cat "/sys/class/net/$dev/mtu")"
    # 56 bytes is fping's default payload; start there and bisect up to the MTU.
    low=56 high=$(($(cat "/sys/class/net/$dev/mtu") - 28))
    fping -q -c 1 -t 1000 -M -b "$low" "$2" 2>/dev/null || die "$2 unreachable over group $1"
    while [ "$low" -lt "$high" ]; do
        mid=$(((low + high + 1) / 2))
        if fping -q -c 1 -t 1000 -M -b "$mid" "$2" 2>/dev/null; then low=$mid; else high=$((mid - 1)); fi
    done
    printf 'largest DF ICMP payload to %s: %s bytes (IP packet %s)\n' "$2" "$low" $((low + 28))
}

# --- main -------------------------------------------------------------------

[ $# -ge 1 ] || usage
[ "$(id -u)" = 0 ] || die "run as root"
check_ifname "$MESH"
check_ifname "$BRIDGE"
command=$1
shift
case $command in
    keygen) cmd_keygen "$@" ;;
    up) cmd_up "$@" ;;
    addr) cmd_addr "$@" ;;
    status) cmd_status "$@" ;;
    down) cmd_down "$@" ;;
    watch) cmd_watch "$@" ;;
    leak) cmd_leak "$@" ;;
    mtu) cmd_mtu "$@" ;;
    *) usage ;;
esac
