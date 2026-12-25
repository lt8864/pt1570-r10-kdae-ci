# PT1570-R10-4GE ImmortalWrt + kdae/daed 云编译

友华 PT1570-R10-4GE（RTL9617C，target `taurus/generic`，profile
`youhua_pt1570_r10_4ge`，内核 6.18）集成 **kdae + luci-app-daed** 的
GitHub Actions 固件。**不含 honk**。

## 组成

- 源码：`lt8864/rtl9617c-immortalwrt@master`，基准包集 `configs/taurus.config`
  锁单机型。
- `daed`：QiuSimons/luci-app-daed（默认分支 `kix`）自带的 daed 包定义
  （dae-wing API/UI + dae-core），core 换成 `olicesx/dae@kdae`
  （dae 架构重构分支，Go + eBPF C，cilium/ebpf CO-RE；prepare 阶段
  patch 并断言 clone 目标与精确 SHA）。
- `luci-app-daed`：同仓库 LuCI 界面，依赖 `+daed`。
- BTF 用内核自带（`DAED_USE_KERNEL_BTF`，种子开 DEBUG_INFO/BTF），
  不用外部 vmlinux-btf blob。
- Go 工具链由 packages feed `golang/host` 提供（默认 1.27；
  kdae `go.mod` 要求 go 1.27.4）。

## 用法

把本目录放到仓库根目录，Actions 手动 Run workflow，默认参数即可：
source `lt8864/rtl9617c-immortalwrt@master`、dae `olicesx/dae@kdae`、
luci-daed `QiuSimons/luci-app-daed@kix`、`disable_flow_offload=true`。

产物（artifact，保留 30 天）：
- `pt1570-r10-4ge-immortalwrt-kdae-<source_sha>`：固件镜像
- `pt1570-r10-kdae-meta`：manifest/full.config/SHA256SUMS/BUILD-INFO
- `pt1570-r10-kdae-apk`：daed/luci-app-daed apk（重装备用）

## 刷机提醒

- 认准 `*-youhua_pt1570_r10_4ge-squashfs-sysupgrade.itb` 刷机；
  包内 `recovery.itb` 是 initramfs 恢复镜像，别混用。
- 刷前备份原厂/当前固件与配置。
- daed **默认禁用**（`/etc/config/daed` enabled=0，监听 `0.0.0.0:2023`）：
  刷完在 LuCI「服务 → Daed」里配好节点/订阅再启用；daed 自带 WebUI
  在 2023 端口，**不要暴露到 WAN**。
- flow offload 首次开机默认关（硬件卸载流可能绕过 dae 的 TC/eBPF）。
  想开：LuCI 网络→防火墙勾软件/硬件流量分载，或
  `uci set firewall.@defaults[0].flow_offloading='1'` 后 commit 并重启
  firewall；开了之后 dae 分流失效就先关硬件分载再试。
- bpffs 开机自动挂载（overlay init 脚本）。

## 构建要点（借鉴近期成功固件的教训）

- prepare 阶段 fail-fast 断言：profile、defconfig 后 daed/luci-app-daed/
  内核 BTF/XDP_SOCKETS、冲突对三对（firewall4/fw3、ip-full/ip-tiny、
  dnsmasq/dnsmasq-full）显式选边、honk/dae/mihomo/sing-box 不在。
- feeds 关 kenzok8 honk feed 与 video feed；删 feed 同名 symlink 防
  daed/luci-app-daed 被 feed 版遮蔽。
- 不删 Go 工具链/daed build target、不删 `openwrt/.git` 与 feeds `.git`
  （autorebuild 与 REVISION=unknown 两轮教训），REVISION 前置校验。
- ccache 配 `CONFIG_DEVEL=y`、路径 `openwrt/.ccache`、always-save、
  restore 后重设 5G 上限。
- toolchain 缓存：`staging_dir/host|hostpkg|toolchain-*` +
  `build_dir/host|hostpkg|toolchain-*`（含 tools/toolchain stamp 与
  各 host 包 `.built`，缺 stamp 会在 world 阶段重编），key 精确绑定
  源码 SHA + config/prepare/workflow/feeds hash，无 restore-keys
  近似匹配。命中且断言（gcc 可执行、stamp 齐全）通过则跳过
  tools/toolchain 整步，断言失败自动丢弃缓存回退正常编译。
  前提是 runner 路径固定（staging 内有绝对路径引用）；换仓库名或
  自托管 runner 时缓存自动失效回退，不会编出坏固件。
- 固件镜像先上传、再 verify，verify bug 不绑架已编出的固件；
  失败上传 logs + defconfig。
