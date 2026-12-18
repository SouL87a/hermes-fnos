#!/bin/bash
# Hermes 运行期安装 —— 由 cmd/install_callback 与 cmd/main 共用。
#
# 为什么需要：本包不再预置 Python / 依赖 / 源码，全部在这里获取，
# 让上游 PM 用【真实 venv】管理依赖环境（与官方 scripts/install.sh 一致）。
#
# 流程：
#   1. ensure_uv          锁定版本 + sha256 校验 + 镜像回退
#   2. install_source     git clone --filter=blob:none（保留 .git → 支持 hermes update）
#   3. bootstrap_python   从 <src>/pm/lock.json 读版本，uv python find/install
#   4. pm_install         boot_py -m pm.cli install --extra web --extra messaging
#
# 用法：
#   install-runtime.sh <data_dir> <app_dir> [--source-only]
#
# 环境变量（由调用方设置）：
#   HERMES_REF           上游 ref（tag 或分支），默认 v0.22.5
#   HERMES_PYPI_INDEX    PyPI 源；非空则覆盖
#   HERMES_GH_MIRROR     GitHub 加速前缀（如 https://gh-proxy.com/）
#   代理变量（HTTP_PROXY 等）由调用方 export，本脚本不处理

set -uo pipefail

DATA_DIR="${1:?缺少 data_dir}"
APP_DIR="${2:?缺少 app_dir}"
MODE="${3:-full}"

SRC="${DATA_DIR}/src"
PAYLOAD_VENV=0          # 1 = 本次用的是包内预置 venv（跳过 uv sync）
LOG="${DATA_DIR}/log/install-runtime.log"
UV_STORE="${DATA_DIR}/tools"
UV_VER="0.13.5"
REPO="NousResearch/hermes-agent"

mkdir -p "${DATA_DIR}/log" "${UV_STORE}"

# 前缀 [123s] 是脚本启动以来的累计秒数：装机后可直接看出哪一步最花时间
log() { printf '[%3ss] %s\n' "${SECONDS:-0}" "$*" | tee -a "${LOG}"; }
die() { log "✗ $*"; exit 1; }

# 上游 ref：优先环境变量，否则读包内的 upstream-ref（构建期写入，与包版本一致）。
# ⚠ 不能写死版本号：包升到 0.22.7 而这里还是 v0.22.5 时，安装出来的源码
#   与 manifest/stamp 声明的版本不一致（实机 P4，2026-11-05）。
if [ -z "${HERMES_REF:-}" ] && [ -f "${APP_DIR}/upstream-ref" ]; then
    HERMES_REF="$(tr -d '[:space:]' < "${APP_DIR}/upstream-ref" 2>/dev/null || true)"
fi
# 读不到 upstream-ref 就明确失败，不能静默退回写死的版本号——
# 那会把源码永久钉在旧 tag 且日志里看不出来（实机报告 P4 附带问题）。
[ -n "${HERMES_REF:-}" ] || die "无法确定上游 ref（env HERMES_REF 与 ${APP_DIR}/upstream-ref 都不可用）"

# 上游同一提交会打多个 tag（例如 v1.0.6 与 canary.…-v1.0.6 指向同一提交），
# git describe --tags 可能挑到 canary 名 → 不能用 describe 字符串判断「源码树是不是
# 包声明的版本」。判据改为提交比对：HEAD 的提交 == refs/tags/${HERMES_REF} 指向的提交。
src_head_matches_ref() {
    local _h _t
    _h="$(git -C "${SRC}" -c safe.directory="${SRC}" rev-parse --verify 'HEAD^{commit}' 2>/dev/null || true)"
    _t="$(git -C "${SRC}" -c safe.directory="${SRC}" rev-parse --verify "refs/tags/${HERMES_REF}^{commit}" 2>/dev/null || true)"
    [ -n "${_h}" ] && [ "${_h}" = "${_t}" ]
}

# ── 工具 ─────────────────────────────────────────────────────
have() { command -v "$1" > /dev/null 2>&1; }

sha256_of() {
    if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# ── 下载策略 ─────────────────────────────────────────────────
#
# 用户要求：不要卡在 10KB/s 上耗时间；该走镜像走镜像、该走代理走代理。
#
#   · 配了代理   → 只走原地址（curl 自动用 HTTP(S)_PROXY）。
#                  镜像会再套一层代理，更慢且更容易失败。
#   · 没配代理   → 直连 + GitHub 镜像【并行竞速】，谁先下完用谁。
#   · 任何单路   → 20 秒内平均低于 20KB/s 判定龟速，主动放弃转下一源。
#
# 竞速判定：每源先写 .part，完成后原子 mv → 正式名存在即「已完成」。

# 下载到 <out>.part，成功后原子 mv 到 <out>。
# ⚠ 竞速模式靠「<out> 是否存在」判断【已完成】；直接写 <out> 会在下载中途
#   就被误判成功（拿到半截文件），所以必须先写 .part 再 mv。
_dl_one() {  # $1 输出 $2 URL
    local out="$1" url="$2"
    rm -f "${out}.part"
    local rc=1
    if have curl; then
        curl -fsSL --retry 1 --connect-timeout 15 --max-time 1800              --speed-limit 20480 --speed-time 20              -o "${out}.part" "${url}" 2>>"${LOG}"
        rc=$?
    elif have wget; then
        wget -q --timeout=20 --tries=2 -O "${out}.part" "${url}" 2>>"${LOG}"
        rc=$?
    fi
    if [ "${rc}" -eq 0 ] && [ -s "${out}.part" ]; then
        mv "${out}.part" "${out}"
        return 0
    fi
    rm -f "${out}.part"
    return 1
}

# fetch <目标> <原始URL>
fetch() {
    local out="$1" url="$2"
    if [ -n "${HTTPS_PROXY:-}${HTTP_PROXY:-}" ]; then
        log "  下载（代理）: ${url}"
        rm -f "${out}"
        _dl_one "${out}" "${url}"
        [ -s "${out}" ] && return 0
        rm -f "${out}"
        return 1
    fi

    # 候选源
    local -a urls=("${url}")
    case "${url}" in
        https://github.com/*|https://codeload.github.com/*)
            [ -n "${HERMES_GH_MIRROR:-}" ] && urls+=("${HERMES_GH_MIRROR%/}/${url}")
            urls+=("https://gh-proxy.com/${url}" "https://ghproxy.net/${url}")
            ;;
    esac

    if [ "${#urls[@]}" -eq 1 ]; then
        log "  下载: ${url}"
        rm -f "${out}"
        _dl_one "${out}" "${url}"
        [ -s "${out}" ] && return 0
        rm -f "${out}"
        return 1
    fi

    # 并行竞速
    local tmpd; tmpd="$(mktemp -d)"
    local -a pids=()
    local i=0 u
    for u in "${urls[@]}"; do
        i=$((i + 1))
        log "  竞速#${i}: ${u}"
        _dl_one "${tmpd}/r${i}" "${u}" &
        pids+=($!)
    done
    # 轮询等待第一个成功的（最多 1800 秒）
    local waited=0 winner=""
    while [ "${waited}" -lt 1800 ]; do
        for i in $(seq 1 "${#urls[@]}"); do
            if [ -s "${tmpd}/r${i}" ]; then
                winner="${tmpd}/r${i}"; break
            fi
        done
        [ -n "${winner}" ] && break
        # 全部进程都已退出且没有赢家 → 失败
        local alive=0 p
        for p in "${pids[@]}"; do kill -0 "${p}" 2>/dev/null && alive=$((alive + 1)); done
        [ "${alive}" -eq 0 ] && break
        sleep 1
        waited=$((waited + 1))
    done
    local p
    for p in "${pids[@]}"; do kill "${p}" 2>/dev/null || true; done
    wait 2>/dev/null || true

    if [ -n "${winner}" ]; then
        mv "${winner}" "${out}"
        rm -rf "${tmpd}"
        return 0
    fi
    rm -rf "${tmpd}"
    return 1
}

# ── 1. uv ────────────────────────────────────────────────────
ensure_uv() {
    local entry="${UV_STORE}/uv-${UV_VER}-linux-x64"
    local bin="${entry}/uv"
    if [ -x "${bin}" ] && "${bin}" --version > /dev/null 2>&1; then
        log "✓ uv 已存在: $("${bin}" --version)"
        UV="${bin}"; return 0
    fi
    ### 包内预置优先：cn/offline 档把 uv 打进了包 → 就地解开，不联网。
    ### （此前 uv 是【先下载再预置】，等于白走一趟 GitHub：实测日志里
    ###   "获取 uv 0.13.5…" 出现在 "✓ uv 已在 uv-0.13.5-linux-x64，跳过预置" 之前。）
    local preset="${APP_DIR}/runtime/tools/uv.tar.xz"
    if [ -f "${preset}" ]; then
        log "使用包内预置 uv ${UV_VER}（不联网）"
        local pt; pt="$(mktemp -d)"
        if tar --use-compress-program='xz -d -T0' -xf "${preset}" -C "${pt}" >> "${LOG}" 2>&1; then
            local inner; inner="$(find "${pt}" -mindepth 1 -maxdepth 1 -type d | head -1)"
            mkdir -p "${entry}"
            [ -n "${inner}" ] && [ -f "${inner}/uv" ] && mv -f "${inner}/uv" "${bin}" 2>/dev/null || true
            [ -n "${inner}" ] && [ -f "${inner}/uvx" ] && mv -f "${inner}/uvx" "${entry}/uvx" 2>/dev/null || true
            chmod +x "${bin}" "${entry}/uvx" 2>/dev/null || true
            rm -rf "${pt}"
            if [ -x "${bin}" ] && "${bin}" --version > /dev/null 2>&1; then
                UV="${bin}"; log "✓ uv $("${bin}" --version)（包内预置）"; return 0
            fi
            log "⚠ 包内 uv 不可用，回落到下载"
        else
            rm -rf "${pt}"; log "⚠ 包内 uv 解包失败，回落到下载"
        fi
    fi

    local url="https://github.com/astral-sh/uv/releases/download/${UV_VER}/uv-x86_64-unknown-linux-gnu.tar.gz"
    local tmp; tmp="$(mktemp -d)"
    log "获取 uv ${UV_VER}…"
    fetch "${tmp}/uv.tar.gz" "${url}" || { rm -rf "${tmp}"; die "uv 下载失败（可填写代理后重试）"; }

    # 校验（哈希与上游 install.sh 一致）
    local want="f68d291c75783122dad58ab77def0e13f3233f358731db5d6d7e8715603b928f"
    local got; got="$(sha256_of "${tmp}/uv.tar.gz")"
    if [ "${got}" != "${want}" ]; then
        rm -rf "${tmp}"
        die "uv 校验失败（期望 ${want}，实际 ${got}）—— 可能是镜像返回了错误内容"
    fi

    tar -xzf "${tmp}/uv.tar.gz" -C "${tmp}" || { rm -rf "${tmp}"; die "uv 解压失败"; }
    local unpacked; unpacked="$(find "${tmp}" -mindepth 1 -maxdepth 2 -name uv -type f | head -n1)"
    [ -n "${unpacked}" ] || { rm -rf "${tmp}"; die "压缩包里找不到 uv"; }
    mkdir -p "${entry}"
    mv "${unpacked}" "${bin}"
    [ -f "$(dirname "${unpacked}")/uvx" ] && mv "$(dirname "${unpacked}")/uvx" "${entry}/uvx" 2>/dev/null
    chmod +x "${bin}" "${entry}/uvx" 2>/dev/null || true
    rm -rf "${tmp}"
    "${bin}" --version > /dev/null 2>&1 || die "uv 下载后无法运行"
    UV="${bin}"
    log "✓ uv $("${bin}" --version)"
}

# ── 2. 源码 ──────────────────────────────────────────────────
# 优先 git clone（保留 .git → sealed_steward() 返回 None → 允许 hermes update）
### 把「无 .git 的源码树」变成合法 git checkout（本地 init + commit + tag）。
### 为什么必须做：上游 sealed_steward() 只认 `.git` 是否存在 ——
###   没有它 → sealed → `hermes update` 永久禁用 + 面板版本显示 unknown。
### 包内预置源码（B2）与在线 tarball 兜底都走这条路。
### 给「包内预置源码」补一个**与上游共享祖先**的 git 仓库。
###
### ⚠ 绝不能用 git init + add -A + commit 伪造提交：
###   那样得到的 commit 与上游没有任何共同祖先，`hermes update` 的
###   `git merge-base --is-ancestor HEAD <target>` 返回 1 → 走 divergence 路径；
###   而伪造仓库的分支名是 master（update 期望 main）→ 走 merge 分支 →
###   `fatal: refusing to merge unrelated histories` → 升级永久失败。
###   （2026-12-09 实测：-2/-3 两档的 src 都是这种仓库。）
###
### 正确做法：在空仓库里 fetch 上游真 tag，checkout 到那个 commit。
###   代价：一次 ~40 MB 的 shallow fetch（depth 1 只取一个 commit 的树）。
###   好处：commit 与上游一致、describe 正确、update 能 fast-forward。
###   网络不可用时退化为伪造提交（保留「能启动」这一最低目标），并明确告警。
### ── git 仓库：拆成「只 fetch」（可后台并行）+「checkout」（必须独占工作树）────
### 为什么：实测直连 GitHub 取 tag 要 34s，占冷装 114s 的三成；而 fetch 只写 .git/，
### 不碰工作树，完全可以和 pm install（52s）重叠。checkout 会 -f 重写工作树，必须等 pm 完。
GIT_FETCH_STATUS=""

gitify_fetch() {
    # 只做：挪走旧 .git → init → remote add → fetch tag。成功则返回 0，结果放 GIT_FETCH_STATUS
    have git || { GIT_FETCH_STATUS="nogit"; return 0; }
    local mark="${SRC}/.git/.hermes-upstream-sync" mref msha
    if [ -f "${mark}" ]; then
        mref="$(sed -n 1p "${mark}" 2>/dev/null)"
        msha="$(sed -n 2p "${mark}" 2>/dev/null)"
        if [ "${mref}" = "${HERMES_REF}" ] && [ -n "${msha}" ] \
           && [ "$(git -C "${SRC}" rev-parse HEAD 2>/dev/null)" = "${msha}" ]; then
            GIT_FETCH_STATUS="already"; return 0
        fi
    fi

    local u
    local -a _urls=("https://github.com/${REPO}.git")
    [ -n "${HERMES_GH_MIRROR:-}" ] && _urls+=("${HERMES_GH_MIRROR%/}/https://github.com/${REPO}.git")
    _urls+=("https://gh-proxy.com/https://github.com/${REPO}.git" "https://ghproxy.net/https://github.com/${REPO}.git")
    for u in "${_urls[@]}"; do
        [ -n "${u}" ] || continue
        if [ -d "${SRC}/.git" ]; then
            mv "${SRC}/.git" "${SRC}/.git.replaced-$(date -u +%Y%m%d-%H%M%S)" 2>/dev/null || rm -rf "${SRC}/.git"
        fi
        if ( cd "${SRC}" \
             && git init -q \
             && git config gc.auto 0 \
             && git remote add origin "${u}" \
             && nice -n 10 timeout 300 git -c http.lowSpeedLimit=10240 -c http.lowSpeedTime=20 \
                  fetch --depth 1 origin "refs/tags/${HERMES_REF}:refs/tags/${HERMES_REF}" ) >> "${LOG}" 2>&1; then
            GIT_FETCH_STATUS="ok"; return 0
        fi
        log "  （${u} 取 tag ${HERMES_REF} 失败，换下一个源）"
    done
    GIT_FETCH_STATUS="fail"
    return 0
}

gitify_checkout() {
    case "${GIT_FETCH_STATUS}" in
        nogit) log "⚠ 系统没有 git：源码无 .git，hermes update 不可用"; return 0 ;;
        already) log "✓ 源码已与上游同源，复用现有 .git"; return 0 ;;
        ok)
            if ( cd "${SRC}" && git checkout -f -q --detach "refs/tags/${HERMES_REF}" ) >> "${LOG}" 2>&1; then
                git -C "${SRC}" remote set-url origin "https://github.com/${REPO}.git" 2>/dev/null || true
                local sha; sha="$(git -C "${SRC}" rev-parse HEAD 2>/dev/null)"
                printf '%s\n%s\n' "${HERMES_REF}" "${sha}" > "${SRC}/.git/.hermes-upstream-sync" 2>/dev/null || true
                local _d; _d="$(git -C "${SRC}" describe --tags 2>/dev/null)"
                if src_head_matches_ref; then
                    log "✓ 源码已建 git 仓库（与上游同源 ${sha:0:7}，tag ${_d}，hermes update 可用）"
                else
                    log "⚠ 仓库已建但 describe=${_d:-失败}（期望 ${HERMES_REF}）"
                fi
            else
                log "⚠ fetch 成功但 checkout 失败 → 退化为本地提交"
                gitify_src_offline
            fi
            return 0 ;;
        skip|"")
            # 已有同源 .git（升级安装 / 之前补过）→ 不动它，update 仍可用
            if [ -d "${SRC}/.git" ]; then
                # online 档是 clone 下来的源码，天生带 .git；预置档若之前补过也在这里
                log "· 源码已有 .git，跳过拉取（hermes update 可用）"
            else
                log "· 按向导设置未拉取 .git：hermes update 不可用（升级请重装安装包）"
                log "  需要时随时补：bash ${DATA_DIR}/scripts/fetch-git.sh，成功后再 update"
            fi
            return 0 ;;
        *)  ### fetch 全失败时，原来会 `git add -A && git commit` 造一个本地仓库兜底。
            ### 实测那一步要 16s（9000+ 文件），而它的唯一作用是给界面显示个版本号 ——
            ### hermes update 在两条路上都不可用。所以直接不建，只留日志。
            log "⚠ 三个源都取不到 tag ${HERMES_REF}（网络不可用）"
            log "  本次不建 .git：应用内 hermes update 不可用，升级请重装 fpk" ;;
    esac
}

