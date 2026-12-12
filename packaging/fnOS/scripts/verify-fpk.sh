#!/usr/bin/env bash
#
# 校验单个 fpk 产物 —— 按档位断言（档位名 = 预置了什么）
# ============================================================
# 用法：
#   bash packaging/fnOS/scripts/verify-fpk.sh <path/to/hermes-xxx.fpk> <档位>
#   档位：online | wheel | src | src+ffmpeg | wheel+src | full
#         （旧名 A/B/B2/B2+F 仍可用）
#
# 为什么单独成脚本：
#   · CI 里原本把断言内联在 build.yml，两个档位硬绑在一起 —— 单独验证 B 时
#     会被"必须同时存在 A"挡住，无法只跑 B。
#   · 抽出来后本地也能对下载的 fpk 复验，不必重跑整个构建。
#
# 档位差异（这是本脚本存在的核心价值）：
#   online      ：不预置 → 体积 <110MB，且【不得】含 python.tar.gz / wheelhouse / src.tgz
#   wheel       ：必须有 wheelhouse 且非空，
#         其中 wheelhouse 里的 Pillow 必须是 13.0.0（browser-harness 声明
#         pillow==12.3.0，靠 uv override 才能上 13；若 pip download 又按
#         传递依赖解析，就会退回 12.x 或直接失败 —— 实机 2026-11-05 踩过）
#
# ⚠ 断言一律用 `grep ... <<<"$VAR"`（here-string），不要 `echo "$VAR" | grep`。
#   后者在 grep -q 命中后提前退出，echo 收到 SIGPIPE，在 set -o pipefail 下
#   被当成失败 → 断言误报"缺少 xxx"（CI 2026-11-06 实测，$A 变大后必现）。

set -euo pipefail

FPK="${1:-}"
PRESET="${2:-}"

[ -n "${FPK}" ] || { echo "用法：$0 <fpk 路径> <A|B>"; exit 2; }
[ -f "${FPK}" ] || { echo "✗ 文件不存在：${FPK}"; exit 1; }
# 归一化到规范名，并拆出三个布尔：预置了依赖 / 源码 / ffmpeg
case "${PRESET}" in
    A|a|online)                  MODE="online";     W=0; S=0; F=0; T=0 ;;
    B|b|wheel|wheelhouse|presetB) MODE="wheel";     W=1; S=0; F=0; T=0 ;;
    B2|b2|src)                   MODE="src";        W=0; S=1; F=0; T=0 ;;
    B2F|b2f|B2+F|b2+f|src+ffmpeg) MODE="src+ffmpeg"; W=0; S=1; F=1; T=0 ;;
    wheel+src|b+src)             MODE="wheel+src";  W=1; S=1; F=0; T=0 ;;
    full|all)                    MODE="full";       W=1; S=1; F=1; T=0 ;;
    offline|离网)                 MODE="offline";    W=1; S=1; F=1; T=1 ;;
    cn|store|国内)                MODE="cn";         W=0; S=1; F=1; T=2 ;;
    *) echo "✗ 档位必须是 online / wheel / src / src+ffmpeg / wheel+src / full（或旧名 A/B/B2/B2+F），收到：'${PRESET}'"; exit 2 ;;
esac

SIZE=$(stat -c%s "${FPK}")
echo "── 档位 ${MODE}：${FPK} ($(du -h "${FPK}" | cut -f1)) ──"
LIST="$(tar -tzf "${FPK}")"

### 断言收集器：失败不立即退出，先记下来继续跑完，最后统一汇总。
### 为什么：CI 一次只能看到【第一条】失败，改一版跑一次，来回好几轮。
### 全跑完再报，一次就能看全。
FAILS=()
fail() { FAILS+=("$*"); echo "✗ $*"; }
ok()   { echo "✓ $*"; }
finish() {
    if [ "${#FAILS[@]}" -gt 0 ]; then
        echo
        echo "✗ 档位 ${PRESET} 校验失败，共 ${#FAILS[@]} 项："
        local i=1 f
        for f in "${FAILS[@]}"; do echo "   $i) $f"; i=$((i + 1)); done
        exit 1
    fi
    echo "✓ 档位 ${PRESET} 校验通过"
    exit 0
}

