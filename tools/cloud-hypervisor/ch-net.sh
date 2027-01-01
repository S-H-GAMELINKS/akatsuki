#!/bin/sh
# Sets up the Cloud Hypervisor network as root, then runs a command with the host user's uid (docs/spec.md §12.11)
#
#   sh ch-net.sh UID GID GROUPS -- COMMAND...      (GROUPS is a comma-separated list of supplementary group IDs; empty if none)
#
# exe/akatsuki (lib/akatsuki/launcher.rb) calls it as root as the entry point of the builder image container when VMM=ch (--cap-add NET_ADMIN, --device /dev/net/tun,
# --sysctl net.ipv4.ip_forward=1; --privileged is not needed). It creates:
#   - a tap (akatsuki0, 192.168.249.1/24), owned by UID, which Cloud Hypervisor (given CAP_NET_ADMIN) opens
#     with the host user's uid
#   - dnsmasq (DHCP giving the VM 192.168.249.10, and DNS; DNS queries go to the container's resolv.conf)
#   - outbound NAT (NTP, DNS, outbound HTTPS, database servers). Forwards the container's port 8080 to the VM's port 3000
#     (tests connect to the VM's port 3000 directly; the forward is for reaching it from the host with docker run -p)
# These exist only in the container's network namespace. After creating them, drop root privileges and run COMMAND as UID
# (so created files are owned by the host user, as with docker run -u)
set -eu
uid=${1:?usage: ch-net.sh UID GID GROUPS -- COMMAND...}
gid=${2:?}
groups=${3-}
shift 3
[ "${1-}" = "--" ] && shift

TAP=akatsuki0
HOST_IP=192.168.249.1
VM_IP=192.168.249.10

ip tuntap add dev "$TAP" mode tap user "$uid" group "$gid"
ip addr add "$HOST_IP/24" dev "$TAP"
ip link set "$TAP" up
iptables -t nat -A POSTROUTING -s 192.168.249.0/24 ! -o "$TAP" -j MASQUERADE
iptables -t nat -A PREROUTING ! -i "$TAP" -p tcp --dport 8080 -j DNAT --to-destination "$VM_IP:3000"
# Run in the background (until the container exits; docker run --init cleans up). Also log DHCP exchanges (--log-dhcp),
# and make the log readable by the host user's uid (printed when a test fails). If dnsmasq opens a log file itself,
# it changes the owner and permissions (nobody, 660), so have it write to stderr (--log-facility=-) and append to a
# file created by root
: > /tmp/akatsuki-dnsmasq.log
chmod 644 /tmp/akatsuki-dnsmasq.log
dnsmasq --keep-in-foreground --interface="$TAP" --bind-interfaces --except-interface=lo \
    --dhcp-range="$VM_IP,$VM_IP,12h" --log-dhcp --log-facility=- 2>> /tmp/akatsuki-dnsmasq.log &

if [ -n "$groups" ]; then
    exec setpriv --reuid="$uid" --regid="$gid" --groups="$groups" -- "$@"
fi
exec setpriv --reuid="$uid" --regid="$gid" --clear-groups -- "$@"
