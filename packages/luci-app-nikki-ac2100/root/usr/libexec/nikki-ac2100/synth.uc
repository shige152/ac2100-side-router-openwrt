#!/usr/bin/ucode

'use strict';

import { cursor } from 'uci';
import { access, popen, readfile, unlink, writefile } from 'fs';

const self_pid = split(trim(readfile('/proc/self/stat') ?? '0'), ' ')[0] || '0';

function fail(msg) {
	warn(msg + '\n');
	exit(1);
}

function sh_quote(s) {
	return "'" + replace(sprintf('%s', s), /'/g, "'\\''") + "'";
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
	const tmp_file = `/tmp/ac2100-selfhost-${idx}.${self_pid}.yaml`;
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

const PRESET_RULESETS = {
	google: { geosite: 'google', geoip: 'google' },
	youtube: { geosite: 'youtube' },
	ai: { geosite: 'category-ai-!cn' },
	openai: { geosite: 'openai' },
	anthropic: { geosite: 'anthropic' },
	github: { geosite: 'github' },
	telegram: { geosite: 'telegram', geoip: 'telegram' },
	twitter: { geosite: 'twitter' },
	discord: { geosite: 'discord' },
	netflix: { geosite: 'netflix' },
	spotify: { geosite: 'spotify' },
	tiktok: { geosite: 'tiktok' },
	microsoft: { geosite: 'microsoft' },
	apple: { geosite: 'apple' },
	steam: { geosite: 'steam' },
};

function normalize_preset_list(raw) {
	const items = (type(raw) == 'array')
		? raw
		: ((raw != null && trim(sprintf('%s', raw)) != '')
			? split(replace(trim(sprintf('%s', raw)), /[, \t\r\n]+/g, ' '), ' ')
			: []);
	const out = [];
	const seen = {};
	for (let raw_item in items) {
		const k = trim(sprintf('%s', raw_item ?? ''));
		if (length(k) == 0 || !PRESET_RULESETS[k] || seen[k]) {
			continue;
		}
		seen[k] = true;
		push(out, k);
	}
	return out;
}

const opts = parse_args(ARGV);
const uci = opts.config_dir ? cursor(opts.config_dir) : cursor();

const rule_mirror = uci.get('nikki_ac2100', 'general', 'rule_mirror') ?? 'jsdelivr';
const route_mode_raw = trim(uci.get('nikki_ac2100', 'general', 'route_mode') ?? 'bypass_cn');
const route_mode = (route_mode_raw == 'whitelist') ? 'whitelist' : 'bypass_cn';
const selected_presets = normalize_preset_list(uci.get('nikki_ac2100', 'general', 'proxy_rulesets'));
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
const used_proxy_names = {
	'代理选择': true,
	'机场节点': true,
	'自动故障转移': true,
	'自建节点': true,
	'SOCKS5节点': true,
	'广告拦截': true,
	'DIRECT': true,
	'REJECT': true,
	'GLOBAL': true,
	'PASS': true,
};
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
const custom_direct_realip_overrides = [];
const seen_fakeip = {};
const seen_direct_realip = {};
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
	if (match(matcher, /[,\r\n\t ]/)) {
		fail(`ERROR: Custom rule matcher cannot contain commas or whitespace: '${matcher}'`);
	}
	const no_res = (rtype == 'IP-CIDR' && uci_bool(sec.no_resolve, true));
	const line = no_res ? `${rtype},${matcher},${target},no-resolve` : `${rtype},${matcher},${target}`;
	push(custom_rules, line);
	referenced_targets[target] = true;

	if (domain_rule_types[rtype]) {
		if (target == 'DIRECT') {
			const r_rule = `${rtype},${matcher},real-ip`;
			if (!seen_direct_realip[r_rule]) {
				seen_direct_realip[r_rule] = true;
				push(custom_direct_realip_overrides, r_rule);
			}
		} else {
			const f_rule = `${rtype},${matcher},fake-ip`;
			if (!seen_fakeip[f_rule]) {
				seen_fakeip[f_rule] = true;
				push(custom_fakeip_overrides, f_rule);
			}
		}
	}
});

// 4. Strategy groups (omit unconfigured & unreferenced source groups)
const select_members = [];
if (length(airport_keys) > 0) {
	push(select_members, '机场节点');
	push(select_members, '自动故障转移');
}
if (length(self_hosted_names) > 0) push(select_members, '自建节点');
if (length(socks5_names) > 0) push(select_members, 'SOCKS5节点');
push(select_members, 'DIRECT');

const proxy_groups = [
	{
		name: '代理选择',
		type: 'select',
		proxies: select_members,
	},
];

if (length(airport_keys) > 0) {
	push(proxy_groups, { name: '机场节点', type: 'select', use: airport_keys });
	push(proxy_groups, {
		name: '自动故障转移',
		type: 'fallback',
		use: airport_keys,
		url: 'http://www.gstatic.com/generate_204',
		interval: 600,
		timeout: 8000,
		lazy: true,
	});
} else if (referenced_targets['机场节点']) {
	push(proxy_groups, { name: '机场节点', type: 'select', proxies: [ 'DIRECT' ] });
}

if (referenced_targets['自动故障转移'] && length(airport_keys) == 0) {
	push(proxy_groups, { name: '自动故障转移', type: 'select', proxies: [ 'DIRECT' ] });
}

