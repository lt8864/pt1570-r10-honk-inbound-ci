#!/usr/bin/env bash
# Prepare rtl9617c-immortalwrt (taurus) tree for PT1570-R10-4GE + honk-inbound.
# Inputs (env): OPENWRT_DIR, HONK_SRC, PKGS_DIR, CONFIG_SEED, OVERLAY_DIR, META_DIR,
#               DISABLE_FLOW_OFFLOAD (true/false)
set -euo pipefail

: "${OPENWRT_DIR:?}" "${HONK_SRC:?}" "${PKGS_DIR:?}" "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
META_DIR="${META_DIR:-$OPENWRT_DIR/../artifacts-meta}"
mkdir -p "$META_DIR"
export GIT_TERMINAL_PROMPT=0

cd "$OPENWRT_DIR"

# --- 1. Fail fast: profile and package definitions must exist ---
# target 是 taurus/generic（不是 rtl9617c），profile youhua_pt1570_r10_4ge，
# DTS rtl9617c-pt1570-r10-4ge。行尾精确匹配防误配其它 pt1570 机型。
if ! grep -qs "define Device/youhua_pt1570_r10_4ge$" target/linux/taurus/image/Makefile; then
  echo "::error::Device/youhua_pt1570_r10_4ge not found in target/linux/taurus/image/Makefile (wrong repo/branch?)."
  grep -rhoE 'define Device/[A-Za-z0-9_-]*pt1570[A-Za-z0-9_-]*' \
    target/linux/taurus/image/ 2>/dev/null | sort -u || true
  exit 1
fi
test -f target/linux/taurus/dts/rtl9617c-pt1570-r10-4ge.dts
grep -q '^BOARD:=taurus$' target/linux/taurus/Makefile
# honk check_kernel 只认 .ko 文件，sch_ingress 必须是 =m（上游 workflow 硬前提）
if ! grep -qx 'CONFIG_NET_SCH_INGRESS=m' target/linux/taurus/config-6.18; then
  echo "::error::CONFIG_NET_SCH_INGRESS=m missing in taurus config-6.18; honk will report kernel_module_missing"
  exit 1
fi
# honk-inbound 源码与 daeuniverse 包定义必须齐全；native-ui 靠
# ci/fetch-doona.sh 拉 pins.env 锁定的 doona 并嵌入，缺了就不是 honk+doona。
test -f "$HONK_SRC/Cargo.toml"
test -f "$HONK_SRC/ci/fetch-doona.sh"
test -f "$HONK_SRC/.github/ci/pins.env"
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin; do
  test -f "$PKGS_DIR/$name/Makefile"
done
grep -m1 '^version' "$HONK_SRC/Cargo.toml" || true

# --- 2. Feeds ---
# 上游 workflow 已验证的硬前提，缺一不可：
# - video feed 在 rtl9617c 上拽进 qt 依赖递归，defconfig 直接报错，关掉；
# - honk feed（kenzok8 预编译版）与我们注入的 daeuniverse honk 同名，
#   必须关掉，否则包名遮蔽、选到预编译版；
# - rtl9617c feed 的 PON/PE/WFO 包是 git 子模块，不 init 则目录为空；
# - openwrt-fttr Kconfig 自依赖让 defconfig 报 recursive dependency。
sed -i 's|^src-git video |#src-git video |' feeds.conf.default
sed -i 's|^src-git honk |#src-git honk |' feeds.conf.default
grep -E '^#?src-git' feeds.conf.default
./scripts/feeds update -a
git -C feeds/rtl9617c submodule update --init --recursive --depth 1
FTTR_MK=feeds/rtl9617c/openwrt-fttr/fttr/Makefile
if [ -f "$FTTR_MK" ]; then
  sed -i -e 's|+FTTR_PLATFORM_FIBERHOME_AN4475_G2:kmod-fiberhome-fsl ||g' \
         -e 's|+FTTR_PLATFORM_FIBERHOME_AN4475_G2:ip-full ||g' "$FTTR_MK"
