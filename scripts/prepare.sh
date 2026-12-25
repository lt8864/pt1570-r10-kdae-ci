#!/usr/bin/env bash
# Prepare rtl9617c-immortalwrt (taurus) tree for PT1570-R10-4GE + kdae/daed.
# Inputs (env): OPENWRT_DIR, DAE_SRC, DAED_PKGS_DIR, DAE_REPO, DAE_SHA,
#               CONFIG_SEED, OVERLAY_DIR, META_DIR, DISABLE_FLOW_OFFLOAD (true/false)
set -euo pipefail

: "${OPENWRT_DIR:?}" "${DAE_SRC:?}" "${DAED_PKGS_DIR:?}" "${DAE_REPO:?}" "${DAE_SHA:?}" "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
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
# dae 的 TC ingress 挂载依赖 sch_ingress，必须是 =m（与 honk 版同一硬前提）
if ! grep -qx 'CONFIG_NET_SCH_INGRESS=m' target/linux/taurus/config-6.18; then
  echo "::error::CONFIG_NET_SCH_INGRESS=m missing in taurus config-6.18; dae TC ingress will fail"
  exit 1
fi
# kdae 源码（olicesx/dae@kdae，dae 重构分支）与 QiuSimons 包定义必须齐全。
# luci-app-daed 依赖 +daed；daed 包定义在同一仓库 daed/ 下（dae-wing+dae-core），
# 我们把 dae-core 的 clone 目标换成 kdae（见第 3 节 patch+断言）。
test -f "$DAE_SRC/go.mod"
test -f "$DAE_SRC/control/control.go"
test -f "$DAED_PKGS_DIR/daed/Makefile"
test -f "$DAED_PKGS_DIR/luci-app-daed/Makefile"
grep -E '^go ' "$DAE_SRC/go.mod" || true
grep -E '^LUCI_DEPENDS' "$DAED_PKGS_DIR/luci-app-daed/Makefile" 

# --- 2. Feeds ---
# 上游 workflow 已验证的硬前提，缺一不可：
# - video feed 在 rtl9617c 上拽进 qt 依赖递归，defconfig 直接报错，关掉；
# - honk feed（kenzok8 预编译版）本版不用 honk，且可能带同名代理包，
#   关掉防遮蔽；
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

# packages/luci feed 里很可能也有 daed/luci-app-daed/dae 同名包，删符号链接，
# 避免选到 feed 版而非注入版（honk 同理，本版明确不要）。
for name in daed luci-app-daed dae honk luci-app-honk vmlinux-btf vmlinux-btf-builtin; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done

# --- 3. Inject packages ---
# QiuSimons/luci-app-daed 仓库自带 daed + luci-app-daed 两个包定义，
# 按其 README 放 package/dae/ 下。daed 的 Build/Prepare 会 clone
# dae-wing 与 dae-core（默认 daeuniverse/dae@CORE_HASH_SHORT）；
# 这里把 dae-core 换成 olicesx/dae@kdae 的精确 SHA，并同步
# GOEXPERIMENT 到 kdae Makefile 的 DEFAULT_GOEXPERIMENT 全集。
mkdir -p package/dae
for name in daed luci-app-daed; do
  rm -rf "package/dae/$name"
  cp -a "$DAED_PKGS_DIR/$name" "package/dae/$name"
