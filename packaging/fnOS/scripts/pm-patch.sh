#!/bin/bash
# pm-patch.sh — 给上游 pm（包管理器）打本地补丁：缩短下载超时 + 减少重试次数
#
# 为什么需要：
#   上游 pm/downloader.py 的传输 timeout 是 120 秒，pm/network.py 的 _ATTEMPTS 是 4。
#   在弱网 / DPI 环境下，TCP 连接会「假活」——连得上但一个字节都收不到，
#   要等满 120 秒才判超时，同一个 URL 最多等 4 次（≈8 分钟）才回退到镜像源。
#   2026-12-09 实测：ffmpeg 120.7 MiB 直连只需 5.8 秒，但安装时 python 那一项
#   花了 196 秒、依赖阶段 326 秒，绝大部分是纯等待超时。
#
#   改成 timeout 30s / _ATTEMPTS 2 后，最坏等待从 ~8 分钟降到 ~1 分钟，
#   且「有进展就重置预算」的语义不变 —— 慢但活着的连接不受影响。
#
# 用法：
#   bash pm-patch.sh <源码根>            # 打补丁（幂等：已打过就跳过）
#   bash pm-patch.sh <源码根> --check    # 只检查状态，不写文件
#   bash pm-patch.sh <源码根> --quiet    # 只在真正打补丁时输出
#
# 退出码：0 = 已就绪（含「已打过」）；1 = 补丁失败（源码版本变了，需人工看）
set -u

SRC="${1:-}"
MODE="${2:-}"

if [ -z "${SRC}" ]; then
    echo "用法: bash pm-patch.sh <源码根> [--check|--quiet]" >&2
    exit 2
fi

# 补丁目录：优先用本脚本同级目录（安装后布局），回退到包内 patches/
HERE="$(cd "$(dirname "$0")" && pwd)"
PATCH=""
for cand in "${HERE}/pm-download-timeout.patch" "${HERE}/../patches/pm-download-timeout.patch"; do
    [ -f "${cand}" ] && { PATCH="${cand}"; break; }
done

if [ -z "${PATCH}" ]; then
    [ "${MODE}" = "--quiet" ] || echo "⚠ 找不到 pm-download-timeout.patch，跳过"
    exit 0
fi

# ── 已打过？用两个文件的特征值判断，比 patch --dry-run 快且不依赖文件权限
already() {
    [ -f "${SRC}/pm/network.py" ] && [ -f "${SRC}/pm/downloader.py" ] || return 1
    grep -q '^_ATTEMPTS = 2$' "${SRC}/pm/network.py" 2>/dev/null || return 1
    # 三处 timeout 必须都是收紧后的值
    local n; n="$(grep -c 'timeout=30' "${SRC}/pm/downloader.py" 2>/dev/null || true)"
    [ "${n:-0}" -ge 2 ] || return 1
    grep -q 'timeout=20' "${SRC}/pm/downloader.py" 2>/dev/null || return 1
    return 0
}

if already; then
    [ "${MODE}" = "--check" ] && echo "pm 补丁：已应用"
    [ "${MODE}" = "--quiet" ] || [ "${MODE}" = "--check" ] || echo "✓ pm 补丁已在位，跳过"
    exit 0
fi

if [ "${MODE}" = "--check" ]; then
    echo "pm 补丁：未应用"
    exit 0
fi

# ── 打补丁
# ⚠ 必须先 --dry-run 全部通过再真打：patch 是逐文件提交的，
#   若 network.py 成功而 downloader.py 失败，会留下半打状态（超时没改、重试改了）。
if ! command -v patch > /dev/null 2>&1; then
    echo "⚠ 系统没有 patch 命令，pm 补丁未应用（安装会慢，但不影响正确性）"
    exit 0
fi

if ! ( cd "${SRC}" && patch -p1 --forward --batch --dry-run < "${PATCH}" > /dev/null 2>&1 ); then
    if already; then
        [ "${MODE}" = "--quiet" ] || echo "✓ pm 补丁已在位"
        exit 0
    fi
    echo "⚠ pm 补丁失败：${SRC} 的 pm 源码与补丁不匹配（上游可能改了下载器）"
    echo "  安装会退回上游默认行为（120s 超时 / 4 次重试），功能不受影响。"
    exit 1
fi

if ( cd "${SRC}" && patch -p1 --forward --batch < "${PATCH}" > /dev/null 2>&1 ); then
    [ "${MODE}" = "--quiet" ] || echo "✓ pm 补丁已应用（timeout 120→30s，重试 4→2 次）"
    exit 0
fi

# dry-run 过了但真打失败：极罕见（磁盘只读等），回退判断
if already; then
    [ "${MODE}" = "--quiet" ] || echo "✓ pm 补丁已在位"
    exit 0
fi

echo "⚠ pm 补丁写入失败：${SRC}（可能是只读文件系统）"
exit 1