fi
./scripts/feeds install -a
# DEVICE_PACKAGES 的 PON/PE/WFO 包必须真实存在（子模块没拉下来会在 defconfig
# 时被静默丢弃，固件缺 PON 功能还不报错）
for d in rtl9617c-pon-control rtl9617c-pe-offload rtl9617c-wfo; do
  if [ ! -f "feeds/rtl9617c/$d/Makefile" ]; then
    echo "::error::feeds/rtl9617c/$d/Makefile missing (submodule not fetched)"
    exit 1
  fi
done

# feed 里若也有 honk/luci-app-honk，删符号链接，避免选到 feed 版而非注入版。
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf vmlinux-btf-builtin; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done

# --- 3. Inject packages ---
# daeuniverse 包定义只注入四个；honk-inbound 源码放 package/daeuniverse/honk/src
# （包 Makefile 的 HONK_SRC 预期位置），doona 由 native-ui 内嵌。
mkdir -p package/daeuniverse
for name in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf-builtin; do
  rm -rf "package/daeuniverse/$name"
  cp -a "$PKGS_DIR/$name" "package/daeuniverse/$name"
done
mkdir -p package/daeuniverse/honk/src
rsync -a --exclude .git "$HONK_SRC/" package/daeuniverse/honk/src/

# --- 4. Kernel fragment: taurus config-6.18 没有 DEBUG_INFO/BTF ---
# honk 是 CO-RE eBPF，没有 BTF 直接起不来。种子 config 的 CONFIG_KERNEL_* 与
# 这里的 fragment 双写，kernel prepare 后再由 verify-kernel.sh 查生成结果。
set_kernel_symbol() {
  local file="$1" sym="$2" val="$3"
  if grep -qE "^(# )?${sym}(=| is not set)" "$file"; then
    if [ "$val" = "n" ]; then
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@# ${sym} is not set@" "$file"
    else
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@${sym}=${val}@" "$file"
    fi
  elif [ "$val" = "n" ]; then
    echo "# ${sym} is not set" >> "$file"
  else
    echo "${sym}=${val}" >> "$file"
  fi
}

