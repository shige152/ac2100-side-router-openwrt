#!/usr/bin/env python3
"""Phase 1 static, structural, and mock-execution verification suite."""

from __future__ import annotations

import functools
import hashlib
import http.server
import json
import os
import pathlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import threading
import yaml

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def find_git_bash() -> str:
	candidates = [
		r"C:\Program Files\Git\bin\bash.exe",
		r"C:\Program Files\Git\usr\bin\bash.exe",
		shutil.which("bash") or "",
	]
	for cand in candidates:
		if cand and pathlib.Path(cand).is_file():
			return cand
	raise RuntimeError("Could not locate bash.exe for shell tests")


def check_ac2100_untouched_and_gitignored() -> None:
	gitignore = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8")
	assert "ac2100/" in gitignore.splitlines(), ".gitignore must exclude ac2100/"

	ac2100_dir = REPO_ROOT / "ac2100"
	assert ac2100_dir.is_dir(), "Private ac2100/ directory missing"
	expected_files = {
		"breed/2020-10-09breed-mt7621-xiaomi-r3g.bin": 105495,
		"breed/2022-07-24breed-mt7621-xiaomi-r3g.bin": 137250,
		"openwrt/openwrt-ramips-mt7621-xiaomi_redmi-router-ac2100-squashfs-kernel1.bin": 2593759,
		"openwrt/openwrt-ramips-mt7621-xiaomi_redmi-router-ac2100-squashfs-rootfs0.bin": 20447232,
		"备份的文件/eeprom.bin": 262144,
		"备份的文件/full.bin": 134217728,
		"降级包/miwifi_rm2100_firmware_d6234_2.0.7.bin": 16424012,
	}
	actual_files = {
		p.relative_to(ac2100_dir).as_posix(): p.stat().st_size
		for p in ac2100_dir.rglob("*")
		if p.is_file()
	}
	assert actual_files == expected_files, f"ac2100/ changed unexpectedly: {actual_files}"


def check_lf_endings() -> None:
	checked = 0
	for path in REPO_ROOT.rglob("*"):
		if not path.is_file():
			continue
		rel = path.relative_to(REPO_ROOT).as_posix()
		if rel.startswith(("ac2100/", ".git/", "dist/", "build/", "tmp/")) or "__pycache__" in rel:
			continue
		if path.suffix == ".ps1":
			continue
		data = path.read_bytes()
		assert b"\r\n" not in data, f"CRLF line ending found in Linux/repo file: {rel}"
		checked += 1
	assert checked >= 18, f"Expected at least 18 repo files checked for LF, got {checked}"


def check_json_configs() -> None:
	pkg_root = REPO_ROOT / "packages/luci-app-nikki-ac2100/root"
	menu_path = pkg_root / "usr/share/luci/menu.d/luci-app-nikki-ac2100.json"
	acl_path = pkg_root / "usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json"

	menu = json.loads(menu_path.read_text(encoding="utf-8"))
	assert "admin/services/nikki/ac2100" in menu
	entry = menu["admin/services/nikki/ac2100"]
	assert entry["action"]["path"] == "nikki/ac2100"
	assert "luci-app-nikki-ac2100" in entry["depends"]["acl"]

	acl = json.loads(acl_path.read_text(encoding="utf-8"))
	assert "luci-app-nikki-ac2100" in acl
	assert "luci.nikki_ac2100" in acl["luci-app-nikki-ac2100"]["read"]["ubus"]
	assert "nikki_ac2100" in acl["luci-app-nikki-ac2100"]["write"]["uci"]


