// Copyright 2026 Supa Cudy contributors
// SPDX-License-Identifier: Apache-2.0
//
// Which DNS servers the router's dnsmasq asks: the provider's (automatic),
// servers typed by the user (manual), or DNS over HTTPS through
// https-dns-proxy (encrypted); rebind protection; and local host names
// (dnsmasq "domain" sections).

'use strict';

import { access } from 'fs';
import { INVALID, NOT_FOUND, uci, run, run_later, fail, ipv4_to_int } from 'supacudy.util';
import { CLEAR_CACHE_CMD } from 'supacudy.adguard';
import { apply_dns, apply_firewall } from 'supacudy.vpn';

const MODES = ['auto', 'manual', 'encrypted'];
const PROXY = '/etc/init.d/https-dns-proxy';
const PROXY_PORT = '5053';
// What the proxy adds to dnsmasq's servers: itself, and names that tell
// Firefox and iCloud Private Relay not to bypass the router's DNS.
const PROXY_SERVERS = [ `127.0.0.1#${PROXY_PORT}`, '/mask.icloud.com/', '/mask-h2.icloud.com/', '/use-application-dns.net/' ];
const SERVERS_MAX = 4;
const HOSTS_MAX = 128;
const HOSTNAME_RE = /^[A-Za-z0-9]([A-Za-z0-9-]{0,62})(\.[A-Za-z0-9]([A-Za-z0-9-]{0,62}))*$/;

// Addressed by IP: looking up a provider's name first takes a plain DNS
// query, which many VPN exits drop, and https-dns-proxy exits when it times
// out. The certificates cover these addresses. The first one is the default.
const DEFAULT_PROVIDER = 'alidns';
const PROVIDERS = {
	alidns: 'https://223.5.5.5/dns-query',
	cloudflare: 'https://1.1.1.1/dns-query',
	google: 'https://8.8.8.8/dns-query',
	quad9: 'https://9.9.9.9/dns-query',
	adguard: 'https://94.140.14.14/dns-query',
	dnspod: 'https://1.12.12.12/dns-query'
};
// Only custom addresses may have a name to look up.
const CUSTOM_BOOTSTRAP = '223.5.5.5,119.29.29.29';

function dnsmasq_section(cur) {
	let name = null;
	cur.foreach('dhcp', 'dnsmasq', (s) => {
		name ??= s['.name'];
	});
	return name;
}

function as_list(v) {
	return type(v) == 'array' ? v : (v ? [ v ] : []);
}

function hosts(cur) {
	const out = [];
	cur.foreach('dhcp', 'domain', (s) => {
		if (s.name && s.ip)
			push(out, { id: s['.name'], name: s.name, ip: s.ip });
	});
	return out;
}

function dns_get() {
	const cur = uci();
	const provider = cur.get('supacudy', 'dns', 'provider') ?? DEFAULT_PROVIDER;
	return {
		mode: cur.get('supacudy', 'dns', 'mode') ?? 'auto',
		servers: as_list(cur.get('supacudy', 'dns', 'server')),
		provider,
		url: cur.get('supacudy', 'dns', 'url') ?? '',
		providers: keys(PROVIDERS),
		encrypted_available: access(PROXY, 'x') ?? false,
		rebind_protection: cur.get('dhcp', dnsmasq_section(cur) ?? '', 'rebind_protection') != '0',
		hosts: hosts(cur)
	};
}


// Rebind protection drops answers that point public names at private
// addresses, which blocks attacks on the LAN from web pages.
function dns_rebind_set(req) {
	if (type(req.args.enabled) != 'bool')
		return req.error(INVALID);
	const cur = uci();
	const section = dnsmasq_section(cur);
	if (!section)
		return req.error(NOT_FOUND);
	cur.set('dhcp', section, 'rebind_protection', req.args.enabled ? '1' : '0');
	cur.commit('dhcp');
	run_later(`/etc/init.d/dnsmasq restart; ${CLEAR_CACHE_CMD}`, 1);
	return { applied: true };
}

function host_set(req) {
	const a = req.args;
	if (type(a.id) != 'string' || type(a.name) != 'string' || length(a.name) > 253 || !match(a.name, HOSTNAME_RE) ||
	    ipv4_to_int(a.ip) == null)
		return req.error(INVALID);
	const cur = uci();
	if (a.id != '' && cur.get('dhcp', a.id) != 'domain')
		return req.error(NOT_FOUND);
	for (let h in hosts(cur))
		if (h.id != a.id && lc(h.name) == lc(a.name))
			return fail('host_exists');
	if (a.id == '' && length(hosts(cur)) >= HOSTS_MAX)
		return fail('too_many_rules');
	const id = a.id != '' ? a.id : cur.add('dhcp', 'domain');
	cur.set('dhcp', id, 'name', a.name);
	cur.set('dhcp', id, 'ip', a.ip);
	cur.commit('dhcp');
	run_later(`/etc/init.d/dnsmasq reload; ${CLEAR_CACHE_CMD}`, 1);
	return { id };
}

function host_delete(req) {
	const id = req.args.id;
	if (type(id) != 'string')
		return req.error(INVALID);
	const cur = uci();
	if (cur.get('dhcp', id) != 'domain')
		return req.error(NOT_FOUND);
	cur.delete('dhcp', id);
	cur.commit('dhcp');
	run_later(`/etc/init.d/dnsmasq reload; ${CLEAR_CACHE_CMD}`, 1);
	return { deleted: true };
}

