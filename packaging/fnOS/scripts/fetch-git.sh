#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# fetch-git.sh —— 事后给已装好的 Hermes Desktop 补上源码的 .git
#
# 为什么需要它：安装向导的「可选组件」页默认不拉 .git（拉取要 GitHub 通畅、
# 约 40MB/30s，网络不通就白等）。而 .git 只服务一件事——应用内的
# `hermes update` 能拉上游增量更新。所以做成"装完随时可补"。
#
# 用法（装好后任意时刻，root 或 hermes 用户都行）：
#     bash /vol1/@appdata/hermes-desktop/scripts/fetch-git.sh
# 或者在对话里让 Hermes 执行这一条。
#
# 结果：
#   · 成功 → 源码目录变成与上游 vX.Y.Z 同源的 git 仓库，hermes update 可用
#   · 失败 → 源码不动（工作树不碰），只是没有 .git，升级照旧靠重装安装包
# 阈值：32KB/s×10s 实测会误杀（实测代理下 20-100s 才起来），改成 10KB/s×20s + 10 分钟硬超时。
# 代理：自动读数据目录 .env 里的 HTTP_PROXY/HTTPS_PROXY/ALL_PROXY；没有就直连
#       + 两个 GitHub 加速镜像。
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$(cd "${SELF_DIR}/.." && pwd)"
SRC="${DATA_DIR}/src"
LOG="${DATA_DIR}/log/fetch-git.log"

mkdir -p "${DATA_DIR}/log"
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG}"; }

if [ ! -d "${SRC}" ]; then
    log "✗ 找不到源码目录 ${SRC}"
    exit 1
fi

if ! command -v git >/dev/null 2>&1; then
    log "✗ 系统没有 git，无法补 .git（可先装 git，再重跑本脚本）"
    exit 1
fi

# 上游 ref：优先环境变量，其次数据目录里的 upstream-ref（安装时由包内带入）
REF="${HERMES_REF:-}"
if [ -z "${REF}" ] && [ -f "${DATA_DIR}/upstream-ref" ]; then
    REF="$(tr -d '[:space:]' < "${DATA_DIR}/upstream-ref" 2>/dev/null || true)"
fi
if [ -z "${REF}" ]; then
    log "✗ 读不到上游 ref（${DATA_DIR}/upstream-ref 缺失），无法确定要拉哪个版本"
    exit 1
fi

REPO="NousResearch/hermes-agent"

# 代理：从 .env 里取（安装向导填的那个）
if [ -f "${DATA_DIR}/.env" ]; then
    for k in HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
        v="$(grep -m1 -E "^[[:space:]]*${k}=" "${DATA_DIR}/.env" 2>/dev/null | cut -d= -f2- | tr -d '"'\'' \r')"
        [ -n "${v}" ] && export "${k}=${v}"
    done
    [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}" ] && \
        export NO_PROXY="${NO_PROXY:-localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.local}"
fi

log "=== fetch-git 开始：${REF} → ${SRC} ==="
[ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}" ] && log "· 使用代理（来自 .env）" || log "· 未配置代理，走直连 + 镜像"

URLS=("https://github.com/${REPO}.git")
[ -n "${HERMES_GH_MIRROR:-}" ] && URLS+=("${HERMES_GH_MIRROR%/}/https://github.com/${REPO}.git")
URLS+=("https://gh-proxy.com/https://github.com/${REPO}.git" "https://ghproxy.net/https://github.com/${REPO}.git")

for u in "${URLS[@]}"; do
    [ -n "${u}" ] || continue
    log "· 尝试 ${u}"
    if [ -d "${SRC}/.git" ]; then
        mv "${SRC}/.git" "${SRC}/.git.replaced-$(date -u +%Y%m%d-%H%M%S)" 2>/dev/null || rm -rf "${SRC}/.git"
    fi
    # 工作树不动：fetch 只写 .git/；失败时把 .git 删掉，保持"没有 .git"的原状
    if ( cd "${SRC}" \
         && git init -q \
         && git config gc.auto 0 \
         && git remote add origin "${u}" \
         && nice -n 10 timeout 600 git -c http.lowSpeedLimit=10240 -c http.lowSpeedTime=20 \
              fetch --depth 1 origin "refs/tags/${REF}:refs/tags/${REF}" ) >> "${LOG}" 2>&1; then
        if ( cd "${SRC}" && git checkout -f -q --detach "refs/tags/${REF}" ) >> "${LOG}" 2>&1; then
            git -C "${SRC}" remote set-url origin "https://github.com/${REPO}.git" 2>/dev/null || true
            SHA="$(git -C "${SRC}" rev-parse HEAD 2>/dev/null)"
            printf '%s\n%s\n' "${REF}" "${SHA}" > "${SRC}/.git/.hermes-upstream-sync" 2>/dev/null || true
            log "✓ 完成：源码已与上游同源（${SHA:0:7}，tag ${REF}），hermes update 现在可用"
            exit 0
        fi
        log "⚠ fetch 成功但 checkout 失败（工作树可能被占用），已回滚 .git"
        rm -rf "${SRC}/.git"
        exit 2
    fi
    rm -rf "${SRC}/.git"
    log "  这个源不行，换下一个"
done

log "✗ 四个源都失败：GitHub 网络不通。源码与功能不受影响，升级继续用重装安装包。"
log "  有代理的话：把代理填进「应用设置」再重跑本脚本；或换网络后重试。"
exit 3