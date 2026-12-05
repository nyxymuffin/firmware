#!/bin/bash
# Kernel-level emulation of the MACsec group data path (Phase 0 T2/T3/T6
# without MKA). Three node namespaces join a switch namespace by veth; in
# each node, bat0 is a port of br-ahwlan exactly as on a radio. Static
# SAKs from /dev/urandom stand in for the MKA-distributed key.
# Run as root. Cleans up everything it creates.
set -u
NODES="a b c"
SW=gkt-sw
PASS=0 FAIL=0

ok()   { echo "PASS  $*"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL + 1)); }
in_ns() { local n=$1; shift; ip netns exec "gkt-$n" "$@"; }
hexkey() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

cleanup() {
    for n in $NODES sw; do ip netns del "gkt-$n" 2>/dev/null; done
}
trap cleanup EXIT
cleanup

modprobe macsec && modprobe 8021q && modprobe bridge || { echo "modules missing"; exit 2; }

ip netns add $SW
ip -n $SW link add mesh type bridge
ip -n $SW link set mesh up

i=0
for n in $NODES; do
    i=$((i + 1))
    ip netns add "gkt-$n"
    ip link add "sw-$n" netns $SW type veth peer name bat0 netns "gkt-$n"
    ip -n $SW link set "sw-$n" master mesh up
    in_ns $n ip link set lo up
    in_ns $n ip link set bat0 address "02:00:00:00:00:0$i"
    in_ns $n ip link add br-ahwlan type bridge
    in_ns $n ip link set bat0 master br-ahwlan up
    in_ns $n ip link set br-ahwlan up
    in_ns $n ip addr add "10.41.0.$i/16" dev br-ahwlan
done

# --- the bug: MACsec straight on a bridged bat0 -------------------------
if in_ns a ip link add link bat0 name direct type macsec port 1 2>/tmp/gkt-err; then
    bad "MACsec on bridged bat0 was accepted (expected EBUSY)"
    in_ns a ip link del direct
else
    grep -qi busy /tmp/gkt-err && ok "MACsec on bridged bat0 refused: $(cat /tmp/gkt-err)" \
        || bad "MACsec on bat0 failed for another reason: $(cat /tmp/gkt-err)"
fi

