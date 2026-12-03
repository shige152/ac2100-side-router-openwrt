#!/usr/bin/ucode

'use strict';

import { cursor } from 'uci';
import { access, popen, unlink, writefile } from 'fs';

function fail(msg) {
	warn(msg + '\n');
	exit(1);
}

function sh_quote(s) {
	return "'" + replace(sprintf('%s', s), "'", "'\\''") + "'";
}

function uci_bool(val, defval) {
	if (val == null || val == '') {
		return defval;
	}
	return val == '1' || val == 'true' || val == 'yes';
}

function uci_int(val, defval) {
	if (val == null || val == '') {
		return defval;
	}
	const s = trim(sprintf('%s', val));
	if (!match(s, /^-?[0-9]+$/)) {
		return defval;
	}
	const n = int(s);
	return (n == null || n != n) ? defval : n;
}

function sanitize_id(name, fallback) {
	let s = replace(sprintf('%s', name ?? ''), /[^A-Za-z0-9_-]+/g, '_');
	s = replace(s, /^_+|_+$/g, '');
	return length(s) > 0 ? s : fallback;
}

function parse_args(argv) {
	const opts = {
		config_dir: null,
		output: null,
		json_only: false,
	};
	for (let i = 0; i < length(argv); i++) {
		const arg = argv[i];
		if (arg == '--config-dir') {
			if (i + 1 >= length(argv)) {
				fail('ERROR: --config-dir requires a directory argument');
			}
			opts.config_dir = argv[++i];
		} else if (arg == '--output') {
			if (i + 1 >= length(argv)) {
				fail('ERROR: --output requires a file path argument');
			}
			opts.output = argv[++i];
		} else if (arg == '--json-only') {
			opts.json_only = true;
		} else {
			fail(`ERROR: Unknown argument: ${arg}`);
		}
	}
	return opts;
}

function parse_yaml_node(raw_yaml, idx, sec_name) {
	const tmp_file = `/tmp/ac2100-selfhost-${idx}.yaml`;
	if (!writefile(tmp_file, raw_yaml)) {
		fail(`ERROR: Failed to write temporary node YAML file: ${tmp_file}`);
	}

	const cmd = 'yq -M -p yaml -o json ' + sh_quote(tmp_file) + ' 2>&1';
	const proc = popen(cmd, 'r');
	if (!proc) {
		unlink(tmp_file);
		fail('ERROR: Failed to invoke yq for self-hosted node parsing');
	}
	const out = proc.read('all');
	const rc = proc.close();
	unlink(tmp_file);

	if (rc != 0) {
		fail(`ERROR: Invalid YAML in self-hosted node #${idx} (${sec_name ?? 'unnamed'}): ${trim(out)}`);
	}

	let parsed;
	try {
		parsed = json(out);
	} catch (e) {
		fail(`ERROR: Failed to decode JSON from yq for node #${idx}: ${e}`);
	}

	if (type(parsed) == 'array') {
		if (length(parsed) != 1) {
			fail(`ERROR: Self-hosted node #${idx} (${sec_name ?? 'unnamed'}) YAML list must contain exactly 1 node object`);
		}
		parsed = parsed[0];
	}

	if (type(parsed) != 'object') {
		fail(`ERROR: Self-hosted node #${idx} (${sec_name ?? 'unnamed'}) must be a YAML mapping`);
	}

	if (!parsed.type || !parsed.server) {
		fail(`ERROR: Self-hosted node #${idx} (${sec_name ?? 'unnamed'}) requires at least 'type' and 'server' fields`);
	}

	return parsed;
}

function make_unique_name(name, used_names) {
	if (!used_names[name]) {
		used_names[name] = true;
		return name;
	}
	let n = 2;
	while (used_names[`${name}_${n}`]) {
		n++;
	}
	const unique = `${name}_${n}`;
	used_names[unique] = true;
	return unique;
}

