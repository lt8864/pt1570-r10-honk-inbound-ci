# PT1570-R10-4GE ImmortalWrt + honk-inbound 云编译

友华 PT1570-R10-4GE（RTL9617C，target `taurus/generic`，profile
`youhua_pt1570_r10_4ge`，内核 6.18）集成 honk-inbound（源码编译，
defaults+ebpf,native-ui，doona 内嵌）的 GitHub Actions 脚手架。
结构借鉴 2026-12-24 已成功出固件的 ZTE G7615+G7615V2 honk-inbound 版。

## 用法

把本目录内容放到一个仓库根目录，Actions → Run workflow，默认参数：
`lt8864/rtl9617c-immortalwrt@master` + `6106757-lab/honk-inbound@6.6-rc`，
首次开机关闭 flow offload。

## 关键逻辑（都是实跑教训，不要改回去）

- target 是 `taurus` 不是 `rtl9617c`；产物
  `*-youhua_pt1570_r10_4ge-squashfs-sysupgrade.itb` + `*-recovery.itb`，
  manifest 是单个 target 级文件。
- feeds：关 `video`（qt 依赖递归）和 `honk`（kenzok8 预编译版与注入的
  daeuniverse honk 同名遮蔽）；`rtl9617c` feed 必须 init 子模块；
  openwrt-fttr Kconfig 自依赖 sed 修复。
- clang-18/ld.lld-18 是 PE 裸机固件硬前提，做无版本号符号链接。
- PROVIDES 冲突对显式选边并在 prepare 断言：firewall4（关 fw3）、
  ip-full（关 ip-tiny）、dnsmasq（关 dnsmasq-full）。defconfig 不报错、
  组装 rootfs 时 apk 才失败的坑，prepare 阶段几分钟内暴露。
- ccache 需 `CONFIG_DEVEL=y`；缓存路径 `openwrt/.ccache`，restore/save
  前缀一致且 always-save。
- honk 编完**不删** Rust/cargo target（AUTOREBUILD 会重编 honk），
  **不删** `openwrt/.git`/feeds `.git`（REVISION=unknown 使 base-files
  apk 版本非法）；Build firmware 前校验 REVISION 非 unknown。
- 不设 `HONK_VERSION_OVERRIDE`；内核 BTF 双写（种子 + fragment patch）
  并在 `target/linux/compile` 后验证生成配置。
- `CONFIG_NET_SCH_INGRESS=m` 是 honk check_kernel 硬前提，prepare 断言。

## 刷机警告

- 认准镜像名含 `youhua_pt1570_r10_4ge`，刷前确认
  `cat /tmp/sysinfo/board_name` 为 `youhua,pt1570-r10-4ge`，并备份
  factory/原厂分区与校准数据。
- honk 默认禁用：先在 LuCI「服务 → Honk」初始化、配好节点再启用。
- flow offload 首次开机默认关（硬件卸载可能绕过 honk eBPF）；
  要打开：LuCI 网络→防火墙勾选流量分载，或
  `uci set firewall.@defaults[0].flow_offloading='1'` 后 commit 并重启
  firewall，开后实测 honk 分流是否仍命中。
- doona 面板端口不要暴露到 WAN。