done
DAED_MK=package/dae/daed/Makefile
python3 - "$DAED_MK" "$DAE_REPO" "$DAE_SHA" "$DAE_SRC" <<'PYEOF'
import pathlib, re, sys
mk, repo, sha = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
dae_src = pathlib.Path(sys.argv[4])
t = mk.read_text()
old_clone = "git clone https://github.com/daeuniverse/dae $(PKG_BUILD_DIR)/dae-core"
new_clone = f"git clone https://github.com/{repo}.git $(PKG_BUILD_DIR)/dae-core"
assert old_clone in t, "dae-core clone line not found; upstream Makefile changed"
t = t.replace(old_clone, new_clone)
old_co = "git -C $(PKG_BUILD_DIR)/dae-core checkout $(CORE_HASH_SHORT)"
new_co = f"git -C $(PKG_BUILD_DIR)/dae-core checkout {sha}"
assert old_co in t, "dae-core checkout line not found; upstream Makefile changed"
t = t.replace(old_co, new_co)
old_exp = "GOEXPERIMENT=newinliner,simd"
new_exp = "GOEXPERIMENT=newinliner,simd,heapminimum512kib,randomizedheapbase64"
assert old_exp in t, "GOEXPERIMENT line not found"
t = t.replace(old_exp, new_exp)
# AppVersion 里的 core 标识同步为 kdae SHA，别再显示旧 core-5db27a0
old_ver = "CORE_VERSION:=core-5db27a0"
new_ver = f"CORE_VERSION:=core-{sha[:7]}"
assert old_ver in t, "CORE_VERSION line not found"
t = t.replace(old_ver, new_ver)
# run #5 根因：Go 的 replace 只在主模块生效，依赖（dae-core）go.mod
# 里的 replace 被忽略。wing 自带旧 replace outbound=>olicesx/outbound
# sticky-ip(2026-04)，而 kdae 要求新 olicesx/quic-go(2026-12，MVS 抬升)
# 并已用新 outbound 的 protocol.ErrDomainResolution；旧 outbound 的
# pacer.go 又引用新 quic-go 已删的 congestion.InitialPacketSizeIPv4，
# Compile 直接 undefined。tidy 不会吸收 core 的 replace，必须把
# kdae go.mod 的全部 replace（outbound/quic-go/utls fork 钉版）同步进
# wing go.mod 再 tidy。下面从本次构建的 kdae 源码 go.mod 现读现生成
# go mod edit 命令，不硬编码版本，kdae 更新钉版自动跟随。
core_gomod = (dae_src / "go.mod").read_text()
replace_edits = []
in_block = False
for line in core_gomod.splitlines():
    s = line.strip()
    if s.startswith("//"):
        continue
    if s == "replace (":
        in_block = True
        continue
    if in_block and s == ")":
        in_block = False
        continue
    if s.startswith("replace "):
        s = s[len("replace "):].strip()
    elif not in_block:
        continue
    m = re.match(r"(\S+)(?:\s+(\S+))?\s*=>\s*(\S+)(?:\s+(\S+))?$", s)
    assert m, f"unparsable replace line in kdae go.mod: {line!r}"
    old, old_ver, new, new_ver = m.groups()
    assert new_ver and not new.startswith((".", "/")), \
        f"kdae replace {old} => {new} is a local path; cannot sync into wing"
    lhs = f"{old}@{old_ver}" if old_ver else old
    replace_edits.append(f"-replace={lhs}={new}@{new_ver}")
assert replace_edits, "no replace directives found in kdae go.mod"
sync_replaces = "go mod edit " + " ".join(replace_edits)
print(f"kdae replace sync into wing: {sync_replaces}")
# run #1 根因：wing go.mod 是 go 1.26、kdae 是 go 1.27.4，换 core 后必须
# tidy 抬升 wing 的 go 指令并重解依赖。但上游
# Build/Prepare 的 `go get -u=patch ; go mod tidy ;` 是分号串联、无
# set -e，且 PATH 里的 go 不是 staging 的 Go 1.27，tidy 失败被吞、
# .prepared stamp 照常生成；Build/Compile 的 go generate 又在 readonly
# 模式报 "updates to go.mod needed"，且同样被分号吞掉，最后
# golang-build.sh 才以 no Go files 报错。修法：
# 1) Prepare 的 tidy 失败只打 warning（host go 不可信，不作准）；
# 2) Compile 里 generate 前用 staging Go（PATH/GOTOOLCHAIN=local 已由
#    GO_*_CONFIG_VARS 设好）先 tidy + go list -m all 断言，wing 与
#    dae-core 都做，全链 && 让任一步失败直接 fail-fast。
old_prep_tidy = "\t\t\tgo get -u=patch ; \\\n\t\t\tgo mod tidy ; \\"
new_prep_tidy = ('\t\t\tgo get -u=patch && go mod tidy || '
                 'echo "::warning::prepare-time go mod tidy failed; '
                 'compile-time tidy with staging Go is authoritative" ; \\')
