#!/usr/bin/env bash
#
# 构建飞牛 fnOS 原生应用包（.fpk）—— Hermes Agent
# ===============================================
# 产物：packaging/fnOS/dist/hermes-<version>.fpk
#
# payload 不是上游的现成 runtime（上游只给安装脚本，靠 uv 现拉），而是本地装配：
#   1. python-build-standalone 的 CPython 3.14（可重定位、自带 SQLite 3.53.1，随包分发）
#   2. 依赖装进该 CPython 的 site-packages（构建时联网一次，运行期零联网）
#   3. 前端预构建（npm build → hermes_cli/web_dist）
#   4. 上游源码树（钉住 upstream.version 的提交）
#
# 用法：
#   bash packaging/fnOS/scripts/build.sh
#   bash packaging/fnOS/scripts/build.sh --src /path/to/hermes-agent   # 复用已有源码树
#   bash packaging/fnOS/scripts/build.sh --skip-web                    # 跳过前端构建（复用已有 web_dist）
#   bash packaging/fnOS/scripts/build.sh --preset wheel                # 内置 Python 依赖 wheelhouse
#   HERMES_VERSION=0.2.0 bash packaging/fnOS/scripts/build.sh
#
# 档位（--preset）——名字 = 包里预置了哪几块，安装期就少下哪几块：
#   online      —              25MB      全在线（默认）
#   wheel       ① 依赖         111MB     装时不从 PyPI 下 900MB
#   src         ② 源码          55MB     装时不 clone（唯一必须翻墙的环节）
#   src+ffmpeg  ②③            176MB
#   wheel+src   ①②            145MB     装得最快（旧称「B2 合并档」）
#   full        ①②③          266MB     最快且含 ffmpeg
#   offline     ①②③+工具闭包  410MB     装的时候几乎不联网（工具也不下载）
#   cn          ② + GitHub 系工具 + 裁剪版 ffmpeg   ~200MB
#               只预置「国内网络不友好」的：源码、uv、python、ripgrep、ffmpeg；
#               PyPI 依赖 / node / npm / pnpm 实测下载快，不预置（装时下 ~145MB）
#   旧名兼容：B = wheel、B2 = src、B2+F = src+ffmpeg。
#
# 前置：bash、curl、tar、python3（>=3.10，仅构建脚本自用）；前端构建需 node/npm。
#
# ⚠ fnpack 打 app.tgz 时会把权限拍平成 0666/0777（官方模板同款行为），
#   可执行位由 cmd/install_callback 在装机时补回。

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${HERE}/.." && pwd)"                 # packaging/fnOS
REPO="$(cd "${PKG_DIR}/../.." && pwd)"              # 仓库根
APP="hermes-desktop"

DIST="${PKG_DIR}/dist"
STAGE="${PKG_DIR}/.build-staging/${APP}"            # 交给 fnpack 的目录
APP_DIR="${STAGE}/app"                              # 应用内容树（会打成 app.tgz）
RT="${APP_DIR}/runtime"                             # python/ + hermes/ + web_dist/

# ── 参数 ─────────────────────────────────────────────────────
SRC_DIR_ARG=""
SKIP_WEB=0
PRESET=""
while [ $# -gt 0 ]; do
    case "$1" in
        --src)      SRC_DIR_ARG="${2:-}"; shift 2 ;;
        --skip-web) SKIP_WEB=1; shift ;;
        --preset)   PRESET="${2:-}"; shift 2 ;;
        -h|--help)  sed -n '2,42p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)          echo "未知参数：$1"; exit 1 ;;
    esac
done

# ── 档位归一化 ───────────────────────────────────────────────
# 安装期三个「联网/费时」环节各对应一个预置：
#   ① Python 依赖（~900MB PyPI）        → runtime/wheelhouse     +86MB
#   ② 源码 clone（GitHub，唯一必须翻墙）  → runtime/src.tgz        +34MB
#   ③ ffmpeg 工具包（120.7MB）           → runtime/tools/ffmpeg   +121MB
# 档位名就是预置了哪几块。旧名保留为别名，语义不变。
case "${PRESET}" in
    ''|A|a|online)                : ;;
    B|b|wheel|wheelhouse)         PRESET="B" ;;
    B2|b2|src)                    PRESET=""; export HERMES_PRESET_SRC=1 ;;
    B2F|b2f|B2+F|b2+f|src+ffmpeg) PRESET=""; export HERMES_PRESET_SRC=1 HERMES_PRESET_FFMPEG=1 ;;
    wheel+src|b+src)              PRESET="B"; export HERMES_PRESET_SRC=1 ;;
    full|all)                     PRESET="B"; export HERMES_PRESET_SRC=1 HERMES_PRESET_FFMPEG=1 ;;
    offline|离网)                 PRESET="B"; export HERMES_PRESET_SRC=1 HERMES_PRESET_FFMPEG=1 HERMES_PRESET_TOOLS=1 ;;
    cn|store|国内)                PRESET=""; export HERMES_PRESET_SRC=1 HERMES_PRESET_FFMPEG=1 \
                                    HERMES_PRESET_FFMPEG_TRIM=2 HERMES_PRESET_TOOLS="uv,python,ripgrep,node,npm,pnpm" \
                                    HERMES_PRESET_WHEELS=1
                                  PRESET_XZ=1
                                  ### cn 档 node/python 全自带（tools 里预置）→ 不声明依赖应用，
                                  ### 用户少装 nodejs_v26 + python314 两个 app（约 80MB 下载）。
                                  ### ⚠ online 档必须保留：它不带 python，bootstrap 只能靠商店版。
                                  export HERMES_NO_DEP_APPS=1 ;;
    *) echo "✗ 未知档位：${PRESET}；可用 online / wheel / src / src+ffmpeg / wheel+src / full"; exit 1 ;;
esac
if [ -n "${PRESET}" ]; then
    echo "[build] 档位：wheel=${PRESET} src=${HERMES_PRESET_SRC:-0} ffmpeg=${HERMES_PRESET_FFMPEG:-0}"
fi

# ── 工具定位 ─────────────────────────────────────────────────
if [ -z "${FNPACK:-}" ]; then
    if command -v fnpack > /dev/null 2>&1; then
        FNPACK="fnpack"
    elif [ -f "${REPO}/fnpack" ]; then
        FNPACK="${REPO}/fnpack"
    elif [ -f "${PKG_DIR}/fnpack" ]; then
        FNPACK="${PKG_DIR}/fnpack"
    else
        FNPACK=""
    fi
fi

### 路径转换：Windows 的 Git Bash 下需要 cygpath（传给原生 exe 的路径要转
### Windows 形式）；Linux/WSL 下 cygpath 不存在，原样返回即可。
winpath() { cygpath -w "$1" 2>/dev/null || echo "$1"; }

need() { command -v "$1" > /dev/null 2>&1 || { echo "✗ 缺少命令：$1"; exit 1; }; }
need curl; need tar; need git

### 平台提示：**必须在 Linux 上构建**（WSL 即可）。
### 原因：包里要分发 Linux 的 CPython 与 Linux 的 .so 依赖，Windows 无法执行
### 这些 ELF 二进制，无法完成依赖安装。WSL 与目标 fnOS 同属 Debian 系，最接近。
if [ "$(uname -s)" = "Darwin" ]; then
    echo "⚠ 在 macOS 上构建：目标 Linux 的 CPython 无法在本机执行，依赖安装会失败。"
    echo "  请改用 Linux 或 WSL 构建。"
fi

# ── 版本号 ───────────────────────────────────────────────────
# 覆盖顺序：HERMES_VERSION env > fnos.version > 上游 ref 推导。
#
# fnos.version 用于「同一上游版本的重打包」：上游仍是 v0.22.2，但我们修了
# 打包缺陷 → 写 0.22.2-1，让 fnOS 判定为升级（Debian 的 upstream-revision
# 规则，0.22.2-1 > 0.22.2），用户可直接覆盖安装而不必卸载。
#   fnos.version: 0.22.2-1  → fpk 版本 0.22.2-1
# 未提供 fnos.version 时跟随上游 tag（去掉 v 与 +canary 后缀，保留 -N）：
#   v0.22.2                        → 0.22.2
#   v0.22.2-1                      → 0.22.2-1
#   v0.21.4+canary.20261001T070239Z → 0.21.4
#   v2026.9.24                     → 2026.9.24
### ⚠ 两处 grep 都加 `|| true`：文件若只剩注释（无有效行），grep 返回 1，
### 在 `set -euo pipefail` 下会让整个脚本【静默退出且无任何输出】
### （实机踩过：清空 fnos.version 的值行后，CI 只报 exit code 1、无日志）。
UPSTREAM_REF_V="$(grep -vE '^\s*#|^\s*$' "${REPO}/upstream.version" 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
UP_VER=""
[ -n "${UPSTREAM_REF_V}" ] && UP_VER="$(printf '%s' "${UPSTREAM_REF_V}" | sed -E 's/^v//; s/\+.*$//')"
VERSION="${HERMES_VERSION:-}"
if [ -z "${VERSION}" ] && [ -f "${REPO}/fnos.version" ]; then
    _fv="$(grep -vE '^\s*#|^\s*$' "${REPO}/fnos.version" | head -n 1 | tr -d '[:space:]' || true)"
    if [ -n "${_fv}" ]; then
        if [ -z "${UP_VER}" ] || [ "${_fv%%-*}" = "${UP_VER}" ]; then
            VERSION="${_fv}"
            echo "[build] 使用 fnos.version 指定的打包版本：${VERSION}"
        else
            echo "[build] ⚠ fnos.version=${_fv} 与上游 ${UP_VER} 不一致，已忽略（请更新或清空 fnos.version）"
        fi
    fi
fi
[ -z "${VERSION}" ] && VERSION="${UP_VER}"
[ -z "${VERSION}" ] && VERSION="0.0.0"
echo "[build] 版本 ${VERSION}（跟随上游 ${UPSTREAM_REF_V:-?}）"

# ── 架构（首版 x86_64 单架构）───────────────────────────────
# fnOS 的 TRIM_SYS_ARCH 取值是 x86 / arm（manifest platform 同款口径）。
ARCH="${HERMES_ARCH:-x86_64}"
case "${ARCH}" in
    x86_64)  PBS_TRIPLE="x86_64-unknown-linux-gnu";  MANIFEST_PLATFORM="x86" ;;
    aarch64) PBS_TRIPLE="aarch64-unknown-linux-gnu"; MANIFEST_PLATFORM="arm" ;;
    *)       echo "✗ 不支持的架构：${ARCH}（用 x86_64 / aarch64）"; exit 1 ;;
esac
echo "[build] 架构 ${ARCH} (${PBS_TRIPLE})"

### 构建缓存（ripgrep 等可选组件；不再用于 CPython/依赖）
PBS_CACHE="${PKG_DIR}/.cache"
mkdir -p "${PBS_CACHE}"

# ── 上游源码树 ───────────────────────────────────────────────
if [ -n "${SRC_DIR_ARG}" ]; then
    SRC="${SRC_DIR_ARG}"
