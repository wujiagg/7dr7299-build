#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENWRT_DIR="${1:?Usage: customize.sh <openwrt-dir>}"
PROXY_SUITE="${PROXY_SUITE:-passwall}"
USE_NEW_FW="${USE_NEW_FW:-true}"
ENABLE_RAMOOPS="${ENABLE_RAMOOPS:-true}"

echo "=== [1/5] Verify required PR #446 WPA3/IPv6/FW/SMP/TurboACC assets ==="
required_files=(
  "target/linux/mediatek/dts/mt7988a-tplink-tl-7dr7299-v1.dts"
  "target/linux/mediatek/filogic_hwifi_a73/config-6.6"
  "package/mtk/drivers/mt_wifi7/patches/980-070-mt_wifi7-fix-wtbl-group-key-and-allgen-security.patch"
  "package/mtk/drivers/mt_wifi7/patches/980-150-mt_wifi7-harden-ipv6-mat-mldv2-and-exthdr.patch"
  "package/mtk/drivers/mt_hwifi/patches/070-mt_hwifi-skip-wed-hnat-hook-on-bmc-tx.patch"
  "package/mtk/drivers/mt_hwifi/Makefile"
  "package/mtk/applications/mtk-qos/Makefile"
  "package/mtk/applications/mtk-smp/files/smp.sh"
  "package/mtk/applications/luci-app-turboacc-mtk/root/etc/config/turboacc"
  "package/mtk/applications/luci-app-turboacc-mtk/root/etc/uci-defaults/turboacc"
)
if [[ "${USE_NEW_FW}" == "true" ]]; then
  required_files+=("package/mtk/drivers/mt_hwifi/files/BE7200-20260310/WIFI_RAM_CODE_MT7992_1_1.bin")
fi
for rel in "${required_files[@]}"; do
  if [[ ! -f "${OPENWRT_DIR}/${rel}" ]]; then
    echo "ERROR: Missing expected PR #446 file: ${rel}" >&2
    exit 1
  fi
done
echo "All required PR #446 baseline files present."

echo "=== [2/5] Apply custom patches ==="
pushd "${OPENWRT_DIR}" >/dev/null

if [[ "${ENABLE_RAMOOPS}" == "true" ]]; then
  echo "Applying 001-dts-7dr7299-add-ramoops.patch ..."
  git apply --check "${REPO_ROOT}/patches/001-dts-7dr7299-add-ramoops.patch"
  git apply "${REPO_ROOT}/patches/001-dts-7dr7299-add-ramoops.patch"
else
  echo "Skipping ramoops DTS patch (ENABLE_RAMOOPS=false)."
fi

for patch in \
  002-kernel-6.6-performance-no-debug.patch \
  003-mtk-smp-7dr7299-irq-balance.patch \
  004-turboacc-bind-rate-30.patch \
  005-mt_hwifi-drop-testmode-fw.patch \
  006-mt_wifi7-harden-all-sta-unsolicit-event-bounds.patch \
  007-iwinfo-mtk-fast-l1profile-and-mtd-le.patch \
  008-mt_hwifi-harden-wsys-and-wed-mcu-bounds.patch \
  009-warp-fix-reload-teardown-wo-reset-and-ser-order.patch \
  010-mtwifi-cfg-quiesce-hnat-on-hwifi-reload.patch \
  011-kernel-fix-eth-ser-and-hnat-wdma-localout.patch \
  012-userspace-fix-rps-hotplug-qos-turboacc-mtwifi-luci.patch \
  013-kernel-fix-wo-recovery-and-sta-accounting.patch \
  014-mtwifi-validate-hnat-and-stop-credential-logging.patch \
  015-kernel-swconfig-leds-skip-down-port-stats.patch \
  016-mtk-eth-dbg-priv-ioctl-cap.patch; do
  echo "Applying ${patch} ..."
  git apply --check "${REPO_ROOT}/patches/${patch}"
  git apply "${REPO_ROOT}/patches/${patch}"
done

mtwifi_views="package/mtk/applications/luci-app-mtwifi-cfg/htdocs/luci-static/resources/view"
mtk_status_views="package/mtk/applications/luci-app-mtk-online-hosts/htdocs/luci-static/resources/view/status"
dhcp_view="feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/40_dhcp.js"
for view in \
  "${mtwifi_views}/network/mtwifi.js" \
  "${mtwifi_views}/status/mtwifi_channel_analysis.js" \
  "${mtk_status_views}/mtk_index.js" \
  "${mtk_status_views}/mtk_online_hosts.js" \
  "${dhcp_view}"; do
  node "${REPO_ROOT}/scripts/fix-luci-regressions.cjs" "${view}"
done