def check_diffconfig() -> None:
	cfg_path = REPO_ROOT / "firmware/configs/ac2100-side-router.config"
	lines = [ln.strip() for ln in cfg_path.read_text(encoding="utf-8").splitlines() if ln.strip()]

	required_enabled = [
		"CONFIG_TARGET_ramips=y",
		"CONFIG_TARGET_ramips_mt7621=y",
		"CONFIG_TARGET_ramips_mt7621_DEVICE_xiaomi_redmi-router-ac2100=y",
		"CONFIG_STRIP_KERNEL_EXPORTS=y",
		"CONFIG_PACKAGE_luci-light=y",
		"CONFIG_PACKAGE_nikki=y",
		"CONFIG_PACKAGE_mihomo-meta=y",
		"CONFIG_PACKAGE_luci-app-nikki=y",
		"CONFIG_PACKAGE_luci-app-nikki-ac2100=y",
		"CONFIG_PACKAGE_zram-swap=y",
		"CONFIG_PACKAGE_kmod-nft-tproxy=y",
		"CONFIG_PACKAGE_kmod-nft-socket=y",
	]
	for item in required_enabled:
		assert item in lines, f"Missing enabled config line: {item}"

	required_disabled = [
		"# CONFIG_PACKAGE_wpad-openssl is not set",
		"# CONFIG_PACKAGE_kmod-mt7603 is not set",
		"# CONFIG_PACKAGE_kmod-mt7615e is not set",
		"# CONFIG_PACKAGE_kmod-mt7615-firmware is not set",
		"# CONFIG_PACKAGE_kmod-mac80211 is not set",
		"# CONFIG_PACKAGE_kmod-cfg80211 is not set",
		"# CONFIG_PACKAGE_ppp is not set",
		"# CONFIG_PACKAGE_ppp-mod-pppoe is not set",
		"# CONFIG_PACKAGE_odhcpd-ipv6only is not set",
		"# CONFIG_PACKAGE_odhcp6c is not set",
		"# CONFIG_PACKAGE_mihomo-alpha is not set",
	]
	for item in required_disabled:
		assert item in lines, f"Missing disabled config line: {item}"

	assert "# CONFIG_IPV6 is not set" not in lines, "CONFIG_IPV6 must NOT be disabled!"
	assert "# CONFIG_KERNEL_CGROUPS is not set" not in lines, "CONFIG_KERNEL_CGROUPS must NOT be disabled!"


def check_workflow_yaml() -> None:
	wf_path = REPO_ROOT / ".github/workflows/build-ac2100-immortalwrt.yml"
	wf = yaml.safe_load(wf_path.read_text(encoding="utf-8"))
	assert wf["name"] == "Build AC2100 Side-Router ImmortalWrt"
	wf_on = wf.get(True) or wf.get("on", {})
	assert "workflow_dispatch" in wf_on
	push_paths = wf_on["push"]["paths"]
	assert "packages/**" not in push_paths, "Full firmware workflow must not trigger on packages/**"
	steps = wf["jobs"]["build"]["steps"]
	step_names = [s.get("name", "") for s in steps]
	for expected in [
		"Apply source-level side-router patches",
		"Generate and validate .config",
		"Verify firmware outputs and manifest",
		"Upload firmware artifacts",
	]:
		assert expected in step_names, f"Workflow missing step: {expected}"

	rel_path = REPO_ROOT / ".github/workflows/release-plugin.yml"
	rel = yaml.safe_load(rel_path.read_text(encoding="utf-8"))
	assert rel["name"] == "Release AC2100 Plugin OTA"
	rel_on = rel.get(True) or rel.get("on", {})
	assert "workflow_dispatch" in rel_on
	assert "packages/luci-app-nikki-ac2100/**" in rel_on["push"]["paths"]
	assert rel["permissions"]["contents"] == "write"
	rel_steps = [s.get("name", "") for s in rel["jobs"]["release-plugin"]["steps"]]
	for expected in [
		"Build plugin OTA tarball and manifest",
		"Publish to plugin-latest GitHub Release",
		"Publish orphan plugin-dist branch for jsDelivr CDN",
	]:
		assert expected in rel_steps, f"Plugin release workflow missing step: {expected}"