gitify_src() {
    gitify_fetch
    gitify_checkout
}

### 兜底：网络不可用时建一个本地提交（能启动、面板版本号正确，但 update 不可用）
gitify_src_offline() {
    if ( cd "${SRC}" \
         && git init -q \
         && git config user.email "packaging@fnnas.local" \
         && git config user.name "hermes-fnos" \
         && git config gc.auto 0 \
         && { git remote set-url origin "https://github.com/${REPO}.git" 2>/dev/null \
              || git remote add origin "https://github.com/${REPO}.git"; } \
         && git add -A >> "${LOG}" 2>&1 \
         && git commit -qm "hermes ${HERMES_REF} (sealed source)" >> "${LOG}" 2>&1 \
         && git tag -f "${HERMES_REF}" >> "${LOG}" 2>&1 ); then
        # gc 只影响仓库体积，失败不影响 hermes update —— 单独一步，不参与上面的 && 链。
        # （撞车时 git 会写 .git/gc.log 并拒绝，但 commit/tag 已经成功，仓库可用。）
        if ! git -C "${SRC}" gc -q --prune=now >> "${LOG}" 2>&1; then
            log "  （gc 未完成，仅影响体积；仓库可用）"
        fi
        if git -C "${SRC}" describe --tags > /dev/null 2>&1; then
            log "✓ 源码已建本地 git 仓库（tag ${HERMES_REF}，但 update 不可用）"
        else
            log "⚠ 仓库已建但 describe 失败：面板版本号可能显示 unknown"
        fi
    else
        log "⚠ 建 git 仓库失败（hermes update 将不可用）"
    fi
}