# ── 顶层结构 ──────────────────────────────────────────────
for need in manifest ICON.PNG ICON_256.PNG app.tgz \
            cmd/main cmd/install_callback cmd/config_callback cmd/uninstall_callback \
            config/privilege config/resource \
            wizard/install wizard/config wizard/uninstall; do
    grep -qx -- "$need" <<<"${LIST}" || fail "fpk 顶层缺少 ${need}"
done

X="$(mktemp -d)"
trap 'rm -rf "${X}"' EXIT
tar -xzf "${FPK}" -C "${X}" app.tgz manifest cmd/main cmd/install_callback \
                   wizard/install wizard/config
# 归一化：fnpack 打的 app.tgz 条目没有 ./ 前缀，build.sh 手动 tar 的有。
# 断言统一按「无前缀」比较，否则换打包路径就整片误报（2026-12-09 实测）。
A="$(tar -tzf "${X}/app.tgz" | sed 's#^\./##')"

# ── app.tgz 必须含的安装期组件 ────────────────────────────
for need in scripts/install-runtime.sh gateway-proxy.py envfile.sh \
            ui/config bin/hermes-desktop runtime/web_dist/index.html \
            runtime/install-stamp.json upstream-ref; do
    grep -qx -- "$need" <<<"${A}" || fail "app.tgz 缺少 ${need}"
done

# ── app.tgz 不得包含的东西（两档都必须在安装期获取）──────
if grep -qE '^runtime/(python|hermes)/' <<<"${A}"; then
    fail "app.tgz 仍含 runtime/python 或源码树"
fi
if grep -qx -- 'runtime/deps.txt' <<<"${A}"; then
    fail "app.tgz 仍含 deps.txt"
fi
if grep -qx -- 'hermes-update.py' <<<"${A}"; then
    fail "app.tgz 仍含 hermes-update.py（已改用上游 hermes update）"
fi

# ── desktop bundle（浏览器版工作区）──────────────────────────
# 预置了它，装机后无需联网 npm 构建即可从飞牛桌面打开 desktop。
# 上游 < v0.22.6 没有 webapp 能力，此时允许缺失（cmd/main 会自动退回 dashboard）。
# ⚠ 必须预置：本包的门户默认指向 desktop，没有 bundle 就等于退回 dashboard，
#   与"默认进 desktop"的需求不符。上游 v0.22.7 已带 webapp，构建期必须产出它。
if grep -q '^runtime/webapp_dist\.tar\.xz$' <<<"${A}"; then
    # 预置档（PRESET_XZ）把前端产物压成 tar.xz，装机时解到 <data>/webapp_dist
    ok "desktop bundle 已预置（runtime/webapp_dist.tar.xz，装机解包）"
elif grep -q '^runtime/webapp_dist/index\.html$' <<<"${A}"; then
    grep -q '^runtime/webapp_dist/assets/' <<<"${A}" \
        || fail "webapp_dist 缺 assets/（bundle 不完整）"
    ok "desktop bundle 已预置"
else
    fail "未预置 desktop bundle（runtime/webapp_dist/index.html）—— 门户将退回 dashboard"
fi

# ── manifest 关键字段 ─────────────────────────────────────
grep -q '^service_port[[:space:]]*=[[:space:]]*9221' "${X}/manifest" \
    || fail "manifest 缺少 service_port = 9221（desktop 是真实 UI 端口，飞牛拿它做健康探测）"
grep -q '^checkport[[:space:]]*=[[:space:]]*true' "${X}/manifest" \
    || fail "manifest 缺少 checkport"
# 应用信息：发布者仍是 soul87，其余归 Hermes 官方
grep -qE '^developer[[:space:]]*=[[:space:]]*Hermes[[:space:]]*$' "${X}/manifest" \
    || fail "manifest 的 developer 应为 Hermes（官方）"
grep -qE '^maintainer[[:space:]]*=[[:space:]]*Hermes[[:space:]]*$' "${X}/manifest" \
    || fail "manifest 的 maintainer 应为 Hermes（官方；fnOS 把它显示为「开发者」）"
grep -qE '^distributor[[:space:]]*=[[:space:]]*soul87' "${X}/manifest" \
    || fail "manifest 的 distributor 应为 soul87（发布者保持不变）"

# ── 向导字段 ──────────────────────────────────────────────
for f in wizard/install wizard/config; do
    grep -q 'wizard_auth_password' "${X}/${f}" \
        || fail "${f} 缺少面板密码字段"
    grep -q 'wizard_webapp_port_access' "${X}/${f}" \
        || fail "${f} 缺少 desktop 端口访问开关"
    grep -q 'wizard_dash_port_access' "${X}/${f}" \
        || fail "${f} 缺少 dashboard 端口访问开关"