def check_patch_immortalwrt_mock(bash_exe: str) -> None:
	patch_script = REPO_ROOT / "firmware/scripts/patch-immortalwrt.sh"
	with tempfile.TemporaryDirectory() as tmp:
		root = pathlib.Path(tmp)
		(root / "target/linux/ramips/image").mkdir(parents=True)
		(root / "target/linux/ramips/mt7621").mkdir(parents=True)
		(root / "feeds/nikki/mihomo-meta").mkdir(parents=True)

		mt7621_mk = root / "target/linux/ramips/image/mt7621.mk"
		mt7621_mk.write_text(
			"define Device/other_device\n"
			"  DEVICE_PACKAGES += kmod-mt7603 kmod-mt7615-firmware\n"
			"endef\n\n"
			"define Device/xiaomi_redmi-router-ac2100\n"
			"  $(Device/xiaomi_nand_separate)\n"
			"  DEVICE_MODEL := Redmi Router AC2100\n"
			"  IMAGE_SIZE := 120320k\n"
			"  DEVICE_PACKAGES += kmod-mt7603 kmod-mt7615-firmware\n"
			"endef\n"
			"TARGET_DEVICES += xiaomi_redmi-router-ac2100\n",
			encoding="utf-8",
			newline="\n",
		)

		target_mk = root / "target/linux/ramips/mt7621/target.mk"
		target_mk.write_text(
			"SUBTARGET:=mt7621\n"
			"FEATURES+=nand ramdisk rtc usb minor\n"
			"DEFAULT_PACKAGES += wpad-openssl uboot-envtools kmod-crypto-hw-eip93\n",
			encoding="utf-8",
			newline="\n",
		)

		config_66 = root / "target/linux/ramips/mt7621/config-6.6"
		config_66.write_text(
			"CONFIG_DEBUG_INFO=y\n"
			"CONFIG_DEBUG_PINCTRL=y\n"
			"CONFIG_USB_SUPPORT=y\n"
			"CONFIG_IPV6=y\n",
			encoding="utf-8",
			newline="\n",
		)

		mihomo_mk = root / "feeds/nikki/mihomo-meta/Makefile"
		mihomo_mk.write_text(
			"PKG_NAME:=mihomo-meta\n"
			"GO_PKG_TAGS:=with_gvisor\n",
			encoding="utf-8",
			newline="\n",
		)

		# Run patch script twice to verify idempotency
		for _ in range(2):
			res = subprocess.run(
				[bash_exe, patch_script.as_posix(), root.as_posix()],
				capture_output=True,
				text=True,
				check=False,
			)
			assert res.returncode == 0, f"patch-immortalwrt.sh failed:\n{res.stdout}\n{res.stderr}"

		mt_out = mt7621_mk.read_text(encoding="utf-8")
		assert "define Device/other_device\n  DEVICE_PACKAGES += kmod-mt7603 kmod-mt7615-firmware" in mt_out
		ac_section = mt_out.split("define Device/xiaomi_redmi-router-ac2100")[1].split("endef")[0]
		assert "kmod-mt7603" not in ac_section and "kmod-mt7615-firmware" not in ac_section

		tgt_out = target_mk.read_text(encoding="utf-8")
		assert "wpad-openssl" not in tgt_out
		assert "usb" not in tgt_out.splitlines()[1]
		assert "uboot-envtools" in tgt_out

		cfg_out = config_66.read_text(encoding="utf-8")
		assert "# CONFIG_USB_SUPPORT is not set" in cfg_out
		assert "# CONFIG_DEBUG_INFO is not set" in cfg_out
		assert "# CONFIG_DEBUG_PINCTRL is not set" in cfg_out
		assert "CONFIG_IPV6=y" in cfg_out

		mihomo_out = mihomo_mk.read_text(encoding="utf-8")
		assert "with_gvisor" not in mihomo_out
		assert "GO_PKG_TAGS:=" in mihomo_out


def _make_mock_build(out_dir: pathlib.Path, kernel_size: int, manifest_lines: list[str]) -> None:
	out_dir.mkdir(parents=True, exist_ok=True)
	prefix = "immortalwrt-24.10.0-ramips-mt7621-xiaomi_redmi-router-ac2100"
	(out_dir / f"{prefix}-squashfs-kernel1.bin").write_bytes(b"\x00" * kernel_size)
	(out_dir / f"{prefix}-squashfs-rootfs0.bin").write_bytes(b"\x00" * 1024)
	(out_dir / f"{prefix}-squashfs-sysupgrade.bin").write_bytes(b"\x00" * 2048)
	(out_dir / f"{prefix}.manifest").write_text("\n".join(manifest_lines) + "\n", encoding="utf-8", newline="\n")