install_source() {
    if [ -d "${SRC}/.git" ] && git -C "${SRC}" rev-parse --verify HEAD > /dev/null 2>&1; then
        # ⚠ 源码已存在还不够：必须确认它的版本与包声明的一致（P4，2026-11-05）。
        #   包从 0.22.5 升到 0.22.7 时 src 还是首次 clone 的 v0.22.5 ——
        #   manifest/stamp 说 0.22.7，跑的是 0.22.5 的代码。
        #   判据：git describe --tags 与 HERMES_REF 一致；不等就 fetch + checkout。
        local cur_ver
        cur_ver="$(git -C "${SRC}" describe --tags 2>/dev/null || git -C "${SRC}" rev-parse --short HEAD 2>/dev/null || echo '?')"
        if src_head_matches_ref; then
            log "✓ 源码已存在且版本匹配: ${SRC} (${cur_ver})"
            return 0
        fi
        log "源码版本不匹配（当前 ${cur_ver}，包需要 ${HERMES_REF}），切换…"
        # ⚠ 先处理本地修改（实机 2026-11-05：3 个本地补丁的未提交修改挡住
        #   checkout → 静默沿用旧源码 → 用户以为升级了实际一行新代码都没进来）。
        #   备份 diff 到 <data>/local-patches/pre-upgrade-<ts>/ 再 stash（可恢复）。
        if ! git -C "${SRC}" diff --quiet 2>/dev/null; then
            local pbak="${DATA_DIR}/local-patches/pre-upgrade-$(date +%Y%m%d-%H%M%S)"
            mkdir -p "${pbak}" 2>/dev/null || true
            git -C "${SRC}" diff > "${pbak}/local-changes.patch" 2>>"${LOG}" || true
            git -C "${SRC}" stash push -u -m "hermes-fnos pre-upgrade $(date -Is)" >> "${LOG}" 2>&1 \
                || git -C "${SRC}" checkout -- . >> "${LOG}" 2>&1 \
                || die "本地修改既无法 stash 也无法还原，请手工处理 ${SRC}"
            log "⚠ 检测到本地修改，已备份到 ${pbak} 并暂存（升级后请重打本地补丁）"
        fi
        # ⚠ fetch 必须带目标 refspec（refs/tags/X:refs/tags/X）：
        #   只写 refs/tags/X 的话 git 只更新 FETCH_HEAD，不落地 refs/tags/X
        #   → checkout 后 git describe --tags 失败 → 版本串退化成 git.<sha> →
        #   面板显示 vunknown（实机 P5，2026-11-05）。
        if git -C "${SRC}" fetch --depth 1 origin "refs/tags/${HERMES_REF}:refs/tags/${HERMES_REF}" >> "${LOG}" 2>&1 \
           && git -C "${SRC}" checkout --detach "refs/tags/${HERMES_REF}" >> "${LOG}" 2>&1; then
            log "✓ 源码已切换到 ${HERMES_REF} ($(git -C "${SRC}" rev-parse --short HEAD))"
            # 自动重打本地补丁（报告建议 C）：脚本对跨版本冲突的处理是
            # 「冲突就报冲突、不强打」，用户能拿到明确清单。
            # 路径以实机为准：<data>/local-patches/（workspace 下的是旧版）。
            local repatch="${DATA_DIR}/local-patches/repatch-after-update.sh"
            if [ -x "${repatch}" ]; then
                log "重打本地补丁…"
                sh "${repatch}" >> "${LOG}" 2>&1 || log "⚠ 补丁有冲突未打全，清单见日志"
            else
                log "⚠ 源码已切换，若有本地补丁请重打（未找到 ${repatch}）"
            fi
            # ⚠ 源码换了 → 依赖图可能变了 → 现有 venv 不能再算「就绪」。
            #   删掉当前 key 的 facts.json，让 pm_env_ok 返回假 → 走 pm install 重装。
            #
            # ⚠⚠ 但【不能直接删】：pm install 在后面独立的步骤里，一旦失败（实机
            #   2026-11-13：0.23.0→0.23.1 时 pnpm 工具装不上），facts.json 已经没了
            #   → cmd/main 的 pm_env_ready() 恒假 → 启动时自动重跑 install-runtime →
            #   再次失败 → 应用彻底起不来；而平台已把包体回滚成旧版，形成「包旧 +
            #   源码新 + 无运行期记录」的半升级状态。
            #   改为【备份】：pm install 成功后新 facts 自然覆盖；失败则恢复备份，
            #   让应用至少还能用旧环境启动。
            local nk
            nk="$( (command -v python3 >/dev/null 2>&1 && python3 -c \
                "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])" "${SRC}") 2>/dev/null || true)"
            if [ -n "${nk}" ] && [ -f "${DATA_DIR}/installs/${nk}/facts.json" ]; then
                FACTS_BAK="${DATA_DIR}/installs/${nk}/facts.json.pre-upgrade-$(date +%s)"
                cp -p "${DATA_DIR}/installs/${nk}/facts.json" "${FACTS_BAK}" 2>/dev/null || FACTS_BAK=""
                [ -n "${FACTS_BAK}" ] && log "已备份运行期记录 → ${FACTS_BAK}"
                rm -f "${DATA_DIR}/installs/${nk}/facts.json" 2>/dev/null || true
            fi
            return 0
        fi
        # checkout 失败必须中止（fail loud）：静默沿用旧源码 = 用户以为升级了
        # 实际一行新代码都没进来（实机 2026-11-05 的现象）。
        die "源码切换失败：${cur_ver} → ${HERMES_REF}（详见上方 git 输出；本地修改已备份到 ${DATA_DIR}/local-patches/）"
    fi
    # 有残留但不是可用 git checkout → 挪开（不删，可能是用户的东西）
    if [ -e "${SRC}" ]; then
        local bak="${SRC}.broken-$(date -u +%Y%m%d-%H%M%S)"
        log "⚠ ${SRC} 不是可用的 git checkout，移到 ${bak}"
        mv "${SRC}" "${bak}" || die "无法移开 ${SRC}"
    fi
    mkdir -p "$(dirname "${SRC}")"

    ### 档位 B2：包内自带源码 tarball → 完全不联网（实测省 11 分钟）。
    # 源码预置两种格式：src.tgz（gz）或 src.tar.xz（cn 档用，实测 34.1→25.6MB）
    local preset="${APP_DIR}/runtime/src.tgz"
    [ -f "${preset}" ] || preset="${APP_DIR}/runtime/src.tar.xz"
    if [ -f "${preset}" ]; then
        log "使用包内预置源码：${preset} ($(du -h "${preset}" | cut -f1))"
        [ -e "${SRC}" ] && { mv "${SRC}" "${SRC}.old-$(date -u +%Y%m%d-%H%M%S)" || die "无法移开旧源码 ${SRC}"; }
        mkdir -p "${SRC}"
        case "${preset}" in
            *.tar.xz) tar --use-compress-program='xz -d -T0' -xf "${preset}" -C "${SRC}" --strip-components=0 >> "${LOG}" 2>&1 \
                        || die "预置源码解包失败：${preset}" ;;
            *)        tar -xzf "${preset}" -C "${SRC}" --strip-components=0 >> "${LOG}" 2>&1 \
                        || die "预置源码解包失败：${preset}" ;;
        esac
        echo "${HERMES_REF}" > "${SRC}/.tarball-ref"
        log "✓ 源码就绪（包内预置）"
        [ "${SKIP_GITIFY:-0}" = "1" ] || gitify_src
        return 0
    fi

    if have git; then
        log "git clone ${REPO}@${HERMES_REF}…"
        local urls=("https://github.com/${REPO}.git")
        [ -n "${HERMES_GH_MIRROR:-}" ] && urls+=("${HERMES_GH_MIRROR%/}/https://github.com/${REPO}.git")
        urls+=("https://gh-proxy.com/https://github.com/${REPO}.git")
        urls+=("https://ghproxy.net/https://github.com/${REPO}.git")
        urls+=("https://kkgithub.com/${REPO}.git")
        local u attempt
        for u in "${urls[@]}"; do
          for attempt in 1 2; do
            log "  尝试(${attempt}/2): ${u}"
            # sparse-checkout：排除 NAS 上用不到的目录（tests/website/桌面端等），
            # 下载量与磁盘同时省 ~178MB（实测 285→107M）。hermes_cli/plugins/
            # skills/apps/shared 等运行期必需的目录全部保留。
            # .git 仍完整记录引用，hermes update 正常工作。
            # ⚠ 断点续传：上次失败留下的 ${SRC} 不删，先 fetch 补齐再 checkout。
            #   2026-12-09 实机：clone 下了 300+MB 后连接中断 → 整目录被 rm -rf →
            #   换源重下 → 又断 → 最终 tarball 兜底（丢失 .git，update 失效）。
            if [ -d "${SRC}/.git" ]; then
                git -C "${SRC}" remote set-url origin "$u" >> "${LOG}" 2>&1 || true
                git -C "${SRC}" fetch --depth 1 origin "refs/tags/${HERMES_REF}:refs/tags/${HERMES_REF}" >> "${LOG}" 2>&1 || true
            fi
            if { [ -d "${SRC}/.git" ] || git clone --filter=blob:none --depth 1 --single-branch \
                   --no-checkout --branch "${HERMES_REF}" "$u" "${SRC}" >> "${LOG}" 2>&1; } \
               && { git -C "${SRC}" sparse-checkout init --no-cone >> "${LOG}" 2>&1 \
                    && git -C "${SRC}" sparse-checkout set '/*' '!/tests' '!/tests-js' \
                           '!/evals' '!/website' '!/apps/desktop' '!/contributors/emails' >> "${LOG}" 2>&1 \
                    && git -C "${SRC}" checkout >> "${LOG}" 2>&1; }; then
                log "✓ 源码就绪（git sparse，支持在线更新）"
                return 0
            fi
            # 只在「连 .git 都没建起来」时清空；有 .git 就留着给下一轮续传
            [ -d "${SRC}/.git" ] || rm -rf "${SRC}"
          done
        done
        log "⚠ git clone 全部失败，回退 tarball（将失去 hermes update）"
    else
        log "⚠ 系统没有 git，使用 tarball（将失去 hermes update）"
    fi

    # 回退：tarball（无 .git）
    local tmp; tmp="$(mktemp -d)"
    local tars=("https://codeload.github.com/${REPO}/tar.gz/refs/tags/${HERMES_REF}")
    [ -n "${HERMES_GH_MIRROR:-}" ] && tars+=("${HERMES_GH_MIRROR%/}/https://github.com/${REPO}/archive/refs/tags/${HERMES_REF}.tar.gz")
    tars+=("https://gh-proxy.com/https://github.com/${REPO}/archive/refs/tags/${HERMES_REF}.tar.gz")
    local t
    for t in "${tars[@]}"; do
        if fetch "${tmp}/src.tgz" "$t"; then
            mkdir -p "${SRC}"
            tar -xzf "${tmp}/src.tgz" -C "${SRC}" --strip-components=1 || continue
            rm -rf "${tmp}"
            echo "${HERMES_REF}" > "${SRC}/.tarball-ref"
            log "✓ 源码就绪（tarball）"
            [ "${SKIP_GITIFY:-0}" = "1" ] || gitify_src
            return 0
        fi
    done
    rm -rf "${tmp}"
    die "源码获取失败（git 与 tarball 都不可用）"
}

# ── 2.5 给上游 pm 打补丁（缩短下载超时 / 减少重试）────────────
# 为什么：pm 的传输 timeout=120s、_ATTEMPTS=4，弱网下「连得上但收不到字节」
#   要空等 4 轮 ≈8 分钟才回退镜像。实测同一文件直连只需 5.8 秒。
#   补丁把 timeout 收到 30s、尝试次数收到 2 → 最坏等待 ~1 分钟。
#   只改等待时长，不改「有进展就重置预算」的语义，慢而活的连接不受影响。
# 幂等：已打过直接跳过；上游改版对不上就整份放弃（绝不半打）。
apply_pm_patch() {
    local helper="${APP_DIR}/scripts/pm-patch.sh"
    if [ ! -f "${helper}" ]; then
        log "  （包内无 pm-patch.sh，跳过 pm 调优）"
        return 0
    fi
    if bash "${helper}" "${SRC}" >> "${LOG}" 2>&1; then
        # 把 helper 自己的输出搬进日志（--quiet 时无输出）
        grep -q '^_ATTEMPTS = 2$' "${SRC}/pm/network.py" 2>/dev/null \
            && log "✓ pm 下载调优已生效（timeout 30s / 重试 2 次）" \
            || log "  （pm 调优未生效，使用上游默认值）"
    else
        log "⚠ pm 补丁未应用（上游源码已变化）；安装继续，仅下载慢一些"
    fi

    ### 补丁 2/2：让 `uv sync` 用包内 wheelhouse。
    ### 没有它，预置 wheelhouse 对冷装完全无效（uv sync 不认 UV_FIND_LINKS，
    ### 只认命令行 --find-links），每次都要下载约 238MB —— 网差时就是 700 秒。
    local wh_helper="${APP_DIR}/scripts/pm-wheelhouse-patch.sh"
    if [ -f "${wh_helper}" ]; then
        if bash "${wh_helper}" "${SRC}" >> "${LOG}" 2>&1; then
            grep -q 'HERMES_WHEELHOUSE' "${SRC}/pm/environment.py" 2>/dev/null \
                && log "✓ wheelhouse 补丁已生效（uv sync 用包内 wheel）" \
                || log "  （wheelhouse 补丁未生效，冷装将联网下载依赖）"
        else
            log "⚠ wheelhouse 补丁失败；安装继续，冷装会联网下载依赖"
        fi
    fi
}