else
    SRC="${PKG_DIR}/.src/hermes-agent"
    if [ ! -d "${SRC}/hermes_cli" ]; then
        # upstream.version 可能带 # 注释行，取第一个非注释、非空行
        UPSTREAM="$(grep -vE '^\s*#|^\s*$' "${REPO}/upstream.version" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
        echo "[build] 克隆上游源码树（${UPSTREAM:-main}）…"
        rm -rf "${SRC}"
        mkdir -p "$(dirname "${SRC}")"
        # 浅克隆 tag：上游仓库很大，--depth 1 + 单分支能省几分钟
        if [ -n "${UPSTREAM}" ]; then
            git clone --depth 1 --branch "${UPSTREAM}" \
                https://github.com/NousResearch/hermes-agent.git "${SRC}" \
              || { echo "✗ 克隆 tag ${UPSTREAM} 失败，回退 main"; \
                   git clone --depth 1 https://github.com/NousResearch/hermes-agent.git "${SRC}"; }
        else
            git clone --depth 1 https://github.com/NousResearch/hermes-agent.git "${SRC}"
        fi
    fi
fi
[ -d "${SRC}/hermes_cli" ] || { echo "✗ 源码树无效：${SRC}"; exit 1; }
echo "[build] 源码树：${SRC} ($(cd "${SRC}" && git rev-parse --short HEAD 2>/dev/null || echo '?'))"

# ⚠ 版本一致性闸门（2026-12-09 事故回归）：.src 目录一旦存在，上面就【不会】重新
#   克隆——之前 upstream.version 升到 v0.23.5、树却停在 v0.23.4，于是包声明 0.23.5、
#   前端产物却来自 0.23.4（后端安装时又拉 0.23.5 → 前后端版本错位）。
if [ -n "${UPSTREAM_REF_V}" ] && [ -d "${SRC}/.git" ]; then
    # 同一提交可能被上游打多个 tag（v1.0.6 与 canary.…-v1.0.6 指向同一提交），
    # git describe --tags 可能挑到 canary 名 → 不能用 describe 字符串判版本；
    # 判据：HEAD 的提交 == refs/tags/${UPSTREAM_REF_V} 指向的提交。
    src_head_is_ref() {
        local _h _t
        _h="$(git -C "${SRC}" rev-parse --verify 'HEAD^{commit}' 2>/dev/null || true)"
        _t="$(git -C "${SRC}" rev-parse --verify "refs/tags/${UPSTREAM_REF_V}^{commit}" 2>/dev/null || true)"
        [ -n "${_h}" ] && [ "${_h}" = "${_t}" ]
    }
    _have="$(git -C "${SRC}" describe --tags 2>/dev/null || echo '?')"
    if ! src_head_is_ref; then
        echo "[build] 源码树版本不符（describe=${_have}，期望 tag=${UPSTREAM_REF_V}），切换…"
        if ! git -C "${SRC}" fetch --depth 1 --force origin \
                 "refs/tags/${UPSTREAM_REF_V}:refs/tags/${UPSTREAM_REF_V}" >/dev/null 2>&1 \
           && ! git -C "${SRC}" fetch --depth 1 --force origin "${UPSTREAM_REF_V}" >/dev/null 2>&1; then
            echo "[build] ✗ 拉取 ${UPSTREAM_REF_V} 失败"; exit 1
        fi
        git -C "${SRC}" checkout -f --detach "refs/tags/${UPSTREAM_REF_V}" >/dev/null 2>&1 \
            || git -C "${SRC}" checkout -f --detach "${UPSTREAM_REF_V}" >/dev/null 2>&1 \
            || { echo "[build] ✗ 切到 ${UPSTREAM_REF_V} 失败"; exit 1; }
        if ! src_head_is_ref; then
            _now="$(git -C "${SRC}" describe --tags 2>/dev/null || echo '?')"
            echo "[build] ✗ 切换后仍不符：describe=${_now} 期望 tag=${UPSTREAM_REF_V} HEAD=$(git -C "${SRC}" rev-parse --short HEAD 2>/dev/null || echo '?')"
            exit 1
        fi
        echo "[build] ✓ 源码树已切到 ${UPSTREAM_REF_V} ($(git -C "${SRC}" rev-parse --short HEAD))"
        # 源码换了 → 前端依赖与产物都可能过期，强制重装/重建
        rm -rf "${SRC}/node_modules/.vite" 2>/dev/null || true
    else
        echo "[build] ✓ 源码树版本一致（${UPSTREAM_REF_V}，describe=${_have}）"
    fi
fi

# ── 干净重建 ─────────────────────────────────────────────────
rm -rf "${STAGE}"
mkdir -p "${STAGE}" "${APP_DIR}" "${DIST}" "${RT}"

# ── 1. 运行期不由构建期提供 ────────────────────────────────
# 本包不再预置 CPython / 依赖 / 源码树 / .git。
# 这些由 cmd/install_callback 调 scripts/install-runtime.sh 在 NAS 上获取：
#   1. uv（锁定版本 + sha256）
#   2. git clone 源码 → <data>/src（保留 .git，支持 hermes update）
#   3. pm install（PM 下 Python、建真实 venv、装依赖）
# 这样得到的是上游原生的 venv，不需要任何补丁。
#
# 构建期仍需预构建前端（web_dist），因为不保证 NAS 上有 node/npm。

# ── 3. install-stamp.json（构建信息戳）─────────────────────
# 只记录版本来源；不再写 distribution/payload —— 源码在数据目录且带 .git，
# 上游 sealed_steward() 见到 .git 即返回 None，允许 hermes update。
# 写 distribution 反而可能让某些路径误判为"受管安装"而拒绝更新。
STAMP="${RT}/install-stamp.json"
STAMP_COMMIT="$("git" -C "${SRC}" rev-parse HEAD 2>/dev/null || echo '')"
STAMP_BRANCH="$("git" -C "${SRC}" branch --show-current 2>/dev/null || echo '')"
STAMP_DATE="$("git" -C "${SRC}" log -1 --format=%ct 2>/dev/null || echo '')"
[ -n "${STAMP_COMMIT}" ] || STAMP_COMMIT="$(printf '0%.0s' $(seq 1 40))"

STAMP_PY=""
for cand in python3 python; do
    command -v "${cand}" > /dev/null 2>&1 && { STAMP_PY="${cand}"; break; }
done
[ -n "${STAMP_PY}" ] || { echo "✗ 找不到 python 用于生成 install-stamp.json"; exit 1; }

"${STAMP_PY}" - "$(winpath "${STAMP}")" "${STAMP_COMMIT}" "${VERSION}" "${STAMP_BRANCH}" "${STAMP_DATE}" <<'PY'
import json, sys, datetime
out, commit, base, branch, cdate = sys.argv[1:6]
stamp = {
    "schemaVersion": 2,
    "commit": commit,
    "commitDate": int(cdate) if cdate.isdigit() else None,
    "branch": branch or None,
    "builtAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "dirty": False,
    "source": "local",
    "baseVersion": base,
    "displayVersion": base,
    "distance": 0,
}
open(out, "w", encoding="utf-8").write(json.dumps(stamp, ensure_ascii=False, indent=2) + chr(10))
PY
[ -f "${STAMP}" ] || { echo "✗ install-stamp.json 生成失败"; exit 1; }
# 记录上游 ref，安装期 install-runtime.sh 要用它 clone 对应版本
echo "${UPSTREAM_REF_V:-v0.22.5}" > "${APP_DIR}/upstream-ref"

# ── 3b. 档位 B 预置（--preset B）────────────────────────────
# 在线版（默认）安装期要下 ~900 MB（uv 16M + 源码 60M + Python 73M + 依赖 venv）。
# 档位 B 把最大的一块打进 fpk：
#   · wheelhouse（~50 MB）→ PM 解析后 uv 从本地装 wheel（仍需 git 做 universal 解析）
# CPython 不再预置：manifest 的 install_dep_apps=python314 会让应用中心装好
# Python 3.14，install-runtime 直接复用（省 73 MB 包体 + 73 MB 下载）。
# 需要离网兜底时设 HERMES_PRESET_PYTHON=1，把 CPython 压缩包也塞进包。
# 收益：安装期下载 900 MB → ~60 MB（只剩源码 clone，保留 .git 与 hermes update）
# 代价：fpk 4 MB → ~55 MB（含 CPython 时 ~130 MB）
if [ "${PRESET}" = "B" ] || [ "${HERMES_PRESET_WHEELS:-0}" = "1" ]; then
    echo "[build] 档位 B：预置 wheelhouse（CPython 由应用中心 python314 提供）"
    if [ "${HERMES_PRESET_PYTHON:-0}" = "1" ]; then
        PY_VERSION="${HERMES_PY_VERSION:-}"
        PBS_TAG="${HERMES_PBS_TAG:-}"
        if [ -z "${PY_VERSION}" ] || [ -z "${PBS_TAG}" ]; then
            # 与 PM 的锁定版本对齐：从源码树的 pm/lock.json 读（如 "3.14.9+20261021"）
            [ -n "${STAMP_PY}" ] || { echo "✗ 缺 python 用于解析 pm/lock.json"; exit 1; }
            LOCKED="$("${STAMP_PY}" -c "
    import json,sys
    d=json.load(open(sys.argv[1],encoding='utf-8'))
    print(d['packages']['python']['version'])" "${SRC}/pm/lock.json" 2>/dev/null || true)"
            [ -n "${LOCKED}" ] || { echo "✗ 无法从 pm/lock.json 读 Python 版本"; exit 1; }
            PY_VERSION="${PY_VERSION:-${LOCKED%%+*}}"
            PBS_TAG="${PBS_TAG:-${LOCKED##*+}}"
        fi
        echo "[build]   预置 Python ${PY_VERSION}+${PBS_TAG}（与 pm/lock.json 对齐）"

        PBS_TGZ="${PBS_CACHE}/cpython-${PY_VERSION}-${PBS_TRIPLE}.tar.gz"
        if [ ! -f "${PBS_TGZ}" ]; then
            PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PBS_TAG}/cpython-${PY_VERSION}+${PBS_TAG}-${PBS_TRIPLE}-install_only.tar.gz"
            PBS_URL="${HERMES_GH_MIRROR:+${HERMES_GH_MIRROR}/}${PBS_URL}"
            echo "[build]   下载 PBS → ${PBS_URL}"
            curl -fL --retry 3 -o "${PBS_TGZ}.part" "${PBS_URL}" \
                && mv "${PBS_TGZ}.part" "${PBS_TGZ}" \
                || { rm -f "${PBS_TGZ}.part"; echo "✗ PBS 下载失败"; exit 1; }
        fi
        cp "${PBS_TGZ}" "${RT}/python.tar.gz"
        echo "[build]   python.tar.gz ✓ ($(du -h "${RT}/python.tar.gz" | cut -f1))"
    else
        echo "[build]   跳过 CPython 预置（install_dep_apps=python314 提供；离网兜底才设 HERMES_PRESET_PYTHON=1）"
    fi

    # wheelhouse：从源码树的 uv.lock 导出精确依赖再下载（与 PM 同一解析结果）
    echo "[build]   导出依赖清单…"
    "${STAMP_PY}" -c "import uv" 2>/dev/null || need uv
    UV_EXPORT=(export --frozen --no-hashes --no-dev --no-emit-project
               --extra web --extra messaging
               --extra mcp --extra computer-use --extra vercel
               --extra wake-openwakeword --extra uvloop)
    ( cd "${SRC}" && uv "${UV_EXPORT[@]}" -o "${RT}/requirements.lock" ) \
        || { echo "✗ uv export 失败"; exit 1; }
    WH_CACHE="${PKG_DIR}/.cache/wheelhouse"
    if [ "$(ls "${WH_CACHE}" 2>/dev/null | wc -l)" -gt 0 ]; then
        cp -a "${WH_CACHE}/." "${RT}/wheelhouse/" 2>/dev/null || { mkdir -p "${RT}/wheelhouse"; cp -a "${WH_CACHE}/." "${RT}/wheelhouse/"; }
        echo "[build]   wheelhouse 复用缓存（$(ls "${RT}/wheelhouse" | wc -l) 个）"
    else
    echo "[build]   下载 wheelhouse（pip download，用构建机 python3 的 pip）…"
    # ⚠ uv 没有 `pip download` 子命令（实测 0.13.5：unrecognized subcommand）。
    #   用标准 pip download：构建机 python3 自带 pip，语义一致
    #   （-r 需求清单 → 下载 wheel 到目录）。指定 cp314/linux 平台，
    #   避免拉到源码包或其它平台的 wheel。
    # ⚠ --platform 必须枚举全部标签族：上游新 wheel 用 manylinux_2_28 等新标签，
    #   只给 manylinux2014 会漏掉它们 → 报 "No matching distribution"（实机 2026-11-05
    #   的 cbor2：PyPI 有 cp314+manylinux_2_28 wheel，但平台参数不含该标签族 → 失败）。
    #   一次报错就是失败（pip download 不会跳过单个包），所以宁可多列。
    # ⚠ 必须 --no-deps：requirements.lock 是 `uv export --frozen` 的产物，
    #   本身就是 uv.lock 解析完的【完整扁平依赖图】（逐包精确 pin），不需要
    #   也不应该再由 pip 重新解析。pip 一旦解析传递依赖就会撞上
    #   browser-harness 0.1.13 元数据里精确 pin 的 pillow==12.3.0，与清单中
    #   override 后的 13.0.0 直接冲突 → ResolutionImpossible（实机 2026-11-05）。
    #   uv 能把它们放一起靠的是 `[tool.uv] override-dependencies`，pip 没有
    #   等价语义：--constraint 只会【收窄】版本，无法覆盖依赖自己的 pin，
    #   反而制造死锁（pm/environment.py 安装期也是靠 `uv pip install
    #   --overrides` 把 lock 里的 overrides 加回来，见 pm/pip_check.py）。
    #   --no-deps 让 pip 退化成"按清单逐条下 wheel"，冲突不复存在，
    #   且产物与 uv.lock 一致（清单本来就从它导出）。
    PIP_ARGS=(download
        -r "${RT}/requirements.lock"
        -d "${RT}/wheelhouse"
        --no-deps
        --only-binary :all:
        --python-version 3.14
        --platform manylinux2014_x86_64
        --platform manylinux_2_17_x86_64
        --platform manylinux_2_28_x86_64
        --platform manylinux_2_34_x86_64
        --platform manylinux_2_35_x86_64
        --platform manylinux_2_36_x86_64
        --platform manylinux_2_39_x86_64
        --platform linux_x86_64
        --platform any
        --implementation cp
        --abi cp314
        --abi cp313
        --abi abi3
        --abi none)
    [ -n "${HERMES_PIP_INDEX:-}" ] && PIP_ARGS+=(--index-url "${HERMES_PIP_INDEX}")
    ### ⚠⚠ pip 会用【运行它的解释器】去求值 requirements.lock 里的环境标记。
    ###   上游 uv export 给每一行都打了 `; python_full_version >= '3.14'`，
    ###   所以用 3.11/3.12 的 pip 下载时，所有行都被判定「不适用」→
    ###   一个 wheel 都不下，却仍然 exit 0，wheelhouse 目录为空、包体静默退回在线版。
    ###   （2026-12-10 本机实测：wheelhouse ✓ (0 个, 0)，而 CI 同版本是 114 个 84M。）
    ###   因此这里必须挑一个 ≥3.14 的解释器；可用 HERMES_PIP_PY 显式指定。
    PIP_PY="${HERMES_PIP_PY:-}"
    if [ -z "${PIP_PY}" ]; then
        for _cand in python3.14 python3.13 python3.12 python3 python; do
            command -v "${_cand}" > /dev/null 2>&1 || continue
            _v="$("${_cand}" -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null || echo 0.0)"
            case "${_v}" in
                3.1[4-9]|3.[2-9][0-9]|4.*) PIP_PY="${_cand}"; PIP_PY_V="${_v}"; break ;;
            esac
        done
    fi
    [ -n "${PIP_PY}" ] || {
        echo "✗ 档位 B 需要 Python ≥3.14 的 pip：requirements.lock 的每行都带"
        echo "  marker 'python_full_version >= 3.14'，低版本 pip 会把全部依赖判为不适用、"
        echo "  静默产出空 wheelhouse。请把 3.14 放进 PATH，或设 HERMES_PIP_PY=/path/to/python3.14"
        exit 1
    }
    echo "[build]   wheelhouse 使用 ${PIP_PY} (Python ${PIP_PY_V:-?})"
    # ⚠ 构建机 python 可能没有 pip 模块（WSL Debian 实测就没有）→ 先 ensurepip。
    if ! "${PIP_PY}" -m pip --version > /dev/null 2>&1; then
        echo "[build]   ${PIP_PY} 缺 pip，ensurepip 补装…"
        "${PIP_PY}" -m ensurepip --upgrade >> /dev/null 2>&1             || { echo "✗ ${PIP_PY} 无 pip 且 ensurepip 失败"; exit 1; }
    fi
    "${PIP_PY}" -m pip "${PIP_ARGS[@]}" 2>&1 | tail -20         || { echo "✗ wheelhouse 下载失败（上方为 pip 输出）"; exit 1; }
    mkdir -p "${WH_CACHE}"; cp -a "${RT}/wheelhouse/." "${WH_CACHE}/" 2>/dev/null || true
    fi
    ### 构建后端（PEP 517 隔离构建要的，不在 uv.lock 里）：
    ### pyproject 的 [build-system] requires = ["setuptools==84.1.0","wheel==0.48.0"]。
    ### 不预置它们，每次装项目本体都要临时去索引抓 → 索引抽风时这一步能空等好几分钟
    ### （实测某轮冷装 venv 阶段 362s，而同样的包在本地复刻只要 12s）。
    BOOT_REQ="$("${STAMP_PY}" - "${SRC}/pyproject.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"(?ms)^\[build-system\].*?^requires\s*=\s*\[(.*?)\]", text)