shopt -s nullglob
kernel_configs=(target/linux/taurus/config-* target/linux/taurus/*/config-*)
if [ "${#kernel_configs[@]}" -eq 0 ]; then
  echo "::warning::No target/linux/taurus/**/config-* found; verify-kernel.sh will check the result."
else
  for f in "${kernel_configs[@]}"; do
    [ -f "$f" ] || continue
    echo "kernel fragment: $f"
    for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
               CONFIG_NET_SCHED CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS \
               CONFIG_NET_EGRESS CONFIG_NET_NS CONFIG_BPF_EVENTS \
               CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF \
               CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE; do
      set_kernel_symbol "$f" "$sym" y
    done
    set_kernel_symbol "$f" CONFIG_DEBUG_INFO_REDUCED n
  done
  # 提前暴露 fragment 没改到的问题，别等 toolchain 编完才在 verify 阶段发现。
  echo "kernel fragment BPF/BTF symbols after edit:"
  grep -H -E '^CONFIG_(DEBUG_INFO|DEBUG_INFO_BTF|FUNCTION_TRACER|DYNAMIC_FTRACE|BPF|BPF_SYSCALL|BPF_JIT|CGROUP_BPF)=' \
    "${kernel_configs[@]}" || true
  if ! grep -qsx 'CONFIG_DEBUG_INFO_BTF=y' "${kernel_configs[@]}"; then
    echo "::error::CONFIG_DEBUG_INFO_BTF=y not present in any taurus kernel fragment after edit"
    exit 1
  fi
fi

# --- 5. Files overlay: bpffs 开机挂载 + (可选) 关闭 flow offload ---
mkdir -p files
cp -a "$OVERLAY_DIR/." files/
chmod +x files/etc/init.d/bpffs 2>/dev/null || true
if [ "${DISABLE_FLOW_OFFLOAD:-true}" = "true" ]; then
  chmod +x files/etc/uci-defaults/99-honk-flow-offload 2>/dev/null || true
  echo "overlay: bpffs init + disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-honk-flow-offload
  echo "overlay: bpffs init only; flow offloading left at source default (test honk carefully)"
fi

# --- 6. Config seed + defconfig + assertions ---
cp "$CONFIG_SEED" .config
make defconfig

fail=0
for sym in \
  CONFIG_TARGET_taurus \
  CONFIG_TARGET_taurus_generic \
  CONFIG_TARGET_taurus_generic_DEVICE_youhua_pt1570_r10_4ge \
  CONFIG_DEVEL \
  CONFIG_CCACHE \
  CONFIG_PACKAGE_luci \
  CONFIG_PACKAGE_honk \
  CONFIG_PACKAGE_luci-app-honk \
  CONFIG_PACKAGE_vmlinux-btf-builtin \
  CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf \
  CONFIG_PACKAGE_kmod-veth \
  CONFIG_KERNEL_DEBUG_INFO_BTF
do
  if ! grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y was dropped by defconfig (unmet dependency or wrong feed/profile)."
    grep -E "^#? ?${sym}(=| is not set)" .config || true
    fail=1
  fi
done

# honk 的 control.sh 会拒绝与 dae/daed/mihomo/sing-box 等冲突进程同跑；
# 固件里就不该默认带它们。
for sym in CONFIG_PACKAGE_dae CONFIG_PACKAGE_daed \
           CONFIG_PACKAGE_mihomo CONFIG_PACKAGE_sing-box; do
  if grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y conflicts with honk; remove it from the config seed/defaults."
    fail=1
  fi
done

# run #1 教训：firewall(fw3) 与 firewall4 同时 =y 时，defconfig 不报错，
# 要等 target/linux install 组装 rootfs 时 apk 才因 uci-firewall 冲突失败，
# 白烧近 2 小时。必须在 prepare 阶段就断言：只要 firewall4，不要 fw3。
grep -E '^(# )?CONFIG_(PACKAGE_firewall|PACKAGE_firewall4|DEFAULT_firewall|DEFAULT_firewall4)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_firewall4=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall4=y missing after defconfig."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_firewall=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall=y (fw3) selected alongside firewall4; both provide uci-firewall and apk rootfs assembly will fail at target/install."
  fail=1
fi

# run #3 教训：DEVICE_PACKAGES 含 ip-full（MODULE_DEFAULT_ip-full=y），
# 全局默认 ip-tiny=y，两者都 PROVIDES ip 且互相 conflicts，同样要等
# target/linux install 组装 rootfs 时 apk 才失败。prepare 阶段断言：
# 只要 ip-full，不要 ip-tiny。
grep -E '^(# )?CONFIG_(PACKAGE_ip-full|PACKAGE_ip-tiny|MODULE_DEFAULT_ip-full)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_ip-full=y' .config; then
  echo "::error::CONFIG_PACKAGE_ip-full=y missing after defconfig (device packages require ip-full)."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_ip-tiny=y' .config; then
  echo "::error::CONFIG_PACKAGE_ip-tiny=y selected alongside device ip-full; both provide ip and apk rootfs assembly will fail at target/install."
  fail=1
fi

# dnsmasq/dnsmasq-full 同变体组（上游 taurus.config 选普通 dnsmasq，
# dnsmasq-full 与 odhcpd IPv6 冲突）：断言只选 dnsmasq。
grep -E '^(# )?CONFIG_(PACKAGE_dnsmasq|PACKAGE_dnsmasq-full)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_dnsmasq=y' .config; then
  echo "::error::CONFIG_PACKAGE_dnsmasq=y missing after defconfig."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_dnsmasq-full=y' .config; then
  echo "::error::CONFIG_PACKAGE_dnsmasq-full=y selected alongside dnsmasq; variant conflict will fail apk rootfs assembly."
  fail=1
fi

[ "$fail" -eq 0 ] || exit 1

./scripts/diffconfig.sh > "$META_DIR/diffconfig.txt" || true
cp .config "$META_DIR/defconfig.config"
echo "prepare OK: youhua_pt1570_r10_4ge + honk-inbound/luci-app-honk/vmlinux-btf-builtin selected, BTF+ccache enabled"
grep -E '^(CONFIG_TARGET_|CONFIG_DEVEL=|CONFIG_CCACHE=|CONFIG_PACKAGE_(honk|luci-app-honk)=|CONFIG_KERNEL_DEBUG_INFO_BTF=)' .config