# ── 3. bootstrap Python ──────────────────────────────────────
# 版本来自 <src>/pm/lock.json，不由本脚本写死 —— 上游更新时自动跟随。
bootstrap_python() {
    local lock="${SRC}/pm/lock.json"
    [ -f "${lock}" ] || die "缺少 ${lock}"

    local pyver
    pyver="$(awk -F '"' '
        /^[[:space:]]*("[^"]+"[[:space:]]*:[[:space:]]*)?\{/ { path[++depth] = $2; next }
        /^[[:space:]]*\}[[:space:]]*,?[[:space:]]*$/ { delete path[depth--]; next }
        path[2] == "packages" && path[3] == "python" && $2 == "version" && depth == 3 { print $4; exit }
    ' "${lock}" | cut -d+ -f1 | cut -d. -f1,2)"
    [ -n "${pyver}" ] || pyver="3.14"
    log "PM 需要 Python ${pyver}（来自 pm/lock.json）"

    local py=""
    # ── 应用中心 Python（**仅**当包里没有预置 python 时才用，即 online 档）──
    # 只在 major.minor 与 pm/lock.json 一致时采用：Hermes 的 requires-python 是
    # >=3.11,<3.15，跨 minor 会踩依赖解析不一致。注意本包 manifest 可能已经
    # 删掉 install_dep_apps（按档位），所以这里绝不能假设它存在。
    # HERMES_FORCE_DOWNLOAD_PY=1 可强制走自下载（排障用）。
    ### ⚠ 包内优先：本包 manifest 已按档位删掉 install_dep_apps（build.sh:969），
    ###   不能再假设 /var/apps/python314 存在。包里有 tools/python.tar.xz 时直接用它，
    ###   与 pm 的 pin 一致；只有 online 档（不带 python）才回落到应用中心版本。
    if [ "${HERMES_FORCE_DOWNLOAD_PY:-0}" != "1" ] \
       && [ ! -f "${APP_DIR}/runtime/tools/python.tar.xz" ]; then
        local appid cand
        appid="python${pyver//./}"
        for cand in "/var/apps/${appid}/target/bin/python3" "/var/apps/${appid}/bin/python3" \
                    /vol*/@appcenter/"${appid}"/bin/python3 /vol*/@appcenter/"${appid}"/target/bin/python3; do
            [ -x "${cand}" ] || continue
            case "$("${cand}" -V 2>&1)" in
                "Python ${pyver}."*) py="${cand}"; log "✓ 使用应用中心 Python: ${py} ($("${cand}" -V 2>&1))"; break ;;
            esac
        done
        [ -n "${py}" ] || log "应用中心无 ${pyver}.x，改用 uv 托管解释器"
    fi
    # 预置档（cn）：包内 tools/python.tar.xz → 直接解到 pm 的工具目录
    # （<data>/tools/python-<完整版本>-linux-x64）。这样一处解包两用：
    #   · bootstrap 用它跑 uv/pm
    #   · 后面的 seed_preset_tools 看到目录已在就跳过，不会再多解一份
    # 实测 3.14.9 strip 版可建 venv、uv venv --python <路径> 正常。
    if [ -z "${py}" ] && [ -f "${APP_DIR}/runtime/tools/python.tar.xz" ]; then
        local pyfull entry pydir
        pyfull="$(awk -F '"' '
            /^[[:space:]]*("[^"]+"[[:space:]]*:[[:space:]]*)?\{/ { path[++depth] = $2; next }
            /^[[:space:]]*\}[[:space:]]*,?[[:space:]]*$/ { delete path[depth--]; next }
            path[2] == "packages" && path[3] == "python" && $2 == "version" && depth == 3 { print $4; exit }
        ' "${lock}")"
        [ -n "${pyfull}" ] || pyfull="${pyver}"
        entry="python-${pyfull}-linux-x64"
        pydir="${DATA_DIR}/tools/${entry}"
        if [ ! -x "${pydir}/bin/python3" ]; then
            log "解压包内预置 Python ${pyfull} → tools/${entry} …"
            mkdir -p "${pydir}"
            # 我们的 tools tarball 顶层是 ./python/… → 剥 2 层
            nice -n 5 tar -xf "${APP_DIR}/runtime/tools/python.tar.xz" \
                --use-compress-program='xz -d -T1' -C "${pydir}" --strip-components=2 \
                || log "⚠ 预置 Python 解包失败（继续尝试其它来源）"
            chmod +x "${pydir}/bin/"* 2>/dev/null || true
        fi
        if [ -x "${pydir}/bin/python3" ]; then
            py="${pydir}/bin/python3"
            log "✓ 使用包内预置 Python: ${py} ($("${py}" -V 2>&1))"
        fi
    fi
    if [ -n "${py}" ]; then
        :
    elif py="$(UV_SYSTEM_PYTHON=1 UV_NO_PROJECT=1 "${UV}" python find --managed-python "${pyver}" 2>>"${LOG}")"; then
        log "✓ 复用已有 Python: ${py}"
    elif py="$("${UV}" python find --system --no-project "${pyver}" 2>>"${LOG}")"; then
        log "✓ 使用系统 Python: ${py}"
    elif [ -f "${APP_DIR}/runtime/python.tar.gz" ]; then
        # 档位 B：包内预置了 Python 压缩包 → 解压到 uv 的 managed 目录，跳过下载。
        # ⚠ 目录布局必须与 `uv python install` 一致：
        #   <UV_PYTHON_INSTALL_DIR>/cpython-<ver>-<triple>/bin/python3.x
        log "解压预置 Python ${pyver}…"
        local pydir="${DATA_DIR}/pythons/cpython-${pyver}-x86_64-unknown-linux-gnu"
        if [ "$(uname -m)" = "aarch64" ]; then
            pydir="${DATA_DIR}/pythons/cpython-${pyver}-aarch64-unknown-linux-gnu"
        fi
        mkdir -p "${pydir}"
        tar -xzf "${APP_DIR}/runtime/python.tar.gz" -C "${pydir}" --strip-components=1 \
            || die "预置 Python 解压失败"
        py="$(UV_SYSTEM_PYTHON=1 UV_NO_PROJECT=1 UV_PYTHON_INSTALL_DIR="${DATA_DIR}/pythons" \
              "${UV}" python find --managed-python "${pyver}")" || die "预置 Python 未被 uv 识别"
        log "✓ 使用预置 Python: ${py}"
    else
        log "下载 Python ${pyver}…"
        UV_PYTHON_INSTALL_DIR="${DATA_DIR}/pythons" \
            "${UV}" python install --no-bin --no-registry "${pyver}" >> "${LOG}" 2>&1 \
            || die "Python 下载失败（可填写代理后重试）"
        py="$(UV_SYSTEM_PYTHON=1 UV_NO_PROJECT=1 UV_PYTHON_INSTALL_DIR="${DATA_DIR}/pythons" \
              "${UV}" python find --managed-python "${pyver}")" || die "Python 安装后找不到"
        log "✓ Python 已下载: ${py}"
    fi
    py="${py%$'\r'}"
    [ -x "${py}" ] || die "Python 不可执行: ${py}"
    BOOT_PY="${py}"
}

# ── 4. pm install ────────────────────────────────────────────
### 解包预置前端产物（webapp_dist.tar.xz）。预置档把 54MB/1200+ 文件的目录压成 16.7MB，
### 装机解一次（1–2s）；cmd/main 的 resolve_webapp_dist 会优先用它。
extract_webapp_dist() {
    local _wd="${DATA_DIR}/webapp_dist" _t0
    [ -f "${_wd}/index.html" ] && return 0
    [ -f "${APP_DIR}/runtime/webapp_dist.tar.xz" ] || return 0
    _t0=$(date +%s)
    mkdir -p "${_wd}"
    if nice -n 5 tar -xf "${APP_DIR}/runtime/webapp_dist.tar.xz" \
         --use-compress-program='xz -d -T1' -C "${DATA_DIR}"; then
        log "✓ 前端产物已解出（$(( $(date +%s) - _t0 ))s，$(ls "${_wd}/assets" 2>/dev/null | wc -l) 个资源）"
        rm -f "${APP_DIR}/runtime/webapp_dist.tar.xz"   # 解完就删，省 16.7MB 磁盘
    else
        log "⚠ 前端产物解包失败：desktop 页面将回落到上游自建（需要联网）"
    fi
}

### 解包预置 wheelhouse（1-2s）。独立于 pm，可在工具预置/源码准备期间并行跑。
extract_wheelhouse() {
    local _wh="${DATA_DIR}/wheelhouse"
    if [ ! -d "${_wh}" ] && [ -f "${APP_DIR}/runtime/wheelhouse.tar.xz" ]; then
        local _t0; _t0=$(date +%s)
        mkdir -p "${_wh}"
        nice -n 5 tar -xf "${APP_DIR}/runtime/wheelhouse.tar.xz" --use-compress-program='xz -d -T1' -C "${DATA_DIR}" \
            && log "✓ 预置 wheelhouse 已解出（$(( $(date +%s) - _t0 ))s，$(ls "${_wh}" 2>/dev/null | wc -l) 个 wheel）" \
            || log "⚠ wheelhouse 解包失败：本次退回联网下载"
    fi
}

### ── 预置 venv：装机只解包，不跑 uv sync ────────────────────────────────
### 为什么：同一台机器、同一 wheelhouse、同一 extras，构建机上 uv sync=11s，
### 装进飞牛应用后要 240–560s，最坏直接僵死（12 线程全 S、0 读、0 网络、CPU 1.7%）。
### 目录本身没问题（同用户 dd 560MB/s，3000 空文件 0.17s），慢在 uv 在应用安装
### 上下文里的 I/O 行为。把环境在打包时装好，装机只剩解包。
###
### ⚠ 环境必须落在 installs/<key>/environments/<gen>/ 之内：
###   pm 的 _read_recorded_venv()（pm/environments.py:432）要求 facts.json 里
###   environment 是 environments/ 的子路径，否则启动期直接
###   「dependency environment is missing or outside this install」→ gateway 反复退出
###   → 界面 502 Bad Gateway（实机 2026-12-11 11:42）。放 src/venv 会踩这条。
###   key = sha256(源码绝对路径)[:16]，gen = sha256(venv.tar.xz)[:32]（都是确定值，
###   重装/升级可复算，不需要先有解释器去读 facts）。
payload_venv_path() {
    local tb="${APP_DIR}/runtime/venv.tar.xz" boot="" c key gen
    [ -f "${tb}" ] || return 1
    for c in "$(command -v python3 2>/dev/null)" "${PY:-}" "${VENV_PY:-}"; do
        if [ -n "${c}" ] && [ -x "${c}" ]; then boot="${c}"; break; fi
    done
    [ -n "${boot}" ] || return 1
    key="$( "${boot}" -c 'import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "${SRC}" 2>/dev/null || true )"
    gen="$(sha256sum "${tb}" 2>/dev/null | cut -c1-32)"
    [ -n "${key}" ] && [ -n "${gen}" ] || return 1
    echo "${DATA_DIR}/installs/${key}/environments/${gen}/venv"
}

payload_venv_install() {
    local tb="${APP_DIR}/runtime/venv.tar.xz"
    local pre="${APP_DIR}/runtime/venv-build-prefix.txt"
    [ -f "${tb}" ] || return 1
    if [ ! -f "${pre}" ]; then
        log "⚠ 预置 venv 缺 venv-build-prefix.txt，回退 pm install"
        return 1
    fi
    local build_prefix dest
    build_prefix="$(head -1 "${pre}" | tr -d '\r\n')"
    [ -n "${build_prefix}" ] || { log "⚠ 预置 venv 前缀为空，回退 pm install"; return 1; }
    [ -d "${SRC}" ] || { log "⚠ 源码目录不存在，回退 pm install"; return 1; }
    dest="$(payload_venv_path)" || { log "⚠ 算不出预置环境路径，回退 pm install"; return 1; }

    local genroot="${dest%/venv}"
    log "解包预置 Python 环境（$(du -h "${tb}" | cut -f1)）→ ${dest} …"
    local t0=${SECONDS}
    rm -rf "${genroot}"
    mkdir -p "${genroot}" || { log "✗ 建目录失败：${genroot}（回退）"; return 1; }
    tar --use-compress-program='xz -d -T0' -xf "${tb}" -C "${genroot}" >> "${LOG}" 2>&1 \
        || { log "✗ 预置 venv 解包失败（回退 pm install）"; return 1; }

    ### 1) 文本文件里的绝对路径：pyvenv.cfg、bin/* 脚本、*.pth（editable 安装指向源码）
    local nfix=0 f
    while IFS= read -r f; do
        sed -i "s|${build_prefix}|${DATA_DIR}|g" "$f" 2>/dev/null && nfix=$((nfix+1))
    done < <(grep -rlI -- "${build_prefix}" "${dest}" 2>/dev/null)
    ### 2) bin/ 下指向构建机解释器的符号链接（sed 改不了软链）
    local link tgt
    while IFS= read -r link; do
        tgt="$(readlink "${link}" 2>/dev/null)" || continue
        case "${tgt}" in
            "${build_prefix}"*) ln -sfn "${DATA_DIR}${tgt#"${build_prefix}"}" "${link}" ;;
        esac
    done < <(find "${dest}/bin" -maxdepth 1 -type l 2>/dev/null)

    [ -x "${dest}/bin/python3" ] || { log "✗ 预置 venv 解析后没有可执行 python3（回退）"; return 1; }

    ### 3) 校验：解释器能跑、关键依赖能导入（与 verify() 同口径）
    if "${dest}/bin/python3" -c 'import fastapi, uvicorn, aiohttp, PIL, cryptography, psutil' \
            >> "${LOG}" 2>&1; then
        log "✓ 预置 venv 就绪：$("${dest}/bin/python3" -V 2>&1)，$((SECONDS-t0))s，改写 ${nfix} 个文件"
        ### 版本戳：包里的 venv.tar.xz 一变（依赖变动/升级），下次安装就会重解
        sha256sum "${tb}" 2>/dev/null | cut -d' ' -f1 > "${dest}/.payload-stamp" || true

        ### 让平台回调（cmd/install_callback）、启动器（cmd/main）、gateway-proxy
        ### 都能看到这个环境：它们都读 installs/<key>/facts.json 的
        ### packages.venv.environment，而 pm 要求它必须在 environments/ 之内 ——
        local _state="${genroot%/environments/*}"
        mkdir -p "${_state}" 2>/dev/null || true
        ### facts.json 必须用 pm 自己的 schema：{"schema":1,"packages":{"venv":{stamp,extras,environment}}}
        ### 旧实现只写 {packages:{venv:{environment,extras,version,source}}}，两个后果（实机 2026-12-11）：
        ###   1) 缺顶层 "schema" → pm 的 Facts._read(strict=True) 判
        ###      「cannot read recorded package state: …/facts.json」→ 首启直接退出，
        ###      平台弹「应用程序启动失败（本地运行异常）」，supervisor 重试一次才起来
        ###   2) 缺 "stamp" → 即使能读也会判 venv out of sync（可能触发联网重装）
        ### 这里调 pm 自己的 record_state()，stamp 用 expected_stamp() 算（含 _carried 展开），
        ### 与 pm.install.venv_is_current() 的判据逐字一致（沙箱实测 current=True）。
        ( cd "${SRC}" && "${dest}/bin/python3" - "${_state}/facts.json" "${dest}" \
              "${DATA_DIR}/enabled-features.json" <<'PYFACTS'
import json, sys
from pathlib import Path
facts_file, env, feat = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
extras = []
try:
    f = json.load(open(feat, encoding="utf-8-sig"))
    if isinstance(f.get("extras"), list):
        extras = sorted({str(e) for e in f["extras"] if str(e).strip()})
except (OSError, ValueError, AttributeError):
    pass
from pm.lock import Facts
from pm.packages import Venv
from pm.install import _carried, _member_inputs
src = Path.cwd()
pkg = Venv(src)
enabled = sorted(set(_carried(pkg, extras)) | set(extras))
stamp = pkg.expected_stamp(enabled, **_member_inputs(None))
Facts(facts_file).record_state("venv", stamp, enabled, environment=env)
back = json.load(open(facts_file, encoding="utf-8"))
ok = (back.get("schema") == 1
      and (back.get("packages", {}).get("venv", {}) or {}).get("stamp") == stamp)
print(f"facts: {facts_file} | extras: {enabled} | schema+stamp: {'ok' if ok else 'MISMATCH'}")
PYFACTS
        ) >> "${LOG}" 2>&1 || log "⚠ 写 facts.json 失败（pm/启动器可能找不到环境）"
        log "✓ facts.json 已登记预置环境 → ${_state}/facts.json"
        PAYLOAD_VENV=1
        VENV_PY="${dest}/bin/python3"
        return 0
    fi
    log "✗ 预置 venv 关键依赖导入失败（回退 pm install），末尾 5 行："
    tail -5 "${LOG}" 2>/dev/null | while IFS= read -r _l; do log "  ${_l}"; done
    rm -rf "${genroot}"
    return 1
}