assert t.count(old_prep_tidy) == 2, f"prepare tidy lines: {t.count(old_prep_tidy)} != 2"
t = t.replace(old_prep_tidy, new_prep_tidy)
# run #7 根因：replace 同步后 wing 与 kdae core 的 Go API 不兼容，
# Compile 报 7 处 undefined（dialer.NewFromLink、ControlPlane.
# ListenAndServe、netutils.FallbackDns、control.NewControlPlane、
# control.SnapshotRuntimeStats、DefaultUdpEndpointPool.Count、
# daeConfig.FunctionOrStringToFunction）。kdae 都有等价新 API
# （NewFromLinkContext、Listen+Serve、ctor 内建 SystemDNSResolver、
# NewControlPlaneWithContextOptions+InheritedBpf、ctl.
# SnapshotRuntimeStats(window,max)、ParseFunctionOrString），
# olicesx 无 dae-wing fork，只能在 Compile 前给 wing 打兼容补丁。
# 补丁脚本写到 daed 包目录，Compile 里 tidy/generate 前 && 串联执行，
# 每条替换带断言（已打过则跳过，幂等），上游 wing 改版会当场 fail-fast。
compat_py = r'''
import pathlib, sys
wing = pathlib.Path(sys.argv[1])
# (file, old, new); new == "" means delete old (idempotent by absence)
edits = [
    ("db/node_utils.go",
     'import (\n\t"strings"',
     'import (\n\t"context"\n\t"strings"'),
    ("db/node_utils.go",
     "dialer.NewFromLink(&dialer.GlobalOption{",
     "dialer.NewFromLinkContext(context.Background(), &dialer.GlobalOption{"),
    ("graphql/service/node/latency_mutation_utils.go",
     "dialer.NewFromLink(option,",
     "dialer.NewFromLinkContext(context.Background(), option,"),
    # run #8: kdae Dialer has no ProbeLatency (only the
    # LatencyProbeResult type remains); probe like upstream wing
    # HEAD does: TcpCheckOptionRaw.Option + HttpCheck per family.
    ("graphql/service/node/latency_mutation_utils.go",
     '\tdialer "github.com/daeuniverse/dae/component/outbound/dialer"\n'
     '\t"github.com/graph-gophers/graphql-go"\n',
     '\tdialer "github.com/daeuniverse/dae/component/outbound/dialer"\n'
     '\t"github.com/daeuniverse/outbound/netproxy"\n'
     '\t"github.com/graph-gophers/graphql-go"\n'),
    ("graphql/service/node/latency_mutation_utils.go",
     "\tresult, err := d.ProbeLatency()\n"
     "\tif err != nil {\n"
     "\t\tmsg := err.Error()\n"
     "\t\tresolver.MessageV = &msg\n"
     "\t\treturn resolver\n"
     "\t}\n",
     "\tresult := &dialer.LatencyProbeResult{CheckedAt: time.Now()}\n"
     "\tif opt, optErr := d.TcpCheckOptionRaw.Option(); optErr != nil {\n"
     "\t\tresult.Message = optErr.Error()\n"
     "\t} else {\n"
     "\t\tvar soMark uint32\n"
     "\t\tvar mptcp bool\n"
     "\t\tif network, parseErr := netproxy.ParseMagicNetwork("
     "d.TcpCheckOptionRaw.ResolverNetwork); parseErr == nil {\n"
     "\t\t\tsoMark = network.Mark\n"
     "\t\t\tmptcp = network.Mptcp\n"
     "\t\t}\n"
     "\t\tvar lastErr error\n"
     "\t\tfor _, family := range []struct {\n"
     "\t\t\tidx   int\n"
     "\t\t\tvalid bool\n"
     "\t\t}{{dialer.IdxTcp4, opt.Ip4.IsValid()}, "
     "{dialer.IdxTcp6, opt.Ip6.IsValid()}} {\n"
     "\t\t\tif !family.valid {\n"
     "\t\t\t\tcontinue\n"
     "\t\t\t}\n"
     "\t\t\tip := opt.Ip4\n"
     "\t\t\tif family.idx == dialer.IdxTcp6 {\n"
     "\t\t\t\tip = opt.Ip6\n"
     "\t\t\t}\n"
     "\t\t\tprobeCtx, cancel := context.WithTimeout("
     "context.Background(), 1500*time.Millisecond)\n"
     "\t\t\tstart := time.Now()\n"
     "\t\t\tok, probeErr := d.HttpCheck(probeCtx, family.idx, "
     "opt.Url, ip, opt.Method, soMark, mptcp)\n"
     "\t\t\tlatency := time.Since(start)\n"
     "\t\t\tcancel()\n"
     "\t\t\tif probeErr != nil {\n"
     "\t\t\t\tlastErr = probeErr\n"
     "\t\t\t}\n"
     "\t\t\tif !ok || probeErr != nil {\n"
     "\t\t\t\tcontinue\n"
     "\t\t\t}\n"
     "\t\t\tif !result.Alive || latency < result.Latency {\n"
     "\t\t\t\tresult.Alive = true\n"
     "\t\t\t\tresult.Latency = latency\n"
     "\t\t\t}\n"
     "\t\t}\n"
     "\t\tif !result.Alive {\n"
     "\t\t\tif lastErr != nil {\n"
     "\t\t\t\tresult.Message = lastErr.Error()\n"
     "\t\t\t} else {\n"
     "\t\t\t\tresult.Message = \"no latency result\"\n"
     "\t\t\t}\n"
     "\t\t}\n"
     "\t}\n"),
    ("dae/run.go",
     '\t"fmt"\n\t"net/netip"',
     '\t"context"\n\t"fmt"'),
    ("dae/run.go",
     '\t"github.com/daeuniverse/dae/common/netutils"\n',
     ""),
    ("dae/run.go",
     "\t\t\tif listener, err = c.ListenAndServe(readyChan, conf.Global.TproxyPort); err != nil {\n"
     "\t\t\t\tlog.Errorln(\"ListenAndServe:\", err)\n"
     "\t\t\t}\n",
     "\t\t\tif listener, err = c.Listen(conf.Global.TproxyPort); err == nil {\n"
     "\t\t\t\terr = c.Serve(readyChan, listener)\n"
     "\t\t\t}\n"
     "\t\t\tif err != nil {\n"
     "\t\t\t\tlog.Errorln(\"ListenAndServe:\", err)\n"
     "\t\t\t}\n"),
    # kdae ctor builds SystemDNSResolver from FallbackResolver itself
    ("dae/run.go",
     "\tnetutils.FallbackDns = netip.MustParseAddrPort(conf.Global.FallbackResolver)\n",
     ""),
    ("dae/run.go",
     "func newControlPlane(log *logrus.Logger, bpf interface{},",
     "func newControlPlane(log *logrus.Logger, bpf *control.InheritedBpf,"),
    ("dae/run.go",
     "\tc, err = control.NewControlPlane(\n\t\tlog,\n\t\tbpf,\n\t\tdnsCache,\n",
     "\tc, err = control.NewControlPlaneWithContextOptions(\n"
     "\t\tcontext.Background(),\n\t\tlog,\n\t\tdnsCache,\n"),
    ("dae/run.go",
     "\t\t&conf.Dns,\n\t\texternGeoDataDirs,\n\t)\n",
     "\t\t&conf.Dns,\n\t\texternGeoDataDirs,\n"
     "\t\tcontrol.ControlPlaneBuildOptions{\n"
     "\t\t\tIsReload:     bpf != nil,\n"
     "\t\t\tInheritedBpf: bpf,\n"
     "\t\t},\n\t)\n"),
    ("dae/runtime.go",
     '\t"github.com/daeuniverse/dae/control"\n',
     ""),
    ("dae/runtime.go",
     "\tactiveTCPConnections := 0\n"
     "\tctl, err := ControlPlane()\n"
     "\tif err != nil {\n"
     "\t\tif !errors.Is(err, ErrControlPlaneNotInit) {\n"
     "\t\t\treturn nil, err\n"
     "\t\t}\n"
     "\t} else {\n"
     "\t\tactiveTCPConnections = ctl.ActiveTCPConnections()\n"
     "\t}\n"
     "\n"
     "\tsnapshot := control.SnapshotRuntimeStats(activeTCPConnections, "
     "control.DefaultUdpEndpointPool.Count(), windowSec, maxPoints)\n",
     "\tctl, err := ControlPlane()\n"
     "\tif err != nil && !errors.Is(err, ErrControlPlaneNotInit) {\n"
     "\t\treturn nil, err\n"
     "\t}\n"
     "\n"
     "\tsnapshot := ctl.SnapshotRuntimeStats(windowSec, maxPoints)\n"),
    ("dae/utils.go",
     "\tf := daeConfig.FunctionOrStringToFunction(routing.Fallback)\n"
     "\toutbounds = append(outbounds, f.Name)\n",
     "\tif f, err := daeConfig.ParseFunctionOrString(routing.Fallback); "
     "err == nil && f != nil {\n"
     "\t\toutbounds = append(outbounds, f.Name)\n"
     "\t}\n"),
]
for rel, old, new in edits:
    p = wing / rel
    t = p.read_text()
    if old in t:
        assert t.count(old) == 1, f"{rel}: {t.count(old)} matches for {old[:60]!r}"
        p.write_text(t.replace(old, new))
        print(f"kdae-wing-compat: patched {rel}: {old.splitlines()[0][:70]}")
    elif new and new in t:
        print(f"kdae-wing-compat: already patched {rel}")
    elif not new:
        print(f"kdae-wing-compat: already removed in {rel}: {old.splitlines()[0][:70]}")
    else:
        raise SystemExit(f"kdae-wing-compat: pattern not found in {rel}: {old[:80]!r}")
print("kdae-wing-compat: all wing API adaptations applied")
'''
compat_path = mk.parent / "kdae-wing-compat.py"
compat_path.write_text(compat_py)
print(f"wrote {compat_path}")
old_gen = "\t\tgo generate ./... ; \\\n\t\tcd dae-core ; \\"
new_gen = ('\t\tpython3 $(CURDIR)/kdae-wing-compat.py . && \\\n'
           '\t\t(cd dae-core && GOFLAGS="-mod=mod" go mod tidy && '
           'go list -m all > /dev/null) && \\\n'
           f'\t\t{sync_replaces} && \\\n'
           '\t\tGOFLAGS="-mod=mod" go mod tidy && go list -m all > /dev/null && \\\n'
           '\t\tgo generate ./... && \\\n'
           '\t\tcd dae-core ; \\')
