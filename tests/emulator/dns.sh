#!/usr/bin/env bash
# Copyright 2026 Supa Cudy contributors
# SPDX-License-Identifier: Apache-2.0
#
# Emulator tests for DNS modes. They check what dnsmasq and https-dns-proxy
# are told to do, not real lookups, so they work without internet access.
# Sourced by run.sh.

AUTO='{"mode":"auto","servers":[],"provider":"","url":""}'
DNSMASQ_CONF="/var/etc/dnsmasq.conf.*"
# Clearing AdGuard Home's cache is the last step of applying a change; the
# next change must not overlap with the services still restarting.
DNS_SETTLED="! pgrep -f '[c]lear_cache()'"

check "encrypted DNS is installed but off after first boot" \
	"[ -x /etc/init.d/https-dns-proxy ] && ! ls /etc/rc.d | grep -q https-dns-proxy && ! pgrep https-dns-proxy"
check "a server set outside the UI is kept" \
	"uci add_list dhcp.@dnsmasq[0].server=/corp.example/10.0.0.53 && uci commit dhcp"
check "manual DNS servers are accepted" \
	"ubus call supacudy dns_set '{\"mode\":\"manual\",\"servers\":[\"9.9.9.9\",\"1.1.1.1\"],\"provider\":\"\",\"url\":\"\"}' | grep -q applied"
eventually "dnsmasq only asks the manual servers" \
	"grep -q '^server=9.9.9.9$' $DNSMASQ_CONF && grep -q '^server=1.1.1.1$' $DNSMASQ_CONF &&
	 grep -q '^no-resolv$' $DNSMASQ_CONF && grep -q 'server=/corp.example/10.0.0.53' $DNSMASQ_CONF"
check "a malformed server is rejected as invalid" \
	"! ubus call supacudy dns_set '{\"mode\":\"manual\",\"servers\":[\"dns.example\"],\"provider\":\"\",\"url\":\"\"}'"
check "manual mode without servers is rejected as invalid" \
	"! ubus call supacudy dns_set '{\"mode\":\"manual\",\"servers\":[],\"provider\":\"\",\"url\":\"\"}'"
check "a plain-HTTP DoH address is refused" \
	"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"custom\",\"url\":\"http://dns.example/q\"}' | grep -q doh_url_invalid"

check "AliDNS by address is the default encrypted DNS provider" \
	"ubus call supacudy dns_get | jsonfilter -e @.provider | grep -qx alidns && ubus call supacudy dns_get | jsonfilter -e '@.providers[0]' | grep -qx alidns"
check "encrypted DNS with the default provider is accepted" \
	"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"alidns\",\"url\":\"\"}' | grep -q applied"
eventually "the proxy asks 223.5.5.5 over HTTPS" "uci show https-dns-proxy | grep -q \"resolver_url='https://223.5.5.5/dns-query'\""
# Looking up a provider's own name takes a plain DNS query, which VPN exits
# often block; the proxy also exits when that query times out.
for provider in cloudflare google quad9 adguard dnspod alidns; do
	check "$provider is reached by address, without a DNS lookup first" \
		"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"$provider\",\"url\":\"\"}' | grep -q applied &&
		 uci get https-dns-proxy.@https-dns-proxy[0].resolver_url | grep -Eq '^https://[0-9.]+/dns-query$'"
	eventually "$provider is fully applied" "$DNS_SETTLED"
done
check "a custom provider given by name keeps servers to look it up" \
	"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"custom\",\"url\":\"https://dns.example/dns-query\"}' | grep -q applied &&
	 uci get https-dns-proxy.@https-dns-proxy[0].bootstrap_dns | grep -q 223.5.5.5"