const opts = parse_args(ARGV);
const uci = opts.config_dir ? cursor(opts.config_dir) : cursor();

const rule_mirror = uci.get('nikki_ac2100', 'general', 'rule_mirror') ?? 'jsdelivr';
const adblock_enabled = uci_bool(uci.get('nikki_ac2100', 'general', 'adblock_enabled'), false);
const cn_bypass_fakeip = uci_bool(uci.get('nikki_ac2100', 'general', 'cn_bypass_fakeip'), true);
const default_dns = trim(uci.get('nikki_ac2100', 'general', 'default_dns') ?? '223.5.5.5');
const fallback_dns = trim(uci.get('nikki_ac2100', 'general', 'fallback_dns') ?? '119.29.29.29');

const bootstrap_dns = [];
if (length(default_dns) > 0) push(bootstrap_dns, default_dns);
if (length(fallback_dns) > 0 && fallback_dns != default_dns) push(bootstrap_dns, fallback_dns);
if (length(bootstrap_dns) == 0) {
	push(bootstrap_dns, '223.5.5.5', '119.29.29.29');
}

const mirror_base = (rule_mirror == 'github')
	? 'https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo'
	: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo';

// 1. Airport subscriptions -> proxy-providers
const proxy_providers = {};
const airport_keys = [];
let sub_idx = 0;

uci.foreach('nikki_ac2100', 'subscription', (sec) => {
	if (!uci_bool(sec.enabled, false)) {
		return;
	}
	const url = trim(sec.url ?? '');
	if (length(url) == 0) {
		return;
	}
	sub_idx++;
	const safe_name = sanitize_id(sec.name, `airport_${sub_idx}`);
	const key = `sub_${sub_idx}_${safe_name}`;
	const ua = trim(sec.user_agent ?? 'clash.meta');
	const interval = uci_int(sec.interval, 86400);

	proxy_providers[key] = {
		type: 'http',
		url: url,
		path: `./providers/proxy/${key}.yaml`,
		interval: interval > 0 ? interval : 86400,
		proxy: 'DIRECT',
		header: {
			'User-Agent': [ length(ua) > 0 ? ua : 'clash.meta' ],
		},
		'health-check': {
			enable: false,
			url: 'https://www.gstatic.com/generate_204',
			interval: 600,
		},
	};
	push(airport_keys, key);
});

// 2. Self-hosted & SOCKS5 nodes -> proxies
const proxies = [];
const self_hosted_names = [];
const socks5_names = [];
const used_proxy_names = {};
let node_idx = 0;

uci.foreach('nikki_ac2100', 'node', (sec) => {
	if (!uci_bool(sec.enabled, false)) {
		return;
	}
	node_idx++;
	const kind = trim(sec.kind ?? '');
	const uci_name = trim(sec.name ?? '');

	if (kind == 'socks5') {
		const server = trim(sec.server ?? '');
		const port = uci_int(sec.port, 0);
		if (length(server) == 0 || port <= 0 || port > 65535) {
			fail(`ERROR: SOCKS5 node #${node_idx} (${uci_name || 'unnamed'}) requires valid 'server' and 'port'`);
		}
		const name = make_unique_name(length(uci_name) > 0 ? uci_name : `socks5_${node_idx}`, used_proxy_names);
		const obj = {
			name: name,
			type: 'socks5',
			server: server,
			port: port,
			udp: uci_bool(sec.udp, true),
		};
		const username = trim(sec.username ?? '');
		const password = sec.password ?? '';
		if (length(username) > 0) {
			obj.username = username;
		}
		if (length(password) > 0) {
			obj.password = password;
		}
		push(proxies, obj);
		push(socks5_names, name);
	} else if (kind == 'self_hosted') {
		const raw_yaml = trim(sec.raw_yaml ?? '');
		if (length(raw_yaml) == 0) {
			fail(`ERROR: Self-hosted node #${node_idx} (${uci_name || 'unnamed'}) has empty raw_yaml`);
		}
		const obj = parse_yaml_node(raw_yaml, node_idx, uci_name);
		const desired_name = length(uci_name) > 0 ? uci_name : trim(obj.name ?? `vps_${node_idx}`);
		obj.name = make_unique_name(desired_name, used_proxy_names);
		push(proxies, obj);
		push(self_hosted_names, obj.name);
	} else {
		fail(`ERROR: Node #${node_idx} has unsupported kind '${kind}'`);
	}
});