assert old_gen in t, "compile go generate line not found"
t = t.replace(old_gen, new_gen)
old_bpf_gen = ("\t\tgo generate ./control/control.go ; \\\n"
               "\t\tgo generate ./trace/trace.go ; \\")
new_bpf_gen = ("\t\tgo generate ./control/control.go && \\\n"
               "\t\tgo generate ./trace/trace.go ; \\")
assert old_bpf_gen in t, "dae-core bpf generate lines not found"
t = t.replace(old_bpf_gen, new_bpf_gen)
# run #2 根因：WebUI 没进 webrender/web，Go embed 报
# "pattern web: cannot embed directory web: contains no embeddable files"。
# 上游 Prepare 的 node/pnpm/WebUI 段同样全分号吞错：任一步失败，
# .prepared stamp 照常生成、空 web 目录拖到 Compile 才爆。且
# `npm install -g pnpm` 装最新版 pnpm（run #2 时已是 12.x），与 daed
# 前端 package.json 的 packageManager=pnpm@10.24.0 及 pnpm-lock.yaml
# 不一致，CI 下 frozen-lockfile 安装极易失败被吞。修法：钉死
# pnpm@10.24.0、HUSKY=0 跳过无 .git 的 husky prepare、pnpm
# install/build 与 dist 断言 && 串联、cp 后断言 index.html、
# Prepare 最后一行断言 webrender/web 有 index.html(.gz)，
# 让 WebUI 失败在 Prepare 当场 fail-fast 而不是 Compile。
# run #3 根因：上游 daed 前端 pnpm-lock.yaml 与 package.json 的
# catalog: specifier 不一致（@graphql-codegen/cli lockfile 记 7.1.3、
# manifest 记 catalog:，而 catalog 里正是 7.1.3），--frozen-lockfile
# （CI 默认也是 true）直接 ERR_PNPM_OUTDATED_LOCKFILE 拒绝安装。
# 改 --no-frozen-lockfile 让 pnpm 在一次性 build_dir 里按 catalog
# 重写 lockfile specifier 后安装同版本；dist 断言仍 && 串联兜底。
old_npm = "\t\tnpm install -g pnpm ; \\"
new_npm = ("\t\ttest -x $(DAED_BUILD_DIR)/.node_tmp/bin/node && "
           "npm install -g pnpm@10.24.0 && pnpm --version ; \\")
