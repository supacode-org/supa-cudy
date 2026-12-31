#!/usr/bin/env bash
# Copyright 2026 Supa Cudy contributors
# SPDX-License-Identifier: Apache-2.0
#
# Upgrade tests: boot the emulator image of older releases, configure them,
# upgrade to the current image with "keep settings" the way the UI does, and
# check that the settings are still there and work.
#
#   tests/upgrade/run.sh          from the releases versions.sh picks
#   tests/upgrade/run.sh TAG...   from these
#
# Needs the current image (scripts/emulator.sh image). Each older release is
# built from its tag the first time, which takes several minutes.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=tests/emulator/lib.sh
. "$HERE/../emulator/lib.sh"
. "$ROOT/config/openwrt.env"

NEW_IMAGE="$ROOT/out/images/emulator/openwrt-${OPENWRT_VERSION}-supacudy-armsr-armv8-generic-ext4-combined-efi.img.gz"
NEW_VERSION="$(sed -n 's/^PKG_VERSION:=//p' "$ROOT/packages/supacudy-base/Makefile")"
# The first release whose firmware keeps /etc/supacudy by itself.
KEEPS_FILES=0.5.2
PASSWORD=upgrade-test
LAPTOP="ip netns exec laptop"

keeps_files() {
	[ "$(printf '%s\n' "$KEEPS_FILES" "${1#v}" | sort -V | head -n 1)" = "$KEEPS_FILES" ]
}

configure() {
	vm 'cat > /tmp/ovpn-add.uc' < "$HERE/../emulator/ovpn-add.uc"
	check "an OpenVPN profile with a login is saved" \
		"ucode /tmp/ovpn-add.uc > /etc/config/.ovpn-id && id=\$(cat /etc/config/.ovpn-id) &&
		 ubus call supacudy vpn_ovpn_set \"{\\\"id\\\":\\\"\$id\\\",\\\"name\\\":\\\"Office\\\",\\\"config\\\":\\\"\\\",\\\"username\\\":\\\"alice\\\",\\\"password\\\":\\\"s3cret\\\"}\" | grep -q '\"id\"'"
	check "a WireGuard profile is saved" \
		"ubus call supacudy vpn_profile_set '{\"id\":\"\",\"name\":\"Home\",\"private_key\":\"oGwIsQXePkq1NIVJdElbnzYDLLHMwFq5A+5Ilruz11s=\",\"public_key\":\"qrYCfRcXMOaEA2xznhSAKdDiPRWAHe6VeBTg4Jqawzg=\",\"preshared_key\":\"\",\"addresses\":[\"10.250.30.2/32\"],\"dns\":[],\"endpoint_host\":\"10.250.10.2\",\"endpoint_port\":51820,\"allowed_ips\":[\"0.0.0.0/0\"],\"keepalive\":25,\"mtu\":0}' | grep -q '\"id\"'"
	check "the kill switch is turned on" \
		"ubus call supacudy vpn_options '{\"kill_switch\":true,\"allow_lan\":false,\"route_mode\":\"all\",\"devices\":[],\"destinations\":[]}' | grep -q applied"
	check "a local host name is added" \
		"ubus call supacudy host_set '{\"id\":\"\",\"name\":\"nas.home\",\"ip\":\"192.168.200.50\"}' | grep -q '\"id\"'"
	check "encrypted DNS is chosen" \
		"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"cloudflare\",\"url\":\"\"}' | grep -q applied"
	eventually "encrypted DNS is in use" "pgrep -f '[h]ttps-dns-proxy -r' && ! pgrep -f '[c]lear_cache()'"
	check "the VPN is connected" "ubus call supacudy vpn_connect \"{\\\"id\\\":\\\"\$(cat /etc/config/.ovpn-id)\\\"}\" | grep -q applied"
	eventually "LAN devices are online through it" "$LAPTOP ping -c1 -W2 10.250.31.1"
	check "the admin password is changed" "printf '$PASSWORD\n$PASSWORD\n' | passwd root"
}

upgrade() {
	vm 'cat > /tmp/firmware.bin' < "$NEW_IMAGE"
	check "the new firmware is accepted" "ubus call supacudy firmware_check | grep -q '\"valid\": true'"
	check "the upgrade that keeps settings starts" \
		"ubus call supacudy firmware_upgrade '{\"keep_settings\":true}' | grep -q upgrading"
	eventually "the router comes back with $NEW_VERSION" "grep -q '^$NEW_VERSION-' /etc/supacudy_version"
	eventually "its services are up" "ubus call supacudy info && $LAPTOP ping -c1 -W2 192.168.200.1"
}

verify_settings() {
	check "the kill switch is still on and the same profile in use" \
		"[ \"\$(uci get supacudy.vpn.kill_switch)\" = 1 ] && [ \"\$(uci get supacudy.vpn.active)\" = \"\$(cat /etc/config/.ovpn-id)\" ]"
	check "the WireGuard profile kept its key" \
		"uci show supacudy | grep -q \"private_key='oGwIsQXePkq1NIVJdElbnzYDLLHMwFq5A+5Ilruz11s='\""
	check "encrypted DNS kept its provider, now reached by address" \
		"[ \"\$(uci get supacudy.dns.mode) \$(uci get supacudy.dns.provider)\" = 'encrypted cloudflare' ] &&
		 [ \"\$(uci get https-dns-proxy.@https-dns-proxy[0].resolver_url)\" = https://1.1.1.1/dns-query ]"
	eventually "dnsmasq asks only the encrypted DNS proxy" \
		"pgrep -f '[h]ttps-dns-proxy -r https://1.1.1.1/' && grep -q '^server=127.0.0.1#5053$' /var/etc/dnsmasq.conf.* && grep -q '^no-resolv$' /var/etc/dnsmasq.conf.*"
	eventually "the local host name resolves" "$LAPTOP nslookup nas.home 192.168.200.1 | grep -q 'Address: 192.168.200.50'"
	local reply
	reply="$(curl -s --max-time 20 "http://127.0.0.1:$EMU_HTTP_PORT/cgi-bin/supacudy-login" -H 'Content-Type: application/json' -d "{\"password\":\"$PASSWORD\"}")"
	if echo "$reply" | grep -q ubus_rpc_session; then ok "the admin password still logs in"; else not_ok "the admin password still logs in"; fi
}

verify_vpn_works() {
	check "the OpenVPN file and login are still there" \
		"d=/etc/supacudy/ovpn/\$(cat /etc/config/.ovpn-id); grep -q '^remote' \$d.ovpn && [ \"\$(cat \$d.auth)\" = \"\$(printf 'alice\ns3cret')\" ] &&
		 ! ubus call supacudy vpn_get | grep -q '\"config_missing\": true'"
	eventually "the VPN connects and LAN devices are online through it" \
		"ubus call supacudy vpn_get | jsonfilter -e @.status.connected | grep -q true && $LAPTOP ping -c1 -W2 10.250.31.1"
}

verify_loss_is_reported() {
	check "the profile says its file is missing" "ubus call supacudy vpn_get | grep -q '\"config_missing\": true'"
	check "the kill switch holds devices back" "! $LAPTOP ping -c1 -W2 10.250.2.2"
	check "disconnecting is accepted" "ubus call supacudy vpn_disconnect | grep -q applied"
	eventually "devices are online again" "$LAPTOP ping -c1 -W2 10.250.2.2"
	check "connecting without the file is refused" \
		"ubus call supacudy vpn_connect \"{\\\"id\\\":\\\"\$(cat /etc/config/.ovpn-id)\\\"}\" | grep -q ovpn_missing"
}

# keep: the settings survive. lost: an old firmware is upgraded without
# telling it to keep the OpenVPN files first.
run_upgrade() {
	local tag="$1" mode="$2"
	EMU_IMAGE="$ROOT/out/upgrade/$tag.img.gz"
	export EMU_IMAGE
	"$EMU" stop >/dev/null
	"$EMU" start --fresh
	trap '"$EMU" stop >/dev/null' EXIT
	eventually "$tag is running" "grep -q '^${tag#v}-' /etc/supacudy_version && $LAPTOP ping -c1 -W2 10.250.2.2"
	configure
	if [ "$mode" = keep ] && ! keeps_files "$tag"; then
		check "the old firmware is told to keep the OpenVPN files" "echo /etc/supacudy/ >> /etc/sysupgrade.conf"
	fi
	check "the profile's id is noted for later" "echo /etc/config/.ovpn-id >> /etc/sysupgrade.conf"
	upgrade
	verify_settings
	if [ "$mode" = keep ]; then verify_vpn_works; else verify_loss_is_reported; fi
	[ "$FAILED" = 0 ]
}

TAGS=("$@")
if [ $# = 0 ]; then
	while IFS= read -r tag; do TAGS+=("$tag"); done < <("$HERE/versions.sh")
fi
[ "${#TAGS[@]}" -gt 0 ] || { echo "No older release found; fetch the tags (git fetch --tags)." >&2; exit 1; }
[ -f "$NEW_IMAGE" ] || { echo "No emulator image. Run: scripts/emulator.sh build" >&2; exit 1; }

RUNS=()
LOST_TESTED=""
for tag in "${TAGS[@]}"; do
	"$HERE/old-image.sh" "$tag"
	RUNS+=("$tag keep")
	if [ -z "$LOST_TESTED" ] && ! keeps_files "$tag"; then
		RUNS+=("$tag lost")
		LOST_TESTED=1
	fi
done

STATUS="$(mktemp -d)"
trap 'rm -rf "$STATUS"' EXIT
n=0
for spec in "${RUNS[@]}"; do
	read -r tag mode <<< "$spec"
	(
		export EMU_STATE="$ROOT/out/upgrade/vm-$tag-$mode"
		export EMU_HTTP_PORT=$((18700 + n)) EMU_SSH_PORT=$((12700 + n)) EMU_ADGUARD_PORT=$((13700 + n))
		if (run_upgrade "$tag" "$mode") 2>&1 | while IFS= read -r line; do printf '[%s %s] %s\n' "$tag" "$mode" "$line"; done; then
			touch "$STATUS/$tag-$mode"
		fi
		rm -rf "$EMU_STATE"
	) &
	n=$((n + 1))
done
wait

if [ "$(find "$STATUS" -type f | wc -l)" -eq "${#RUNS[@]}" ]; then
	echo "upgrade tests: PASS (${RUNS[*]})"
else
	echo "upgrade tests: FAIL" >&2
	exit 1
fi