// 3. Collect custom rules & smart Fake-IP overrides first so unused empty groups stay hidden
const custom_rules = [];
const custom_fakeip_overrides = [];
const seen_fakeip = {};
const referenced_targets = {};
const domain_rule_types = {
	'DOMAIN': true,
	'DOMAIN-SUFFIX': true,
	'DOMAIN-KEYWORD': true,
};

uci.foreach('nikki_ac2100', 'rule', (sec) => {
	if (!uci_bool(sec.enabled, false)) {
		return;
	}
	const rtype = trim(sec.rule_type ?? '');
	const matcher = trim(sec.matcher ?? '');
	const target = trim(sec.target ?? '');
	if (length(rtype) == 0 || length(matcher) == 0 || length(target) == 0) {
		return;
	}
	const no_res = (rtype == 'IP-CIDR' && uci_bool(sec.no_resolve, false));
	const line = no_res ? `${rtype},${matcher},${target},no-resolve` : `${rtype},${matcher},${target}`;
	push(custom_rules, line);
	referenced_targets[target] = true;

	if (domain_rule_types[rtype] && target != 'DIRECT') {
		const f_rule = `${rtype},${matcher},fake-ip`;
		if (!seen_fakeip[f_rule]) {
			seen_fakeip[f_rule] = true;
			push(custom_fakeip_overrides, f_rule);
		}
	}
});

// 4. Strategy groups (omit unconfigured & unreferenced source groups)
const source_groups = [
	{ name: '机场节点', use: airport_keys, proxies: null },
	{ name: '自建节点', use: null, proxies: self_hosted_names },
	{ name: 'SOCKS5节点', use: null, proxies: socks5_names },
];

const select_members = [];
for (let g in source_groups) {
	if ((g.use && length(g.use) > 0) || (g.proxies && length(g.proxies) > 0)) {
		push(select_members, g.name);
	}
}
push(select_members, 'DIRECT');

const proxy_groups = [
	{
		name: '代理选择',
		type: 'select',
		proxies: select_members,
	},
];

for (let g in source_groups) {
	if (g.use && length(g.use) > 0) {
		push(proxy_groups, { name: g.name, type: 'select', use: g.use });
	} else if (g.proxies && length(g.proxies) > 0) {
		push(proxy_groups, { name: g.name, type: 'select', proxies: g.proxies });
	} else if (referenced_targets[g.name]) {
		push(proxy_groups, { name: g.name, type: 'select', proxies: [ 'DIRECT' ] });
	}
}

if (adblock_enabled) {
	push(proxy_groups, {
		name: '广告拦截',
		type: 'select',
		proxies: [ 'REJECT', 'DIRECT' ],
	});
}

// 5. Binary .mrs rule-providers
const rule_providers = {
	geosite_private: {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/private.mrs`,
		path: './providers/rule/geosite_private.mrs',
		interval: 86400,
		proxy: 'DIRECT',
	},
	geosite_cn: {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/cn.mrs`,
		path: './providers/rule/geosite_cn.mrs',
		interval: 86400,
		proxy: 'DIRECT',
	},
	geoip_cn: {
		type: 'http',
		behavior: 'ipcidr',
		format: 'mrs',
		url: `${mirror_base}/geoip/cn.mrs`,
		path: './providers/rule/geoip_cn.mrs',
		interval: 86400,
		proxy: 'DIRECT',
	},
};