pm_install() {
    # extras 以 <data>/enabled-features.json 为准（install_callback 已写好），
    # 环境变量 PM_EXTRAS 可覆盖。避免两处各写一份清单。
    local extras="${PM_EXTRAS:-}"
    if [ -z "${extras}" ]; then
        local feat="${DATA_DIR}/enabled-features.json"
        if [ -r "${feat}" ] && [ -n "${BOOT_PY:-}" ]; then
            extras="$("${BOOT_PY}" - "${feat}" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    raise SystemExit(0)
ex = d.get("extras")
if isinstance(ex, list):
    print(" ".join(str(e) for e in ex if str(e).strip()))
PY
)"
        fi
    fi
    [ -n "${extras}" ] || extras="web messaging"
    # "all" 对我们没意义（会装全量，体积爆炸）
    extras="$(printf '%s' "${extras}" | tr ' ' '\n' | grep -vx 'all' | tr '\n' ' ')"
    extras="${extras% }"
    ### 唤醒词单独走第二步：包里不再预置它的 wheel（numpy/pyopen_wakeword，23MB），
    ### 所以【不能】和主安装混在一起 —— 没网时会把整个安装拖失败。
    ### 这里先摘出来，主安装装完再单独试，失败只丢这一个功能。
    local _want_wake=0
    case " ${extras} " in *" wake-openwakeword "*) _want_wake=1 ;; esac
    if [ "${_want_wake}" = "1" ]; then
        extras="$(printf '%s' "${extras}" | tr ' ' '\n' | grep -vx 'wake-openwakeword' | tr '\n' ' ')"
        extras="${extras% }"
    fi
    log "extras: ${extras}"
    local args=(install)
    local e
    for e in ${extras}; do args+=(--extra "$e"); done

    log "执行 pm ${args[*]}…"
    # ⚠ 关键：显式把系统目录放进 PATH。
    #
    # 实机 2026-11-05 定位：安装回调由 appcenter 拉起，PATH 可能与运行期
    # 进程不同（可能缺 /usr/bin）。而 pm/workspace.py 会剥掉
    # [tool.uv] exclude-newer → uv 判定 lock 过期 → 重新做 universal 解析
    # → 必须拉 android 专用的 psutil git 依赖 → 需要 git。
    # git 不在 PATH 里时的报错是「Git executable not found」，与线上逐字一致。
    #
    # 这里保证 /usr/local/bin:/usr/bin:/bin 一定在 PATH 前部（系统 git/node 在这）。
    local syspath="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    local curpath="${PATH:-}"
    case ":${curpath}:" in
        *":/usr/bin:"*) : ;;                      # 已有，不重复加
        *) curpath="${syspath}${curpath:+:${curpath}}" ;;
    esac
    log "PATH(交给 pm)=${curpath}"
    log "git=$(command -v git 2>/dev/null || echo '<未找到>')"

    # 用数组传环境变量，避免 URL 含空格时被分词
    local -a envs=(
        "HOME=${DATA_DIR}"
        "PATH=${curpath}"
        "UV_CACHE_DIR=${DATA_DIR}/.uv-cache"
        "UV_PYTHON_INSTALL_DIR=${DATA_DIR}/pythons"
        "PYTHONPATH=${SRC}"
        "HERMES_HOME=${DATA_DIR}"
    )
    if [ -n "${HERMES_PYPI_INDEX:-}" ]; then
        envs+=("UV_DEFAULT_INDEX=${HERMES_PYPI_INDEX}")
        envs+=("PIP_INDEX_URL=${HERMES_PYPI_INDEX}")
        envs+=("UV_INDEX_URL=${HERMES_PYPI_INDEX}")
    fi
    log "PyPI 源: ${HERMES_PYPI_INDEX:-默认}"

    # 档位 B：包内预置了 wheelhouse → uv 优先从本地取 wheel（找不到才联网）。
    # ⚠ 这只加速「装包」；universal 解析仍可能需要 git（拉 android 的 psutil 元数据）。
    #   用 find-links 而不是 --no-index：lock 里若有 wheelhouse 没有的包（如新插件依赖），
    #   还能回落到网络，不至于直接失败。
    ### wheelhouse 由主流程提前并行解好（extract_wheelhouse）；这里只负责把路径交给 uv。
    local _wh="${DATA_DIR}/wheelhouse"
    if [ -d "${_wh}" ] && [ "$(ls "${_wh}" 2>/dev/null | wc -l)" -gt 0 ]; then
        envs+=("UV_FIND_LINKS=${_wh}")
        ### 关键：pm 走的是 `uv sync`，它不认 UV_FIND_LINKS —— 必须由
        ### wheelhouse 补丁把这两个变量变成命令行的 --find-links / --no-index。
        envs+=("HERMES_WHEELHOUSE=${_wh}")
        envs+=("HERMES_WHEELHOUSE_STRICT=1")
        log "预置 wheelhouse: ${_wh} ($(ls "${_wh}" | wc -l) 个) —— uv sync 直接用它（--no-index），装完即删"
    elif [ -d "${APP_DIR}/runtime/wheelhouse" ]; then
        envs+=("UV_FIND_LINKS=${APP_DIR}/runtime/wheelhouse")
        log "预置 wheelhouse: ${APP_DIR}/runtime/wheelhouse ($(ls "${APP_DIR}/runtime/wheelhouse" | wc -l) 个)"
    fi
    ### 工具闭包预装（带重试）。
    ### ⚠ 为什么单独先装：`pm install` 的第一步就是发布 lock 里声明的全部工具，
    ###   然后 activate() 检查它们是否在 PATH 上。上游新版本若新增了必需工具
    ###   （v0.23.1 新增 pnpm 12.15.0，约 25MB），这一步要现下载；一次性失败就
    ###   整包回滚，代价很大（实机 2026-11-13：pnpm 没装上 → pm install 非 0 →
    ###   install_callback 失败 → 平台回滚，且 facts.json 已删 → 应用起不来）。
    ### 先单独跑一次 `--tools-only` 并重试，把网络抖动挡在这里。
    ### ⚠ 该选项【不接受】names（实测报 "it does not take names"），只能无参调用。
    ### 浏览器 / 计算机使用工具（chromium + cua-driver，合计约 400MB）默认不装：
    ### 上游把二者标为 default=True 的可选包，`--without` 会写进 declined-packages.json，
    ### 之后 `hermes-desktop pm install chromium` 可随时补装，且 hermes update 不会再加回来。
    ### HERMES_INSTALL_BROWSER=1 由安装向导的「浏览器自动化」勾选传入。
    local -a _without=()
    if [ "${HERMES_INSTALL_BROWSER:-0}" != "1" ]; then
        _without=(--without chromium --without cua-driver)
    fi
    local _try
    # 本次 pm 输出的单独副本：失败时只回显【这一次】的内容，不掺历史
    local _pm_out="${DATA_DIR}/log/pm-install-last.log"
    : > "${_pm_out}" 2>/dev/null || _pm_out="/dev/null"
    for _try in 1 2 3; do
        # ⚠ 用 tee -a 而不是 >>：让 pm 的工具阶段输出同时进日志【和】回调 stdout，
        #   否则应用中心那条「执行脚本出错」后面什么线索都没有（实机 2026-11-13：
        #   日志里既没有 ✓ pnpm 也没有 ✗ pnpm，无法定位）。
        if (
            cd "${SRC}" || exit 1
            env "${envs[@]}" "${BOOT_PY}" -m pm.cli install --tools-only "${_without[@]}"
        ) 2>&1 | tee -a "${LOG}" "${_pm_out}" > /dev/null; then
            log "✓ 工具闭包已就绪（第 ${_try} 次）"
            break
        fi
        # 失败时立刻回显本次工具阶段的输出（这是报告 §6 缺失的关键线索）
        log "⚠ 工具闭包第 ${_try} 次失败，末尾 20 行："
        tail -20 "${_pm_out}" 2>/dev/null | while IFS= read -r _l; do log "  ${_l}"; done
        : > "${_pm_out}" 2>/dev/null || true
        if [ "${_try}" -lt 3 ]; then
            log "⚠ 工具闭包安装第 ${_try} 次失败，5s 后重试…"
            sleep 5
        else
            log "⚠ 工具闭包安装 3 次均失败 —— 继续走 pm install（它会再试一次），"
            log "  若仍失败请看 ${LOG} 里的工具阶段输出"
        fi
    done
    ### 严格本地失败（wheelhouse 缺某个包）→ 放开 --no-index 联网重试一次。
    ### 只在确实用了 wheelhouse 时才多这一次机会，正常路径不会多跑。
    _pm_ok=0
    if (
        cd "${SRC}" || exit 1
        env "${envs[@]}" "${BOOT_PY}" -m pm.cli "${args[@]}"
    ) 2>&1 | tee -a "${LOG}" "${_pm_out}" > /dev/null; then
        _pm_ok=1
    elif printf '%s\n' "${envs[@]}" | grep -qx 'HERMES_WHEELHOUSE_STRICT=1'; then
        log "⚠ 完全本地安装失败（wheelhouse 可能缺个别包），放开索引联网重试一次…"
        local -a _envs_relaxed=("${envs[@]/HERMES_WHEELHOUSE_STRICT=1/HERMES_WHEELHOUSE_STRICT=0}")
        : > "${_pm_out}" 2>/dev/null || true
        if (
            cd "${SRC}" || exit 1
            env "${_envs_relaxed[@]}" "${BOOT_PY}" -m pm.cli "${args[@]}"
        ) 2>&1 | tee -a "${LOG}" "${_pm_out}" > /dev/null; then
            _pm_ok=1
            log "✓ 联网重试成功"
        fi
    fi
    if [ "${_pm_ok}" = "0" ]; then
        # 失败：把【本次】pm 输出的末尾回显到安装日志（应用中心只显示这一层），
        # 再恢复运行期记录，让应用还能用旧环境启动 —— 否则「起不来 + 半升级」。
        # ⚠ 用单独的 _pm_out 而不是 tail 整个 LOG：后者会取到上一次的旧内容。
        log "✗ pm install 失败，本次输出末尾 40 行："
        tail -40 "${_pm_out}" 2>/dev/null | while IFS= read -r _l; do log "  ${_l}"; done
        if [ -n "${FACTS_BAK:-}" ] && [ -f "${FACTS_BAK}" ]; then
            local _nk
            _nk="$(basename "$(dirname "${FACTS_BAK}")")"
            if mv -f "${FACTS_BAK}" "${DATA_DIR}/installs/${_nk}/facts.json" 2>/dev/null; then
                log "已恢复旧运行期记录（应用仍可用旧环境启动）"
            fi
        fi
        die "pm install 失败，详见 ${LOG}"
    fi
    log "✓ 依赖环境已就绪"
    ### 唤醒词（选装）：依赖环境已建好，只补这两个包。联网实测 2–7s；
    ### 失败就把基线里的 wake-openwakeword 摘掉（否则下次 pm sync 会一直重试它），
    ### 安装继续 —— 用户只是没有免手唤醒。
    if [ "${_want_wake:-0}" = "1" ] && "${VENV_PY:-/bin/false}" -c "import pyopen_wakeword" 2>/dev/null; then
        ### 唤醒词已随预置 venv 内置（build.sh 的 --extra wake-openwakeword）
        log "✓ 唤醒词引擎已内置（pyopen_wakeword 可导入），跳过联网补装"
    elif [ "${_want_wake:-0}" = "1" ]; then
        log "唤醒词：单独补装（numpy + pyopen_wakeword）…"
        local _wake_out="${DATA_DIR}/log/pm-wake.log"
        if ( cd "${SRC}" || exit 1
             env "${envs[@]/HERMES_WHEELHOUSE_STRICT=1/HERMES_WHEELHOUSE_STRICT=0}" \
                 "${BOOT_PY}" -m pm.cli install --extra wake-openwakeword
           ) >> "${_wake_out}" 2>&1; then
            log "✓ 唤醒词引擎已安装（Hey Hermes 免手唤醒可用）"
        else
            log "⚠ 唤醒词没装上（多半是网络），不影响使用 —— 已从功能基线移除"
            tail -5 "${_wake_out}" 2>/dev/null | while IFS= read -r _l; do log "  ${_l}"; done
            if [ -f "${DATA_DIR}/enabled-features.json" ] && command -v python3 >/dev/null 2>&1; then
                python3 - "${DATA_DIR}/enabled-features.json" <<'PYDROP' 2>/dev/null || true
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8-sig"))
d["extras"] = [e for e in d.get("extras", []) if e != "wake-openwakeword"]
open(p, "w", encoding="utf-8").write(json.dumps(d, indent=2) + "\n")
PYDROP
            fi
        fi
    fi
    # 成功后备份已无用（新 facts 已就位），清掉避免堆积
    [ -n "${FACTS_BAK:-}" ] && rm -f "${FACTS_BAK}" 2>/dev/null || true

    ### 回收旧 generation：每次 sync 会新建 ~440MB 的环境目录，旧的不自动删
    ### （实机 2026-11-05：3 代共存 1.3G）。上游 `pm gc` 会清理
    ### 「非 selected 且已满 24h 冷静期」的 generation —— 冷静期内的保留，
    ### 这是上游防止误删正在使用的环境的保守设计，我们尊重它。
    ### 失败不影响安装结果（只是磁盘清理）。
    log "清理旧依赖环境（24h 内的会保留）…"
    (
        cd "${SRC}" || exit 1
        env "${envs[@]}" "${BOOT_PY}" -m pm.cli gc
    ) >> "${LOG}" 2>&1 || log "⚠ pm gc 未成功（不影响使用）"
}