for (let g in [
	{ name: '自建节点', proxies: self_hosted_names },
	{ name: 'SOCKS5节点', proxies: socks5_names },
]) {
	if (length(g.proxies) > 0) {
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
const rule_proxy = (rule_mirror == 'github' && length(select_members) > 1) ? '代理选择' : 'DIRECT';
const rule_providers = {
	geosite_private: {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/private.mrs`,
		path: './providers/rule/geosite_private.mrs',
		interval: 86400,
		proxy: rule_proxy,
	},
};

if (route_mode == 'bypass_cn') {
	rule_providers.geosite_cn = {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/cn.mrs`,
		path: './providers/rule/geosite_cn.mrs',
		interval: 86400,
		proxy: rule_proxy,
	};
	rule_providers.geoip_cn = {
		type: 'http',
		behavior: 'ipcidr',
		format: 'mrs',
		url: `${mirror_base}/geoip/cn.mrs`,
		path: './providers/rule/geoip_cn.mrs',
		interval: 86400,
		proxy: rule_proxy,
	};
}

if (adblock_enabled) {
	rule_providers.geosite_ads = {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/category-ads-all.mrs`,
		path: './providers/rule/geosite_ads.mrs',
		interval: 86400,
		proxy: rule_proxy,
	};
}

for (let key in selected_presets) {
	const spec = PRESET_RULESETS[key];
	rule_providers[`geosite_${key}`] = {
		type: 'http',
		behavior: 'domain',
		format: 'mrs',
		url: `${mirror_base}/geosite/${spec.geosite}.mrs`,
		path: `./providers/rule/geosite_${key}.mrs`,
		interval: 86400,
		proxy: rule_proxy,
	};
	if (spec.geoip) {
		rule_providers[`geoip_${key}`] = {
			type: 'http',
			behavior: 'ipcidr',
			format: 'mrs',
			url: `${mirror_base}/geoip/${spec.geoip}.mrs`,
			path: `./providers/rule/geoip_${key}.mrs`,
			interval: 86400,
			proxy: rule_proxy,
		};
	}
}

const fake_ip_filter = [
	'DOMAIN-SUFFIX,lan,real-ip',
	'DOMAIN-SUFFIX,local,real-ip',
	'DOMAIN-SUFFIX,home.arpa,real-ip',
	'DOMAIN-SUFFIX,ntp.org,real-ip',
	'DOMAIN-KEYWORD,ntp,real-ip',
	'DOMAIN-WILDCARD,time.*,real-ip',
	'DOMAIN-WILDCARD,stun.*,real-ip',
	'DOMAIN-SUFFIX,msftconnecttest.com,real-ip',
	'DOMAIN-SUFFIX,msftncsi.com,real-ip',
	'RULE-SET,geosite_private,real-ip',
];

for (let ov in custom_direct_realip_overrides) {
	push(fake_ip_filter, ov);
}
for (let ov in custom_fakeip_overrides) {
	push(fake_ip_filter, ov);
}
for (let key in selected_presets) {
	push(fake_ip_filter, `RULE-SET,geosite_${key},fake-ip`);
}
if (route_mode == 'whitelist') {
	push(fake_ip_filter, 'MATCH,real-ip');
} else {
	if (cn_bypass_fakeip) {
		push(fake_ip_filter, 'RULE-SET,geosite_cn,real-ip');
	}
	push(fake_ip_filter, 'MATCH,fake-ip');
}

const rules = [];
for (let r in custom_rules) {
	push(rules, r);
}
if (adblock_enabled) {
	push(rules, 'RULE-SET,geosite_ads,广告拦截');
}
push(rules, 'RULE-SET,geosite_private,DIRECT');
for (let key in selected_presets) {
	const spec = PRESET_RULESETS[key];
	if (route_mode == 'whitelist') {
		push(rules, `AND,((NETWORK,UDP),(DST-PORT,443),(RULE-SET,geosite_${key})),REJECT`);
	}
	push(rules, `RULE-SET,geosite_${key},代理选择`);
	if (spec.geoip) {
		push(rules, `RULE-SET,geoip_${key},代理选择,no-resolve`);
	}
}
if (route_mode == 'whitelist') {
	push(rules, 'MATCH,DIRECT');
} else {
	push(rules, 'RULE-SET,geosite_cn,DIRECT');
	push(rules, 'RULE-SET,geoip_cn,DIRECT');
	push(rules, 'AND,((NETWORK,UDP),(DST-PORT,443)),REJECT');
	push(rules, 'MATCH,代理选择');
}

// 6. Final Mihomo profile structure (pure IPv4 side-router, no TUN)
const profile = {
	ipv6: false,
	'allow-lan': true,
	mode: 'rule',
	'log-level': 'warning',
	'unified-delay': true,
	'keep-alive-idle': 60,
	'keep-alive-interval': 15,
	'mixed-port': 7890,
	'redir-port': 7891,
	'tproxy-port': 7892,
	'external-controller': '0.0.0.0:9090',
	tun: {
		enable: false,
		stack: 'system',
	},
	sniffer: {
		enable: true,
		'force-dns-mapping': true,
		'parse-pure-ip': true,
		'override-destination': true,
		sniff: {
			HTTP: {
				ports: [ 80, '8080-8880' ],
				'override-destination': true,
			},
			TLS: {
				ports: [ 443, 8443 ],
			},
		},
		'skip-domain': [
			'Mijia Cloud',
			'+.push.apple.com',
		],
	},
	dns: {
		enable: true,
		ipv6: false,
		listen: '0.0.0.0:1053',
		'enhanced-mode': 'fake-ip',
		'fake-ip-range': '198.18.0.1/16',
		'cache-algorithm': 'arc',
		'default-nameserver': bootstrap_dns,
		'proxy-server-nameserver': bootstrap_dns,
		'direct-nameserver': bootstrap_dns,
		nameserver: bootstrap_dns,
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

const tmp_json = `/tmp/ac2100-synth-in.${self_pid}.json`;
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