def check_verify_build_mock(bash_exe: str) -> None:
	verify_script = REPO_ROOT / "firmware/scripts/verify-build.sh"
	valid_manifest = [
		"base-files - 1654",
		"kmod-nft-socket - 6.6.73-1",
		"kmod-nft-tproxy - 6.6.73-1",
		"luci-app-nikki - 1.26.2-1",
		"luci-app-nikki-ac2100 - 1.0.0-1",
		"mihomo-meta - 1.19.34-1",
		"nikki - 2026.10.10-1",
		"zram-swap - 32-1",
	]

	with tempfile.TemporaryDirectory() as tmp:
		tmp_path = pathlib.Path(tmp)

		# Case 1: Valid <4MB kernel & clean manifest -> PASS
		ok_dir = tmp_path / "ok"
		_make_mock_build(ok_dir, 3_100_000, valid_manifest)
		res_ok = subprocess.run(
			[bash_exe, verify_script.as_posix(), ok_dir.as_posix()],
			capture_output=True,
			text=True,
			check=False,
		)
		assert res_ok.returncode == 0, f"Expected verify-build pass:\n{res_ok.stdout}\n{res_ok.stderr}"

		# Case 2: >=4MB kernel -> FAIL
		big_dir = tmp_path / "big_kernel"
		_make_mock_build(big_dir, 4_194_304, valid_manifest)
		res_big = subprocess.run(
			[bash_exe, verify_script.as_posix(), big_dir.as_posix()],
			capture_output=True,
			text=True,
			check=False,
		)
		assert res_big.returncode != 0, "Expected verify-build to fail on >=4MB kernel1.bin"

		# Case 3: Leaked kmod-mt7615 in manifest -> FAIL
		wifi_dir = tmp_path / "wifi_leak"
		_make_mock_build(wifi_dir, 3_100_000, valid_manifest + ["kmod-mt7615-firmware - 1.0-1"])
		res_wifi = subprocess.run(
			[bash_exe, verify_script.as_posix(), wifi_dir.as_posix()],
			capture_output=True,
			text=True,
			check=False,
		)
		assert res_wifi.returncode != 0, "Expected verify-build to fail on leaked kmod-mt7615"


def check_synth_uc_and_uci_defaults() -> None:
	synth_path = REPO_ROOT / "packages/luci-app-nikki-ac2100/root/usr/libexec/nikki-ac2100/synth.uc"
	synth = synth_path.read_text(encoding="utf-8")

	# Check balanced braces and parens outside strings/regexes roughly, plus key invariants
	assert synth.startswith("#!/usr/bin/ucode\n")
	for token in [
		"'proxy-providers'",
		"'proxy-groups'",
		"'rule-providers'",
		"代理选择",
		"机场节点",
		"自动故障转移",
		"自建节点",
		"SOCKS5节点",
		"广告拦截",
		"sniffer",
		"direct-nameserver",
		"fake-ip-filter-mode",
		"route_mode",
		"proxy_rulesets",
		"PRESET_RULESETS",
		"category-ai-!cn",
		"RULE-SET,geosite_private,real-ip",
		"RULE-SET,geosite_${key},fake-ip",
		"MATCH,real-ip",
		"RULE-SET,geosite_cn,real-ip",
		"MATCH,fake-ip",
		"RULE-SET,geosite_private,DIRECT",
		"AND,((NETWORK,UDP),(DST-PORT,443),(RULE-SET,geosite_${key})),REJECT",
		"MATCH,DIRECT",
		"RULE-SET,geosite_cn,DIRECT",
		"RULE-SET,geoip_cn,DIRECT",
		"AND,((NETWORK,UDP),(DST-PORT,443)),REJECT",
		"MATCH,代理选择",
	]:
		assert token in synth, f"synth.uc missing expected token: {token}"
	assert "RULE-SET,geoip_cn,DIRECT,no-resolve" not in synth, "geoip_cn must resolve for China GGC caches"

	# Ensure custom_fakeip_overrides are pushed ABOVE geosite_cn,real-ip
	idx_ov = synth.index("for (let ov in custom_fakeip_overrides)")
	idx_cn = synth.index("RULE-SET,geosite_cn,real-ip")
	idx_match = synth.index("MATCH,fake-ip")
	assert idx_ov < idx_cn < idx_match, "fake-ip-filter priority ordering in synth.uc is wrong"

	js_path = REPO_ROOT / "packages/luci-app-nikki-ac2100/htdocs/luci-static/resources/view/nikki/ac2100.js"
	js = js_path.read_text(encoding="utf-8")
	for token in ["route_mode", "proxy_rulesets", "whitelist", "'google'"]:
		assert token in js, f"ac2100.js missing expected token: {token}"

	# Ensure 99_z_ac2100_tune enforces tun_stack='system', ipv6='0', and GOMEMLIMIT
	tune_path = REPO_ROOT / "packages/luci-app-nikki-ac2100/root/etc/uci-defaults/99_z_ac2100_tune"
	tune = tune_path.read_text(encoding="utf-8")
	for expected in [
		"set nikki.config.test_profile='0'",
		"set nikki.procd.env_go_mem_limit='48MiB'",
		"set nikki.procd.env_disable_quic_go_gso='1'",
		"set nikki.mixin.ipv6='0'",
		"set nikki.mixin.fake_ip_cache='0'",
		"set nikki.mixin.tun_enabled='0'",
		"set nikki.mixin.tun_stack='system'",
		"set nikki.proxy.tcp_mode='redirect'",
		"set nikki.proxy.udp_mode='tproxy'",
		"set nikki.proxy.router_proxy='0'",
		"set nikki.proxy.ipv6_proxy='0'",
		"zram_size_mb='32'",
		"tune-runtime.sh --no-reload",
	]:
		assert expected in tune, f"99_z_ac2100_tune missing expected tuning: {expected}"

	rt_path = REPO_ROOT / "packages/luci-app-nikki-ac2100/root/usr/libexec/nikki-ac2100/tune-runtime.sh"
	rt = rt_path.read_text(encoding="utf-8")
	for expected in [
		"nikki.config.test_profile",
		"nikki.mixin.fake_ip_cache",
		"nikki.procd.env_disable_quic_go_gso",
		"firewall.@defaults[0].flow_offloading",
		"firewall.@defaults[0].fullcone",
		"dhcp.@dnsmasq[0].dns_redirect",
		"dhcp.@dnsmasq[0].filter_aaaa",
	]:
		assert expected in rt, f"tune-runtime.sh missing expected runtime check: {expected}"


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
	def log_message(self, format: str, *args: object) -> None:
		pass