eventually "the custom provider is fully applied" "$DNS_SETTLED"
check "an upgrade moves a provider saved by name to its address" \
	"uci set supacudy.dns.provider=quad9 && uci commit supacudy &&
	 uci set https-dns-proxy.@https-dns-proxy[0].resolver_url=https://dns.quad9.net/dns-query && uci commit https-dns-proxy &&
	 ucode -e \"import { upgrade } from 'supacudy.dns'; upgrade();\" &&
	 [ \"\$(uci get https-dns-proxy.@https-dns-proxy[0].resolver_url)\" = https://9.9.9.9/dns-query ]"
check "encrypted DNS is accepted" \
	"ubus call supacudy dns_set '{\"mode\":\"encrypted\",\"servers\":[],\"provider\":\"quad9\",\"url\":\"\"}' | grep -q applied"
eventually "the proxy runs the chosen provider and dnsmasq forwards to it" \
	"pgrep -f '[h]ttps-dns-proxy.*https://9.9.9.9/dns-query' && grep -q '^server=127.0.0.1#5053$' $DNSMASQ_CONF &&
	 ! grep -q '^server=9.9.9.9$' $DNSMASQ_CONF && [ \"\$(uci show https-dns-proxy | grep -c resolver_url)\" = 1 ]"
check "the proxy starts again after a reboot" "ls /etc/rc.d | grep -q https-dns-proxy"

check "automatic DNS is restored" "ubus call supacudy dns_set '$AUTO' | grep -q applied"
eventually "the proxy stops and dnsmasq uses the network's servers again" \
	"! pgrep https-dns-proxy && ! ls /etc/rc.d | grep -q https-dns-proxy &&
	 ! grep -q '^no-resolv$' $DNSMASQ_CONF && ! grep -q '127.0.0.1#5053' $DNSMASQ_CONF &&
	 ! uci show dhcp | grep -q '127.0.0.1#5053\|mask.icloud.com' &&
	 grep -q 'server=/corp.example/10.0.0.53' $DNSMASQ_CONF"
# As its interface trigger does when an uplink or the VPN goes down.
check "the proxy does not take over again when something restarts it" \
	"/etc/init.d/https-dns-proxy reload; sleep 3; ! pgrep -f '[h]ttps-dns-proxy -r' &&
	 ! uci show dhcp | grep -q '#5053\|doh_\|noresolv' && ! grep -q '^no-resolv$' $DNSMASQ_CONF"
check "the outside server is cleaned up" \
	"uci del_list dhcp.@dnsmasq[0].server=/corp.example/10.0.0.53 && uci commit dhcp && /etc/init.d/dnsmasq restart"

# Answered inside the VM: a proxy on the host may invent an address for any name.
check "names under .home do not exist upstream" \
	"uci add_list dhcp.@dnsmasq[0].server=/home/ && uci commit dhcp && /etc/init.d/dnsmasq restart"
# Until AdGuard Home has answered "no such name", which it then caches.
eventually "a device looks the name up before it exists" \
	"ip netns exec laptop nslookup nas.home 192.168.200.1 2>&1 | grep -q NXDOMAIN"
check "a local host name is added" \
	"ubus call supacudy host_set '{\"id\":\"\",\"name\":\"nas.home\",\"ip\":\"192.168.200.50\"}' | jsonfilter -e @.id > /tmp/host-id"
# AdGuard Home must not keep answering from its cache that the name does
# not exist; a cache entry would outlast this wait.
resolved=0
for _ in $(seq 8); do
	if vm "ip netns exec laptop nslookup nas.home 192.168.200.1 | grep -q 'Address: 192.168.200.50'" >/dev/null 2>&1; then
		resolved=1
		break
	fi
	sleep 2
done
if [ "$resolved" = 1 ]; then ok "LAN devices resolve it through the router at once"; else not_ok "LAN devices resolve it through the router at once"; fi
check "a duplicate name is refused" \
	"ubus call supacudy host_set '{\"id\":\"\",\"name\":\"NAS.home\",\"ip\":\"192.168.200.51\"}' | grep -q host_exists"
check "a malformed name is rejected as invalid" \
	"! ubus call supacudy host_set '{\"id\":\"\",\"name\":\"bad name\",\"ip\":\"192.168.200.51\"}'"
check "the host name is deleted" \
	"ubus call supacudy host_delete \"{\\\"id\\\":\\\"\$(cat /tmp/host-id)\\\"}\" | grep -q deleted && ! uci show dhcp | grep -q nas.home"
check "names under .home go upstream again" \
	"uci del_list dhcp.@dnsmasq[0].server=/home/ && uci commit dhcp"
check "rebind protection can be turned off and on" "
	ubus call supacudy dns_rebind_set '{\"enabled\":false}' | grep -q applied && [ \"\$(uci get dhcp.@dnsmasq[0].rebind_protection)\" = 0 ] &&
	ubus call supacudy dns_rebind_set '{\"enabled\":true}' | grep -q applied && [ \"\$(uci get dhcp.@dnsmasq[0].rebind_protection)\" = 1 ]"
eventually "dnsmasq stops rebind protection only while it is off" "grep -q '^stop-dns-rebind$' /var/etc/dnsmasq.conf.*"