# ── 5. 校验 ──────────────────────────────────────────────────
### 预编译字节码。
### gateway 以 PYTHONDONTWRITEBYTECODE=1 启动（cmd/main 的 GW_CMD），运行期不写 .pyc；
### 不预编译的话，首启要现场编译整棵源码树（实测 ~970 个模块 / 5s+，冷盘更久），
### 平台启动窗口内 9221 端口没起来 → 弹「应用程序启动失败（本地运行异常）」，
### 过一会编译完、端口起来，又显示运行中（实机 2026-12-11 现象）。
### 放安装期做：安装本来就要几分钟，多这 5-10s 无感，首启则立即可用。
precompile_bytecode() {
    [ -x "${VENV_PY:-}" ] || return 0
    [ -d "${SRC}" ] || return 0
    local _t0 _t1
    _t0="$(date +%s)"
    "${VENV_PY}" -m compileall -q -j 0 "${SRC}" >/dev/null 2>&1 || true
    _t1="$(date +%s)"
    log "✓ 预编译字节码 $((_t1 - _t0))s（首启不再现编译）"
}

verify() {
    ### 预置 venv 档：没有 facts 的 venv 条目，直接校验源码树里的环境
    if [ -f "${APP_DIR}/runtime/venv.tar.xz" ]; then
        local _pv
        _pv="$(payload_venv_path 2>/dev/null || true)"
        if [ -n "${_pv}" ] && [ -x "${_pv}/bin/python3" ]; then
            "${_pv}/bin/python3" -c "import fastapi, uvicorn, aiohttp, PIL, cryptography, psutil" \
                || die "预置 venv 关键依赖导入失败"
            log "✓ 校验通过（预置 venv）: ${_pv}"
            VENV_PY="${_pv}/bin/python3"
            PAYLOAD_VENV=1
            return 0
        fi
    fi
    local facts
    facts="$(find "${DATA_DIR}/installs" -maxdepth 2 -name facts.json -type f \
               -not -path '*.disabled-*' 2>/dev/null | head -n 1)"
    [ -n "${facts}" ] || die "pm install 后仍未找到 facts.json"

    local venv
    venv="$("${BOOT_PY}" - "${facts}" <<'PY'
import json, sys
from pathlib import Path
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
env = ((d.get("packages") or {}).get("venv") or {}).get("environment")
print(env if isinstance(env, str) else "")
PY
)"
    [ -n "${venv}" ] || die "facts.json 里没有 environment"
    local py="${venv}/bin/python3"
    [ -x "${py}" ] || die "venv 解释器不存在: ${py}"

    "${py}" -c "import fastapi, uvicorn, aiohttp, PIL, cryptography, psutil" \
        || die "关键依赖导入失败"
    log "✓ 校验通过: ${venv}"
    VENV_PY="${py}"
}

# ── main ─────────────────────────────────────────────────────
log "=== install-runtime $(date -Is) mode=${MODE} ==="

### 幂等：PM 环境已就绪且源码存在 → 直接返回，不重复下载/安装。
### 升级或重装时这能省掉几分钟。
### 环境是否【属于当前源码】且可用。
### ⚠ 必须校验 key 匹配，不能只看「有个能用的 venv」：
###   install_key = sha256(源码绝对路径)[:16]。旧布局源码在包内
###   (<appcenter>/runtime/hermes)，新布局在 <data>/src —— key 不同。
###   只判断「有 venv」会命中旧环境 → 幂等跳过 → 新源码下无法运行。
pm_env_ok() {
    [ -d "${SRC}/hermes_cli" ] || return 1
    # ⚠ 源码版本必须与包声明的一致（P4，2026-11-05）。
    #   此前把版本校验写在 install_source() 里，但幂等跳过分支在它【之前】
    #   exit 0 → 校验是死代码，五次升级 src 一直停在首次 clone 的 v0.22.5。
    #   并入这里：每次判定「环境是否就绪」都包含「源码版本对不对」。
    #   git describe 毫秒级，代价可忽略。
    #   ⚠ hermes 用户可能遇到 dubious ownership（root 装的、hermes 跑）→ 加 -c safe.directory。
    #   ⚠ tarball 安装（无 .git）没有 describe：用 .tarball-ref 标记文件核对。
    #     两者都没有/都不匹配 → 需重装。
    local cur_ver=""
    if [ -d "${SRC}/.git" ]; then
        src_head_matches_ref || return 1
    elif [ -f "${SRC}/.tarball-ref" ]; then
        cur_ver="$(tr -d '[:space:]' < "${SRC}/.tarball-ref" 2>/dev/null || echo '?')"
        [ "${cur_ver}" = "${HERMES_REF}" ] || return 1
    else
        return 1
    fi
    ### 预置 venv 档：环境在 installs/<key>/environments/<gen>/venv（不进 generation
    ### 之外的路径 —— pm 会因为「outside this install」拒绝启动）
    if [ -f "${APP_DIR}/runtime/venv.tar.xz" ]; then
        local pv
        pv="$(payload_venv_path 2>/dev/null)" || return 1
        [ -n "${pv}" ] || return 1
        [ -x "${pv}/bin/python3" ] || return 1
        [ "$(sha256sum "${APP_DIR}/runtime/venv.tar.xz" 2>/dev/null | cut -d' ' -f1)" = \
          "$(cat "${pv}/.payload-stamp" 2>/dev/null)" ] || return 1
        ### 用户改过功能基线（enabled-features 的 extras 超出预置集合）→ 回退补装
        local _state="${pv%/environments/*}"
        "${pv}/bin/python3" - "${_state}/facts.json" "${DATA_DIR}/enabled-features.json" \
            <<'PYX' 2>/dev/null || return 1
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    raise SystemExit(1)
have = {str(e).lower() for e in (((d.get("packages") or {}).get("venv") or {}).get("extras") or [])}
if "all" in have:
    raise SystemExit(0)
want = set()
try:
    f = json.load(open(sys.argv[2], encoding="utf-8-sig"))
    if isinstance(f.get("extras"), list):
        want = {str(e).lower() for e in f["extras"] if str(e).strip()}
except (OSError, ValueError, AttributeError):
    pass
raise SystemExit(1 if (want - have) else 0)
PYX
        [ $? -eq 0 ] || return 1
        PAYLOAD_VENV=1
        VENV_PY="${pv}/bin/python3"
        return 0
    fi
    local boot=""
    boot="$(command -v python3 2>/dev/null)" || return 1
    local want_key
    want_key="$("${boot}" -c \
        "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])" "${SRC}" 2>/dev/null || true)"
    [ -n "${want_key}" ] || return 1

    local facts="${DATA_DIR}/installs/${want_key}/facts.json"
    [ -f "${facts}" ] || return 1

    # 要求 extras 覆盖 enabled-features.json 的基线，否则视为需重装。
    # ⚠ 这条必须有：实机 2026-11-05 升级时只查了「venv 可用」→ 跳过安装
    #   → 基线从 computer-use/wake 收窄成 web+messaging 后，MCP 等模块从此缺失，
    #   而幂等检查永远认为「已就绪」，再也不会补装。
    local feat="${DATA_DIR}/enabled-features.json"
    "${boot}" - "${facts}" "${feat}" <<'PY' 2>/dev/null
import json, sys
from pathlib import Path
try:
    d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
except (OSError, ValueError):
    raise SystemExit(1)
env = ((d.get("packages") or {}).get("venv") or {}).get("environment")
if not isinstance(env, str) or not env:
    raise SystemExit(1)
if not (Path(env) / "bin" / "python3").is_file():
    raise SystemExit(1)
have = {str(e).lower() for e in (((d.get("packages") or {}).get("venv") or {}).get("extras") or [])}
if "all" in have:
    raise SystemExit(0)
want = set()
try:
    feat = json.load(open(sys.argv[2], encoding="utf-8-sig"))
    if isinstance(feat.get("extras"), list):
        want = {str(e).lower() for e in feat["extras"] if str(e).strip()}
except (OSError, ValueError, AttributeError):
    pass
missing = want - have
if missing:
    print("missing extras: " + ",".join(sorted(missing)), file=sys.stderr)
    raise SystemExit(1)
raise SystemExit(0)
PY
    return $?
}

if [ "${MODE}" != "--force" ] && pm_env_ok; then
    log "✓ 运行期已就绪（PM 环境 + 源码），跳过安装"
    # 环境虽就绪，旧 generation 仍需要回收（24h 冷静期过后才会被删，
    # 但 pm gc 必须有人调 —— 只在"真安装"时调的话，日常重启永远清不到）。
    # 静默执行：失败无关紧要，别刷日志。
    if [ -n "${BOOT_PY:-}" ] || boot_py="$(command -v python3 2>/dev/null)"; then
        (
            cd "${SRC}" 2>/dev/null && \
            env HOME="${DATA_DIR}" UV_CACHE_DIR="${DATA_DIR}/.uv-cache" \
                UV_PYTHON_INSTALL_DIR="${DATA_DIR}/pythons" PYTHONPATH="${SRC}" \
                HERMES_HOME="${DATA_DIR}" \
                "${boot_py}" -m pm.cli gc
        ) >> "${LOG}" 2>&1 || true
    fi
    log "=== 完成 $(date -Is)（幂等跳过）==="
    exit 0
fi