print(" ".join(x.strip().strip('"\'') for x in (m.group(1).split(",") if m else []) if x.strip()))
PY
)"
    if [ -n "${BOOT_REQ}" ]; then
        echo "[build]   构建后端 → ${BOOT_REQ}"
        # shellcheck disable=SC2086
        # PIP_PY 只在「真去下载」的分支里设置；复用缓存时没它 → 用 STAMP_PY 兜底
        _bpip="${PIP_PY:-${STAMP_PY:-python3}}"
        "${_bpip}" -m pip --version > /dev/null 2>&1 || "${_bpip}" -m ensurepip --upgrade >> /dev/null 2>&1 || true
        "${_bpip}" -m pip download -d "${RT}/wheelhouse" --no-deps --only-binary :all: ${BOOT_REQ} 2>&1 | tail -3 | sed 's/^/[build]     /'
    fi
    ### 唤醒词改成选装：numpy + pyopen_wakeword 这两个 wheel 从包里剔掉（−22.7MB）。
    ### 依据：装上它们只为 wake-openwakeword 一个 extra 服务（venv 实测 115 包里
    ### 只有这两个是它带来的，其余 extras 都不需要 numpy）。
    ### 勾选唤醒词的人装机时现装：实测清华源 2s、官方 PyPI 7s；失败不阻断安装。
    if [ "${HERMES_DROP_WAKE_WHEELS:-1}" = "1" ] && [ -d "${RT}/wheelhouse" ]; then
        _b4="$(du -sm "${RT}/wheelhouse" | cut -f1)"
        rm -f "${RT}/wheelhouse"/numpy-*.whl "${RT}/wheelhouse"/pyopen_wakeword-*.whl
        echo "[build]   剔除唤醒词 wheel（numpy/pyopen_wakeword）：${_b4}MB → $(du -sm "${RT}/wheelhouse" | cut -f1)MB"
    fi
    _wh="$(ls "${RT}/wheelhouse" 2>/dev/null | wc -l)"
    echo "[build]   wheelhouse ✓ (${_wh} 个, $(du -sh "${RT}/wheelhouse" | cut -f1))"
    ### 压成单档：wheels 本身是 zip，xz 只省 ~2MB（实测 84→82），但装机一次 tar 解完、
    ### 少 114 个 inode，也不受 fnpack 拍平权限影响。
    ### ⚠ 预置 venv 档：wheelhouse 先留在目录里给 venv 构建用，由那段代码用完再删；
    ###   这里若提前压成 tar 并删目录，后面的 venv 构建就无米下锅（buildCn28 实测）。
    if [ "${PRESET_XZ:-0}" = "1" ] && [ -d "${RT}/wheelhouse" ] \
       && [ "${HERMES_PRESET_VENV:-1}" != "1" ]; then
        tar -cf "${RT}/wheelhouse.tar.xz" --use-compress-program='xz -9e -T0 --block-size=256MiB' -C "${RT}" wheelhouse
        rm -rf "${RT}/wheelhouse"
        echo "[build]   wheelhouse → wheelhouse.tar.xz $(du -h "${RT}/wheelhouse.tar.xz" | cut -f1)"
    fi
    ### 闸门：B 档的核心价值就是「不联网装依赖」，空 wheelhouse 等于白打 25MB 包。
    [ "${_wh}" -gt 0 ] || { echo "✗ 档位 B 的 wheelhouse 为空（pip 把依赖全判为不适用）→ 拒绝出包"; exit 1; }
fi

### 安装前端依赖。上游 v0.23.1 起从 npm 换成 **pnpm**，且 package.json 的
### preinstall 会硬校验 pnpm 版本、明确拒绝 npm：
###   "npm is refused here: run pnpm install --frozen-lockfile at the repository root"
### 而 package-lock.json 已删除，只剩 pnpm-lock.yaml。
###
### 做法：按 <src>/pm/lock.json 里 pin 的 pnpm 版本（packages.pnpm.version）
### 确保 PATH 上有匹配的 pnpm；装不到才回退 npm（兼容 v0.23.0 及更早）。
###
### ⚠ pnpm 用 npm 全局安装即可 —— npm 本身可用，只是上游拒绝用【npm 装依赖】。
install_web_deps() {
    # NPM_REG 由调用方提供（镜像参数）。
    # ⚠ 不能用 "${NPM_REG[@]:-}"：空数组时它会展开成一个【空字符串参数】，
    #   传给 npm 就成了 `npm install -g pnpm@1 "" ...` → npm 把空串当子命令，
    #   报一堆用法帮助并失败（CI 实测）。用下面的写法才是"零个参数"。
    local -a _reg=()
    [ "${#NPM_REG[@]}" -gt 0 ] && _reg=("${NPM_REG[@]}")
    local lock="${SRC}/pm/lock.json"
    local pin=""
    # ⚠ STAMP_PY 是命令名（python3）不是绝对路径，不能用 [ -x ] 判断
    if [ -f "${lock}" ] && [ -n "${STAMP_PY}" ]; then
        pin="$("${STAMP_PY}" -c "
import json,sys
try:
    print(json.load(open(sys.argv[1],encoding='utf-8'))['packages']['pnpm']['version'])
except Exception:
    print('')
" "${lock}" 2>/dev/null || true)"
    fi

    # 用 pnpm 的前提：有 pnpm-lock.yaml
    if [ -f "${SRC}/pnpm-lock.yaml" ]; then
        echo "[build] 装前端依赖（pnpm ${pin:-}，上游 v0.23.1+ 用 pnpm）"
        # 确保 PATH 上有匹配版本的 pnpm
        local have=""
        if command -v pnpm > /dev/null 2>&1; then
            have="$(pnpm --version 2>/dev/null || true)"
        fi
        if [ -z "${have}" ] || { [ -n "${pin}" ] && [ "${have}" != "${pin}" ]; }; then
            echo "[build]   pnpm 不可用或版本不符（有=${have:-无}，需=${pin:-任意}）→ 用 npm 全局安装"
            # ⚠ 不吞输出：CI 上装失败时这是唯一的诊断来源
            if ! npm install -g "pnpm@${pin:-latest}" --no-audit --no-fund "${_reg[@]}" 2>&1 | tail -20; then
                echo "✗ pnpm 安装失败（见上方 npm 输出）"
                return 1
            fi
            have="$(pnpm --version 2>/dev/null || true)"
            echo "[build]   pnpm 就绪：${have:-?}"
        fi
        # ⚠ 不传 --ignore-scripts：pnpm 的 workspace 依赖可能靠 install script
        #   产出原生模块；上游的 preinstall 只是版本校验（此时已满足）。
        #   ⚠ pnpm 用 --frozen-lockfile 对应 npm ci。
        # 先落日志再判退出码：CI 上失败时这是唯一诊断来源。
        _pnpm_log="${PBS_CACHE}/pnpm-install.log"
        # HERMES_SKIP_NATIVE=1：跳过 install scripts（原生模块编译）。
        # 用途：构建机没有 C/C++ 工具链时（如 fnOS 无 gcc/g++，node-pty 的
        # `node scripts/prebuild.js || node-gyp rebuild` 必挂）。本包只分发
        # 前端产物（web_dist / webapp_dist），不打包 node_modules，所以跳过
        # 原生编译对产物无影响。
        local -a _pn=()
        [ "${HERMES_SKIP_NATIVE:-0}" = "1" ] && _pn+=(--ignore-scripts)
        set +e
        ( cd "${SRC}" && pnpm install --frozen-lockfile --trust-lockfile "${_pn[@]}" "${_reg[@]}" ) \
            > "${_pnpm_log}" 2>&1
        local rc=$?
        set -e
        if [ "${rc}" = "0" ]; then
            echo "[build]   pnpm install ✓"
            rm -f "${_pnpm_log}"
            return 0
        fi
        echo "[build]   ⚠ pnpm install 失败（rc=${rc}），末尾 40 行："
        tail -40 "${_pnpm_log}" 2>/dev/null || true
        rm -f "${_pnpm_log}"
        return 1
    fi

    # 回退：v0.23.0 及更早用 npm + package-lock.json
    echo "[build] 装前端依赖（npm ci --ignore-scripts，避开会挂死的 postinstall）"
    ( cd "${SRC}" && npm ci --no-audit --no-fund --ignore-scripts "${_reg[@]}" ) \
      || { echo "  npm ci 失败，回退 npm install"; \
           ( cd "${SRC}" && npm install --no-audit --no-fund --ignore-scripts "${_reg[@]}" ) \
           || return 1; }
    return 0
}

# ── 4. 前端预构建（web_dist）────────────────────────────────
# 实测踩到的坑：
#  a) 依赖必须 `npm ci --ignore-scripts`：某些包的 postinstall（如
#     unicode-animations）会联网下载资源而**挂死**（CPU 0s、十几分钟不动）——
#     上游 package.json 自己也把它禁了（allowScripts: {unicode-animations: false}）。
#  b) 上游 `_build_web_ui` 会先做 **TypeScript 全量类型检查**（tsc solution
#     builder，进程内跑、不起子进程），大型 React 项目上极慢（实测十几分钟）；
#     而类型检查**只做校验、不产出文件**，对 web_dist 无影响。故这里直接用
#     等价构建（跳过 typecheck，只跑 vite），实测 10 秒出产物。
#     HERMES_WEB_TYPECHECK=1 可改回上游的完整构建（含类型检查）。
if [ "${SKIP_WEB}" = "1" ] && [ -f "${SRC}/hermes_cli/web_dist/index.html" ]; then
    echo "[build] --skip-web：复用已有 web_dist"
    cp -r "${SRC}/hermes_cli/web_dist" "${RT}/web_dist"
