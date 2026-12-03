'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require request';
'require ui';
'require poll';
'require tools.nikki as nikki';

const callStatus = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'status',
	expect: { '': {} }
});

const callPreview = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'preview',
	expect: { '': {} }
});

const callApply = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'apply',
	params: ['enable'],
	expect: { '': {} }
});

const callApplyStatus = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'apply_status',
	expect: { '': {} }
});

const callCheckUpdate = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'check_update',
	expect: { '': {} }
});

const callSelfUpdate = rpc.declare({
	object: 'luci.nikki_ac2100',
	method: 'self_update',
	params: ['force'],
	expect: { '': {} }
});

function applyUciChangesUnchecked() {
	return request.request(L.url('admin/uci', 'apply_unchecked'), {
		method: 'post',
		query: {
			sid: L.env.sessionid,
			token: L.env.token
		}
	}).then(function (r) {
		if (r.status === 200 || r.status === 204) {
			return;
		}
		throw new Error('UCI 提交失败 (HTTP ' + r.status + '): ' + (r.responseText || r.statusText || ''));
	});
}

function kbToMb(kb) {
	return ((kb || 0) / 1024).toFixed(1);
}

function updateStatusDom(st) {
	const memEl = document.getElementById('ac2100-mem-val');
	const rssEl = document.getElementById('ac2100-rss-val');
	const zramEl = document.getElementById('ac2100-zram-val');
	const nikkiEl = document.getElementById('ac2100-nikki-val');
	const verEl = document.getElementById('ac2100-ver-val');
	const logEl = document.getElementById('ac2100-watchdog-log');

	if (memEl) {
		const avail = kbToMb(st.mem_avail_kb);
		const total = kbToMb(st.mem_total_kb);
		const ratio = st.mem_total_kb > 0 ? Math.round((st.mem_avail_kb / st.mem_total_kb) * 100) : 0;
		memEl.textContent = `${avail} MB / ${total} MB (${ratio}% 可用)`;
		memEl.style.color = (st.mem_avail_kb > 0 && st.mem_avail_kb < 16384) ? '#d9534f' : '#2e7d32';
	}
	if (rssEl) {
		if (st.mihomo_pid) {
			rssEl.textContent = `${kbToMb(st.mihomo_rss_kb)} MB (PID ${st.mihomo_pid})`;
			rssEl.style.color = st.mihomo_rss_kb >= 65536 ? '#d9534f' : '#1565c0';
		} else {
			rssEl.textContent = '未运行';
			rssEl.style.color = '#757575';
		}
	}
	if (zramEl) {
		zramEl.textContent = st.swap_total_kb > 0
			? `${kbToMb(st.swap_used_kb)} MB / ${kbToMb(st.swap_total_kb)} MB`
			: '未启用';
	}
	if (nikkiEl) {
		const active = !!(st.nikki_enabled && st.mihomo_pid);
		nikkiEl.textContent = active ? '运行中 (已接管旁路由)' : (st.nikki_enabled ? '已启用但核心未运行' : '未启用');
		nikkiEl.style.color = active ? '#2e7d32' : '#d9534f';
	}
	if (verEl) {
		const ver = st.plugin_version || '1.0.0';
		const commit = st.plugin_commit || 'local';
		verEl.textContent = `v${ver} (${commit})`;
	}
	if (logEl) {
		logEl.textContent = st.watchdog_log || '暂无看门狗日志记录';
	}
}