### 归档「不属于当前源码」的旧 PM 环境。
### 为什么放在这里而不是 upgrade_callback：安装失败会中止升级流程，
### upgrade_callback 根本不会被调用（实机 2026-11-05 的 upgrade.log 只有
### upgrade_init，没有 upgrade_callback），旧环境就一直留着。
### 放在真正执行安装的脚本里，无论从哪条路径进来都能收敛。
archive_stale_envs() {
    [ -d "${DATA_DIR}/installs" ] || return 0
    local want_key
    want_key="$( (command -v python3 >/dev/null 2>&1 && python3 -c         "import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])" "${SRC}") 2>/dev/null || true)"
    [ -n "${want_key}" ] || { log "⚠ 无法计算 install key，跳过旧环境归档"; return 0; }
    local arch="${DATA_DIR}/installs.archived-$(date +%Y%m%d-%H%M%S)" moved=0 d name
    for d in "${DATA_DIR}/installs"/*/; do
        [ -d "${d}" ] || continue
        name="$(basename "${d%/}")"
        case "${name}" in
            *.disabled-*) continue ;;      # 历史归档，不动
            "${want_key}") continue ;;     # 当前 key，保留
        esac
        mkdir -p "${arch}" 2>/dev/null || true
        if mv "${d%/}" "${arch}/${name}" 2>/dev/null; then moved=$((moved + 1)); fi
    done
    if [ "${moved}" -gt 0 ]; then
        log "已归档 ${moved} 个旧 PM 环境 → ${arch}（当前 key=${want_key}）"
    fi
}
archive_stale_envs

### 档位预置工具：包内自带工具闭包的原始 tarball（lock 里 linux-x64 的产物）→
### 直接解到 <data>/tools/ 并按 pm 的 facts 结构登记，pm 就不再下载。
### ⚠ 必须写全 facts（artifacts/digest/entry/env/owners/target/version）：
###   少了 env.PATH，工具不会进 PATH（ffmpeg 不进 PATH 会让语音链路静默降级）；
###   少了 digest/artifacts，pm 判定「未安装」→ 仍然重下，白搭。
### 覆盖范围（各包体积为实测）：uv 16MB、node 32.5、npm 2.9、pnpm 24.9、
###   python 72.7、ripgrep 2.2、ffmpeg 120.7 —— 合计约 272MB，
###   是 full 档之外唯一还会联网的部分。
### ── 系统 ffmpeg 兜底 ────────────────────────────────────────────
### fnOS 自带 /usr/bin/ffmpeg（mediasrv 版 8.1.1，动态链接）。实测它与 Hermes 的
### 4 处真实调用等价（decode→s16le / libopus ogg / concat / ffprobe 元数据，
### 14 项对照全过），所以包内 ffmpeg 缺失或解包失败时可以用它顶上，
### 免得 pm 判定工具损坏后去重下 120MB。
ffmpeg_system_fallback() {
    local sysff sysfp ver entry
    sysff="$(command -v ffmpeg 2>/dev/null || true)"
    if [ -z "${sysff}" ] || [ ! -x "${sysff}" ]; then
        log "⚠ 包内 ffmpeg 缺失，且系统没有 ffmpeg → 只能联网重装"
        return 1
    fi
    sysff="$(readlink -f "${sysff}")"
    sysfp="$(command -v ffprobe 2>/dev/null || true)"
    [ -n "${sysfp}" ] && sysfp="$(readlink -f "${sysfp}")" || sysfp="/usr/bin/ffprobe"
    ver="$(env PYTHONPATH="${SRC}" "${BOOT_PY}" -c \
        "import json;print(json.load(open('${SRC}/pm/lock.json'))['packages']['ffmpeg']['version'])" 2>/dev/null || true)"
    [ -n "${ver}" ] || ver=9.0.1
    entry="${DATA_DIR}/tools/ffmpeg-${ver}-linux-x64"
    ### 包内的真货已经在 → 不动它
    if [ -x "${entry}/bin/ffmpeg" ] && head -c 4 "${entry}/bin/ffmpeg" 2>/dev/null | grep -q ELF; then
        return 0
    fi
    mkdir -p "${entry}/bin"
    ### 用 wrapper 而不是软链：pm 的 tree_digest 对普通文件最稳，
    ### 软链在跨目录 mv / 打包时容易断
    cat > "${entry}/bin/ffmpeg" <<EOS
#!/bin/sh
# 兜底：包内 ffmpeg 不可用，转发到 fnOS 自带的 mediasrv 版（$( "${sysff}" -version 2>/dev/null | head -1 | cut -c1-40 )）
exec "${sysff}" "\$@"
EOS
    cat > "${entry}/bin/ffprobe" <<EOS
#!/bin/sh
exec "${sysfp}" "\$@"
EOS
    chmod +x "${entry}/bin/ffmpeg" "${entry}/bin/ffprobe"
    log "⚠ 包内 ffmpeg 不可用 → 兜底到系统 ${sysff}"
    log "  $( "${sysff}" -version 2>/dev/null | head -1 )"
    return 0
}

seed_preset_tools() {
    [ -n "${BOOT_PY:-}" ] || { log "⚠ 无 bootstrap python，跳过工具预置"; return 0; }
    local specs=(
        "uv|uv.tar.xz|none"
        "node|node.tar.xz|bin"
        "npm|npm.tar.xz|bin"
        "pnpm|pnpm.tar.xz|root"
        "python|python.tar.xz|bin"
        "ripgrep|ripgrep.tar.gz|root"
        "ffmpeg|ffmpeg.tar.xz|bin"
    )
    local spec name fname envkind tarball ver entry tmp inner
    local seeded=()
    ### 六个工具互相独立 → 并行解包。原来串行 13s（node 5 + python 3 + ffmpeg 4 + npm 1
    ### + pnpm 3 + ripgrep 1），并行后接近最慢那个（node/pnpm），实测省 6-7s。
    local _seeddir; _seeddir="$(mktemp -d)"
    local -a _pids=()
    for spec in "${specs[@]}"; do
        IFS='|' read -r name fname envkind <<<"${spec}"
        tarball="${APP_DIR}/runtime/tools/${fname}"
        [ -f "${tarball}" ] || continue          # 没预置 → 回落到联网下载
        (
            ver="$(env PYTHONPATH="${SRC}" "${BOOT_PY}" -c \
                "import json;print(json.load(open('${SRC}/pm/lock.json'))['packages']['${name}']['version'])" 2>/dev/null)"
            [ -n "${ver}" ] || { log "⚠ 读不到 ${name} 版本，跳过预置"; exit 0; }
            entry="${name}-${ver}-linux-x64"
            if [ -d "${DATA_DIR}/tools/${entry}" ]; then
                log "✓ ${name} 已在 ${entry}，跳过预置"
                printf '%s\n' "${name}" >> "${_seeddir}/ok"
                exit 0
            fi
            tmp="$(mktemp -d)"
            case "${tarball}" in
                *.tar.xz) nice -n 5 tar --use-compress-program='xz -d -T1' -xf "${tarball}" -C "${tmp}" >> "${LOG}" 2>&1 \
                              || { log "⚠ ${name} 解包失败（回落联网）"; rm -rf "${tmp}"; exit 0; } ;;
                *)        tar -xzf "${tarball}" -C "${tmp}" >> "${LOG}" 2>&1 \
                              || { log "⚠ ${name} 解包失败（回落联网）"; rm -rf "${tmp}"; exit 0; } ;;
            esac
            inner="$(find "${tmp}" -mindepth 1 -maxdepth 1 -type d | head -1)"
            mkdir -p "${DATA_DIR}/tools"
            rm -rf "${DATA_DIR}/tools/${entry:?}"
            mkdir -p "${DATA_DIR}/tools/${entry}"
            if [ -n "${inner}" ]; then
                mv "${inner}"/* "${DATA_DIR}/tools/${entry}/" 2>/dev/null || true
                mv "${inner}"/.[!.]* "${DATA_DIR}/tools/${entry}/" 2>/dev/null || true
            else
                mv "${tmp}"/* "${DATA_DIR}/tools/${entry}/" 2>/dev/null || true
            fi
            rm -rf "${tmp}"
            chmod +x "${DATA_DIR}/tools/${entry}/bin/"* 2>/dev/null || true
            chmod +x "${DATA_DIR}/tools/${entry}/${name}" 2>/dev/null || true
            printf '%s\n' "${name}" >> "${_seeddir}/ok"
            log "✓ ${name} ${ver} → tools/${entry}"
        ) &
        _pids+=("$!")
        ### 并发上限 2：这台机器 4 核，之前 6 个 xz -T0 同时跑（24 线程/4 核）把
        ### CPU 打到 100%、连 auto_thumbnailer 一起拖慢，反而更慢。
        while [ "$(jobs -rp | wc -l)" -ge 2 ]; do wait -n 2>/dev/null || true; done
    done
    local _p
    for _p in "${_pids[@]}"; do wait "${_p}" 2>/dev/null || true; done
    ### 包内 ffmpeg 没落位 → 试系统兜底。必须赶在写 facts 之前，
    ### 这样 digest 是对兜底后的目录算的，pm 不会判成损坏。
    if ! { _ef="$(ls -d "${DATA_DIR}"/tools/ffmpeg-*/bin/ffmpeg 2>/dev/null | head -1)"; \
           [ -n "${_ef}" ] && [ -s "${_ef}" ] && [ -x "${_ef}" ]; }; then
        ffmpeg_system_fallback && printf '%s\n' "ffmpeg" >> "${_seeddir}/ok" || true
    fi
    [ -s "${_seeddir}/ok" ] && mapfile -t seeded < "${_seeddir}/ok"
    rm -rf "${_seeddir}"
    [ "${#seeded[@]}" -gt 0 ] || { log "无预置工具（全部走联网下载）"; return 0; }

    local sha key
    key="$(env PYTHONPATH="${SRC}" "${BOOT_PY}" -c \
        "import hashlib;print(hashlib.sha256('${SRC}'.encode()).hexdigest()[:16])" 2>/dev/null)"

    if env PYTHONPATH="${SRC}" "${BOOT_PY}" - \
         "${DATA_DIR}/tools/facts.json" "${key}" "${APP_DIR}/runtime/tools" "${SRC}/pm/lock.json" "${seeded[@]}" >> "${LOG}" 2>&1 <<'PY'
import json, os, sys
from pathlib import Path
from pm.store import tree_digest
facts_path, key, tdir, lock_path = sys.argv[1:5]
names = sys.argv[5:]
tools = os.path.dirname(facts_path)
p = Path(facts_path)
d = json.load(open(p, encoding="utf-8")) if p.is_file() else {"schema": 1}
pkgs = d.setdefault("packages", {})
lock = json.load(open(lock_path, encoding="utf-8"))["packages"]
# 与 build.sh 的包内文件名一一对应
fname = {"uv": "uv.tar.xz", "node": "node.tar.xz", "npm": "npm.tar.xz",
         "pnpm": "pnpm.tar.xz", "python": "python.tar.xz",
         "ripgrep": "ripgrep.tar.gz", "ffmpeg": "ffmpeg.tar.xz"}
envkind = {"uv": "none", "node": "bin", "npm": "bin", "pnpm": "root",
           "python": "bin", "ripgrep": "root", "ffmpeg": "bin"}
for name in names:
    ver = lock[name]["version"]
    entry = f"{name}-{ver}-linux-x64"
    if not (Path(tools) / entry).is_dir():
        print("跳过（目录不存在）:", entry); continue
    a = lock[name]["artifacts"].get("linux-x64") or lock[name]["artifacts"].get("any")
    # pnpm 在 lock 里是「两个产物」（exe + 完整包）。只登记第一个时 pm 判定不完整、
    # 会重新下载——所以全部登记。构建期我们正是按两者合并出的 entry。
    shas = [x["sha256"] for x in a] if isinstance(a, list) else [a["sha256"]]
    kind = envkind[name]
    env = {} if kind == "none" else {"PATH": ["{{store}}/" + entry + ("" if kind == "root" else "/bin")]}
    pkgs[name] = {
        "artifacts": shas,
        "digest": tree_digest(Path(tools) / entry),
        "entry": entry,
        "env": env,
        "owners": [key] if key else [],
        "target": "linux-x64",
        "version": ver,
    }
    print("facts 已登记", name, "→", entry)
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
PY
    then
        log "✓ 工具预置完成（facts 已登记，pm 不会再下载）：${seeded[*]}"
    else
        log "⚠ 工具预置写 facts 失败：pm 会重下一次（不致命）"
    fi
}