assert t.count(old_npm) == 1, f"npm pnpm line: {t.count(old_npm)} != 1"
t = t.replace(old_npm, new_npm)
old_pnpm = ("\t\t\tpnpm install ; \\\n"
            "\t\t\tpnpm build --filter daed ; \\")
new_pnpm = ("\t\t\tHUSKY=0 pnpm install --no-frozen-lockfile && \\\n"
            "\t\t\tpnpm build --filter daed && \\\n"
            "\t\t\ttest -f apps/web/dist/index.html ; \\")
assert t.count(old_pnpm) == 1, f"pnpm install/build lines: {t.count(old_pnpm)} != 1"
t = t.replace(old_pnpm, new_pnpm)
old_cp = "\t\tcp -rf $(DAED_BUILD_DIR)/apps/web/dist/* $(PKG_BUILD_DIR)/webrender/web ; \\"
new_cp = (old_cp[:-3] + " && \\\n"
          "\t\ttest -f $(PKG_BUILD_DIR)/webrender/web/index.html ; \\")
assert t.count(old_cp) == 1, f"cp dist line: {t.count(old_cp)} != 1"
t = t.replace(old_cp, new_cp)
old_tail = "\t\trm -rf $(DAED_BUILD_DIR)/.node_tmp ; \\\n\t)"
new_tail = ("\t\trm -rf $(DAED_BUILD_DIR)/.node_tmp ; \\\n"
            "\t\ttest -f $(PKG_BUILD_DIR)/webrender/web/index.html -o "
            "-f $(PKG_BUILD_DIR)/webrender/web/index.html.gz \\\n\t)")