else
    need node; need npm
    # 国内可设 HERMES_NPM_REGISTRY 走镜像加速（如 https://registry.npmmirror.com）
    NPM_REG=()
    [ -n "${HERMES_NPM_REGISTRY:-}" ] && NPM_REG=(--registry "${HERMES_NPM_REGISTRY}")
    install_web_deps

    if [ "${HERMES_WEB_TYPECHECK:-0}" = "1" ]; then
        echo "[build] 前端构建（上游完整入口，含 TypeScript 类型检查，较慢）"
        ( cd "${SRC}" && "${STAMP_PY}" -c "
from pathlib import Path
from hermes_cli.main_web_build import _build_web_ui
import sys
sys.exit(0 if _build_web_ui(Path('${SRC}') / 'web', fatal=True) else 1)
" ) || { echo "✗ 前端构建失败"; exit 1; }
    else
        echo "[build] 前端构建（跳过 typecheck，仅 vite 打包）"
        # 复用上游 frontend-common/freshness 辅助，保证产物布局与上游一致
        cp "${HERE}/web-build.mjs" "${SRC}/.hermes-web-build.mjs"
        ( cd "${SRC}" && node .hermes-web-build.mjs ) \
            || { echo "✗ 前端构建失败"; exit 1; }
        rm -f "${SRC}/.hermes-web-build.mjs"
    fi
    [ -f "${SRC}/hermes_cli/web_dist/index.html" ] \
        || { echo "✗ 前端构建未产出 hermes_cli/web_dist/index.html"; exit 1; }
    # ⚠ 前缀一致性断言：manifest 的 gatewayPrefix 必须等于前端编译期的 base。
    # 2026-12-09 改名 hermes → hermes-desktop 时，web-build.mjs 的 BASE 漏改，
    # 产物仍是 /app/hermes/ 而 build.sh 只检查「有前缀」→ 构建绿、装上白屏。
    # 这里按 manifest 里的 gatewayPrefix 反查，对不上直接失败。
    _gw_prefix="$(sed -n 's/^gatewayPrefix[[:space:]]*=[[:space:]]*//p' "${PKG_DIR}/manifest" | tr -d '[:space:]')"
    [ -n "${_gw_prefix}" ] || { echo "✗ manifest 缺 gatewayPrefix"; exit 1; }
    if ! grep -q "${_gw_prefix}/assets/" "${SRC}/hermes_cli/web_dist/index.html"; then
        echo "✗ 前端 base 与 manifest 不一致：产物里找不到 ${_gw_prefix}/assets/"
        echo "  最近一次产物引用：$(grep -oE '(src|href)="[^"]*assets/[^"]*"' "${SRC}/hermes_cli/web_dist/index.html" | head -1)"
        echo "  检查 scripts/web-build.mjs 的 BASE 是否与 manifest 同步"
        exit 1
    fi
    echo "[build] ✓ 前端 base 与 manifest 一致：${_gw_prefix}/"
    cp -r "${SRC}/hermes_cli/web_dist" "${RT}/web_dist"
fi
[ -f "${RT}/web_dist/index.html" ] || { echo "✗ 缺 web_dist/index.html"; exit 1; }

# 端口直连（http://NAS:<service_port>）需要：产物里的 <gatewayPrefix>/assets/… 能落到真实文件。
# 前端按 base=<gatewayPrefix>/ 构建，而 dashboard 只挂 /assets；经飞牛网关时代理会剥前缀，
# 直连时不会 → 命中 SPA 兜底路由、以 text/html 返回 → module 脚本被 MIME 拒绝 → 白屏
# （2026-11-02 实机报告）。给前缀建一个指向自身的软链即可。
# ⚠ 打包与运行期都要有：cmd/main 启动时补一次（幂等）。
mkdir -p "${RT}/web_dist/app"
# 前缀别名必须跟随 manifest 的 gatewayPrefix（改名后仍写死 app/hermes 会让直连 404）
_WEB_SEG="$(sed -n 's/^gatewayPrefix[[:space:]]*=[[:space:]]*//p' "${PKG_DIR}/manifest" | tr -d '[:space:]')"
_WEB_SEG="${_WEB_SEG##*/}"
mkdir -p "${RT}/web_dist/app" 2>/dev/null || true
ln -sfn .. "${RT}/web_dist/app/${_WEB_SEG}"
echo "[build] web_dist ✓ ($(du -sh "${RT}/web_dist" | cut -f1))，已建 /app/${_WEB_SEG} 前缀别名"

# 把前端构建脚本随包分发 —— 在线更新重建 web_dist 时需要它注入 /app/hermes 前缀，
# 否则会走上游 npm run build（不带 base）→ 前缀丢失 → 白屏。
cp "${HERE}/web-build.mjs" "${RT}/web-build.mjs"

# ── 4b. desktop（浏览器版工作区）bundle 预构建 ───────────────
# 为什么在构建期做：装机现场跑 `hermes webapp --build-only` 要 npm 源 + 约 2 分钟，
# 网络受限/超时就是"装完打不开 desktop"。预置进包后由 HERMES_WEBAPP_DIST 指向它，
# 上游据此【永不重建】（见 hermes_cli/webapp.py: packaged_webapp_dist）。
# ⚠ 上游 v0.22.6 才引入 webapp；老版本源码树没有 apps/desktop/scripts/build-webapp.mjs
#   → 跳过即可（cmd/main 的 webapp_enabled 也会因此判定为不可用）。
# ── 4b-0. 默认经典界面（不启用上游的「全新界面 / Portal」）────────────
# 上游默认走 Portal：导航、侧边栏、对话布局全换，首次打开就是新界面。
# 本包要求默认经典，但【保留开关】——所以只改持久化默认值 null → false，
# 用户仍可在 设置 → 外观 里自行开启新界面。
# （另一种做法是把 apps/shared/src/portal-shell-flag.ts 的
#  PORTAL_SHELL_RELEASE_ENABLED 改成 false，那是上游的"发补丁不带重构"开关，
#  会连设置里的开关一起隐藏，这里不用。）
_pv="${SRC}/apps/desktop/src/store/shell-variant.ts"
if [ -f "${_pv}" ] && grep -q "hermes\\.desktop\\.agentShell\\.v1', null" "${_pv}"; then
    sed -i "s/hermes\\.desktop\\.agentShell\\.v1', null/hermes.desktop.agentShell.v1', false/" "${_pv}"
    if grep -q "hermes\\.desktop\\.agentShell\\.v1', false" "${_pv}"; then
        echo "[build] UI 默认经典界面 ✓（shell 持久化默认值 null → false，开关仍在）"
    else
        echo "✗ UI 默认值改写失败（shell-variant.ts 结构变了）"; exit 1
    fi
else
    echo "[build] ⚠ shell-variant.ts 里没找到默认值 → 沿用上游默认（新界面）"
fi

if [ -f "${SRC}/apps/desktop/scripts/build-webapp.mjs" ]; then
    if [ "${SKIP_WEB}" = "1" ] && [ -f "${SRC}/apps/desktop/dist-webapp/index.html" ]; then
        echo "[build] --skip-web：复用已有 dist-webapp"
    else
        need node
        echo "[build] 构建 desktop bundle（npm run build:webapp，约 1-3 分钟）"
        # ⚠ 不能传 --no-install：上游把依赖装进【私有 workspace】
        #   (.build/webapp-workspace)，不是源码根的 node_modules —— 上面 web_dist
        #   那步装的依赖对它无效。--no-install 会让 vite 找不到而失败。
        #   交给它自己 prepare（reuse=true，重复构建会复用）。
        # ⚠ 它内部走 prepareNodeDependencies → pnpm（v0.23.1+）。pnpm 已由
        #   install_web_deps 装好并放在 PATH 上，这里无需再装。
        # 失败时把完整输出留在日志里（CI 只能看到这里，不能靠 tail 猜）
        _wb_log="${PBS_CACHE}/webapp-build.log"
        if ! ( cd "${SRC}/apps/desktop" && node scripts/build-webapp.mjs ) 2>&1 | tee "${_wb_log}"; then
            echo "✗ desktop bundle 构建失败（完整日志见上，末尾 40 行）："
            tail -40 "${_wb_log}"
            exit 1
        fi
        rm -f "${_wb_log}"
    fi
    [ -f "${SRC}/apps/desktop/dist-webapp/index.html" ] \
        || { echo "✗ desktop bundle 未产出 index.html"; exit 1; }
    # ⚠ 必须先清空：cp -r 是叠加拷贝，不清会把上一次构建的旧 assets 留下来。
    #   2026-12-09 v1.0.0 实测：0.23.5 的 dist-webapp 残留 + 新版构建 → assets 里
    #   出现两份 19.5MB 的 shiki-*.js（1983 vs CI 的 1190 个文件），包体虚胖 6.6MB。
    rm -rf "${RT}/webapp_dist"
    mkdir -p "${RT}/webapp_dist"
    cp -r "${SRC}/apps/desktop/dist-webapp/." "${RT}/webapp_dist/"
    echo "[build] webapp_dist ✓ ($(du -sh "${RT}/webapp_dist" | cut -f1), $(ls "${RT}/webapp_dist/assets" 2>/dev/null | wc -l) 个资源)"
      # 档位 xz：前端产物摊开是 54MB / 1200+ 文件，gzip 后 20.8MB、xz 后 16.7MB
      # （实测）。装机时解一次（1–2s）换 4MB 包体，值。
      if [ "${PRESET_XZ:-0}" = "1" ]; then
          tar -cf "${RT}/webapp_dist.tar.xz" --use-compress-program='xz -9e -T0 --block-size=256MiB' -C "${RT}" webapp_dist
          rm -rf "${RT}/webapp_dist"
          echo "[build] webapp_dist → webapp_dist.tar.xz $(du -h "${RT}/webapp_dist.tar.xz" | cut -f1)"
      fi
else
    echo "[build] 上游无 webapp（v0.22.6 前）→ 跳过 desktop bundle"
fi

# ── 5. 桌面入口 + 网关代理（ui 必须在 app/ 内）───────────────
mkdir -p "${APP_DIR}/ui/images"
cp "${PKG_DIR}/ui/config" "${APP_DIR}/ui/config"
cp "${PKG_DIR}/ui-images/icon_64.png"  "${APP_DIR}/ui/images/icon_64.png"
cp "${PKG_DIR}/ui-images/icon_256.png" "${APP_DIR}/ui/images/icon_256.png"
# 统一网关适配层（替代官方 Go wrapper）
cp "${HERE}/gateway-proxy.py" "${APP_DIR}/gateway-proxy.py"
# .env 读写助手（cmd/main 与 cmd/*_callback 共用，保证与 python-dotenv 逐字节一致）
cp "${HERE}/envfile.sh" "${APP_DIR}/envfile.sh"
# 运行期安装脚本（uv → 源码 → PM 建 venv 装依赖）
mkdir -p "${APP_DIR}/scripts"
cp "${HERE}/install-runtime.sh" "${APP_DIR}/scripts/install-runtime.sh"
### 事后补装脚本：.git 与 Python extra（安装向导默认都不装，装完可随时补）
cp "${HERE}/fetch-git.sh" "${APP_DIR}/scripts/fetch-git.sh"
cp "${HERE}/install-extra.sh" "${APP_DIR}/scripts/install-extra.sh"
chmod +x "${APP_DIR}/scripts/fetch-git.sh" "${APP_DIR}/scripts/install-extra.sh"
chmod 755 "${APP_DIR}/scripts/install-runtime.sh"
# pm 下载调优补丁（install-runtime.sh 的 apply_pm_patch 调用它）
# 补丁与 helper 放同一目录，helper 会先找同级 pm-download-timeout.patch
cp "${HERE}/pm-patch.sh" "${APP_DIR}/scripts/pm-patch.sh"
chmod 755 "${APP_DIR}/scripts/pm-patch.sh"
if [ -f "${HERE}/../patches/pm-download-timeout.patch" ]; then
    cp "${HERE}/../patches/pm-download-timeout.patch" "${APP_DIR}/scripts/pm-download-timeout.patch"
    chmod 644 "${APP_DIR}/scripts/pm-download-timeout.patch"
else
    echo "⚠ 缺 patches/pm-download-timeout.patch（pm 调优将跳过）"
fi
# wheelhouse → uv sync 补丁（冷装不再下载 238MB 依赖）
cp "${HERE}/pm-wheelhouse-patch.sh" "${APP_DIR}/scripts/pm-wheelhouse-patch.sh"
chmod 755 "${APP_DIR}/scripts/pm-wheelhouse-patch.sh"
if [ -f "${HERE}/../patches/pm-wheelhouse-find-links.patch" ]; then
    cp "${HERE}/../patches/pm-wheelhouse-find-links.patch" "${APP_DIR}/scripts/pm-wheelhouse-find-links.patch"
    chmod 644 "${APP_DIR}/scripts/pm-wheelhouse-find-links.patch"
else
    echo "⚠ 缺 patches/pm-wheelhouse-find-links.patch（冷装会走网络）"
fi
# 注：不再提供 bin/hermes-update。源码在数据目录且带 .git，
# 直接用上游 `hermes update`（CLI 入口在 bin/hermes）。

# hermes CLI：usr-local-linker 会把 app/bin/hermes 链接进 PATH，
# 于是 SSH 里可直接 `hermes doctor` / `hermes setup` / `hermes model` …
# 不加它，doctor 输出里的所有「run 'hermes …'」建议都不可执行（command not found）。
# 环境变量与 cmd/main 组装的 dashboard/gateway 启动环境保持一致（同一套 HERMES_*）。
# ⚠ 路径/解释器/node/工作区 的解析必须逐条对齐 cmd/main（不能硬编码）：
#   裸 SSH 会话里没有 fnOS 注入的 TRIM_* 变量 —— 尤其工作区，若不单独探
#   /vol*/@appshare/hermes-desktop/workspace，HERMES_WRITE_SAFE_ROOT 会错算成
#   ${DATA}/workspace，让 CLI 的写安全边界指到错误目录（真机实测发现）。
mkdir -p "${APP_DIR}/bin"
cat > "${APP_DIR}/bin/hermes-desktop" <<'WRAP'
#!/bin/bash
# Hermes CLI —— fnOS 打包版。
# 目的：让 `hermes <子命令>`（doctor/setup/skills/status/cron/tools/auth/mcp…）可用。
# 上游 install.sh 靠 venv console script 生成该入口；本包是「自带 CPython +
# python -m hermes_cli.main」。机制同 usr-local-linker 的其它入口
# （fnOS 把 fpk 的 bin/ 里每个文件软链到 /usr/local/bin）。
# 路径/解释器/node/工作区解析逐条对齐 cmd/main → 跨卷、跨 node 版本、
# 跨「系统 Python ↔ 自带 CPython」模式切换都成立。
set -u
APP="hermes-desktop"

# 应用目录：TRIM_APPDEST → /var/apps 统一视图 → 脚本自身位置
if [ -n "${TRIM_APPDEST:-}" ] && [ -d "${TRIM_APPDEST}" ]; then
    APP_DIR="$(readlink -f "${TRIM_APPDEST}")"
elif [ -d "/var/apps/${APP}/target" ]; then
    APP_DIR="$(readlink -f "/var/apps/${APP}/target")"
else
    APP_DIR="$(readlink -f "$(dirname "$(readlink -f "$0")")/..")"
fi

# 数据目录（跨重装持久）
if [ -n "${TRIM_PKGVAR:-}" ]; then
    DATA_DIR="${TRIM_PKGVAR}"
elif [ -d "/var/apps/${APP}/var" ]; then
    DATA_DIR="$(readlink -f "/var/apps/${APP}/var")"
else
    DATA_DIR="${APP_DIR}/../var"
fi

# 新布局：源码在数据目录（git clone 自带 .git，支持 hermes update）
SRC_DIR="${DATA_DIR}/src"
# 前端：优先用与当前代码树同源的那份（hermes update 会重建到源码树里）。
# 判据与 cmd/main 的 resolve_web_dist 保持一致：构建时间晚于源码 checkout。
resolve_web_dist() {
    local pkg="${APP_DIR}/runtime/web_dist"
    local src="${SRC_DIR}/hermes_cli/web_dist"
    if [ -f "${src}/index.html" ] && [ -d "${src}/assets" ] &&
       [ -f "${SRC_DIR}/hermes_cli/main.py" ] &&
       [ "${src}/index.html" -nt "${SRC_DIR}/hermes_cli/main.py" ]; then
        printf '%s' "${src}"
    else
        printf '%s' "${pkg}"
    fi
}
resolve_webapp_dist() {
    local pkg="${APP_DIR}/runtime/webapp_dist"
    # 预置档把前端产物打成 webapp_dist.tar.xz，安装时解到数据盘 ——
    # 包内没有解开的目录时改用 <data>/webapp_dist（install-runtime 负责解）。
    [ -f "${pkg}/index.html" ] || pkg="${DATA_DIR}/webapp_dist"
    local src="${SRC_DIR}/apps/desktop/dist-webapp"
    local ref="${SRC_DIR}/apps/desktop/package.json"
    if [ -f "${src}/index.html" ] && [ -d "${src}/assets" ] && [ -f "${ref}" ] &&
       [ "${src}/index.html" -nt "${ref}" ]; then
        printf '%s' "${src}"
    else
        printf '%s' "${pkg}"
    fi
}
WEB_DIST="$(resolve_web_dist)"

# 工作区：与 cmd/main 的 resolve_workspace() 同逻辑
WS=""
if [ -n "${TRIM_DATA_SHARE_PATHS:-}" ]; then
    _ifs_save="${IFS}"; IFS=':'
    for p in ${TRIM_DATA_SHARE_PATHS}; do
        case "${p}" in */hermes/workspace) WS="${p}"; break ;; esac
    done
    if [ -z "${WS}" ]; then
        for p in ${TRIM_DATA_SHARE_PATHS}; do
            [ -n "${p}" ] && { WS="${p}"; break; }
        done
    fi
    IFS="${_ifs_save}"