// Remove exactly the servers we added, keeping any the user set elsewhere.
function drop_our_servers(cur, section) {
	const ours = as_list(cur.get('supacudy', 'dns', 'server'));
	// The proxy leaves its own entries behind when it had no servers of the
	// user's to put back, or takes them for the user's when it restarts.
	cur.delete('dhcp', section, 'doh_server');
	const kept = filter(as_list(cur.get('dhcp', section, 'server')), (s) => !(s in ours) && !(s in PROXY_SERVERS));
	if (length(kept))
		cur.set('dhcp', section, 'server', kept);
	else
		cur.delete('dhcp', section, 'server');
	if (cur.get('supacudy', 'dns', 'mode') == 'manual')
		cur.delete('dhcp', section, 'noresolv');
}

function clear_proxy(cur) {
	cur.foreach('https-dns-proxy', 'https-dns-proxy', (s) => {
		cur.delete('https-dns-proxy', s['.name']);
	});
}

function valid_url(url) {
	return type(url) == 'string' && length(url) <= 256 && match(url, /^https:\/\/[A-Za-z0-9.-]+(:\d+)?\/[!-~]*$/) != null;
}

function dns_set(req) {
	const a = req.args;
	if (!(a.mode in MODES) || type(a.servers) != 'array' || length(a.servers) > SERVERS_MAX ||
	    type(a.provider) != 'string' || type(a.url) != 'string')
		return req.error(INVALID);
	for (let s in a.servers)
		if (ipv4_to_int(s) == null)
			return req.error(INVALID);
	if (a.mode == 'manual' && !length(a.servers))
		return req.error(INVALID);
	if (a.mode == 'encrypted') {
		if (!access(PROXY, 'x'))
			return fail('encrypted_unavailable');
		if (a.provider != 'custom' && !PROVIDERS[a.provider])
			return req.error(INVALID);
		if (a.provider == 'custom' && !valid_url(a.url))
			return fail('doh_url_invalid');
	}

	// The proxy edits dnsmasq's config itself when it starts and restores it
	// when it stops, so stop it before touching that config. Its triggers may
	// still start it afterwards, e.g. when the VPN has just gone down; without
	// instances and with "-" that leaves dnsmasq alone.
	if (access(PROXY, 'x')) {
		const proxy = uci();
		clear_proxy(proxy);
		proxy.set('https-dns-proxy', 'config', 'dnsmasq_config_update', '-');
		proxy.commit('https-dns-proxy');
		run(`${PROXY} stop; ${PROXY} disable`);
	}

	const cur = uci();
	const section = dnsmasq_section(cur);
	if (!section)
		return req.error(NOT_FOUND);
	if (!cur.get('supacudy', 'dns'))
		cur.set('supacudy', 'dns', 'dns');
	drop_our_servers(cur, section);

	cur.set('supacudy', 'dns', 'mode', a.mode);
	// The servers the VPN brings, and the kill switch's rule for them, depend
	// on the mode. Before the manual servers, which may be the same ones.
	const vpn = !!cur.get('supacudy', 'vpn', 'active');
	if (vpn) {
		apply_dns(cur);
		apply_firewall(cur);
		cur.commit('firewall');
	}
	cur.delete('supacudy', 'dns', 'server');
	if (a.mode == 'manual') {
		cur.set('supacudy', 'dns', 'server', a.servers);
		cur.set('dhcp', section, 'server', [ ...as_list(cur.get('dhcp', section, 'server')), ...a.servers ]);
		cur.set('dhcp', section, 'noresolv', '1');
	}
	if (a.mode == 'encrypted') {
		cur.set('supacudy', 'dns', 'provider', a.provider);
		cur.set('supacudy', 'dns', 'url', a.provider == 'custom' ? a.url : '');
		clear_proxy(cur);
		cur.set('https-dns-proxy', 'config', 'dnsmasq_config_update', '*');
		const name = cur.add('https-dns-proxy', 'https-dns-proxy');
		cur.set('https-dns-proxy', name, 'resolver_url', a.provider == 'custom' ? a.url : PROVIDERS[a.provider]);
		if (a.provider == 'custom')
			cur.set('https-dns-proxy', name, 'bootstrap_dns', CUSTOM_BOOTSTRAP);
		cur.set('https-dns-proxy', name, 'listen_port', PROXY_PORT);
		cur.commit('https-dns-proxy');
	}
	cur.commit('dhcp');
	cur.commit('supacudy');
	const restart = a.mode == 'encrypted' ? `${PROXY} enable; ${PROXY} restart` : '/etc/init.d/dnsmasq restart';
	run_later(`${restart}; ${vpn ? '/etc/init.d/firewall reload; ' : ''}${CLEAR_CACHE_CMD}`, 1);
	return { applied: true };
}

// For uci-defaults: settings saved by versions that addressed the providers
// by name and did not keep the VPN's settings in step with the DNS mode.
function upgrade() {
	const cur = uci();
	if (cur.get('supacudy', 'dns', 'mode') != 'encrypted')
		return;
	const url = PROVIDERS[cur.get('supacudy', 'dns', 'provider') ?? DEFAULT_PROVIDER];
	if (url)
		cur.foreach('https-dns-proxy', 'https-dns-proxy', (s) => {
			cur.set('https-dns-proxy', s['.name'], 'resolver_url', url);
			cur.delete('https-dns-proxy', s['.name'], 'bootstrap_dns');
		});
	cur.commit('https-dns-proxy');
	if (cur.get('supacudy', 'vpn', 'active')) {
		apply_dns(cur);
		apply_firewall(cur);
		for (let c in [ 'dhcp', 'firewall', 'supacudy' ])
			cur.commit(c);
	}
}

const methods = {
	dns_get: { call: dns_get },
	dns_set: { args: { mode: '', servers: [], provider: '', url: '' }, call: dns_set },
	dns_rebind_set: { args: { enabled: false }, call: dns_rebind_set },
	host_set: { args: { id: '', name: '', ip: '' }, call: host_set },
	host_delete: { args: { id: '' }, call: host_delete }
};

export { methods, upgrade };