return view.extend({
	load: function () {
		return Promise.all([
			uci.load('nikki_ac2100'),
			L.resolveDefault(callStatus(), {})
		]);
	},

	runSaveAndApply: function (enableNikki) {
		const self = this;
		const progressEl = E('pre', {
			id: 'ac2100-apply-progress',
			style: 'margin-top:8px;max-height:180px;overflow:auto;background:#f7f7f7;padding:8px;'
		}, '正在等待 AC2100 开始校验（约需 15-25 秒，请稍候）...');
		ui.showModal('正在保存并校验配置', [
			E('p', { 'class': 'spinning' }, '正在保存 UCI 配置、合成三源 YAML 并调用 mihomo -t 校验（AC2100 校验约需 15-25 秒，请稍候）...'),
			progressEl
		]);

		function pollApplyResult() {
			const maxAttempts = 80;
			let attempts = 0;
			return new Promise(function (resolve, reject) {
				function step() {
					attempts++;
					callApplyStatus()
						.then(function (st) {
							if (st && st.output) {
								progressEl.textContent = st.output;
							}
							if (st && (st.state === 'ok' || st.state === 'error')) {
								resolve({
									ok: st.state === 'ok',
									output: st.output || ''
								});
								return;
							}
							if (st && st.state === 'idle' && attempts >= 3) {
								reject(new Error('校验任务意外中断，请刷新页面查看状态'));
								return;
							}
							if (attempts >= maxAttempts) {
								reject(new Error('校验任务超时（超过 120 秒）'));
								return;
							}
							setTimeout(step, 1500);
						})
						.catch(function (err) {
							if (attempts >= maxAttempts) {
								reject(err);
								return;
							}
							setTimeout(step, 1500);
						});
				}
				setTimeout(step, 1500);
			});
		}

		return self.handleSave(null)
			.then(function () {
				return applyUciChangesUnchecked();
			})
			.then(function () {
				if (ui.changes && typeof ui.changes.setIndicator === 'function') {
					ui.changes.setIndicator(0);
				}
				return callApply(!!enableNikki);
			})
			.then(function (res) {
				if (res && res.async) {
					return pollApplyResult();
				}
				return res;
			})
			.then(function (res) {
				ui.hideModal();
				if (res && res.ok) {
					ui.addNotification(null, E('div', [
						E('strong', '配置已通过 mihomo -t 校验并保存（Nikki 后台热重载中）'),
						E('pre', { 'style': 'margin-top:6px;max-height:220px;overflow:auto;' }, res.output || 'OK')
					]), 'info');
					uci.unload('nikki_ac2100');
					uci.load('nikki_ac2100');
					setTimeout(function () {
						L.resolveDefault(callStatus(), {}).then(updateStatusDom);
					}, 8000);
					return L.resolveDefault(callStatus(), {}).then(updateStatusDom);
				}
				ui.showModal('配置校验失败（已保留原有生效配置）', [
					E('p', '合成或 mihomo -t 校验未通过，请检查自建节点 YAML 或订阅/规则配置：'),
					E('pre', { 'style': 'max-height:320px;overflow:auto;background:#f7f7f7;padding:8px;' }, (res && res.output) || '未知错误'),
					E('div', { 'class': 'right' }, [
						E('button', { 'class': 'btn', 'click': ui.hideModal }, '关闭')
					])
				]);
			})
			.catch(function (err) {
				ui.hideModal();
				ui.addNotification(null, E('p', '保存或应用失败: ' + (err && err.message ? err.message : String(err))), 'error');
			});
	},

	handleSaveApply: function () {
		return this.runSaveAndApply(false);
	},

	runOtaUpdate: function (forceUpdate) {
		ui.showModal('正在执行远端热更新', [
			E('p', { 'class': 'spinning' }, '正在下载插件包、校验 SHA256 并热覆盖文件（配置将完整保留）...')
		]);
		return callSelfUpdate(!!forceUpdate)
			.then(function (res) {
				ui.hideModal();
				if (res && res.ok) {
					ui.addNotification(null, E('div', [
						E('strong', '热更新成功，正在重载 rpcd 并在 2.5 秒后自动刷新页面...'),
						E('pre', { 'style': 'margin-top:6px;max-height:180px;overflow:auto;' }, res.output || 'OK')
					]), 'info');
					setTimeout(function () { window.location.reload(); }, 2500);
					return;
				}
				ui.showModal('远端热更新失败（原有文件未受影响）', [
					E('pre', { 'style': 'max-height:320px;overflow:auto;background:#f7f7f7;padding:8px;' }, (res && res.output) || '未知错误'),
					E('div', { 'class': 'right' }, [
						E('button', { 'class': 'btn', 'click': ui.hideModal }, '关闭')
					])
				]);
			})
			.catch(function (err) {
				ui.hideModal();
				ui.addNotification(null, E('p', '热更新调用失败: ' + (err && err.message ? err.message : String(err))), 'error');
			});
	},

	openUpdateModal: function () {
		const self = this;
		ui.showModal('正在检查远端更新', [
			E('p', { 'class': 'spinning' }, '正在连接 GitHub / jsDelivr 读取插件 manifest.json...')
		]);
		return callCheckUpdate()
			.then(function (res) {
				ui.hideModal();
				if (!res || !res.ok) {
					ui.showModal('检查更新失败', [
						E('p', '无法获取远端版本清单，可在下方设置切换 OTA 镜像源后保存再试：'),
						E('pre', { 'style': 'background:#f7f7f7;padding:8px;' }, (res && res.error) || '请求失败'),
						E('div', { 'class': 'right' }, [
							E('button', { 'class': 'btn', 'click': ui.hideModal }, '关闭')
						])
					]);
					return;
				}
				const hasUpdate = !!res.has_update;
				ui.showModal(hasUpdate ? '发现插件新版本' : '当前已是最新版本', [
					E('div', { 'class': 'table', 'style': 'margin-bottom:12px;' }, [
						E('div', { 'class': 'tr' }, [
							E('div', { 'class': 'td left', 'style': 'width:32%;font-weight:bold;' }, '当前安装版本'),
							E('div', { 'class': 'td left' }, `v${res.current_version} (${res.current_commit})`)
						]),
						E('div', { 'class': 'tr' }, [
							E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, '远端最新版本'),
							E('div', { 'class': 'td left' }, `v${res.remote_version} (${res.remote_commit})`)
						]),
						E('div', { 'class': 'tr' }, [
							E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, '构建时间 / 通道'),
							E('div', { 'class': 'td left' }, `${res.remote_built_at || '-'} / ${res.source}`)
						]),
						E('div', { 'class': 'tr' }, [
							E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, 'SHA256'),
							E('div', { 'class': 'td left', 'style': 'font-family:monospace;font-size:12px;' }, res.sha256 ? `${res.sha256.slice(0, 16)}...` : '-')
						])
					]),
					E('p', { 'style': 'color:#555;' }, '热更新仅替换插件代码与前端页面，不会覆盖 /etc/config/nikki_ac2100 中的节点与规则，且 Mihomo 代理不中断。'),
					E('div', { 'class': 'right', 'style': 'display:flex;justify-content:flex-end;gap:8px;' }, [
						E('button', {
							'class': hasUpdate ? 'btn cbi-button cbi-button-apply' : 'btn cbi-button cbi-button-action',
							'click': function () {
								ui.hideModal();
								return self.runOtaUpdate(!hasUpdate);
							}
						}, hasUpdate ? '立即在线热更新' : '强制重新覆盖'),
						E('button', { 'class': 'btn', 'click': ui.hideModal }, '取消')
					])
				]);
			})
			.catch(function (err) {
				ui.hideModal();
				ui.addNotification(null, E('p', '检查更新异常: ' + (err && err.message ? err.message : String(err))), 'error');
			});
	},

	render: function (data) {
		const self = this;
		const st = data[1] || {};
		const apiPort = st.api_port || '9090';

		const dashboardPanel = E('div', { 'class': 'cbi-section' }, [
			E('h3', 'AC2100 128MB 旁路由状态与快捷操作'),
			E('div', { 'class': 'table', 'style': 'margin-bottom:10px;' }, [
				E('div', { 'class': 'tr' }, [
					E('div', { 'class': 'td left', 'style': 'width:22%;font-weight:bold;' }, '系统可用内存'),
					E('div', { 'class': 'td left', 'id': 'ac2100-mem-val' }, '-'),
					E('div', { 'class': 'td left', 'style': 'width:22%;font-weight:bold;' }, 'Mihomo RSS 占用'),
					E('div', { 'class': 'td left', 'id': 'ac2100-rss-val' }, '-')
				]),
				E('div', { 'class': 'tr' }, [
					E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, 'ZRAM 压缩气囊'),
					E('div', { 'class': 'td left', 'id': 'ac2100-zram-val' }, '-'),
					E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, 'Nikki 核心状态'),
					E('div', { 'class': 'td left', 'id': 'ac2100-nikki-val' }, '-')
				]),
				E('div', { 'class': 'tr' }, [
					E('div', { 'class': 'td left', 'style': 'font-weight:bold;' }, '插件版本 (OTA)'),
					E('div', { 'class': 'td left', 'id': 'ac2100-ver-val' }, '-'),
					E('div', { 'class': 'td left' }, ''),
					E('div', { 'class': 'td left' }, '')
				])
			]),
			E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:8px;' }, [
				E('button', {
					'class': 'btn cbi-button cbi-button-apply',
					'click': function () { return self.runSaveAndApply(false); }
				}, '保存并合成校验重载'),
				E('button', {
					'class': 'btn cbi-button cbi-button-positive',
					'click': function () { return self.runSaveAndApply(true); }
				}, '保存并启用旁路由'),
				E('button', {
					'class': 'btn cbi-button cbi-button-action',
					'click': function () {
						ui.showModal('正在生成配置预览', [
							E('p', { 'class': 'spinning' }, '正在合成 YAML...')
						]);
						return callPreview().then(function (res) {
							ui.hideModal();
							ui.showModal(res && res.ok ? '合成配置预览 (未写入生效目录)' : '配置预览失败', [
								E('pre', { 'style': 'max-height:420px;overflow:auto;background:#f7f7f7;padding:10px;font-size:12px;' },
									(res && res.ok) ? (res.yaml || '') : ((res && res.error) || '合成失败')),
								E('div', { 'class': 'right' }, [
									E('button', { 'class': 'btn', 'click': ui.hideModal }, '关闭')
								])
							]);
						}).catch(function (err) {
							ui.hideModal();
							ui.addNotification(null, E('p', '预览请求失败: ' + String(err)), 'error');
						});
					}
				}, '预览合成配置'),
				E('button', {
					'class': 'btn cbi-button',
					'click': function () {
						return nikki.openDashboard().catch(function () {
							const url = `http://${window.location.hostname}:${apiPort}/ui/`;
							window.open(url, '_blank');
						});
					}
				}, '打开 Zashboard 面板'),
				E('button', {
					'class': 'btn cbi-button cbi-button-action',
					'click': function () { return self.openUpdateModal(); }
				}, '检查并热更新插件')
			])
		]);

		let m, s, o;

		m = new form.Map('nikki_ac2100', 'AC2100 三源分流与 128MB 守护',
			'在此统一维护机场订阅、自建节点、SOCKS5 节点与自定义分流规则。保存后将自动合成 ac2100-merged.yaml 并经 mihomo -t 校验后重载；日常切换规则/全局模式或测速选节点请点击“打开 Zashboard 面板”。');

		// 1. Airport subscriptions
		s = m.section(form.GridSection, 'subscription', '机场订阅源 (proxy-providers)');
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.modaltitle = '编辑机场订阅';

		o = s.option(form.Flag, 'enabled', '启用');
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'name', '名称');
		o.rmempty = false;
		o.placeholder = 'airport_1';

		o = s.option(form.Value, 'url', '订阅地址 (Clash YAML)');
		o.rmempty = false;
		o.placeholder = 'https://example.com/sub';

		o = s.option(form.Value, 'interval', '更新周期 (秒)');
		o.datatype = 'uinteger';
		o.default = '86400';
		o.modalonly = true;

		o = s.option(form.Value, 'user_agent', 'User-Agent');
		o.default = 'clash.meta';
		o.value('clash.meta');
		o.value('clash');
		o.value('mihomo');
		o.modalonly = true;

		// 2. Self-hosted & SOCKS5 nodes
		s = m.section(form.GridSection, 'node', '自建节点与 SOCKS5');
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.modaltitle = '编辑自建 / SOCKS5 节点';

		o = s.option(form.Flag, 'enabled', '启用');
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'name', '节点名称');
		o.rmempty = false;
		o.placeholder = 'my_node';

		o = s.option(form.ListValue, 'kind', '节点类型');
		o.value('socks5', 'SOCKS5 节点');
		o.value('self_hosted', '自建节点 (Clash YAML)');
		o.default = 'socks5';
		o.rmempty = false;

		o = s.option(form.DummyValue, '_summary', '参数摘要');
		o.modalonly = false;
		o.cfgvalue = function (section_id) {
			const kind = uci.get('nikki_ac2100', section_id, 'kind');
			if (kind === 'socks5') {
				const srv = uci.get('nikki_ac2100', section_id, 'server') || '';
				const port = uci.get('nikki_ac2100', section_id, 'port') || '';
				return srv ? `${srv}:${port}` : '(未填写服务器)';
			}
			const raw = (uci.get('nikki_ac2100', section_id, 'raw_yaml') || '').trim();
			return raw ? '已配置 YAML 片段' : '(空 YAML)';
		};

		o = s.option(form.Value, 'server', '服务器地址');
		o.depends('kind', 'socks5');
		o.modalonly = true;
		o.placeholder = '1.2.3.4';

		o = s.option(form.Value, 'port', '端口');
		o.depends('kind', 'socks5');
		o.datatype = 'port';
		o.default = '1080';
		o.modalonly = true;

		o = s.option(form.Value, 'username', '用户名 (可选)');
		o.depends('kind', 'socks5');
		o.optional = true;
		o.modalonly = true;

		o = s.option(form.Value, 'password', '密码 (可选)');
		o.depends('kind', 'socks5');
		o.password = true;
		o.optional = true;
		o.modalonly = true;

		o = s.option(form.Flag, 'udp', '开启 UDP');
		o.depends('kind', 'socks5');
		o.default = '1';
		o.rmempty = false;
		o.modalonly = true;

		o = s.option(form.TextValue, 'raw_yaml', '自建节点 Clash YAML 片段');
		o.depends('kind', 'self_hosted');
		o.rows = 7;
		o.modalonly = true;
		o.description = '粘贴单个 Clash/Mihomo 节点 YAML 对象（包含 type、server、port 等字段），名称将自动与上方“节点名称”对齐。';
		o.placeholder = 'type: vless\nserver: vps.example.com\nport: 443\nuuid: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx\nnetwork: tcp\ntls: true\nudp: true\nflow: xtls-rprx-vision\nservername: www.microsoft.com\nclient-fingerprint: chrome';

		// 3. Custom quick rules
		s = m.section(form.GridSection, 'rule', '自定义分流规则 (置顶优先匹配)');
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.modaltitle = '编辑分流规则';

		o = s.option(form.Flag, 'enabled', '启用');
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.ListValue, 'rule_type', '规则类型');
		o.value('DOMAIN-SUFFIX', 'DOMAIN-SUFFIX (域名后缀)');
		o.value('DOMAIN', 'DOMAIN (精确域名)');
		o.value('DOMAIN-KEYWORD', 'DOMAIN-KEYWORD (域名关键词)');
		o.value('IP-CIDR', 'IP-CIDR (IP 段)');
		o.value('DST-PORT', 'DST-PORT (目标端口)');
		o.default = 'DOMAIN-SUFFIX';
		o.rmempty = false;

		o = s.option(form.Value, 'matcher', '匹配值');
		o.rmempty = false;
		o.placeholder = 'openai.com';

		o = s.option(form.ListValue, 'target', '出口策略');
		o.value('代理选择', '代理选择');
		o.value('机场节点', '机场节点');
		o.value('自建节点', '自建节点');
		o.value('SOCKS5节点', 'SOCKS5节点');
		o.value('DIRECT', 'DIRECT (直连)');
		o.value('REJECT', 'REJECT (拦截)');
		o.default = '代理选择';
		o.rmempty = false;

		o = s.option(form.Flag, 'no_resolve', 'no-resolve');
		o.depends('rule_type', 'IP-CIDR');
		o.default = '1';
		o.modalonly = true;

		o = s.option(form.Value, 'comment', '备注');
		o.optional = true;

		// 4. General & 128MB Watchdog
		s = m.section(form.NamedSection, 'general', 'general', '旁路由策略与 128MB 内存看门狗');

		o = s.option(form.ListValue, 'route_mode', '分流模式');
		o.value('bypass_cn', '绕过大陆 (国内直连，海外兜底走代理)');
		o.value('whitelist', '白名单代理 (仅代理勾选规则集 + 自定义规则，其余全直连)');
		o.default = 'bypass_cn';
		o.rmempty = false;
		o.description = '白名单模式下未命中的一切国内/海外域名均真实 DNS 解析并原生直连，且跳过加载 geosite/geoip_cn，128MB 内存更充裕。';

		o = s.option(form.MultiValue, 'proxy_rulesets', '按需勾选代理规则集 (.mrs)');
		o.optional = true;
		o.rmempty = true;
		o.display_size = 6;
		o.placeholder = '点击按需勾选（如 Google 全家桶、海外 AI 等）';
		o.value('google', 'Google 全家桶 (Search / Play / YouTube / Gemini / FCM)');
		o.value('youtube', 'YouTube (单独媒体/视频域名)');
		o.value('ai', '海外 AI 合集 (OpenAI / Claude / Gemini 等)');
		o.value('openai', 'OpenAI / ChatGPT');
		o.value('anthropic', 'Anthropic / Claude');
		o.value('github', 'GitHub');
		o.value('telegram', 'Telegram (域名 + IP 段)');
		o.value('twitter', 'X / Twitter');
		o.value('discord', 'Discord');
		o.value('netflix', 'Netflix');
		o.value('spotify', 'Spotify');
		o.value('tiktok', 'TikTok');
		o.value('microsoft', 'Microsoft (微软全家桶)');
		o.value('apple', 'Apple (苹果全家桶)');
		o.value('steam', 'Steam');
		o.description = '来自长期维护的 MetaCubeX/meta-rules-dat 官方二进制 .mrs 规则集（同步自 v2fly/domain-list-community，内存极省）。白名单模式下仅勾选服务与自定义规则走代理；绕过大陆模式下勾选服务会优先强制走代理。';

		o = s.option(form.Flag, 'adblock_enabled', '启用轻量广告拦截 (.mrs)');
		o.default = '0';
		o.rmempty = false;
		o.description = '零额外进程，仅加载精简 category-ads-all.mrs 规则集；若追求极致内存余量可保持关闭。';

		o = s.option(form.ListValue, 'rule_mirror', '规则集下载镜像');
		o.value('jsdelivr', 'jsDelivr CDN (推荐国内直连)');
		o.value('github', 'GitHub Raw');
		o.default = 'jsdelivr';
		o.rmempty = false;

		o = s.option(form.Flag, 'cn_bypass_fakeip', '国内域名跳过 Fake-IP 直连绕过');
		o.depends('route_mode', 'bypass_cn');
		o.default = '1';
		o.rmempty = false;
		o.description = '国内域名解析真实 IP 并由 nftables 提前直连绕过 Mihomo，保护千兆内网速率与 CPU。';

		o = s.option(form.Value, 'default_dns', '主引导 DNS (IPv4)');
		o.datatype = 'ip4addr';
		o.default = '223.5.5.5';
		o.rmempty = false;

		o = s.option(form.Value, 'fallback_dns', '备引导 DNS (IPv4)');
		o.datatype = 'ip4addr';
		o.default = '119.29.29.29';
		o.rmempty = false;

		o = s.option(form.Flag, 'watchdog_enabled', '启用 128MB 内存看门狗');
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'watchdog_interval', '巡检间隔 (秒)');
		o.depends('watchdog_enabled', '1');
		o.datatype = 'uinteger';
		o.default = '60';

		o = s.option(form.Value, 'watchdog_rss_limit_mb', 'Mihomo RSS 重启阈值 (MB)');
		o.depends('watchdog_enabled', '1');
		o.datatype = 'uinteger';
		o.default = '68';

		o = s.option(form.Value, 'watchdog_min_avail_mb', '系统最低可用内存阈值 (MB)');
		o.depends('watchdog_enabled', '1');
		o.datatype = 'uinteger';
		o.default = '14';

		o = s.option(form.Value, 'watchdog_cooldown_sec', '重启冷却时间 (秒)');
		o.depends('watchdog_enabled', '1');
		o.datatype = 'uinteger';
		o.default = '300';

		o = s.option(form.ListValue, 'ota_source', '插件 OTA 更新通道');
		o.value('auto', '自动 (GitHub 优先 + jsDelivr 兜底)');
		o.value('github', 'GitHub Releases');
		o.value('jsdelivr', 'jsDelivr CDN');
		o.value('custom', '自定义镜像地址');
		o.default = 'auto';
		o.rmempty = false;
		o.description = '修改 OTA 源后请先点击页面底部保存/应用，再点击“检查并热更新插件”。';

		o = s.option(form.Value, 'ota_repo', 'GitHub 仓库 (owner/repo)');
		o.default = 'shige152/ac2100-side-router-openwrt';
		o.rmempty = false;

		o = s.option(form.Value, 'ota_custom_base_url', '自定义 OTA 基础 URL');
		o.depends('ota_source', 'custom');
		o.placeholder = 'https://gh-proxy.com/https://github.com/shige152/ac2100-side-router-openwrt/releases/download/plugin-latest';
		o.optional = true;

		o = s.option(form.DummyValue, '_watchdog_log', '看门狗运行日志');
		o.cfgvalue = function () {
			return E('pre', {
				'id': 'ac2100-watchdog-log',
				'style': 'max-height:200px;overflow:auto;background:#f7f7f7;padding:8px;font-size:12px;white-space:pre-wrap;'
			}, st.watchdog_log || '暂无看门狗日志记录');
		};

		return m.render().then(function (formEl) {
			const container = E('div', {}, [dashboardPanel, formEl]);
			setTimeout(function () { updateStatusDom(st); }, 0);
			poll.add(function () {
				return L.resolveDefault(callStatus(), {}).then(updateStatusDom);
			}, 5);
			return container;
		});
	}
});