if [[ "${PROXY_SUITE}" == "passwall" || "${PROXY_SUITE}" == "both" ]]; then
  mapfile -t passwall_controllers < <(find feeds package -type f -path '*/luasrc/controller/passwall.lua')
  if [[ "${#passwall_controllers[@]}" -ne 1 ]]; then
    echo "ERROR: Expected exactly one PassWall controller in the build sources" >&2
    exit 1
  fi
  node "${REPO_ROOT}/scripts/fix-passwall-rule-update.cjs" "${passwall_controllers[0]}"
fi

echo "=== [2.5/5] Add Vantage feed ==="
pushd "${OPENWRT_DIR}" >/dev/null

# 添加 Vantage 官方 feed（建议锁定到稳定 tag，例如 v1.3.3）
if ! grep -q 'src-git vantage' feeds.conf 2>/dev/null; then
  echo 'src-git vantage https://github.com/anothaDev/luci-theme-vantage.git;v1.3.3' >> feeds.conf
fi

./scripts/feeds update vantage
./scripts/feeds install -p vantage luci-theme-vantage luci-app-vantage \
  luci-i18n-vantage-zh-cn luci-i18n-vantage-theme-zh-cn

popd >/dev/null

# luci-app-easytier
echo "=== Add EasyTier feed ==="
pushd "${OPENWRT_DIR}" >/dev/null

if ! grep -qE '^src-git[[:space:]]+easytier' feeds.conf 2>/dev/null; then
  echo 'src-git easytier https://github.com/EasyTier/luci-app-easytier.git' >> feeds.conf
fi

./scripts/feeds update easytier
./scripts/feeds install -p easytier luci-app-easytier

popd >/dev/null

echo "=== [3/5] Install custom rootfs overlay (umask 022) ==="
if [[ -d "${REPO_ROOT}/files" ]]; then
  umask 022
  mkdir -p "${OPENWRT_DIR}/files"
  cp -a "${REPO_ROOT}/files/." "${OPENWRT_DIR}/files/"
  find "${OPENWRT_DIR}/files" -type d -exec chmod 0755 {} +
  find "${OPENWRT_DIR}/files" -type f -exec chmod 0644 {} +
  for exec_dir in etc/init.d etc/uci-defaults usr/sbin sbin usr/bin; do
    if [[ -d "${OPENWRT_DIR}/files/${exec_dir}" ]]; then
      find "${OPENWRT_DIR}/files/${exec_dir}" -type f -exec chmod 0755 {} +
    fi
  done
  if [[ -f "${OPENWRT_DIR}/files/root/crash-archive.sh" ]]; then
    chmod 0700 "${OPENWRT_DIR}/files/root/crash-archive.sh"
  fi
fi

# 用环境变量注入 PPPoE 账号密码（Actions Secrets 或本地 export）
if [[ -n "${PPPOE_USERNAME:-}" && -n "${PPPOE_PASSWORD:-}" ]]; then
  NET_SCRIPT="${OPENWRT_DIR}/files/etc/uci-defaults/zzz-7dr7299-network"
  if [[ -f "${NET_SCRIPT}" ]]; then
    sed -i "s|uci set network.wan.username=''|uci set network.wan.username='${PPPOE_USERNAME}'|" "${NET_SCRIPT}"
    sed -i "s|uci set network.wan.password=''|uci set network.wan.password='${PPPOE_PASSWORD}'|" "${NET_SCRIPT}"
    echo "PPPoE credentials injected into uci-defaults"
  else
    echo "WARN: ${NET_SCRIPT} not found, skip PPPoE inject" >&2
  fi
fi

echo "=== [4/5] Prepare .config (PROXY_SUITE=${PROXY_SUITE}, USE_NEW_FW=${USE_NEW_FW}) ==="
cp "${REPO_ROOT}/configs/tl-7dr7299-v1.config" "${OPENWRT_DIR}/.config"

if [[ "${USE_NEW_FW}" != "true" ]]; then
  sed -i 's/^CONFIG_MTK_HWIFI_FW_BE7200=y$/# CONFIG_MTK_HWIFI_FW_BE7200 is not set/' .config
  sed -i 's/^CONFIG_MTK_HWIFI_FW_BE7200_20260310=y$/# CONFIG_MTK_HWIFI_FW_BE7200_20260310 is not set/' .config
fi

disable_passwall() {
  sed -i 's/^CONFIG_PACKAGE_luci-app-passwall\(.*\)=y$/# CONFIG_PACKAGE_luci-app-passwall\1 is not set/' .config
  sed -i 's/^CONFIG_PACKAGE_luci-i18n-passwall-zh-cn=y$/# CONFIG_PACKAGE_luci-i18n-passwall-zh-cn is not set/' .config
}