fi
if [ -z "${WS}" ]; then
    # 裸 SSH 会话没有 TRIM_DATA_SHARE_PATHS，直接探 share 路径
    for d in /vol*/@appshare/${APP}/workspace; do
        [ -d "${d}" ] && { WS="${d}"; break; }
    done
fi
[ -n "${WS}" ] || WS="${DATA_DIR}/workspace"

_py="$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)"
# 解释器：PM 管理的 venv（从 facts.json 读当前 generation）→ PATH 兜底
PY=""
if [ -d "${DATA_DIR}/installs" ]; then
    _facts="$(find "${DATA_DIR}/installs" -maxdepth 2 -name facts.json -type f -not -path '*.disabled-*' 2>/dev/null | head -n 1)"
    if [ -n "${_facts}" ] && [ -n "${_py}" ]; then
        _venv="$("${_py}" -c "import json,sys;d=json.load(open(sys.argv[1],encoding='utf-8-sig'));print(((d.get('packages') or {}).get('venv') or {}).get('environment') or '')" "${_facts}" 2>/dev/null)"
        [ -n "${_venv}" ] && [ -x "${_venv}/bin/python3" ] && PY="${_venv}/bin/python3"
    fi
fi
[ -n "${PY}" ] || PY="$(command -v python3)"

# node：与 cmd/main 的 find_node_bin() 同逻辑（TUI 终端要用）。
# ⚠ 按【版本】分层（v24 → v22），每档覆盖 /var/apps 与跨卷 @appcenter 两种形态；
#   v22 档校验 engines 下限（^22.22.0，应用中心的 22.18.0 会被跳过）。
#   <data>/node 是 Hermes 按需下载的托管 node（通常过时），只作兜底。
NODE=""
for _mj in 26 24 22; do
    [ -n "${NODE}" ] && break
    for d in /var/apps/nodejs_v${_mj}/target/bin/node \
             /var/apps/nodejs_v${_mj}/bin/node \
             /vol*/@appcenter/nodejs_v${_mj}/bin/node; do
        [ -x "${d}" ] || continue
        if [ "${_mj}" = "22" ]; then
            _ver="$("${d}" -v 2>/dev/null)"
            [ "$(printf '%s\nv22.22.0\n' "${_ver}" | sort -V | tail -n 1)" = "${_ver}" ] || continue
        fi
        NODE="${d}"; break
    done
done
if [ -z "${NODE}" ] && [ -x "${DATA_DIR}/node/bin/node" ]; then NODE="${DATA_DIR}/node/bin/node"; fi
if [ -z "${NODE}" ]; then
    d="$(command -v node 2>/dev/null || true)"
    [ -n "${d}" ] && [ -x "${d}" ] && NODE="${d}"
fi
if [ -z "${NODE}" ]; then
    for d in /vol*/@appcenter/nodejs_v25/bin/node /vol*/@appcenter/nodejs_v26/bin/node; do
        [ -x "${d}" ] && { NODE="${d}"; break; }
    done
fi
# ⚠ 必须把 node 的目录加进 PATH，不能只设 HERMES_NODE：
#   HERMES_NODE 只告诉 Hermes「node 在哪」，而那些 npm/npx shim 的首行是
#   `#!/usr/bin/env node` —— env 走的是 PATH，跟 HERMES_NODE 无关。npx 驱动的
#   流程（装浏览器 / 装 MCP 依赖）否则会 `env: 'node': No such file or directory`
#   （真机实测，且上游会假报成功）。
if [ -n "${NODE}" ]; then
    NODE_DIR="$(dirname "${NODE}")"
    case ":${PATH}:" in
        *":${NODE_DIR}:"*) : ;;
        *) export PATH="${NODE_DIR}:${PATH}" ;;
    esac
    export HERMES_NODE="${NODE}"
fi

# 浏览器（Chromium）路径：与 cmd/main 的 browser_env() 同逻辑（策略一致）。
# agent-browser 装到 <data>/.agent-browser/browsers/chrome-*/chrome，而 Hermes 的
# 就绪检测默认只扫 Playwright 的 <home>/.cache/ms-playwright → 装成功仍报「缺失」。
# 本变量是该检测的第一顺位。⚠ 用 sort -V 按版本号取最新（裸 glob 是字典序，
# chrome-99.x 会盖过 chrome-155.x）；版本目录优先，chrome-current 软链兜底。
BROWSER_BASE="${DATA_DIR}/.agent-browser"
CHROME_BIN=""
# while read + 进程替换（保空格；`for in $(ls …)` 会按空白分词拆碎含空格路径）。
# glob 不匹配时列出字面量，由 [ -x ] 过滤。
while IFS= read -r _c; do
    [ -x "${_c}" ] && { CHROME_BIN="${_c}"; break; }
done < <(printf '%s\n' "${BROWSER_BASE}/browsers/"*/chrome | sort -Vr)
[ -n "${CHROME_BIN}" ] || { [ -x "${BROWSER_BASE}/chrome-current" ] && CHROME_BIN="${BROWSER_BASE}/chrome-current"; }
[ -n "${CHROME_BIN}" ] && export AGENT_BROWSER_EXECUTABLE_PATH="${CHROME_BIN}"

# TMPDIR 指向 ${WS}/tmp（工作区内）—— 自动 TTS 等把产物写进 tempdir 的流程，
# 其路径必须落在 HERMES_WRITE_SAFE_ROOT 内，否则被写安全闸门拒绝（真机报告：
# 自动语音回复永久失效，且失败被静默吞掉）。upstream 的 apply_scratch_tmp_env
# 只在 TMPDIR "未设置" 时才覆盖 —— 这里显式设好即可，且它认得这是外部设置。
mkdir -p "${WS}/tmp" 2>/dev/null || true
export TMPDIR="${WS}/tmp" TMP="${WS}/tmp" TEMP="${WS}/tmp"

# 转交 CLI。环境与 cmd/main 启动应用时保持同一套 HERMES_*
# stderr 过滤：上游 v0.22 的 check_runtime() 拿 pm store 的 21 个产品做漂移比对，
# 而本包工具由应用中心/系统提供（rg 在 /usr/local/bin、node 在 nodejs_v24、
# ffmpeg 在 /usr/bin），store 里只登记 python/uv → 每条命令都打一行
# "install out of sync (ffmpeg/node/npm/ripgrep …)"。工具实际都在，纯噪声。
# 这里只滤掉这一行，其余输出（含真实错误）原样透传。
_err="$(mktemp 2>/dev/null || echo "${DATA_DIR}/.hermes-shim-err.$$")"
trap 'rm -f "${_err}"' EXIT
# desktop bundle：只有真存在时才设 HERMES_WEBAPP_DIST —— 设了但目录没有，
# 上游 prepare_webapp_renderer 会直接抛错（"is set but no Webapp renderer exists"），
# 而不是优雅降级。没有 bundle 就不设，让上游走它自己的构建路径。
_WEBAPP_ENV=""
_WD="$(resolve_webapp_dist)"
[ -f "${_WD}/index.html" ] \
    && _WEBAPP_ENV="HERMES_WEBAPP_DIST=${_WD}"
env \
    HOME="${DATA_DIR}" \
    PYTHONPATH="${SRC_DIR}" \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    HERMES_HOME="${DATA_DIR}" \
    HERMES_BUNDLED_SKILLS="${SRC_DIR}/skills" \
    HERMES_OPTIONAL_SKILLS="${SRC_DIR}/optional-skills" \
    HERMES_BUNDLED_PLUGINS="${SRC_DIR}/plugins" \
    HERMES_BUNDLED_LOCALES="${SRC_DIR}/locales" \
    HERMES_OPTIONAL_MCPS="${SRC_DIR}/optional-mcps" \
    HERMES_WEB_DIST="${WEB_DIST}" \
    HERMES_WRITE_SAFE_ROOT="${WS}" \
    HERMES_MANAGED_BY="trim-hermes-fnos" \
    HERMES_TUI_WS_ORPHAN_REAP_GRACE_S="300" \
    ${_WEBAPP_ENV:+"${_WEBAPP_ENV}"} \
    "${PY}" -m hermes_cli.main "$@" 2>"${_err}"
_rc=$?
grep -v '^⚠ install out of sync' "${_err}" >&2 || true
exit "${_rc}"
WRAP
chmod 755 "${APP_DIR}/bin/hermes-desktop"
### 短命令 `hermes`：usr-local-linker 会把 bin/hermes 也链进 /usr/local/bin。
### ⚠ 与另一个 hermes 应用（/var/apps/hermes）的 /usr/local/bin/hermes 冲突：
###   谁后装谁赢。用户已明确选 A（我们的包接管 hermes）。
### 用相对转发而不是复制整段逻辑：链接后 $0=/usr/local/bin/hermes，
### dirname 下的 hermes-desktop 同样是指向本包的软链，转发有效。
cat > "${APP_DIR}/bin/hermes" <<'WRAP'
#!/bin/bash
# 短命令入口：转发到同一目录的 hermes-desktop（两者都被 usr-local-linker 链进 PATH）
exec "$(dirname "$(readlink -f "$0")")/hermes-desktop" "$@"
WRAP
chmod 755 "${APP_DIR}/bin/hermes"

