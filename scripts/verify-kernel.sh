#!/usr/bin/env bash
# Verify the prepared kernel .config has what dae/kdae eBPF datapath needs.
# Run after: make target/linux/compile (prepare alone does not generate .config)
set -euo pipefail

: "${OPENWRT_DIR:?}"
cd "$OPENWRT_DIR"

# 注意：build_dir/toolchain-*/linux-*/.config 是 toolchain kernel-headers 的
# 精简配置，不是目标内核配置（run #2 就误查了它，误报缺 BTF）。
# 目标内核配置在 build_dir/target-*/linux-<target>_<subtarget>/linux-*/.config。
echo "kernel .config candidates:"
find build_dir -path '*linux-*/.config' -type f | sort || true
kconfig="$(find build_dir -path 'build_dir/target-*/linux-*/linux-*/.config' -type f | sort | head -n1)"
if [ -z "$kconfig" ]; then
  kconfig="$(find build_dir -path '*linux-*/.config' -type f \
    ! -path 'build_dir/toolchain-*' | sort | head -n1)"
fi
if [ -z "$kconfig" ]; then
  echo "::error::target kernel .config not found under build_dir/target-*; did target/linux/compile run?"
  exit 1
fi
echo "kernel config: $kconfig"

fail=0
for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
           CONFIG_NET_CLS_ACT CONFIG_DEBUG_INFO_BTF CONFIG_XDP_SOCKETS CONFIG_CGROUPS; do
  if grep -qx "${sym}=y" "$kconfig"; then
    echo "ok      ${sym}=y"
  else
    echo "::error::${sym} is not =y in kernel config (taurus config-6.18 lacks BTF)"
    grep -E "^#? ?${sym}(=| is not set)" "$kconfig" || echo "  (absent)"
    fail=1
  fi
done

for sym in CONFIG_NET_XGRESS CONFIG_NET_INGRESS CONFIG_NET_EGRESS \
           CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE CONFIG_BPF_EVENTS \
           CONFIG_NET_CLS_BPF CONFIG_VETH CONFIG_NF_TABLES \
           CONFIG_NFT_QUEUE CONFIG_NETFILTER_NETLINK_QUEUE; do
  if grep -qE "^${sym}=[ym]$" "$kconfig"; then
    echo "ok      $(grep -E "^${sym}=" "$kconfig")"
  else
    echo "::warning::${sym} not enabled (=y/=m) in kernel config"
  fi
done

[ "$fail" -eq 0 ] || exit 1
echo "kernel BPF/BTF check OK"
