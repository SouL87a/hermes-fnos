#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install-extra.sh —— 事后补装一个 Python extra（示例：唤醒词引擎）
#
# 为什么需要它：应用设置页（飞牛「运行设置」）的保存回调只写 .env，
# 不负责下载/安装。所以装大件要么在安装向导里勾，要么装好后跑这条命令。
#
# 用法：
#     bash /vol1/@appdata/hermes-desktop/scripts/install-extra.sh wake-openwakeword
#     也可以在对话里让 Hermes 执行这一条。
#
# 它做两件事：
#   1. 把 extra 记进 <数据目录>/enabled-features.json —— 否则下次 pm sync
#      重建依赖环境时会把它当成"不需要"，悄悄卸掉（实机踩过：QQ 适配器消失）。
#   2. 跑 hermes-desktop pm install --extra <名字>，只补这一个 extra 的依赖。
#
# 需要联网（PyPI）；有代理时用数据目录 .env 里的代理。
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$(cd "${SELF_DIR}/.." && pwd)"
LOG="${DATA_DIR}/log/postsetup.log"
NAME="${1:-}"

mkdir -p "${DATA_DIR}/log"
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG}"; }

case "${NAME}" in
    ""|-h|--help)
        log "用法：bash $0 <extra 名>    例如：bash $0 wake-openwakeword"
        exit 2 ;;
esac

[ -f "${DATA_DIR}/enabled-features.json" ] || log "⚠ 没有 enabled-features.json，先创建"

# root 直接跑会把 venv 里的文件写成 root 所有 → 应用用户之后读不了。
# 所以以数据目录所有者身份执行。
if [ "$(id -u)" = "0" ]; then
    OWNER="$(stat -c '%U' "${DATA_DIR}")"
    [ -n "${OWNER}" ] && [ "${OWNER}" != "root" ] || { log "✗ 无法确定应用用户，请用非 root 账号执行"; exit 1; }
    log "· root 身份 → 转成 ${OWNER} 执行"
    exec su -s /bin/bash "${OWNER}" -c "$(printf '%q ' "$0" "$NAME")"
fi

# 1) 记进基线
python3 - "${DATA_DIR}/enabled-features.json" "${NAME}" <<'PY' 2>>"${LOG}" || log "⚠ 基线写入失败（继续装，但下次 sync 可能被裁掉）"
import json, os, sys
path, name = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path, encoding="utf-8-sig"))
except (OSError, ValueError):
    data = {}
extras = data.get("extras")
if not isinstance(extras, list):
    extras = []
if name not in extras:
    extras.append(name)
    data["schema"] = data.get("schema", 1)
    data["extras"] = sorted({str(e) for e in extras})
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    print(f"baseline+ {name}")
else:
    print(f"baseline= {name}")
PY

# 2) 代理（来自 .env）
if [ -f "${DATA_DIR}/.env" ]; then
    for k in HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
        v="$(grep -m1 -E "^[[:space:]]*${k}=" "${DATA_DIR}/.env" 2>/dev/null | cut -d= -f2- | tr -d '"'\'' \r')"
        [ -n "${v}" ] && export "${k}=${v}"
    done
fi

HERMES="${HERMES_BIN:-/usr/local/bin/hermes-desktop}"
[ -x "${HERMES}" ] || { log "✗ 找不到 ${HERMES}"; exit 1; }

log "=== 补装 extra: ${NAME} ==="
S=$(date +%s)
"${HERMES}" pm install --extra "${NAME}" >> "${LOG}" 2>&1
RC=$?
log "=== 结束（$(( $(date +%s) - S ))s, exit=${RC}）"
[ "${RC}" = "0" ] && log "✓ 已装上 ${NAME}；重启本应用后生效：hermes-desktop gateway restart 或重启应用"
exit "${RC}"