done

# ── cmd/main 关键机制 ─────────────────────────────────────
# 统一网关默认指向 desktop：上游端口由 gateway_upstream_port 决定
grep -q 'gateway_upstream_port' "${X}/cmd/main" \
    || fail "cmd/main 缺少 gateway_upstream_port（网关未指向 desktop）"
# desktop bundle 经 HERMES_WEBAPP_DIST 指向上游（上游据此永不重建）
grep -q 'HERMES_WEBAPP_DIST' "${X}/cmd/main" \
    || fail "cmd/main 未把 HERMES_WEBAPP_DIST 传给 gateway"
# 凭据文件：gateway 也要 source，否则 desktop 登录必 401
grep -q 'AUTH_ENV_FILE' "${X}/cmd/main" \
    || fail "cmd/main 缺少凭据文件机制"
grep -q 'HERMES_DASHBOARD_BASIC_AUTH_PASSWORD' "${X}/cmd/main" \
    || fail "cmd/main 未注入 basic auth"
grep -q 'envfile.sh' "${X}/cmd/main" \
    || fail "cmd/main 未加载 envfile.sh"
grep -q 'install-runtime.sh' "${X}/cmd/install_callback" \
    || fail "install_callback 未调用 install-runtime.sh"

# ── 关键：补丁必须已删除（防止回退到旧实现）──────────────
for fn in ensure_pm_env_ignored lazy_prune_redundant pm_bootstrap_kick \
          migrate_pm_venv_extras ensure_lazy_site_abi; do
    if grep -q "^${fn}() {" "${X}/cmd/main"; then
        fail "cmd/main 仍含旧补丁 ${fn}"
    fi
done
grep -q 'pm_venv_python()' "${X}/cmd/main" \
    || fail "cmd/main 缺少 pm_venv_python"
ok "补丁已清除，改用 PM 真实 venv"

# ── web_dist 前缀别名（端口直连白屏修复）──────────────────
LINKS="$(tar -tvzf "${X}/app.tgz" | grep 'runtime/web_dist/app/hermes' || true)"
if grep -q '^l' <<<"${LINKS}"; then
    ok "web_dist 前缀别名存在"
else
    fail "web_dist 缺少 app/hermes 软链"
fi

# ── 档位专属断言 ──────────────────────────────────────────
if [ "${MODE}" = "online" ]; then
    # 在线版不预置运行时；但含两个预构建前端：
    #   web_dist（dashboard，~10MB）+ webapp_dist（desktop，~37MB）
    # 故上限放到 110MB。超过说明又把 python/wheelhouse 打包进来了。
    if [ "${SIZE}" -gt 115343360 ]; then
        fail "在线版体积 $(du -h "${FPK}" | cut -f1) 超过 110MB —— 疑似又把运行时打包进去了"
    fi
    # 反向断言：A 版绝不能预置这些（预置了就说明 preset 判断失效）
    for f in runtime/python.tar.gz runtime/requirements.lock; do
        if grep -qx -- "$f" <<<"${A}"; then
            fail "在线版不应含 ${f}（preset 判断可能失效）"
        fi
    done
    if grep -q '^runtime/wheelhouse/' <<<"${A}"; then
        fail "在线版不应含 wheelhouse（preset 判断可能失效）"
    fi
    ok "档位 A：未预置运行时，体积 $(du -h "${FPK}" | cut -f1)（上限 110MB）"