assert t.count(old_tail) == 1, f"prepare tail: {t.count(old_tail)} != 1"
t = t.replace(old_tail, new_tail)
mk.write_text(t)
print(f"patched {mk}: dae-core -> {repo}@{sha}, GOEXPERIMENT synced to kdae, "
      "compile-time go mod tidy + assert injected")
PYEOF
grep -E 'dae-core|GOEXPERIMENT' "$DAED_MK" | head -6
# 断言注入版生效且 core 已指向 kdae，防 feed 遮蔽/补丁没打上
grep -q "github.com/${DAE_REPO}.git" "$DAED_MK"
grep -q "checkout ${DAE_SHA}" "$DAED_MK"
# compile-time tidy 注入必须在（run #1: prepare tidy 失败被分号吞掉）
grep -q 'GOFLAGS="-mod=mod" go mod tidy && go list -m all' "$DAED_MK"
# wing API 兼容补丁注入必须在（run #7: wing 与 kdae core API 不兼容
# 7 处 undefined，Compile 前打补丁，脚本文件与调用行缺一不可）
grep -q 'kdae-wing-compat.py' "$DAED_MK"
test -f "$(dirname "$DAED_MK")/kdae-wing-compat.py"
# kdae replace 同步注入必须在（run #5: 依赖的 replace 被 Go 忽略，
# wing 旧 outbound + 新 quic-go 混搭 undefined；run #6: 断言误写成
# outbound 必须是 go mod edit 后第一个 replace，实际顺序随 kdae
# go.mod 为 quic-go/utls/outbound，grep 不匹配 set -e 杀掉 prepare。
# 断言只查 outbound replace 存在，不假设顺序。）
grep -q 'go mod edit -replace=' "$DAED_MK"
grep -q -- '-replace=github.com/daeuniverse/outbound=' "$DAED_MK"
# WebUI 钉版+断言注入必须在（run #2: pnpm 最新版与 lockfile 不一致、
# 失败被分号吞掉，webrender/web 为空拖到 Compile 才 embed 报错）
grep -q 'npm install -g pnpm@10.24.0' "$DAED_MK"
grep -q 'pnpm install --no-frozen-lockfile' "$DAED_MK"
grep -q 'test -f $(PKG_BUILD_DIR)/webrender/web/index.html' "$DAED_MK"