case "${PROXY_SUITE}" in
  passwall)
    echo "Proxy suite: PassWall (Sing-box single-core)"
    ;;
  homeproxy)
    echo "Proxy suite: HomeProxy (Sing-box native)"
    disable_passwall
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-homeproxy=y
CONFIG_PACKAGE_luci-i18n-homeproxy-zh-cn=y
EOF
    ;;
  both)
    echo "Proxy suite: PassWall (Sing-box) + HomeProxy"
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-homeproxy=y
CONFIG_PACKAGE_luci-i18n-homeproxy-zh-cn=y
EOF
    ;;
  none)
    echo "Proxy suite: None"
    disable_passwall
    ;;
  *)
    echo "ERROR: Unsupported PROXY_SUITE=${PROXY_SUITE}" >&2
    exit 1
    ;;
esac

env -u MAKEFLAGS make defconfig

echo "=== [5/5] Fail-fast audit of resolved .config, overlays & patched files ==="
must_have_config=(
  '^CONFIG_TARGET_mediatek_filogic_hwifi_a73_DEVICE_tplink_tl-7dr7299-v1=y$'
  '^CONFIG_KERNEL_DEBUG_FS=y$'
  '^CONFIG_PACKAGE_dnsmasq-full=y$'
  '^CONFIG_PACKAGE_dnsmasq_full_nftset=y$'
  '^CONFIG_PACKAGE_mtk-qos=y$'
#  '^CONFIG_PACKAGE_adguardhome=y$'
  '^CONFIG_PACKAGE_luci-app-ddns-go=y$'
  '^CONFIG_PACKAGE_px5g-standalone=y$'
)
for pat in "${must_have_config[@]}"; do
  grep -q "${pat}" .config || {
    echo "ERROR: Required .config line missing after defconfig: ${pat}" >&2
    exit 1
  }
done
if grep -q '^CONFIG_PACKAGE_dnsmasq=y$' .config; then
  echo "ERROR: Minimal dnsmasq is still enabled alongside dnsmasq-full!" >&2
  exit 1
fi
if [[ "${USE_NEW_FW}" == "true" ]]; then
  grep -q '^CONFIG_MTK_HWIFI_FW_BE7200=y$' .config && grep -q '^CONFIG_MTK_HWIFI_FW_BE7200_20260310=y$' .config || {
    echo "ERROR: BE7200-20260310 firmware option dropped by defconfig!" >&2
    exit 1
  }
fi

# Verify kernel, smp, turboacc, and rootfs overlay fixes
grep -q '^CONFIG_CPU_FREQ_DEFAULT_GOV_PERFORMANCE=y$' target/linux/mediatek/filogic_hwifi_a73/config-6.6 || {
  echo "ERROR: Kernel CPUFreq default governor is not performance!" >&2; exit 1; }
grep -q '^# CONFIG_DEBUG_INFO is not set$' target/linux/mediatek/filogic_hwifi_a73/config-6.6 || {
  echo "ERROR: Kernel DEBUG_INFO is still enabled!" >&2; exit 1; }
grep -q '^CONFIG_HZ_250=y$' target/linux/mediatek/filogic_hwifi_a73/config-6.6 || {
  echo "ERROR: Kernel HZ_250 is not enabled!" >&2; exit 1; }
grep -q '^CONFIG_PREEMPT_VOLUNTARY=y$' target/linux/mediatek/filogic_hwifi_a73/config-6.6 || {
  echo "ERROR: Kernel PREEMPT_VOLUNTARY is not enabled!" >&2; exit 1; }
grep -q "option governor0 'performance'" "${OPENWRT_DIR}/files/etc/config/cpufreq" || {
  echo "ERROR: files/etc/config/cpufreq performance lock missing!" >&2; exit 1; }
grep -q "packet_steering='1'" "${OPENWRT_DIR}/files/etc/uci-defaults/zzz-7dr7299-rps" || {
  echo "ERROR: files/etc/uci-defaults/zzz-7dr7299-rps missing!" >&2; exit 1; }
test -x "${OPENWRT_DIR}/files/root/crash-archive.sh" && sh -n "${OPENWRT_DIR}/files/root/crash-archive.sh" || {
  echo "ERROR: files/root/crash-archive.sh missing, non-executable, or invalid shell syntax!" >&2; exit 1; }
test -x "${OPENWRT_DIR}/files/etc/uci-defaults/zzz-7dr7299-hardening" && sh -n "${OPENWRT_DIR}/files/etc/uci-defaults/zzz-7dr7299-hardening" || {
  echo "ERROR: files/etc/uci-defaults/zzz-7dr7299-hardening missing, non-executable, or invalid shell syntax!" >&2; exit 1; }
grep -c 'CPU3_AFFINITY="\$wifi1_irq \$wifi2_irq \$eth_rx3 \$usb_irq"' package/mtk/applications/mtk-smp/files/smp.sh | grep -q '^3$' || {
  echo "ERROR: mtk-smp IRQ balance patch must isolate WED IRQ onto CPU3 for num_of_wifi=0/1/2 (expected 3 matches)!" >&2; exit 1; }