else
    # ── B 版：预置 Python + wheelhouse ──
    # 体积上限按【实际预置了哪几项】累加，而不是写死一个数：
    #   基线（两套前端 + app 树）≈ 27MB，留 40MB 余量
    #   wheelhouse ≈ +86MB     src.tgz ≈ +35MB
    #   ffmpeg ≈ +121MB        CPython ≈ +73MB
    # 写死 260MB 是只有 wheelhouse 时代的值，加 src/ffmpeg 后（full 档 262MB）
    # 会被误判为「异常膨胀」。
    _max=$(( 40*1024*1024 ))
    grep -q '^runtime/wheelhouse/'  <<<"${A}" && _max=$(( _max + 110*1024*1024 ))
    grep -qx -- 'runtime/src.tgz'   <<<"${A}" && _max=$(( _max + 45*1024*1024 ))
    grep -q  '^runtime/tools/ffmpeg'<<<"${A}" && _max=$(( _max + 135*1024*1024 ))
    grep -qx -- 'runtime/python.tar.gz' <<<"${A}" && _max=$(( _max + 80*1024*1024 ))
    grep -qx -- 'runtime/tools/uv.tar.xz' <<<"${A}" && _max=$(( _max + 160*1024*1024 ))
    if [ "${SIZE}" -gt "${_max}" ]; then
        fail "档位B 体积 $(du -h "${FPK}" | cut -f1) 超过按预置项累加的上限 $((_max/1048576))MB —— 预置异常膨胀"
    fi
    # CPython 的来源有三种合法形态，断言必须说真话（2026-12-12 实测：cn 档
    # 包内明明带 runtime/tools/python.tar.xz，旧逻辑只认 python.tar.gz，于是打印
    # “由应用中心 python314 提供”，与包内容相反、误导核对）：
    #   ① runtime/tools/python.tar.xz —— cn/预置档的包内 CPython（bootstrap 用它，
    #      seed_preset_tools 把同一份解到 tools/，pm 也认这条）
    #   ② runtime/python.tar.gz       —— B 版离网兜底（HERMES_PRESET_PYTHON=1）
    #   ③ 都没有 + manifest 的 install_dep_apps 含 python314 —— 应用中心提供
    # 三种都不成立才是真问题：装机会落到 `uv python install` 联网下 CPython。
    if grep -qx -- 'runtime/tools/python.tar.xz' <<<"${A}"; then
        ok "档位 ${MODE}：含包内 CPython（runtime/tools/python.tar.xz，bootstrap 与 pm 共用）"
    elif grep -qx -- 'runtime/python.tar.gz' <<<"${A}"; then
        ok "档位 ${MODE}：包含离网兜底 CPython（HERMES_PRESET_PYTHON=1）"
    elif grep -q 'install_dep_apps' "${X}/manifest" 2>/dev/null \
         && grep -q 'python314' "${X}/manifest" 2>/dev/null; then
        ok "档位 ${MODE}：CPython 由应用中心 python314 提供（manifest 已声明依赖）"
    else
        fail "档位 ${MODE}：既无包内 CPython，manifest 也未声明 install_dep_apps=python314（装机会联网下 CPython）"
    fi

    # ── ① 依赖 wheelhouse（只有 wheel / wheel+src / full 要求）──
    if [ "${W}" = "1" ]; then
        grep -qx -- 'runtime/requirements.lock' <<<"${A}" \
            || fail "档位 ${MODE} 缺少 runtime/requirements.lock"
        if ! grep -q '^runtime/wheelhouse/' <<<"${A}"; then
            fail "档位 ${MODE} 缺少 runtime/wheelhouse/"
        fi
        # 空目录同样算失败：pip 用错 Python 版本时会把 requirements.lock 的
        # `python_full_version >= 3.14` 标记全判为不适用，一个 wheel 都不下、
        # 却 exit 0（2026-12-10 本机：wheelhouse 0 个、包体静默退回 25MB）。
        if ! grep -qE '^runtime/wheelhouse/.+\.whl$' <<<"${A}"; then
            fail "档位 ${MODE} 的 wheelhouse 为空（pip 解释器版本不匹配？）"
        fi
        ok "档位 ${MODE}：wheelhouse $(grep -cE '^runtime/wheelhouse/.+\.whl$' <<<"${A}") 个 wheel"

        # 真正解出 wheelhouse 看内容 —— Pillow 冲突修复的回归守卫。
        if tar -xzf "${X}/app.tgz" -C "${X}" runtime/wheelhouse runtime/requirements.lock 2>/dev/null; then
            WH="${X}/runtime/wheelhouse"
            ### ⚠ 先把目录列表抓进变量，再一律用 here-string 断言。
            ### `ls "$WH" | grep -q ...` 在 grep 命中后提前退出 → ls 收到 SIGPIPE →
            ### pipefail 把整条管道判为失败 → 断言随机误报「缺 cbor2 / 缺 Pillow」
            ### （2026-12-10 实测：连跑 3 次，run2 报缺 cbor2、run1/run3 通过）。
            WHLIST="$(ls "${WH}" 2>/dev/null || true)"
            NW=$(printf '%s' "${WHLIST}" | grep -c . || true)
            if [ "${NW}" -eq 0 ]; then
                fail "wheelhouse 为空"
            else
                # Pillow 必须是 13.0.0：browser-harness 0.1.13 元数据精确 pin 12.3.0，
                # 能共存全靠 uv override。若 pip 按传递依赖解析 → 冲突或退回 12.x。
                if grep -qiE '^pillow-12\.' <<<"${WHLIST}"; then
                    fail "wheelhouse 含 Pillow 12.x —— override 失效（应只有 13.0.0）"
                fi
                grep -qiE '^pillow-13\.0\.0-' <<<"${WHLIST}" \
                    || fail "wheelhouse 缺 Pillow 13.0.0"
                for pat in 'browser_harness' 'cbor2' 'websockets'; do
                    grep -qi "^${pat}-" <<<"${WHLIST}" || fail "wheelhouse 缺 ${pat}"
                done
                ok "Pillow 13.0.0 已入 wheelhouse（override 生效，未退回 12.x）"
                ok "档位 ${MODE}：wheelhouse ${NW} 个 wheel，$(du -sh "${WH}" | cut -f1)"
            fi
        else
            fail "解包 wheelhouse 失败"
        fi
    fi

    # ── ② 源码预置（src / src+ffmpeg / wheel+src / full）──
    if [ "${S}" = "1" ]; then
        if grep -qx -- 'runtime/src.tgz' <<<"${A}" || grep -qx -- 'runtime/src.tar.xz' <<<"${A}"; then
            ok "档位 ${MODE}：含预置源码（装机不 clone，不碰 GitHub）"
        else
            fail "档位 ${MODE} 缺少预置源码 src.tgz/src.tar.xz"
        fi
    fi

    # ── ④ 工具闭包预置（offline）──
    # pm install 第一步发布 lock 里全部工具；不预置就要联网下 ~272MB（含 ffmpeg）。
    if [ "${T}" = "2" ]; then
        # cn 档预置「国内网络不友好」的 GitHub 系工具 + 裁剪 ffmpeg + Python 依赖 wheel；
        # 只有 npm/pnpm 由 pm 自己下（实测 registry 快，且布局特殊不好预置）
        for tf in uv.tar.xz python.tar.xz ripgrep.tar.gz node.tar.xz; do
            if grep -qx -- "runtime/tools/${tf}" <<<"${A}"; then
                ok "档位 ${MODE}：含 GitHub 系工具 runtime/tools/${tf}"
            else
                fail "档位 ${MODE} 缺少 runtime/tools/${tf}（该档位声明要预置它）"
            fi
        done
        ### 预置 venv（runtime/venv.tar.xz）已取代 wheelhouse：依赖直接装好进包，
        ### 装机不再跑 uv sync。两者任一存在都算「依赖已预置」。
        if grep -qx -- 'runtime/venv.tar.xz' <<<"${A}"; then
            ok "档位 ${MODE}：含预置 venv（装机跳过 uv sync，不碰 PyPI）"
        elif grep -qx -- 'runtime/wheelhouse.tar.xz' <<<"${A}" || grep -q '^runtime/wheelhouse/' <<<"${A}"; then
            ok "档位 ${MODE}：含预置 wheelhouse（装机不下载 PyPI 依赖）"
        else
            fail "档位 ${MODE} 声明预置依赖，但包里既没有 runtime/venv.tar.xz 也没有 wheelhouse"
        fi
    fi
    if [ "${T}" = "1" ]; then
        for tf in uv.tar.xz node.tar.xz npm.tgz pnpm.tgz python.tar.xz ripgrep.tar.gz; do
            if grep -qx -- "runtime/tools/${tf}" <<<"${A}"; then
                ok "档位 ${MODE}：含工具闭包 runtime/tools/${tf}"
            else
                fail "档位 ${MODE} 缺少 runtime/tools/${tf}（该档位声明要预置工具闭包）"
            fi
        done
    fi

    # ── ③ ffmpeg 预置（src+ffmpeg / full / offline）──
    if [ "${F}" = "1" ]; then
        if grep -q '^runtime/tools/ffmpeg' <<<"${A}"; then
            ok "档位 ${MODE}：含 ffmpeg 工具包"
        else
            fail "档位 ${MODE} 缺少 runtime/tools/ffmpeg.tar.xz（该档位声明要预置 ffmpeg）"
        fi
    fi

fi

finish