# --- 4. Kernel fragment: taurus config-6.18 没有 DEBUG_INFO/BTF ---
# dae 是 CO-RE eBPF，没有 BTF 直接起不来。种子 config 的 CONFIG_KERNEL_* 与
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
               CONFIG_CGROUPS CONFIG_XDP_SOCKETS \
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
  chmod +x files/etc/uci-defaults/99-daed-flow-offload 2>/dev/null || true
  echo "overlay: bpffs init + disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-daed-flow-offload
  echo "overlay: bpffs init only; flow offloading left at source default (test dae carefully)"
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
  CONFIG_PACKAGE_daed \
  CONFIG_PACKAGE_luci-app-daed \
  CONFIG_DAED_USE_KERNEL_BTF \
  CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf \
  CONFIG_PACKAGE_kmod-veth \
  CONFIG_KERNEL_DEBUG_INFO_BTF \
  CONFIG_KERNEL_XDP_SOCKETS
do
  if ! grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y was dropped by defconfig (unmet dependency or wrong feed/profile)."
    grep -E "^#? ?${sym}(=| is not set)" .config || true
    fail=1
  fi
done

# 本版不要 honk；dae 独立包与 daed 重复（daed 已内嵌 core），
# mihomo/sing-box 同为透明代理核心，固件里不该默认带。
for sym in CONFIG_PACKAGE_honk CONFIG_PACKAGE_luci-app-honk \
           CONFIG_PACKAGE_dae CONFIG_PACKAGE_mihomo CONFIG_PACKAGE_sing-box; do
  if grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y conflicts with daed/kdae build; remove it from the config seed/defaults."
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
echo "prepare OK: youhua_pt1570_r10_4ge + daed(kdae core)/luci-app-daed selected, kernel BTF+ccache enabled"
grep -E '^(CONFIG_TARGET_|CONFIG_DEVEL=|CONFIG_CCACHE=|CONFIG_PACKAGE_(daed|luci-app-daed)=|CONFIG_KERNEL_DEBUG_INFO_BTF=)' .config