# ripgrep：Hermes 的 search_files 工具靠 PATH 上的 `rg`（shutil.which("rg")），
# 缺它退化成 grep、大仓库搜索变慢。上游 install.sh 默认会装；本包打进 bin/，
# 经 usr-local-linker 落到 /usr/local/bin。静态 musl 版，无 glibc 依赖。
# 失败不阻断构建（rg 是可选加速项）—— 见下方按需从 resource 里摘掉 bin/rg。
if [ "${HERMES_SKIP_RIPGREP:-0}" != "1" ]; then
    case "${PBS_TRIPLE}" in
        x86_64-unknown-linux-gnu)  RG_TRIPLE="x86_64-unknown-linux-musl" ;;
        aarch64-unknown-linux-gnu) RG_TRIPLE="aarch64-unknown-linux-musl" ;;
        *)                         RG_TRIPLE="" ;;
    esac
    RG_TGZ="${PBS_CACHE}/ripgrep-${RG_TRIPLE}.tar.gz"
    if [ -n "${RG_TRIPLE}" ] && [ ! -f "${RG_TGZ}" ]; then
        RG_URL="https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/ripgrep-15.2.0-${RG_TRIPLE}.tar.gz"
        # 国内可设 HERMES_GH_MIRROR 走加速（与 PBS 下载同一开关）
        RG_URL="${HERMES_GH_MIRROR:+${HERMES_GH_MIRROR}/}${RG_URL}"
        echo "[build] 下载 ripgrep（可选）→ ${RG_URL}"
        curl -fL --retry 3 -o "${RG_TGZ}.part" "${RG_URL}" 2>/dev/null \
            && mv "${RG_TGZ}.part" "${RG_TGZ}" \
            || { rm -f "${RG_TGZ}.part"; echo "[build] ⚠ ripgrep 下载失败（跳过）"; }
    fi
    if [ -f "${RG_TGZ}" ]; then
        RG_TMP="$(mktemp -d)"
        tar -xzf "${RG_TGZ}" -C "${RG_TMP}" 2>/dev/null || true
        RG_BIN="$(find "${RG_TMP}" -type f -name rg 2>/dev/null | head -n 1)"
        if [ -n "${RG_BIN}" ]; then
            cp "${RG_BIN}" "${APP_DIR}/bin/rg"
            chmod 755 "${APP_DIR}/bin/rg"
            echo "[build] ✓ 打包 ripgrep → bin/rg ($("${APP_DIR}/bin/rg" --version 2>/dev/null | head -1 || echo '?'))"
        else
            echo "[build] ⚠ ripgrep 解包异常（跳过）"
        fi
        rm -rf "${RG_TMP}"
    fi
fi
# 包根图标（fnOS 规范）
cp "${PKG_DIR}/ui-images/icon_64.png"  "${STAGE}/ICON.PNG"
cp "${PKG_DIR}/ui-images/icon_256.png" "${STAGE}/ICON_256.PNG"

# ── 6. 自检 ──────────────────────────────────────────────────
if grep -rn -e '{port}' -e '{display_name}' "${APP_DIR}/ui" > /dev/null 2>&1; then
    echo "✗ ui/ 里仍有 {port} / {display_name} 占位符 → 桌面图标会点了没反应"
    exit 1
fi
# 运行期不再预置：不应出现 python/ 或源码树
[ -d "${RT}/python" ] && { echo "✗ 仍打包了 runtime/python（本版应在安装期获取）"; exit 1; }
[ -d "${RT}/hermes" ] && { echo "✗ 仍打包了源码树（本版应在安装期 clone）"; exit 1; }
[ -f "${RT}/deps.txt" ] && { echo "✗ 仍打包了 deps.txt（本版应在安装期由 PM 解析）"; exit 1; }
# 必须有的安装期组件
[ -f "${APP_DIR}/scripts/install-runtime.sh" ] || { echo "✗ 缺 scripts/install-runtime.sh"; exit 1; }
[ -f "${APP_DIR}/upstream-ref" ] || { echo "✗ 缺 upstream-ref"; exit 1; }
[ -f "${RT}/install-stamp.json" ] || { echo "✗ 缺 install-stamp.json"; exit 1; }
[ -f "${RT}/web_dist/index.html" ] || { echo "✗ 缺预构建前端 web_dist/index.html"; exit 1; }

# ── 7. manifest / cmd / config / wizard ─────────────────────
echo "[build] 写 manifest"
sed -e "s/^version  *=.*/version               = ${VERSION}/" \
    -e "s/^platform  *=.*/platform              = ${MANIFEST_PLATFORM}/" \
    "${PKG_DIR}/manifest" > "${STAGE}/manifest"
    # 预置档（node/python 自带）不声明依赖应用。online 档必须保留：它不带 python，
    # bootstrap 只能复用商店的 python314。
    if [ "${HERMES_NO_DEP_APPS:-0}" = "1" ]; then
        sed -i '/^install_dep_apps[[:space:]]*=/d' "${STAGE}/manifest"
        echo "[build] manifest：去掉 install_dep_apps（node/python 由包内预置提供）"
    fi

cp -r "${PKG_DIR}/cmd"    "${STAGE}/cmd"
cp -r "${PKG_DIR}/config" "${STAGE}/config"
cp -r "${PKG_DIR}/wizard" "${STAGE}/wizard"

### 向导文案按档位生成 —— 不同包实际要下载的东西差一个数量级，
### 静态文案在预置包里就是错的（用户实测：cn 包只要下 Python 依赖，
### 向导却写"约 400 MB / 10–30 分钟"）。
if [ -f "${STAGE}/wizard/install" ]; then
    _src_note=""; _wh_note=""; _tools_note=""
    [ "${HERMES_PRESET_SRC:-0}" = "1" ] && _src_note="1"
    { [ "${PRESET:-}" = "B" ] || [ "${HERMES_PRESET_WHEELS:-0}" = "1" ]; } && _wh_note="1"
    [ "${HERMES_PRESET_TOOLS:-0}" != "0" ] && _tools_note="1"

    if [ -n "${_src_note}${_tools_note}" ] && [ -n "${_wh_note}" ]; then
        _ins="源码、工具闭包与 Python 依赖都已打在包里，安装基本不联网。\n装完即可离线使用。"
        _net="【注意】源码、工具与 Python 依赖都已预置，安装几乎不联网。\n只剩 npm/pnpm 约 30 MB 需下载，首次约 1–2 分钟。"
    elif [ -n "${_src_note}" ] && [ -n "${_tools_note}" ]; then
        _ins="源码与常用工具（uv / Python / Node / ripgrep / ffmpeg）已打在包里，安装时只需下载 Python 依赖与 npm、pnpm（合计约 130 MB）。装完即可离线使用。"
        _net="【注意】不填代理也能装：本包已预置源码与工具，实际只下载 Python 依赖约 130 MB。实测：未加代理首次约 4–5 分钟，装过一次再装约 1.5 分钟；加代理通常 1–2 分钟。"
    elif [ -n "${_src_note}" ] && [ -z "${_tools_note}" ]; then
        _ins="源码已打在包里，安装时下载工具闭包与 Python 依赖（约 250 MB）。\n装完即可离线使用。"
        _net="【注意】不填代理也能装，首次约下载 250 MB，国内环境通常 5–15 分钟；加代理一般 2–5 分钟。"
    elif [ -z "${_src_note}" ] && [ -n "${_tools_note}" ]; then
        _ins="工具闭包已打在包里，安装时下载源码与 Python 依赖（约 140 MB）。\n装完即可离线使用。"
        _net="【注意】不填代理也能装，首次约下载 140 MB，国内环境通常 4–10 分钟；加代理一般 1–3 分钟。"
    elif [ -n "${_wh_note}" ]; then
        _ins="Python 依赖已以 wheel 形式打在包里，安装时下载源码与工具闭包（约 190 MB）。\n装完即可离线使用。"
        _net="【注意】不填代理也能装，首次约下载 190 MB，国内环境通常 6–15 分钟；加代理一般 2–4 分钟。"
    else
        _ins="首次安装要联网拉取源码、工具与 Python 依赖（合计约 400 MB）。\n装完即可离线使用。"
        _net="【注意】不填代理也能装，但首次要下载约 400 MB，国内环境通常 10–30 分钟；填了代理一般 3–8 分钟（实测 2 分 40 秒）。"
    fi
    "${STAMP_PY}" - "${STAGE}/wizard/install" "${_ins}" "${_net}" <<'PY'
import sys
path, ins, net = sys.argv[1:4]
text = open(path, encoding="utf-8").read()
for token, value in (("@@PRESET_INSTALL_NOTE@@", ins), ("@@PRESET_NETWORK_NOTE@@", net)):
    assert token in text, token
    text = text.replace(token, value.replace('"', '\\"'))
open(path, "w", encoding="utf-8").write(text)
PY
    echo "[build] 向导文案已按档位生成（src=${HERMES_PRESET_SRC:-0} wheel=${PRESET:-none} tools=${HERMES_PRESET_TOOLS:-0}）"
fi
chmod 755 "${STAGE}/cmd/"*

### 目录权限统一为 755（常规做法，非升级问题修复）。
### 注：2026-10-24 曾怀疑「平台复制到临时目录时把目录降为 644 导致解包失败」，
### 但后续实测推翻了该假设（/vol1 带 trimacl，644 不阻断；平台解包进程是 root）。
### 真正的升级失败根因是 uninstall_callback 的自我误杀（见该文件注释）。
### 这里保留 755 设置本身（显式权限无害），但不要用它解释升级问题。
find "${STAGE}" -type d -exec chmod 755 {} \; 2>/dev/null || true


# config/resource 里 usr-local-linker 列了 bin/hermes-desktop、bin/hermes 与 bin/rg。
# rg 是可选下载（见步骤 5），失败时它不在 app 里 —— 此时把 "bin/rg" 从 resource
# 摘掉，避免 linker 指向不存在的文件。bin/hermes-desktop 恒存在，不动。
# python3 在构建机必然可用（build.sh 前置就用它抽 deps.txt/写 stamp）。
if [ ! -f "${APP_DIR}/bin/rg" ] && grep -q '"bin/rg"' "${STAGE}/config/resource"; then
    "${STAMP_PY}" - "${STAGE}/config/resource" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
bins = (d.get("usr-local-linker") or {}).get("bin") or []
if "bin/rg" in bins:
    bins.remove("bin/rg")
    d["usr-local-linker"]["bin"] = bins
open(p, "w", encoding="utf-8").write(json.dumps(d, ensure_ascii=False, indent=2) + "\n")
PY
    echo "[build] ⚠ 未打包 ripgrep → 已从 config/resource 移除 bin/rg"
fi

# ── 7.4 档位预置（B2 源码 / F ffmpeg）──────────────────────────
# HERMES_PRESET_SRC=1    包内带源码预置 src.tgz（sparse 子集，实测 34 MB）
# HERMES_PRESET_FFMPEG=1 包内带 ffmpeg 工具包（lock 里 linux 的 tar.xz，120.7 MB）
# 两者都只是「把联网环节搬到构建期」，安装期由 install-runtime 直接用它，
# 从而国内无代理也能装成；不影响 hermes update（预置源码同样会 git init + tag）。
if [ "${HERMES_PRESET_SRC:-0}" = "1" ]; then
    _S="${SRC:-${PKG_DIR}/.src/hermes-agent}"
    [ -d "${_S}" ] || { echo "[build] ✗ HERMES_PRESET_SRC=1 但找不到源码树 ${_S}"; exit 1; }
    echo "[build] 预置源码 → runtime/src.tgz（排除 tests/website/apps/contributors/.git/node_modules）"
    tar -czf "${RT}/src.tgz" -C "${_S}" \
        --exclude=./.git --exclude=./node_modules \
        --exclude=./tests --exclude=./tests-js --exclude=./evals \
        --exclude=./website --exclude=./apps --exclude=./contributors \
        --exclude=./.build --exclude=./.dist-webapp-build-* --exclude=./.hermes-web-build.mjs \
        . || { echo "[build] ✗ 源码预置打包失败"; exit 1; }
    if [ "${PRESET_XZ:-0}" = "1" ] && [ -f "${RT}/src.tgz" ]; then
        # 按 commit 缓存：源码不变时不必每次重压（xz -9 要几分钟）
        _sc="$(git -C "${SRC}" rev-parse HEAD 2>/dev/null || echo none)"
        _scf="${PKG_DIR}/.cache/src-${_sc}.tar.xz"
        mkdir -p "${PKG_DIR}/.cache"
        if [ -f "${_scf}" ]; then
            cp -f "${_scf}" "${RT}/src.tar.xz"
            rm -f "${RT}/src.tgz"
            echo "[build] ✓ src.tar.xz 复用缓存（$(du -h "${RT}/src.tar.xz" | cut -f1)）"
        else
            echo "[build]   重压缩源码 src.tgz → src.tar.xz（xz -9 -T0，实测 34.1→25.6MB）…"
            _T="$(mktemp -d)"
            tar -xzf "${RT}/src.tgz" -C "${_T}"
            ( cd "${_T}" && tar -cf "${RT}/src.tar.xz" --use-compress-program='xz -9 -T0' . )
            rm -rf "${_T}" "${RT}/src.tgz"
            cp -f "${RT}/src.tar.xz" "${_scf}" 2>/dev/null || true
            echo "[build] ✓ src.tar.xz $(du -h "${RT}/src.tar.xz" | cut -f1)"
        fi
    else
        echo "[build] ✓ src.tgz $(du -h "${RT}/src.tgz" | cut -f1)"
    fi
fi