# --- group setup: VLAN 3000+g, macsec-grpg on it, br-grpg -----------------
# group <g> <key> <node:host>...
group() {
    local g=$1 key=$2; shift 2
    local vid=$((3000 + g)) members="$*" spec n host mac peer
    for spec in $members; do
        n=${spec%%:*} host=${spec##*:}
        in_ns $n ip link add link bat0 name "bat0.$vid" type vlan id $vid
        in_ns $n ip link set "bat0.$vid" up
        in_ns $n ip link add link "bat0.$vid" name "macsec-grp$g" type macsec \
            port $g cipher gcm-aes-128 encrypt on || { bad "group $g: macsec on bat0.$vid ($n)"; return; }
        in_ns $n ip macsec add "macsec-grp$g" tx sa 0 pn 1 on key 01 "$key"
        in_ns $n ip link add "br-grp$g" type bridge
        in_ns $n ip link set "macsec-grp$g" master "br-grp$g" up
        in_ns $n ip link set "br-grp$g" up
        in_ns $n ip addr add "10.$((200 + g)).0.$host/16" dev "br-grp$g"
    done
    for spec in $members; do
        n=${spec%%:*}
        for peer in $members; do
            [ "$peer" = "$spec" ] && continue
            mac=$(in_ns ${peer%%:*} cat "/sys/class/net/bat0.$vid/address")
            in_ns $n ip macsec add "macsec-grp$g" rx port $g address "$mac"
            in_ns $n ip macsec add "macsec-grp$g" rx port $g address "$mac" sa 0 pn 1 on key 01 "$key"
        done
    done
    ok "group $g: VLAN bat0.$vid + macsec-grp$g + br-grp$g created on: $members"
}

K1=$(hexkey); K2=$(hexkey)
group 1 "$K1" a:1 b:2 c:3
group 2 "$K2" a:1 c:3

# --- checks -------------------------------------------------------------
in_ns a ping -c 2 -W 2 10.41.0.2 >/dev/null && ok "mesh bridge br-ahwlan still works with group VLANs on bat0" \
    || bad "mesh bridge traffic broken"

in_ns a ping -c 2 -W 2 10.201.0.2 >/dev/null && ok "T2/T1 data path: a -> b over group 1" || bad "a -> b over group 1"
in_ns a ping -c 2 -W 2 10.201.0.3 >/dev/null && ok "a -> c over group 1" || bad "a -> c over group 1"

# T2: on the 'air' (switch port toward a) only MACsec frames, no cleartext group IP.
ip netns exec $SW timeout 6 tcpdump -n -i sw-a -w /tmp/gkt.pcap 2>/dev/null &
sleep 1
in_ns b ping -c 3 -W 2 10.201.0.1 >/dev/null
sleep 2; wait
macsec=$(tcpdump -n -r /tmp/gkt.pcap 'vlan 3001 and ether proto 0x88e5' 2>/dev/null | wc -l)
clear=$(tcpdump -n -r /tmp/gkt.pcap 'vlan and net 10.201.0.0/16' 2>/dev/null | wc -l)
clear2=$(tcpdump -n -r /tmp/gkt.pcap 'net 10.201.0.0/16' 2>/dev/null | wc -l)
[ "$macsec" -gt 0 ] && [ "$clear" -eq 0 ] && [ "$clear2" -eq 0 ] \
    && ok "T2 encrypted on the wire: $macsec MACsec frames in VLAN 3001, 0 cleartext 10.201 frames" \
    || bad "T2: macsec=$macsec cleartext_vlan=$clear cleartext=$clear2"

# T3: broadcast inside the group reaches both other members.
in_ns b sysctl -qw net.ipv4.icmp_echo_ignore_broadcasts=0
in_ns c sysctl -qw net.ipv4.icmp_echo_ignore_broadcasts=0
replies=$(in_ns a ping -b -c 3 -W 2 10.201.255.255 2>/dev/null | grep -o 'from 10.201.0.[0-9]*' | sort -u | wc -l)
[ "$replies" -ge 2 ] && ok "T3 broadcast in group 1 answered by $replies members" || bad "T3 broadcast replies=$replies"

# T6: group 2 on a and c only; b has no device and cannot read or reach it.
in_ns a ping -c 2 -W 2 10.202.0.3 >/dev/null && ok "T6 a -> c over group 2" || bad "T6 a -> c over group 2"
in_ns b ip link show macsec-grp2 >/dev/null 2>&1 && bad "T6 b has a group 2 device" || ok "T6 b has no group 2 device"

# b joins VLAN 3002 with a WRONG key: frames arrive but fail to decrypt.
in_ns b ip link add link bat0 name bat0.3002 type vlan id 3002
in_ns b ip link set bat0.3002 up
in_ns b ip link add link bat0.3002 name macsec-grp2 type macsec port 2 cipher gcm-aes-128 encrypt on
in_ns b ip macsec add macsec-grp2 tx sa 0 pn 1 on key 01 "$(hexkey)"
for peer in a c; do
    mac=$(in_ns $peer cat /sys/class/net/bat0.3002/address)
    in_ns b ip macsec add macsec-grp2 rx port 2 address "$mac"
    in_ns b ip macsec add macsec-grp2 rx port 2 address "$mac" sa 0 pn 1 on key 01 "$(hexkey)"
done
in_ns b ip link set macsec-grp2 up
in_ns b ip addr add 10.202.0.2/16 dev macsec-grp2
in_ns b ping -c 2 -W 2 10.202.0.1 >/dev/null && bad "T6 wrong key reached group 2" || ok "T6 wrong key cannot reach group 2"
in_ns a ping -c 2 -W 2 10.202.0.3 >/dev/null && ok "T6 group 2 unaffected by the intruder" || bad "T6 group 2 broken by intruder"
inv=$(in_ns b ip -s macsec show macsec-grp2 | awk '/InPktsNotValid|InPktsBadTag|InPktsNoSA|InPktsNotUsingSA/ {getline; print; exit}')
echo "INFO  intruder rx error counters (InPktsNotValid ... row): $inv"

# T7-ish: MTUs.
echo "INFO  MTU bat0=$(in_ns a cat /sys/class/net/bat0/mtu) bat0.3001=$(in_ns a cat /sys/class/net/bat0.3001/mtu) macsec-grp1=$(in_ns a cat /sys/class/net/macsec-grp1/mtu) br-grp1=$(in_ns a cat /sys/class/net/br-grp1/mtu)"
in_ns a ping -c 1 -W 2 -M do -s 1440 10.201.0.2 >/dev/null && ok "T7 1440-byte DF ping over group 1 (1468 IP MTU)" || bad "T7 1440-byte DF ping"

echo "RESULT pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