grep -Fq 'ccif_wo_irq=243' package/mtk/applications/mtk-smp/files/smp.sh || {
  echo "ERROR: mtk-smp ccif_wo_irq binding missing!" >&2; exit 1; }
grep -Fq '^[0-9]+:$' package/mtk/applications/mtk-smp/files/smp.sh || {
  echo "ERROR: mtk-smp get_virtual_irq colon regex fix missing!" >&2; exit 1; }
grep -q "option fastpath_mh_eth_hnat_bind_rate '30'" package/mtk/applications/luci-app-turboacc-mtk/root/etc/config/turboacc || {
  echo "ERROR: turboacc config bind_rate=30 missing!" >&2; exit 1; }
grep -q "option tcpcca 'bbr'" package/mtk/applications/luci-app-turboacc-mtk/root/etc/config/turboacc || {
  echo "ERROR: turboacc config tcpcca=bbr missing!" >&2; exit 1; }
if grep -q 'cur_bind_rate.*=.*"30"' package/mtk/applications/luci-app-turboacc-mtk/root/etc/uci-defaults/turboacc; then
  echo "ERROR: uci-defaults/turboacc still downgrades bind_rate 30 -> 5!" >&2; exit 1;
fi
grep -Fq 'rm -f $(1)/lib/firmware/WIFI_RAM_CODE_MT7992_1_1_TESTMODE.bin' package/mtk/drivers/mt_hwifi/Makefile || {
  echo "ERROR: mt_hwifi TESTMODE firmware drop patch missing!" >&2; exit 1; }
test -f package/mtk/drivers/mt_wifi7/patches/990-mt_wifi7-harden-all-sta-unsolicit-event-bounds.patch || {
  echo "ERROR: mt_wifi7 990 UniEventAllSta bounds patch missing!" >&2; exit 1; }
test -f package/network/utils/iwinfo/patches/123-iwinfo-mtk-fast-l1profile-and-mtd-le.patch || {
  echo "ERROR: iwinfo 123 fast-l1profile/MTD-LE patch missing!" >&2; exit 1; }
test -f package/mtk/drivers/mt_hwifi/patches/140-mt_hwifi-harden-wsys-and-wed-mcu-bounds.patch || {
  echo "ERROR: mt_hwifi 140 wsys/wed bounds patch missing!" >&2; exit 1; }
test -f package/mtk/drivers/warp/patches/065-warp-fix-reload-teardown-wo-reset-and-ser-order.patch || {
  echo "ERROR: warp 065 reload teardown/WO-reset patch missing!" >&2; exit 1; }
grep -qxF '065-warp-fix-reload-teardown-wo-reset-and-ser-order.patch' package/mtk/drivers/warp/patches/series || {
  echo "ERROR: warp patches/series missing 065 entry!" >&2; exit 1; }
grep -qxF '066-warp-propagate-wo-recovery-errors.patch' package/mtk/drivers/warp/patches/series || {
  echo "ERROR: warp patches/series missing 066 entry!" >&2; exit 1; }
node "${REPO_ROOT}/tests/mtwifi-hnat.test.cjs" package/mtk/applications/mtwifi-cfg/files/mtwifi-cfg/mtwifi_cfg
test -f target/linux/mediatek/vendor-patches-6.6/99994-net-ethernet-mtk-eth-hnat-ser-wdma-localout-fixes.patch || {
  echo "ERROR: kernel 99994 eth SER / hnat WDMA / local_out patch missing!" >&2; exit 1; }
grep -Fq '"iface"' target/linux/mediatek/filogic_hwifi_a73/base-files/etc/hotplug.d/iface/30-ext-devices-rps-setting || {
  echo "ERROR: 30-ext-devices-rps-setting iface storm guard missing!" >&2; exit 1; }
grep -q '^START=92$' package/mtk/applications/mtk-qos/files/mtk_qos.init || {
  echo "ERROR: mtk_qos START=92 ordering fix missing!" >&2; exit 1; }
grep -Fq '0x10000' package/mtk/applications/luci-app-mtk-online-hosts/htdocs/luci-static/resources/view/status/mtk_online_hosts.js || {
  echo "ERROR: mtk_online_hosts.js IPv6 hostid 0x10000 fix missing!" >&2; exit 1; }
grep -q '^CCKTxStream=0$' package/mtk/drivers/wifi-profile/files/mt7992/mt7992.b1.dat || {
  echo "ERROR: mt7992.b1.dat CCKTxStream=0 fix missing!" >&2; exit 1; }

echo "Pre-build V6.3 configuration & patch audit PASSED."
popd >/dev/null
