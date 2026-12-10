#!/bin/bash
# pm-wheelhouse-patch.sh — 让 `uv sync` 用包内 wheelhouse（补丁 2/2）
#
# 为什么单独一个脚本：pm-patch.sh 里有多条 exit 0（已打过/没有 patch 命令等），
# 把第二个补丁塞进去会被这些提前退出跳过。这里独立、幂等、可单测。
#
# 背景（实机 2026-12-10 实测）：
#   pm 装依赖走 `uv sync`，而 uv sync **不认 UV_FIND_LINKS 环境变量**——
#   冷缓存 + 把索引指到死端口，uv 仍去索引取 setuptools 然后失败；
#   只有命令行 `--find-links` 生效，再叠加 `--no-index` 就是全本地
#   （实测 113 个包 / 10 秒 / 213MB venv）。
#   在补打这个补丁之前，预置的 wheelhouse 对冷装完全无效：每次都在下载约 238MB，
#   网差时就是 700 秒。
#
# 用法：bash pm-wheelhouse-patch.sh <源码根> [--check|--quiet]
# 退出码：0 = 已就绪；1 = 补丁失败（上游改了 sync 命令）
set -u

SRC="${1:-}"
MODE="${2:-}"
[ -n "${SRC}" ] || { echo "用法: bash pm-wheelhouse-patch.sh <源码根> [--check|--quiet]" >&2; exit 2; }

HERE="$(cd "$(dirname "$0")" && pwd)"
P2=""
for cand in "${HERE}/pm-wheelhouse-find-links.patch" "${HERE}/../patches/pm-wheelhouse-find-links.patch"; do
    [ -f "${cand}" ] && { P2="${cand}"; break; }
done
[ -n "${P2}" ] || { [ "${MODE}" = "--quiet" ] || echo "⚠ 找不到 pm-wheelhouse-find-links.patch，跳过"; exit 0; }

if grep -q 'HERMES_WHEELHOUSE' "${SRC}/pm/environment.py" 2>/dev/null; then
    [ "${MODE}" = "--quiet" ] || [ "${MODE}" = "--check" ] || echo "✓ wheelhouse 补丁已在位，跳过"
    exit 0
fi
[ "${MODE}" = "--check" ] && { echo "wheelhouse 补丁：未应用"; exit 0; }

if ! command -v patch > /dev/null 2>&1; then
    echo "⚠ 系统没有 patch 命令，wheelhouse 补丁未应用（冷装会走网络下载依赖）"
    exit 0
fi

if ( cd "${SRC}" && patch -p1 --forward --batch --dry-run < "${P2}" > /dev/null 2>&1 ) \
   && ( cd "${SRC}" && patch -p1 --forward --batch < "${P2}" > /dev/null 2>&1 ); then
    [ "${MODE}" = "--quiet" ] || echo "✓ wheelhouse 补丁已应用（uv sync 改用包内 wheel，不再下载依赖）"
    exit 0
fi

echo "⚠ wheelhouse 补丁失败：${SRC}/pm/environment.py 与补丁不匹配（上游可能改了 sync 命令）"
echo "  安装会退回联网下载依赖（功能不受影响，冷装会慢）。"
exit 1