### 装完清理：只删「确定可再生成」的东西，删前先量体积写日志（可回溯）。
### ⚠ 不要碰 tools/ 下的 entry 目录本身：pm 的 facts.json 按目录内容算 digest，
###   删掉 bin/ffmpeg 会被判定为损坏 → 下次启动自动重下 120MB。
trim_install_footprint() {
    local before after
    ### 全量 du 扫 1.8GB/几万文件要 1-2s，两次就 2-4s；只为打一行日志不值。
    ### 需要时 HERMES_TRIM_REPORT=1 再扫。
    local before="" after=""
    [ "${HERMES_TRIM_REPORT:-0}" = "1" ] && before="$(du -sm "${DATA_DIR}" 2>/dev/null | cut -f1)"

    # ① ffmpeg：ffplay（视频播放器，Hermes 零调用）+ doc + man 共 ~160MB
    local ff
    ff="$(ls -d "${DATA_DIR}"/tools/ffmpeg-* 2>/dev/null | head -1)"
    if [ -n "${ff}" ] && [ -d "${ff}" ]; then
        local freed=0 sz
        for t in bin/ffplay doc man presets; do
            [ -e "${ff}/${t}" ] || continue
            sz="$(du -sm "${ff}/${t}" 2>/dev/null | cut -f1)"
            rm -rf "${ff:?}/${t}" 2>/dev/null && freed=$((freed + ${sz:-0}))
        done
        if [ "${freed}" -gt 0 ]; then
            # 预置档（cn）就只有 bin/ffmpeg，没有 ffprobe；措辞按实际存在的东西说
    if [ -n "${ff:-}" ] && [ -x "${ff}/bin/ffprobe" ]; then
        log "✂ ffmpeg 裁剪：释放 ${freed} MB（保留 ffmpeg + ffprobe）"
    else
        log "✂ ffmpeg 裁剪：释放 ${freed} MB（预置档只有 ffmpeg，无 ffprobe）"
    fi
            # ⚠ pm 的 facts 记录的是「目录内容树哈希」（pm/store.py:tree_digest），
            #   删文件后哈希不再匹配 → 下次启动判定损坏 → 重下 120MB。
            #   裁剪后必须用 pm 自己的算法重算并回写 digest。
            local facts="${DATA_DIR}/tools/facts.json"
            if [ -f "${facts}" ] && [ -n "${BOOT_PY:-}" ]; then
                if env PYTHONPATH="${SRC}" "${BOOT_PY}" - "${facts}" "$(basename "${ff}")" <<'PY' >> "${LOG}" 2>&1
import json, sys
from pm.store import tree_digest
facts_path, entry_name = sys.argv[1], sys.argv[2]
d = json.load(open(facts_path, encoding="utf-8"))
pkgs = d.get("packages") or {}
hit = [k for k, v in pkgs.items() if isinstance(v, dict) and v.get("entry") == entry_name]
if not hit:
    raise SystemExit(0)
import os
root = os.path.join(os.path.dirname(facts_path), entry_name)
for k in hit:
    pkgs[k]["digest"] = tree_digest(__import__("pathlib").Path(root))
json.dump(d, open(facts_path, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("facts digest 已重算:", ",".join(hit))
PY
                then
                    log "✓ facts.json 的 ffmpeg digest 已按裁剪后的目录重算"
                else
                    log "⚠ 重算 digest 失败：下次启动 pm 可能重装 ffmpeg（自愈，不致命）"
                fi
            fi
        fi
    fi

    ### ② wheelhouse：装完即删（uv 已把 wheel 收进 <data>/cache/uv，重建不必再解包）
    local whd="${DATA_DIR}/wheelhouse"
    if [ -d "${whd}" ]; then
        local wsz; wsz="$(du -sm "${whd}" 2>/dev/null | cut -f1)"
        rm -rf "${whd:?}" 2>/dev/null && [ "${wsz:-0}" -gt 10 ] && log "✂ wheelhouse：释放 ${wsz} MB（uv 缓存已留副本）"
    fi

    ### ② uv 缓存：只清我们自己用的那个（<data>/.uv-cache，install-runtime 里几次 uv 调用用的）。
    ### ⚠ 不要动 <data>/cache/uv —— 那是 pm 自己算出来的缓存（pm/packages.py:uv_cache_path），
    ### 留着它，任何一次重建 venv 都从本地铺开、不再下 115 个 wheel（实测冷装 210s 全耗在取包，
    ### 解包与字节码编译只占 1s 量级）。删掉它等于让每次重装都回到 210s，且只省几百 MB 磁盘。
    local uc="${DATA_DIR}/.uv-cache"
    if [ -d "${uc}" ]; then
        local usz; usz="$(du -sm "${uc}" 2>/dev/null | cut -f1)"
        rm -rf "${uc:?}" 2>/dev/null && [ "${usz:-0}" -gt 20 ] && log "✂ 临时 uv 缓存：释放 ${usz} MB（pm 的缓存 <data>/cache/uv 保留）"
    fi

    [ "${HERMES_TRIM_REPORT:-0}" = "1" ] && after="$(du -sm "${DATA_DIR}" 2>/dev/null | cut -f1)"
    if [ -n "${before}" ] && [ -n "${after}" ]; then
        log "安装体积：${before} MB → ${after} MB"
    fi
}

### pm install 阶段耗时采样：实测同一套包本地复刻只要 12s，装机却 210–362s，
### 不采样只能猜。每 15s 记一次 uv 子进程的 CPU/磁盘 IO/连接数。
### uv 卡住时把"它到底在等什么"直接写进安装日志。
### 背景（2026-12-10 实测）：uv 有 12 个线程全在 S 状态、CPU 1.7%、收发 0 字节、
### venv 文件数 10 分钟不涨 —— 不是网络/磁盘/CPU，而是卡在某个等待上。
### 只有 root（安装脚本就是）能读 /proc/<pid>/stack 和 locks，所以在这里抓。
dump_uv_stall() {
    local _u="$1" _why="$2" _t
    log "  [stall] ${_why}：uv=${_u} 卡住了，抓现场（线程/内核栈/锁/fd）"
    log "  [stall] threads: $(grep -c '^Threads' "/proc/${_u}/status" 2>/dev/null) $(awk '/^VmRSS/{print $2" "$3}' "/proc/${_u}/status" 2>/dev/null)"
    for _t in /proc/"${_u}"/task/*; do
        local _tid; _tid="$(basename "${_t}")"
        local _st _wc _sc
        _st="$(awk '{print $3}' "${_t}/stat" 2>/dev/null)"
        _wc="$(cat "${_t}/wchan" 2>/dev/null)"
        _sc="$(awk '{print $1}' "${_t}/syscall" 2>/dev/null)"
        log "  [stall] tid=${_tid} state=${_st} wchan=${_wc:-?} syscall=${_sc:-?}"
        # 内核栈（需要 root；没有 CONFIG_STACKTRACE 时为空）
        sed -n '1,6p' "${_t}/stack" 2>/dev/null | while IFS= read -r _l; do log "  [stall]     ${_l}"; done
    done
    log "  [stall] 该进程持有的文件锁："
    grep -E " ${_u} " /proc/locks 2>/dev/null | head -8 | while IFS= read -r _l; do log "  [stall]     ${_l}"; done
    log "  [stall] 打开的 fd（前 15 个）："
    ls -l "/proc/${_u}/fd" 2>/dev/null | head -15 | while IFS= read -r _l; do log "  [stall]     ${_l}"; done
}

pm_install_traced() {
    pm_install & local _pm=$!
    local _t0=${SECONDS} _u _io _conn _lastw _stall_n=0 _same=0
    _lastw=""
    while kill -0 "${_pm}" 2>/dev/null; do
        sleep 15
        kill -0 "${_pm}" 2>/dev/null || break
        _u="$(pgrep -f 'uv (sync|pip|lock)' 2>/dev/null | head -1)"
        if [ -n "${_u}" ]; then
            _io="$(awk '/^(read|write)_bytes/{printf "%s=%s ", $1, $2}' "/proc/${_u}/io" 2>/dev/null)"
            _conn="$(ss -tnp 2>/dev/null | grep -c "pid=${_u}," || echo 0)"
            log "  [pm] +$((SECONDS-_t0))s uv=${_u} cpu=$(ps -o pcpu= -p "${_u}" 2>/dev/null | tr -d ' ')% conn=${_conn} ${_io}"
            ### 连续两次（30s）写字节没变 = 卡住，抓一次现场；之后每 2 分钟再抓一次
            local _w; _w="$(awk '/^write_bytes/{print $2}' "/proc/${_u}/io" 2>/dev/null)"
            if [ -n "${_w}" ] && [ "${_w}" = "${_lastw}" ]; then
                _same=$((_same+1))
                if [ "${_same}" -ge 2 ] && { [ "${_stall_n}" -eq 0 ] || [ $((SECONDS - _stall_n)) -ge 120 ]; }; then
                    dump_uv_stall "${_u}" "+$((SECONDS-_t0))s 写字节 ${_same} 个采样没变（${_w}）"
                    _stall_n=${SECONDS}
                    _same=0
                fi
            else
                _same=0
            fi
            _lastw="${_w}"
        else
            log "  [pm] +$((SECONDS-_t0))s（无 uv 进程，pm 自身阶段）"
        fi
    done
    wait "${_pm}"
}
ensure_uv
### 源码解包与工具预置互不依赖，让它们并行：
###   install_source（只解包，不建 git）→ bootstrap_python（读 lock）→
###   后台 seed_preset_tools（解 6 个工具包，实测 19s）
###   → 主线程 gitify_src（浅 fetch + checkout，实测 19s）
### 两者原本串行占 38s，并行后约取最大值。
SKIP_GITIFY=1 install_source
### 把「事后补 .git」的脚本和上游 ref 放进数据目录：向导默认不拉 .git，
### 装完后用户/agent 随时可以 `bash <data>/scripts/fetch-git.sh` 补上。
mkdir -p "${DATA_DIR}/scripts" "${DATA_DIR}/log"
for _f in fetch-git.sh install-extra.sh; do
    [ -f "${APP_DIR}/scripts/${_f}" ] && cp -f "${APP_DIR}/scripts/${_f}" "${DATA_DIR}/scripts/${_f}" \
        && chmod +x "${DATA_DIR}/scripts/${_f}"
done
[ -f "${APP_DIR}/upstream-ref" ] && cp -f "${APP_DIR}/upstream-ref" "${DATA_DIR}/upstream-ref"
apply_pm_patch
[ "${MODE}" = "--source-only" ] && { log "仅源码模式，结束"; exit 0; }
bootstrap_python
seed_preset_tools & _seed_pid=$!
### git fetch 与 pm install 并行：fetch 只写 .git/，不碰工作树；
### checkout 会 -f 重写源码树，必须等 pm 装完再做，否则会和 uv 读文件打架。
_gitst="${DATA_DIR}/.git-fetch-status"
rm -f "${_gitst}"
### .git 默认【不拉】（向导选装页默认不勾）：它唯一作用是让应用内 hermes update
### 能拉上游增量更新，与运行无关；拉取要 GitHub 通畅（约 40MB / 30s），不通就白等。
GIT_FETCH_STATUS="skip"
_git_pid=""
if [ "${HERMES_FETCH_GIT:-0}" = "1" ]; then
    ( gitify_fetch; printf '%s' "${GIT_FETCH_STATUS}" > "${_gitst}" ) & _git_pid=$!
fi
### wheelhouse 解包（1-2s）与工具预置、git fetch 并行
extract_wheelhouse & _wh_pid=$!
extract_webapp_dist & _wd_pid=$!
if ! wait "${_seed_pid}"; then
    die "工具预置失败（详见上方日志）"
fi
wait "${_wh_pid}" 2>/dev/null || true
wait "${_wd_pid}" 2>/dev/null || true
if payload_venv_install; then
    log "✓ 跳过 pm install 的 uv sync（预置环境已就位）"
else
    pm_install_traced
fi
if [ -n "${_git_pid}" ]; then
    wait "${_git_pid}" 2>/dev/null || true
    GIT_FETCH_STATUS="$(cat "${_gitst}" 2>/dev/null || echo fail)"
    rm -f "${_gitst}"
fi
### checkout 重写源码树（~5s）与 trim（删 wheelhouse/裁 ffmpeg）互不相干 → 并行
( gitify_checkout ) & _co_pid=$!
trim_install_footprint
wait "${_co_pid}" 2>/dev/null || true
verify
precompile_bytecode
log "=== 完成 $(date -Is) ==="