if (adblock_enabled) {
	rule_providers.geosite_ads = {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/category-ads-all.mrs`,
		path: './providers/rule/geosite_ads.mrs',
		interval: 86400,
		proxy: 'DIRECT',
	};
}

const fake_ip_filter = [
	'DOMAIN-SUFFIX,lan,real-ip',
	'DOMAIN-SUFFIX,local,real-ip',
	'DOMAIN-SUFFIX,ntp.org,real-ip',
	'DOMAIN-KEYWORD,ntp,real-ip',
	'RULE-SET,geosite_private,real-ip',
];

for (let ov in custom_fakeip_overrides) {
	push(fake_ip_filter, ov);
}
if (cn_bypass_fakeip) {
	push(fake_ip_filter, 'RULE-SET,geosite_cn,real-ip');
}
push(fake_ip_filter, 'MATCH,fake-ip');

const rules = [];
for (let r in custom_rules) {
	push(rules, r);
}
if (adblock_enabled) {
	push(rules, 'RULE-SET,geosite_ads,广告拦截');
}
push(rules, 'RULE-SET,geosite_private,DIRECT');
push(rules, 'RULE-SET,geosite_cn,DIRECT');
push(rules, 'RULE-SET,geoip_cn,DIRECT,no-resolve');
push(rules, 'MATCH,代理选择');

// 6. Final Mihomo profile structure (pure IPv4 side-router, no TUN)
const profile = {
	ipv6: false,
	'allow-lan': true,
	mode: 'rule',
	'log-level': 'warning',
	'mixed-port': 7890,
	'redir-port': 7891,
	'tproxy-port': 7892,
	'external-controller': '0.0.0.0:9090',
	tun: {
		enable: false,
		stack: 'system',
	},
	dns: {
		enable: true,
		ipv6: false,
		listen: '0.0.0.0:1053',
		'enhanced-mode': 'fake-ip',
		'fake-ip-range': '198.18.0.1/16',
		'default-nameserver': bootstrap_dns,
		'proxy-server-nameserver': bootstrap_dns,
		nameserver: [
			'https://223.5.5.5/dns-query',
			'https://1.12.12.12/dns-query',
		],
		'fake-ip-filter-mode': 'rule',
		'fake-ip-filter': fake_ip_filter,
	},
	'proxy-groups': proxy_groups,
	'rule-providers': rule_providers,
	rules: rules,
};

if (length(proxies) > 0) {
	profile.proxies = proxies;
}
if (length(keys(proxy_providers)) > 0) {
	profile['proxy-providers'] = proxy_providers;
}

if (opts.json_only) {
	const json_out = sprintf('%J\n', profile);
	if (opts.output) {
		if (!writefile(opts.output, json_out)) {
			fail(`ERROR: Failed to write output JSON to ${opts.output}`);
		}
	} else {
		print(json_out);
	}
	exit(0);
}

const tmp_json = '/tmp/ac2100-synth-in.json';
if (!writefile(tmp_json, sprintf('%J', profile))) {
	fail(`ERROR: Failed to write intermediate JSON file: ${tmp_json}`);
}

const yq_proc = popen('yq -M -p json -o yaml ' + sh_quote(tmp_json) + ' 2>&1', 'r');
if (!yq_proc) {
	unlink(tmp_json);
	fail('ERROR: Failed to invoke yq for YAML rendering');
}
const yaml_out = yq_proc.read('all');
const yq_rc = yq_proc.close();
unlink(tmp_json);

if (yq_rc != 0) {
	fail(`ERROR: yq failed to render profile YAML: ${trim(yaml_out)}`);
}

if (opts.output) {
	if (!writefile(opts.output, yaml_out)) {
		fail(`ERROR: Failed to write synthesized YAML to ${opts.output}`);
	}
} else {
	print(yaml_out);
}
exit(0);