if [ "${HERMES_PRESET_FFMPEG:-0}" = "1" ]; then
    _L="${SRC:-${PKG_DIR}/.src/hermes-agent}/pm/lock.json"
    [ -f "${_L}" ] || { echo "[build] ✗ 找不到 ${_L}"; exit 1; }
    _url="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d['packages']['ffmpeg']['artifacts']['linux-x64']['url'])" "${_L}")"
    _sha="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print(d['packages']['ffmpeg']['artifacts']['linux-x64']['sha256'])" "${_L}")"
    [ -n "${_url}" ] && [ -n "${_sha}" ] || { echo "[build] ✗ lock 里没有 ffmpeg linux-x64"; exit 1; }
    mkdir -p "${RT}/tools"
    _out="${RT}/tools/ffmpeg.tar.xz"
    ### 自建 slim 版优先：scripts/build-slim-ffmpeg.sh 产出约 2MB（ffmpeg 4.8MB + ffprobe 4.6MB，
    ### musl 静态），替掉 39.6MB 的 BtbN 全功能包。功能覆盖由 verify-slim-ffmpeg.sh 逐条验证。
    ### 回到官方全功能包：HERMES_PRESET_SLIM_FFMPEG=0
    _slim="${PKG_DIR}/.cache/tools/ffmpeg-slim.tar.xz"
    SLIM_USED=0
    if [ "${HERMES_PRESET_SLIM_FFMPEG:-1}" = "1" ] && [ -f "${_slim}" ]; then
        cp -f "${_slim}" "${_out}"
        SLIM_USED=1
        echo "[build] ✓ ffmpeg 用自建 slim 版（$(du -h "${_out}" | cut -f1)，含 ffmpeg+ffprobe）"
    elif [ ! -f "${_out}" ] || [ "$(sha256sum "${_out}" | cut -d' ' -f1)" != "${_sha}" ]; then
        echo "[build] 预置 ffmpeg：下载 ${_url##*/}"
        rm -f "${_out}"
        for _u in "${_url}" "https://gh-proxy.com/${_url}" "https://ghproxy.net/${_url}"; do
            echo "[build]   尝试 ${_u%%/https*}"
            curl -fL --connect-timeout 20 --retry 2 -o "${_out}.part" "${_u}" && mv "${_out}.part" "${_out}" && break
            rm -f "${_out}.part"
        done
    fi
    [ -f "${_out}" ] || { echo "[build] ✗ ffmpeg 下载失败"; exit 1; }
    if [ "${SLIM_USED}" = "1" ]; then
        ### 自建产物与 lock 的 sha 必然不同，不能拿 lock 值校验（否则必然 exit 1）。
        ### 溯源改用 tarball 自身哈希 + 来源脚本名。
        _got="$(sha256sum "${_out}" | cut -d' ' -f1)"
        echo "[build] ✓ ffmpeg 自建 slim $(du -h "${_out}" | cut -f1)，sha256 ${_got:0:16}…（来源 scripts/build-slim-ffmpeg.sh）"
    else
        _got="$(sha256sum "${_out}" | cut -d' ' -f1)"
        [ "${_got}" = "${_sha}" ] || { echo "[build] ✗ ffmpeg sha256 不符"; echo "  期望 ${_sha}"; echo "  实际 ${_got}"; exit 1; }
        echo "[build] ✓ ffmpeg 预置 $(du -h "${_out}" | cut -f1)，sha256 ${_got:0:16}…"
    fi
    # 构建期裁剪：装机脚本本来就会删 ffplay / doc / man（实测释放 162MB 落盘），
    # 但那是在装完之后。提前在包里裁掉，包体直接从 121MB 降到 ~80MB，
    # 装机也少解 147MB 的 ffplay。facts 的 artifacts sha 仍用 lock 原值（溯源用），
    # digest 按实际落盘树计算，不影响 pm 的判定。
    # 1 = 去 ffplay/doc/man；2 = 再去 ffprobe（cn 档）。两者都进这个块，故用 != 0
    if [ "${SLIM_USED}" = "0" ] && [ "${HERMES_PRESET_FFMPEG_TRIM:-0}" != "0" ]; then
        echo "[build]   裁剪 ffmpeg（去 ffplay/doc/man）…"
        _T="$(mktemp -d)"
        tar -xJf "${_out}" -C "${_T}"
        _D="$(find "${_T}" -mindepth 1 -maxdepth 1 -type d | head -1)"
        [ -n "${_D}" ] || { echo "✗ ffmpeg 结构异常"; exit 1; }
        rm -f "${_D}/bin/ffplay"
        rm -rf "${_D}/doc" "${_D}/man" "${_D}/share/man" "${_D}/share/doc" 2>/dev/null || true
        # 2 级裁剪：连 ffprobe 也去掉（单 bin/ffmpeg 实测 41.5MB，两个 82.9MB）。
        # 依据：pm/packages.py 的 binary_rel 只要求 bin/ffmpeg；上游对 ffprobe 的
        # 调用都是 best-effort（取音频时长/语音气泡时长，有 mutagen/wave 兜底，
        # 缺失只表现为「时长显示 0:00」，不影响播放与转写）。
        if [ "${HERMES_PRESET_FFMPEG_TRIM}" = "2" ]; then
            rm -f "${_D}/bin/ffprobe"
        fi
        _before="$(du -h "${_out}" | cut -f1)"
        mv "${_out}" "${_out}.full"
        ( cd "${_T}" && tar -cJf "${_out}" . )
        rm -rf "${_T}" "${_out}.full"
        echo "[build]   ✓ ffmpeg 裁剪：${_before} → $(du -h "${_out}" | cut -f1)"
    fi
fi

# ── 7.4b 预置工具闭包（HERMES_PRESET_TOOLS=1 / --preset offline）──────
# pm install 的第一步会把 lock 里声明的全部工具发布到 <data>/tools：
#   uv 16MB + node 32.5MB + npm 2.9MB + pnpm 24.9MB + python 72.7MB + ripgrep 2.2MB
# 合计约 151 MB，且【每次安装都重下】——即便预置了依赖与源码，这是唯一
# 剩下的联网大头（无代理/弱网时 151MB 就是 7 分钟以上）。
# 做法与 ffmpeg 预置相同：把 lock 里的 linux-x64 产物放进包，装机时解到
# <data>/tools 并按 pm 的 facts 结构登记，pm 判定「已存在」就不再下载。
### 去调试段：fnOS 上没有 binutils（实测 `strip: command not found`），而官方二进制
### 带着大量调试信息（实测 libpython3.14.so.1.0 130.6→20.1MB、python3 74.9→29.8MB、
### node 143.4→111.5MB；ffmpeg 上游已 strip 过，无收益）。用自带 py 脚本只删非分配段
### （.debug_* / .symtab / .strtab / .comment）：.dynsym/.rela.* 都在 PT_LOAD 内、
### 原样保留，动态链接器不受影响。功能已本地验过：imports/sqlite/ssl/venv，
### node crypto/worker。
strip_preset_tree() {
    local d="$1" py="${STAMP_PY:-python3}" scr="${PKG_DIR}/scripts/strip-elf.py"
    [ -d "${d}" ] || return 0
    if [ ! -f "${scr}" ]; then echo "[build]   ⚠ 缺 strip-elf.py，跳过去调试段"; return 0; fi
    "${py}" -c 'import sys' 2>/dev/null || py=python3
    local _n=0
    while IFS= read -r -d '' f; do
        "${py}" "${scr}" "${f}" 2>&1 | sed 's/^/[build]   /'
        _n=$((_n+1))
    done < <(find "${d}" -type f -size +8M -print0 2>/dev/null)
    [ "${_n}" -gt 0 ] && echo "[build]   去调试段：扫过 ${_n} 个大文件"
    return 0
}

if [ "${HERMES_PRESET_TOOLS:-0}" != "0" ]; then   # 1 = 全部；也可传逗号子集
    case "${HERMES_PRESET_TOOLS}" in
        1|all) _WANT="uv,node,npm,pnpm,python,ripgrep" ;;
        *)     _WANT="${HERMES_PRESET_TOOLS}" ;;
    esac
    echo "[build] 预置工具闭包 → runtime/tools/（${_WANT}）"
    mkdir -p "${RT}/tools"
    _L="${SRC}/pm/lock.json"
    [ -f "${_L}" ] || { echo "✗ 找不到 ${_L}"; exit 1; }
    "${STAMP_PY}" - "${_L}" "${RT}/tools/.preset-tools.list" "${_WANT}" <<'PY'
import json, sys
lock, out, sel = sys.argv[1:4]
pk = json.load(open(lock, encoding="utf-8"))["packages"]
# name -> 包内文件名（与 install-runtime.sh 的 TOOL_SPECS 一一对应）
want = {"uv": "uv.tar.gz", "node": "node.tar.xz", "npm": "npm.tgz",
        "pnpm": "pnpm.tgz", "python": "python.tar.gz", "ripgrep": "ripgrep.tar.gz"}
picked = [s.strip() for s in sel.split(",") if s.strip()]
want = {k: v for k, v in want.items() if k in picked}
lines = []
for name, fname in want.items():
    p = pk[name]
    a = p["artifacts"].get("linux-x64") or p["artifacts"].get("any")
    if isinstance(a, list):
        a = a[0]
    lines.append("|".join([name, p["version"], a["url"], a["sha256"], fname]))
open(out, "w", encoding="utf-8").write("\n".join(lines) + "\n")
print("[build]   待下载工具：", ", ".join(want))
PY
    ### 原始产物缓存在 PKG_DIR/.cache/tools（按 sha256 校验），重复构建不必再下；
    ### 包内只留【重压缩后】的 uv.tar.xz / python.tar.xz（比上游 .tar.gz 小 ~20MB）。
    _CACHE="${PKG_DIR}/.cache/tools"
    mkdir -p "${_CACHE}"
    while IFS='|' read -r _n _v _url _sha _fname; do
        [ -n "${_n}" ] || continue
        _src="${_CACHE}/${_fname}"
        if [ -f "${_src}" ] && [ "$(sha256sum "${_src}" | cut -d' ' -f1)" = "${_sha}" ]; then
            echo "[build]   ${_n} 已在缓存，跳过下载"
        else
            echo "[build]   下载 ${_n} ${_v} → ${_fname}"
            rm -f "${_src}"
            ok=0
            for _u in "${_url}" "https://gh-proxy.com/${_url}" "https://ghproxy.net/${_url}"; do
                curl -fL --connect-timeout 20 --retry 2 -o "${_src}.part" "${_u}" && mv "${_src}.part" "${_src}" && ok=1 && break
                rm -f "${_src}.part"
            done
            [ "${ok}" = "1" ] || { echo "✗ ${_n} 下载失败：${_url}"; exit 1; }
            _got="$(sha256sum "${_src}" | cut -d' ' -f1)"
            [ "${_got}" = "${_sha}" ] || { echo "✗ ${_n} sha256 不符"; echo "  期望 ${_sha}"; echo "  实际 ${_got}"; exit 1; }
            echo "[build]   ✓ ${_n} $(du -h "${_src}" | cut -f1)"
        fi

        case "${_n}" in
            npm|pnpm)
                ### 这两个不能直接上传 tarball：pm 装完的布局与上游包结构不同
                ###  npm : entry/lib/node_modules/npm + entry/bin/{npm,npx} 软链
                ###        （npm 自己的 node_modules/.bin/* 是安装时生成的）
                ###  pnpm: @pnpm/exe 的二进制与 pnpm 的 dist/ 合并进同一个 entry
                ### 构建期用 make-tool-entries.py 重建这份形状，否则 digest 不符会重下。
                _out="${RT}/tools/${_n}.tar.xz"
                _cxz="${_CACHE}/${_n}-entry9e.tar.xz"
                if [ -f "${_cxz}" ] && [ "${_cxz}" -nt "${_src}" ]; then
                    cp -f "${_cxz}" "${_out}"
                    echo "[build]   ${_n} 复用缓存的 entry 包（$(du -h "${_out}" | cut -f1)）"
                else
                    _T="$(mktemp -d)"; mkdir -p "${_T}/package"
                    if [ "${_n}" = "npm" ]; then
                        "${STAMP_PY}" "${PKG_DIR}/scripts/make-tool-entries.py" npm "${_src}" "${_T}/package"
                    else
                        _full="${_CACHE}/pnpm-full.tgz"
                        if [ ! -f "${_full}" ]; then
                            echo "[build]   取 pnpm 完整包（dist/）…"
                            curl -fL --connect-timeout 20 --retry 2 -o "${_full}.part" \
                                "https://registry.npmjs.org/pnpm/-/pnpm-${_v}.tgz" \
                                || { rm -f "${_full}.part"; echo "✗ pnpm 完整包下载失败"; exit 1; }
                            mv "${_full}.part" "${_full}"
                        fi
                        "${STAMP_PY}" "${PKG_DIR}/scripts/make-tool-entries.py" pnpm "${_src}" "${_full}" "${_T}/package"
                    fi
                    ( cd "${_T}" && tar -cf "${_out}" --use-compress-program='xz -9e -T0 --block-size=256MiB' package )
                    rm -rf "${_T}"
                    cp -f "${_out}" "${_cxz}" 2>/dev/null || true
                    echo "[build]   ✓ ${_n} 按 pm 布局重建 → $(du -h "${_out}" | cut -f1)"
                fi
                ;;
            uv|python|node)
                # 重压缩为 xz：只影响落包体积与装机解压耗时，不影响 facts 的
                # artifacts sha（那是溯源值，按 lock 原样写入）
                _out="${RT}/tools/${_n}.tar.xz"
                _cxz="${_CACHE}/${_n}-strip3.tar.xz"   # strip3：xz -9e 的缓存，与旧的 -6 区分
                if [ -f "${_cxz}" ] && [ "${_cxz}" -nt "${_src}" ]; then
                    cp -f "${_cxz}" "${_out}"
                    echo "[build]   ${_n} 复用缓存的 .tar.xz（$(du -h "${_out}" | cut -f1)）"
                else
                    echo "[build]   重压缩 ${_n} → ${_n}.tar.xz（xz -9e -T0 --block-size=256MiB）…"
                    _T="$(mktemp -d)"
                    tar -xf "${_src}" -C "${_T}"
                    strip_preset_tree "${_T}"
                    ( cd "${_T}" && tar -cf "${_out}" --use-compress-program='xz -9e -T0 --block-size=256MiB' . )
                    rm -rf "${_T}"
                    cp -f "${_out}" "${_cxz}" 2>/dev/null || true
                    _before="$(du -h "${_src}" | cut -f1)"
                    echo "[build]   ✓ ${_n} ${_before} → $(du -h "${_out}" | cut -f1)"
                fi
                ;;
            *)
                cp -f "${_src}" "${RT}/tools/${_fname}"
                echo "[build]   ✓ 入包 ${_fname} $(du -h "${RT}/tools/${_fname}" | cut -f1)"
                ;;
        esac
    done < "${RT}/tools/.preset-tools.list"
    rm -f "${RT}/tools/.preset-tools.list"