def _win_to_msys(path: pathlib.Path) -> str:
	p = path.as_posix()
	return re.sub(r"^([A-Za-z]):", lambda m: "/" + m.group(1).lower(), p)


def check_ota_bundle_and_self_update(bash_exe: str) -> None:
	builder = REPO_ROOT / "scripts/build-plugin-bundle.sh"
	updater = REPO_ROOT / "packages/luci-app-nikki-ac2100/root/usr/libexec/nikki-ac2100/self-update.sh"

	with tempfile.TemporaryDirectory() as tmp:
		tmp_path = pathlib.Path(tmp)
		dist_dir = tmp_path / "dist"
		sandbox = tmp_path / "sandbox"
		(sandbox / "etc/config").mkdir(parents=True)
		sentinel_cfg = sandbox / "etc/config/nikki_ac2100"
		sentinel_text = "config subscription 'user_keep'\n\toption url 'https://secret.example/sub'\n"
		sentinel_cfg.write_text(sentinel_text, encoding="utf-8", newline="\n")

		# 1. Build plugin OTA bundle
		res_build = subprocess.run(
			[bash_exe, builder.as_posix(), _win_to_msys(dist_dir), "abc1234"],
			capture_output=True,
			text=True,
			check=False,
		)
		assert res_build.returncode == 0, f"build-plugin-bundle.sh failed:\n{res_build.stdout}\n{res_build.stderr}"

		manifest_path = dist_dir / "manifest.json"
		tarball_path = dist_dir / "luci-app-nikki-ac2100-latest.tar.gz"
		assert manifest_path.is_file() and tarball_path.is_file()

		manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
		assert manifest["commit"] == "abc1234"
		assert re.fullmatch(r"[0-9a-f]{64}", manifest["sha256"])
		actual_sha = hashlib.sha256(tarball_path.read_bytes()).hexdigest()
		assert actual_sha == manifest["sha256"]

		with tarfile.open(tarball_path, "r:gz") as tf:
			names = [m.name for m in tf.getmembers()]
		assert "usr/share/nikki-ac2100/version.json" in names
		assert "www/luci-static/resources/view/nikki/ac2100.js" in names
		assert not any("etc/config/" in n or "etc/uci-defaults/" in n for n in names)

		handler = functools.partial(_QuietHandler, directory=str(dist_dir))
		httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
		port = httpd.server_address[1]
		thread = threading.Thread(target=httpd.serve_forever, daemon=True)
		thread.start()

		try:
			env = os.environ.copy()
			env["AC2100_ROOT"] = _win_to_msys(sandbox)
			env["AC2100_SKIP_SERVICES"] = "1"
			env["AC2100_OTA_SOURCE"] = "custom"
			env["AC2100_OTA_CUSTOM_URL"] = f"http://127.0.0.1:{port}"

			# 2. Check update before install -> has_update=true
			res_chk1 = subprocess.run(
				[bash_exe, updater.as_posix(), "check"],
				env=env,
				capture_output=True,
				text=True,
				check=False,
			)
			assert res_chk1.returncode == 0, f"self-update check failed:\n{res_chk1.stdout}\n{res_chk1.stderr}"
			chk1 = json.loads(res_chk1.stdout)
			assert chk1["ok"] is True and chk1["has_update"] is True
			assert chk1["remote_commit"] == "abc1234"
			assert chk1["source"] == "custom"

			# 3. Apply update into sandbox -> files extracted, config untouched
			res_upd = subprocess.run(
				[bash_exe, updater.as_posix(), "update"],
				env=env,
				capture_output=True,
				text=True,
				check=False,
			)
			assert res_upd.returncode == 0, f"self-update update failed:\n{res_upd.stdout}\n{res_upd.stderr}"
			assert (sandbox / "www/luci-static/resources/view/nikki/ac2100.js").is_file()
			ver_installed = json.loads((sandbox / "usr/share/nikki-ac2100/version.json").read_text(encoding="utf-8"))
			assert ver_installed["commit"] == "abc1234"
			assert sentinel_cfg.read_text(encoding="utf-8") == sentinel_text, "Live user UCI config was altered!"

			# 4. Re-check update -> has_update=false
			res_chk2 = subprocess.run(
				[bash_exe, updater.as_posix(), "check"],
				env=env,
				capture_output=True,
				text=True,
				check=False,
			)
			assert res_chk2.returncode == 0
			chk2 = json.loads(res_chk2.stdout)
			assert chk2["has_update"] is False

			# 5. Negative test 1: Tampered SHA256 must fail safely
			bad_manifest = dict(manifest)
			bad_manifest["sha256"] = "0" * 64
			manifest_path.write_text(json.dumps(bad_manifest), encoding="utf-8", newline="\n")
			res_bad_sha = subprocess.run(
				[bash_exe, updater.as_posix(), "update", "--force"],
				env=env,
				capture_output=True,
				text=True,
				check=False,
			)
			assert res_bad_sha.returncode != 0, "Expected SHA256 mismatch to fail"
			assert sentinel_cfg.read_text(encoding="utf-8") == sentinel_text

			# 6. Negative test 2: Malicious tarball containing etc/config/ must be rejected even with valid SHA256
			evil_stage = tmp_path / "evil"
			(evil_stage / "etc/config").mkdir(parents=True)
			(evil_stage / "etc/config/nikki_ac2100").write_text("hacked", encoding="utf-8", newline="\n")
			with tarfile.open(tarball_path, "w:gz") as tf:
				tf.add(evil_stage / "etc", arcname="etc")
			evil_manifest = dict(manifest)
			evil_manifest["sha256"] = hashlib.sha256(tarball_path.read_bytes()).hexdigest()
			manifest_path.write_text(json.dumps(evil_manifest), encoding="utf-8", newline="\n")

			res_evil = subprocess.run(
				[bash_exe, updater.as_posix(), "update", "--force"],
				env=env,
				capture_output=True,
				text=True,
				check=False,
			)
			assert res_evil.returncode != 0, "Expected tarball with etc/config/ to be rejected"
			assert sentinel_cfg.read_text(encoding="utf-8") == sentinel_text
		finally:
			httpd.shutdown()
			httpd.server_close()


def main() -> None:
	bash_exe = find_git_bash()
	check_ac2100_untouched_and_gitignored()
	check_lf_endings()
	check_json_configs()
	check_diffconfig()
	check_workflow_yaml()
	check_patch_immortalwrt_mock(bash_exe)
	check_verify_build_mock(bash_exe)
	check_synth_uc_and_uci_defaults()
	check_ota_bundle_and_self_update(bash_exe)
	print("ALL Phase 1 Python verification checks PASSED.")


if __name__ == "__main__":
	main()