fi

# ── 7.5 脚本静态检查（2026-12-09 事故回归）────────────────────────
# cmd/main 里拼 \-续行的命令串，**内部不能出现注释行**：行尾 \ 后跟 `###`，
# bash 会在注释处截断命令 → `exec env` 没有命令参数 → 只打印 env 并 exit 0。
# 实机表现：supervisor 每 30s 打一次 env dump、「gateway 退出 (code=0)」、网关 502。
for f in "${STAGE}/cmd/main" "${STAGE}"/cmd/*_callback; do
    [ -f "$f" ] || continue
    bash -n "$f" || { echo "[build] ✗ 语法错误：$f"; exit 1; }
    bad="$(awk 'prev ~ /\\$/ && /^[[:space:]]*#/ {printf "%d: %s\n", NR, $0; n++} {prev=$0} END{exit n>0?1:0}' "$f")" || {
        echo "[build] ✗ ${f##*/} 的续行命令链中间夹了注释行（会截断命令）："
        echo "$bad"
        exit 1
    }
done
echo "[build] ✓ 生命周期脚本语法与续行注释检查通过"

    ### ── 预置 venv 负载：把 uv sync 从「装机」搬到「打包」────────────────
    ### 装机实测（2026-12-10/11，同一台机器、同一 wheelhouse、同一 extras）：
    ###   构建机上 uv sync = 11s；装进飞牛应用后同一动作 = 240–560s，最坏直接僵死
    ###   （12 线程全 S、0 读、0 网络、CPU 1.7%）。目录本身没问题：同用户 dd 560MB/s、
    ###   3000 个空文件 0.17s。慢的是 uv 在应用安装上下文里的 I/O 行为，调参数救不了。
    ### 因此把环境在打包时装好，装机只解包（实测 213MB 解包 <2s）。
    ### 包体账：剔掉 wheelhouse(−60MB) + 加 venv.tar.xz(+~42MB) ≈ 仍在 200MB 线内。
    ### prefix 记录在 runtime/venv-build-prefix.txt，装到真机后一次性改写。
    ### ⚠ 还得有包内 Python：venv 的解释器取自 runtime/tools/python.tar.xz，
    ### 只有带工具闭包的档位（cn）才有。wheel / wheel+src / full 没有 → 必须跳过，
    ### 它们装机走 uv sync + wheelhouse。缺这条判断时 preset B 会在解包 Python
    ### 处 exit 1，而 push 触发的默认两档（online+wheel）里就有 B → CI 必红，
    ### 手动 Run workflow 留空 preset 也是同一条路径（2026-12-12 实测）。
    if [ "${HERMES_PRESET_VENV:-1}" = "1" ] && [ -d "${RT}/wheelhouse" ] \
       && [ ! -f "${RT}/tools/python.tar.xz" ]; then
        echo "[build]   预置 venv：本档位无包内 Python（runtime/tools/python.tar.xz），跳过预置（装机走 wheelhouse）"
    fi
    if [ "${HERMES_PRESET_VENV:-1}" = "1" ] && [ -d "${RT}/wheelhouse" ] \
       && [ -f "${RT}/tools/python.tar.xz" ]; then
        _pv_stage="${PKG_DIR}/.cache/venvstage"
        rm -rf "${_pv_stage}"
        mkdir -p "${_pv_stage}/tools"
        _pv_pyfull="$(awk -F '"' '
            /^[[:space:]]*("[^"]+"[[:space:]]*:[[:space:]]*)?\{/ { path[++depth] = $2; next }
            /^[[:space:]]*\}[[:space:]]*,?[[:space:]]*$/ { delete path[depth--]; next }
            path[2] == "packages" && path[3] == "python" && $2 == "version" && depth == 3 { print $4; exit }
        ' "${SRC}/pm/lock.json")"
        [ -n "${_pv_pyfull}" ] || { echo "✗ 预置 venv：读不到 pm/lock.json 的 python 版本"; exit 1; }
        _pv_entry="python-${_pv_pyfull}-linux-x64"
        echo "[build]   预置 venv：Python ${_pv_pyfull} → ${_pv_stage}/tools/${_pv_entry}"
        mkdir -p "${_pv_stage}/tools/${_pv_entry}"
        tar -xf "${RT}/tools/python.tar.xz" --use-compress-program='xz -d -T0' \
            -C "${_pv_stage}/tools/${_pv_entry}" --strip-components=2 \
            || { echo "✗ 预置 venv：解包 Python 失败"; exit 1; }
        ### ⚠ 源码树必须【复制】进 stage 再 sync：editable 安装会把源路径写进
        ###   site-packages 的 .pth；不复制的话，真机上的 venv 会指回构建机仓库。
        echo "[build]   预置 venv：复制源码树进 stage（源 ${SRC} 共 $(du -sh "${SRC}" | cut -f1)，只带 Python 侧）"
        mkdir -p "${_pv_stage}/src"
        ### 只复制 Python 侧需要的文件：node_modules 1.1GB、.git 180MB、tests/website 等
        ### 与 editable 安装无关，全带上会让这一步多花几分钟、多占 2GB 磁盘。
        tar -C "${SRC}" -cf - \
              --exclude='./node_modules' --exclude='*/node_modules' \
              --exclude='./.git' --exclude='./.cache' \
              --exclude='./tests' --exclude='./tests-js' --exclude='./evals' \
              --exclude='./website' --exclude='./contributors' \
              --exclude='./.venv' --exclude='./venv' \
              --exclude='__pycache__' \
              . 2>/dev/null | tar -C "${_pv_stage}/src" -xf - 2>/dev/null \
            || { echo "✗ 预置 venv：复制源码失败"; exit 1; }
        echo "[build]   预置 venv：源码副本 $(du -sh "${_pv_stage}/src" | cut -f1)"
        _pv_uv="$(command -v uv 2>/dev/null || true)"
        if [ -z "${_pv_uv}" ] && [ -f "${RT}/tools/uv.tar.xz" ]; then
            mkdir -p "${_pv_stage}/uvbin"
            tar -xf "${RT}/tools/uv.tar.xz" --use-compress-program='xz -d -T0' \
                -C "${_pv_stage}/uvbin" 2>/dev/null || true
            _pv_uv="$(find "${_pv_stage}/uvbin" -maxdepth 3 -type f -name uv -perm -u+x | head -1)"
        fi
        [ -n "${_pv_uv}" ] || { echo "✗ 预置 venv：需要 uv（PATH 上没有，包内也没有）"; exit 1; }
        _pv_t0=$(date +%s)
          ### 唤醒词默认内置（+15.9MB 包体 / +67MB 落盘）：numpy + pyopen-wakeword 随 venv 装好，
          ### 免手唤醒开箱可用，装机不再联网补装；向导里的勾选项已删除。
        ( cd "${_pv_stage}/src" && env \
              UV_PROJECT_ENVIRONMENT="${_pv_stage}/src/venv" \
              UV_CACHE_DIR="${_pv_stage}/uvcache" \
              UV_PYTHON_INSTALL_DIR="${_pv_stage}/pythons" \
              "${_pv_uv}" sync --frozen --all-packages \
                  --python "${_pv_stage}/tools/${_pv_entry}/bin/python3" \
                  --no-index --find-links "${RT}/wheelhouse" --no-cache --compile-bytecode \
                  --extra web --extra messaging --extra mcp --extra computer-use \
                    --extra wake-openwakeword \
                  --extra vercel --extra uvloop ) 2>&1 | tail -3 | sed 's/^/[build]     /' \
            || { echo "✗ 预置 venv：uv sync 失败"; exit 1; }
        _pv_pkgs="$(ls "${_pv_stage}/src/venv/lib/python3.14/site-packages" 2>/dev/null | grep -c dist-info)"
        echo "[build]   预置 venv ✓ ${_pv_pkgs} 包, $(du -sm "${_pv_stage}/src/venv" | cut -f1)MB, 构建 $(( $(date +%s) - _pv_t0 ))s"
        [ "${_pv_pkgs}" -gt 90 ] || { echo "✗ 预置 venv：包数异常（${_pv_pkgs}），拒绝出包"; exit 1; }
        ### 成员固定为 venv/：装机时解到 installs/<key>/environments/<gen>/ 之下
        tar -C "${_pv_stage}/src" -cf - venv | xz -6 -T0 --block-size=256MiB > "${RT}/venv.tar.xz" \
            || { echo "✗ 预置 venv：压缩失败"; exit 1; }
        echo "${_pv_stage}" > "${RT}/venv-build-prefix.txt"
        echo "[build]   venv.tar.xz $(du -h "${RT}/venv.tar.xz" | cut -f1)（wheelhouse 不再进包）"
        rm -rf "${RT}/wheelhouse" "${RT}/wheelhouse.tar.xz"
    fi
# ── 8. 打包 ──────────────────────────────────────────────────
FINAL="${DIST}/hermes-desktop-${VERSION}.fpk"
rm -f "${FINAL}"

if [ -n "${FNPACK}" ]; then
    # ── 签名参数 ──────────────────────────────────────────────
    # 优先级：显式 FNPACK_KEY/FNPACK_CRT → fnpack 已导入的证书 → --nosign
    # 应用商店只接受签名包；--nosign 仅供本地调试。
    SIGN_ARGS=()
    if [ -n "${FNPACK_KEY:-}" ] && [ -n "${FNPACK_CRT:-}" ]; then
        SIGN_ARGS=(--key "$(winpath "${FNPACK_KEY}")" --cert "$(winpath "${FNPACK_CRT}")")
        echo "[build] 签名：使用 FNPACK_KEY / FNPACK_CRT"
    elif "${FNPACK}" cert status 2>/dev/null | grep -qi 'certificate is ready'; then
        # ⚠ 不能用退出码判断：fnpack 1.3.4 的 `cert status` 在【未配置证书】时
        #   同样返回 0，只在 stdout 写 "Developer certificate is not configured."。
        #   曾因此误判为「已有证书」→ 不加 --nosign → 打包末尾才报
        #   "Packing failed. Developer certificate is not configured."（2026-12-09 CI 复现）。
        echo "[build] 签名：使用 fnpack 本地已导入的证书"
    else
        SIGN_ARGS=(--nosign)
        echo "[build] ⚠ 未配置开发者证书 → --nosign（此包不能提交应用商店）"
    fi
    echo "[build] fnpack build → ${FINAL}"
    ( cd "${DIST}" && "${FNPACK}" build -d "$(winpath "${STAGE}")" "${SIGN_ARGS[@]}" )
    # fnpack 以 manifest.appname 命名产物（hermes-desktop.fpk），改为带版本号的名字
    if [ ! -f "${FINAL}" ] && [ -f "${DIST}/${APP}.fpk" ]; then
        mv "${DIST}/${APP}.fpk" "${FINAL}"
    fi
else
    # CI 等价打包：fpk = tar.gz，内部 app.tgz（app/ 目录）+ 包根其余文件。
    echo "[build] fnpack 不可用，手动打包 → ${FINAL}"
    APP_TGZ="${DIST}/.app.tgz"
    ( cd "${APP_DIR}" && tar -czf "${APP_TGZ}" . )
    cp "${APP_TGZ}" "${STAGE}/app.tgz"
    rm -f "${APP_TGZ}"
    ( cd "${STAGE}" && tar -czf "${FINAL}" manifest ICON.PNG ICON_256.PNG \
        app.tgz cmd config wizard )
    rm -f "${STAGE}/app.tgz"
fi
[ -f "${FINAL}" ] || { echo "✗ 没有产出 ${FINAL}"; ls -la "${DIST}"; exit 1; }

echo "[build] ✓ ${FINAL} ($(du -h "${FINAL}" | cut -f1))"
