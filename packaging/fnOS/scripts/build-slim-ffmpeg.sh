#!/bin/bash
# 自建 slim ffmpeg + ffprobe（只保留 Hermes 实际用到的音频能力）
#
# 为什么自建：包内 BtbN 全功能构建 139MB（xz 39.6MB），其中 99% 是视频编解码。
# Hermes 只用音频：解码任意输入 → s16le、编码 Ogg/Opus、mp3/m4a/wav/flac 容器转换、
# concat 拼接（见 hermes_cli/web_routers/audio.py、gateway/platforms/base.py、
# speech/synthesis/delivery.py）。
#
# 用什么编：zig cc（自带 musl + libc），无需 root、无需系统 gcc/nasm。
# 产物是【musl 静态】二进制，任何 x86_64 Linux 直接跑，不依赖 glibc 版本。
#
# 可持续性：
#   · 所有源码 URL + sha256 固定在本文件顶部，可重复构建
#   · 版本跟 pm/lock.json 的 ffmpeg 一致（9.0.1 / 上游 commit 固定）
#   · 产物 tar.xz 直接替掉 build.sh 用的 runtime/tools/ffmpeg.tar.xz
#   · 配套验证脚本 scripts/verify-slim-ffmpeg.sh（6 条真实调用逐条比对）
#
# 用法：
#   bash build-slim-ffmpeg.sh --work /path/to/work --out /path/ffmpeg-slim.tar.xz
set -euo pipefail

FFMPEG_COMMIT=e47273f4d9227152dcbf543cebaf9e2430ddbcc4
FFMPEG_VER=9.0.1
WORK=""
OUT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --work) WORK="$2"; shift 2 ;;
        --out)  OUT="$2";  shift 2 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done
[ -n "${WORK}" ] && [ -n "${OUT}" ] || { sed -n '2,20p' "$0"; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"   # 先固化，脚本后面会 cd
mkdir -p "${WORK}"
### ⚠ OUT 必须绝对化：脚本下面会 `cd "${WORK}"`，相对路径会落到 WORK 里
###   （CI 首次就踩了：产物写进 $RUNNER_TEMP/ffbuild/packaging/... 而冒烟步骤找不到）
if [ -n "${OUT}" ] && [ "${OUT#/}" = "${OUT}" ]; then
    mkdir -p "$(dirname "${OUT}")"
    OUT="$(cd "$(dirname "${OUT}")" && pwd)/$(basename "${OUT}")"
fi

cd "${WORK}"

ZIG_URL="https://ziglang.org/download/0.13.0/zig-linux-x86_64-0.13.0.tar.xz"
ZIG_SHA=d45312e61ebcc48032b77bc4cf7fd6915c11fa16e4aad116b66c9468211230ea
FF_URL="https://github.com/FFmpeg/FFmpeg/archive/${FFMPEG_COMMIT}.tar.gz"
FF_SHA=6491dae95e3cf3cdbac02933b55860e782b0c4f0a6bd8f37cef30fded259283c
OGG_URL="https://github.com/xiph/ogg/releases/download/v1.3.5/libogg-1.3.5.tar.gz";    OGG_SHA=0eb4b4b9420a0f51db142ba3f9c64b333f826532dc0f48c6410ae51f4799b664
OPUS_URL="https://github.com/xiph/opus/releases/download/v1.5.2/opus-1.5.2.tar.gz";  OPUS_SHA=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
VORBIS_URL="https://github.com/xiph/vorbis/releases/download/v1.3.7/libvorbis-1.3.7.tar.gz"; VORBIS_SHA=0e982409a9c3fc82ee06e08205b1355e5c6aa4c36bca58146ef399621b0ce5ab
LAME_URL="https://downloads.sourceforge.net/project/lame/lame/3.100/lame-3.100.tar.gz";        LAME_SHA=ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e
X264_URL="https://github.com/mirror/x264/archive/31e19f92f00c7003fa115047ce50978bc98c3a0d.tar.gz"
X264_SHA=d053c9d86988d6bc78237ca5205865c5ddf99c98ef4cd9927eec8f6d388f6dd9
VPX_URL="https://github.com/webmproject/libvpx/archive/refs/tags/v1.14.1.tar.gz"
VPX_SHA=901747254d80a7937c933d03bd7c5d41e8e6c883e0665fadcb172542167c7977
### ⚠ 必须用官方 release tarball（含 autotools 的 configure）；
###   GitHub 的 archive 只有 configure.ac，机器上没有 autoconf/automake
WEBP_URL="https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.4.0.tar.gz"
WEBP_SHA=61f873ec69e3be1b99535634340d5bde750b2e4447caa1db9f61be3fd49ab1e5
# zig 0.13.0 官方下载页给的 sha256 以本文件为准；首次构建会核对，不符立即停。

PREFIX="${WORK}/prefix"
DL="${WORK}/dl"
NPROC="$(nproc 2>/dev/null || echo 4)"
CC_TARGET="zig cc -target x86_64-linux-musl"

say() { echo "[slim-ffmpeg] $*"; }
die() { echo "[slim-ffmpeg] ✗ $*" >&2; exit 1; }

mkdir -p "${DL}" "${PREFIX}"
get() {  # $1=url $2=sha $3=file
    if [ -f "${DL}/$3" ] && [ "$(sha256sum "${DL}/$3" | cut -d' ' -f1)" = "$2" ]; then
        say "复用 ${3}"; return 0
    fi
    say "下载 ${3}"
    curl -L --retry 3 --connect-timeout 20 -sS -o "${DL}/$3" "$1" || die "下载失败: $1"
    [ "$(sha256sum "${DL}/$3" | cut -d' ' -f1)" = "$2" ] || die "sha256 不符: $3"
}

get "${ZIG_URL}"    "${ZIG_SHA}"    zig.tar.xz
get "${FF_URL}"     "${FF_SHA}"     ffmpeg.tar.gz
get "${OGG_URL}"    "${OGG_SHA}"    ogg.tar.gz
get "${OPUS_URL}"   "${OPUS_SHA}"   opus.tar.gz
get "${VORBIS_URL}" "${VORBIS_SHA}" vorbis.tar.gz
get "${LAME_URL}"   "${LAME_SHA}"   lame.tar.gz
get "${X264_URL}"   "${X264_SHA}"   x264.tar.gz
get "${VPX_URL}"    "${VPX_SHA}"    libvpx.tar.gz
get "${WEBP_URL}"   "${WEBP_SHA}"   libwebp.tar.gz

[ -x "${WORK}/zig/zig" ] || { say "解 zig"; tar -xJf "${DL}/zig.tar.xz" -C "${WORK}"; mv "${WORK}"/zig-linux-x86_64-* "${WORK}/zig"; }
ZIG="${WORK}/zig/zig"
"${ZIG}" version >/dev/null || die "zig 不可用"

### autotools 要 `cc` / `ld` / `objdump` 这类可执行名（fnOS 上都没有），
### 用 shim 把名字转发给 zig cc；同时给 configure 显式 --build/--host，
### 免得 config.guess 去调 objdump 猜平台。
SHIM="${WORK}/shim"
mkdir -p "${SHIM}"
for nm in cc gcc ld; do
    cat > "${SHIM}/${nm}" <<EOS
#!/bin/sh
exec "${ZIG}" cc -target x86_64-linux-musl "\$@"
EOS
    chmod +x "${SHIM}/${nm}"
done
### libvpx 里有几个 .cc（ratectrl_rtc）：zig cc 不带 libc++ 头，必须走 zig c++
for nm in c++ g++; do
    cat > "${SHIM}/${nm}" <<EOS
#!/bin/sh
exec "${ZIG}" c++ -target x86_64-linux-musl "\$@"
EOS
    chmod +x "${SHIM}/${nm}"
done
cat > "${SHIM}/objdump" <<'EOS'
#!/bin/sh
echo "objdump (shim)"
EOS
chmod +x "${SHIM}/objdump"
### x264 的 configure 用 `strings conftest.o` 判端序（binutils 才有 strings）
cat > "${SHIM}/strings" <<'EOS'
#!/bin/sh
for f in "$@"; do
    [ -f "$f" ] || continue
    tr -c '[:print:]' '\n' < "$f" | grep -E '.{4,}'
done
EOS
chmod +x "${SHIM}/strings"

export PATH="${SHIM}:${WORK}/zig:${PATH}"
export CC="${SHIM}/cc" CXX="${SHIM}/c++" LD="${SHIM}/ld"
export AR="${ZIG} ar" RANLIB="${ZIG} ranlib"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
export PKG_CONFIG="pkg-config"
unset CFLAGS CXXFLAGS LDFLAGS || true

build_dep() {  # $1=name $2=tarball $3=configure args...
    local name="$1" tb="$2"; shift 2
    if [ -f "${PREFIX}/lib/lib${name}.a" ]; then say "复用 lib${name}"; return 0; fi
    say "构建 ${name}"
    rm -rf "${WORK}/src-${name}"; mkdir -p "${WORK}/src-${name}"
    tar -xf "${DL}/${tb}" -C "${WORK}/src-${name}" --strip-components=1
    ( cd "${WORK}/src-${name}" && ./configure --prefix="${PREFIX}" --disable-shared --enable-static \
        --build=x86_64-pc-linux-gnu --host=x86_64-linux-musl "$@" > "${WORK}/dep-${name}.log" 2>&1 \
        && make -j"${NPROC}" >> "${WORK}/dep-${name}.log" 2>&1 \
        && make install >> "${WORK}/dep-${name}.log" 2>&1 ) \
        || { tail -15 "${WORK}/dep-${name}.log"; die "${name} 构建失败（日志 ${WORK}/dep-${name}.log）"; }
}

build_dep ogg    ogg.tar.gz
build_dep vorbis vorbis.tar.gz --with-ogg="${PREFIX}" --disable-docs --disable-examples
build_dep opus   opus.tar.gz   --disable-doc --disable-extra-programs
build_dep mp3lame lame.tar.gz  --disable-frontend --disable-decoder

### x264：H.264 编码器（p5js render / kanban-video 等技能要用）。
### 它不是 autotools，参数不同；--disable-asm 因为 zig 没有 nasm。
if [ -f "${PREFIX}/lib/libx264.a" ]; then
    say "复用 libx264"
else
    say "构建 x264"
    rm -rf "${WORK}/src-x264"; mkdir -p "${WORK}/src-x264"
    tar -xf "${DL}/x264.tar.gz" -C "${WORK}/src-x264" --strip-components=1
    ( cd "${WORK}/src-x264" && ./configure --prefix="${PREFIX}" --enable-static --disable-cli \
        --disable-asm --disable-opencl --host=x86_64-linux-musl \
        > "${WORK}/dep-x264.log" 2>&1 \
        && make -j"${NPROC}" >> "${WORK}/dep-x264.log" 2>&1 \
        && make install >> "${WORK}/dep-x264.log" 2>&1 ) \
        || { tail -20 "${WORK}/dep-x264.log"; die "x264 构建失败（日志 ${WORK}/dep-x264.log）"; }
fi

### libvpx：VP9/VP8 编码（auteur / scrollcraft 等技能出 webm）
if [ -f "${PREFIX}/lib/libvpx.a" ]; then
    say "复用 libvpx"
else
    say "构建 libvpx"
    rm -rf "${WORK}/src-vpx"; mkdir -p "${WORK}/src-vpx"
    tar -xf "${DL}/libvpx.tar.gz" -C "${WORK}/src-vpx" --strip-components=1
    ### libvpx 没有 --disable-asm：--target=generic-gnu 本身就是纯 C 构建（不找 yasm/nasm）
    ( cd "${WORK}/src-vpx" && ./configure --prefix="${PREFIX}" --target=generic-gnu \
        --disable-examples --disable-tools --disable-docs --disable-install-bins \
        > "${WORK}/dep-libvpx.log" 2>&1 \
        && make -j"${NPROC}" >> "${WORK}/dep-libvpx.log" 2>&1 \
        && make install >> "${WORK}/dep-libvpx.log" 2>&1 ) \
        || { tail -20 "${WORK}/dep-libvpx.log"; die "libvpx 构建失败（日志 ${WORK}/dep-libvpx.log）"; }
fi

### libwebp：WebP 图片编码（封面/贴图）
if [ -f "${PREFIX}/lib/libwebp.a" ]; then
    say "复用 libwebp"
else
    say "构建 libwebp"
    rm -rf "${WORK}/src-webp"; mkdir -p "${WORK}/src-webp"
    tar -xf "${DL}/libwebp.tar.gz" -C "${WORK}/src-webp" --strip-components=1
    ( cd "${WORK}/src-webp" && ./configure --prefix="${PREFIX}" --disable-shared --enable-static \
        --build=x86_64-pc-linux-gnu --host=x86_64-linux-musl \
        --disable-sdl --disable-gl --disable-png --disable-jpeg --disable-tiff \
        --disable-gif --disable-wic --disable-libwebpmux --disable-libwebpdemux \
        > "${WORK}/dep-libwebp.log" 2>&1 \
        && make -j"${NPROC}" >> "${WORK}/dep-libwebp.log" 2>&1 \
        && make install >> "${WORK}/dep-libwebp.log" 2>&1 ) \
        || { tail -20 "${WORK}/dep-libwebp.log"; die "libwebp 构建失败（日志 ${WORK}/dep-libwebp.log）"; }
fi

FRESH=0
[ -d "${WORK}/ffmpeg" ] && [ -f "${WORK}/ffmpeg/config.h" ] || FRESH=1
if [ "${FRESH}" = "1" ]; then
    say "解 ffmpeg 源码"
    rm -rf "${WORK}/ffmpeg-src" "${WORK}/ffmpeg"
    mkdir -p "${WORK}/ffmpeg-src"
    tar -xf "${DL}/ffmpeg.tar.gz" -C "${WORK}/ffmpeg-src" --strip-components=1
    ### 能力清单：全部来自代码里的真实调用点 + 输入格式的合理外延。
    ### 缺失任何一项都会在 verify-slim-ffmpeg.sh 里暴露。
    CD_ARGS=(
      --prefix="${PREFIX}"
      --disable-everything
      --disable-autodetect
      --disable-doc --disable-htmlpages --disable-manpages --disable-podpages --disable-txtpages
      --disable-debug --disable-network
      ### avdevice 只为了 lavfi 输入设备：技能文档里用 `-f lavfi -i testsrc/sine` 造测试素材
      --enable-avdevice --enable-indev=lavfi
      --disable-stripping            # fnOS 没有 strip；后面用 scripts/strip-elf.py
      --disable-x86asm
      --enable-static --disable-shared
      --pkg-config-flags=--static
      ### libx264 是 GPL，必须显式 --enable-gpl（BtbN 官方包同样是 GPL 构建）
      --enable-gpl
      --enable-libopus --enable-libmp3lame --enable-libvorbis --enable-libx264
      --enable-libvpx --enable-libwebp
      --enable-protocol=file,pipe
      --enable-demuxer=wav,w64,mp3,ogg,flac,aac,amr,matroska,mov,concat
      --enable-demuxer=pcm_s16le,pcm_s24le,pcm_f32le,pcm_u8,pcm_alaw,pcm_mulaw
      --enable-decoder=pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_alaw,pcm_mulaw,pcm_u8
      --enable-decoder=mp3,mp3float,opus,libopus,vorbis,libvorbis,flac,aac,aac_fixed,aac_latm
      --enable-decoder=alac,amrnb,amrwb,speex,gsm_ms
      --enable-encoder=libopus,libmp3lame,libvorbis,aac,flac,alac,pcm_s16le,pcm_s24le
      --enable-parser=aac,flac,mpegaudio,opus,vorbis,amr
      --enable-muxer=ogg,opus,mp3,ipod,mp4,mov,flac,wav,adts,matroska,webm
      ### `-f s16le` 的组件名是 pcm_s16le（ff_pcm_s16le_muxer）；写 s16le 不生效
      --enable-muxer=pcm_s16le,pcm_s24le,pcm_f32le,pcm_u8,pcm_alaw,pcm_mulaw
      --enable-filter=aresample,anull,atrim,asetpts,asetnsamples,aformat,format
      --enable-filter=volume,pan,concat,amix,afade,silenceremove,atempo,loudnorm
      --enable-filter=dynaudnorm,highpass,lowpass,anullsrc,apad
      ### ── 视频（可选技能：ai-presenter-video / kanban-video / p5js render）──
      ### 解码：h264/hevc/vp8/vp9/av1/theora/mpeg4/mpeg2 + 图片（mjpeg/png/gif/bmp）
      ### 编码：libx264（+ mpeg4/mjpeg/png/gif/rawvideo 这类轻量兜底）
      ### 滤镜：缩放/裁剪/叠加/抽帧/切段/选帧/调色板（gif），转码类技能够用
      --enable-demuxer=avi,flv,mpegts,mpeg,gif,image2,rawvideo,y4m
      --enable-decoder=h264,hevc,vp8,vp9,av1,theora,mpeg4,mpeg2video,mjpeg,png,gif,bmp,rawvideo
      ### lavfi 的 testsrc/color 等源输出 wrapped_avframe，必须有对应解码器才能喂给编码器
      --enable-decoder=wrapped_avframe
      --enable-encoder=libx264,mpeg4,mjpeg,png,gif,rawvideo,wrapped_avframe
      ### prores 系列：内置组件，不增依赖（剪辑交付用）
      --enable-encoder=prores,prores_ks,libvpx_vp9,libvpx_vp8,libwebp,libwebp_anim
      --enable-parser=h264,hevc,vp9,av1,mpeg4video,mpegvideo,mjpeg
      --enable-muxer=avi,mpegts,flv,gif,image2,rawvideo
      ### framemd5/md5 用于帧级校验；null 用于 -f null 探测
      --enable-muxer=framemd5,md5,null
      --enable-filter=scale,crop,pad,overlay,fps,setpts,trim,select,split,setsar
      --enable-filter=transpose,hflip,vflip,yadif,palettegen,paletteuse,null
      --enable-filter=unsharp,xfade,acrossfade,zoompan,fade
      ### lavfi 的「源滤镜」：技能文档里 `-f lavfi -i testsrc/sine/color` 造素材要用
      --enable-filter=testsrc,testsrc2,sine,color,smptebars,rgbtestsrc,yuvtestsrc,nullsrc
    )
    say "configure（zig cc / musl 静态）"
    mkdir -p "${WORK}/ffmpeg"
    ( cd "${WORK}/ffmpeg" && "${WORK}/ffmpeg-src/configure" \
        --cc="${CC}" --ld="${LD}" --ar="${AR}" --ranlib="${RANLIB}" \
        --arch=x86_64 --target-os=linux --enable-cross-compile \
        --extra-cflags="-I${PREFIX}/include" --extra-ldflags="-L${PREFIX}/lib -static" \
        "${CD_ARGS[@]}" ) > "${WORK}/configure.log" 2>&1 \
      || { tail -30 "${WORK}/configure.log"; die "configure 失败（日志 ${WORK}/configure.log）"; }
fi

say "编译 ffmpeg + ffprobe（-j${NPROC}）"
( cd "${WORK}/ffmpeg" && make -j"${NPROC}" ffmpeg ffprobe ) > "${WORK}/make.log" 2>&1 \
    || { tail -30 "${WORK}/make.log"; die "make 失败（日志 ${WORK}/make.log）"; }

### 用仓库自带的 strip-elf.py 去掉调试段（fnOS 没有 strip 命令）
STRIP_PY="${SCRIPT_DIR}/strip-elf.py"
if [ -f "${STRIP_PY}" ] && command -v python3 >/dev/null 2>&1; then
    for b in ffmpeg ffprobe; do
        python3 "${STRIP_PY}" "${WORK}/ffmpeg/${b}" >/dev/null 2>&1 || say "⚠ strip-elf.py 处理 ${b} 失败（不影响功能，只是体积大）"
    done
    say "已用 strip-elf.py 裁剪"
else
    say "⚠ 找不到 strip-elf.py 或 python3，保留调试段"
fi

for b in ffmpeg ffprobe; do
    [ -x "${WORK}/ffmpeg/${b}" ] || die "没有产出 ${b}"
    file "${WORK}/ffmpeg/${b}" | grep -q 'statically linked' \
        || say "⚠ ${b} 不是静态链接：$(file -b "${WORK}/ffmpeg/${b}")"
done

say "打包 ${OUT}"
### ⚠ 必须有单一顶层目录：install-runtime 的 seeding 会 `find -maxdepth 1 -type d`
###   取第一个目录，然后把它【里面的东西】搬到 tools/<entry>/。
###   如果 tar 里直接是 `bin/`，搬过去就变成 entry/ffmpeg（少了 bin 层），pm 找不到
###   binary_rel=bin/ffmpeg → 判损坏。实机模拟已踩到，这里按 BtbN 的形状摆。
TOPDIR="ffmpeg-slim-${FFMPEG_VER}"
STAGE="${WORK}/stage"
rm -rf "${STAGE}"; mkdir -p "${STAGE}/${TOPDIR}/bin"
install -m 755 "${WORK}/ffmpeg/ffmpeg"  "${STAGE}/${TOPDIR}/bin/ffmpeg"
install -m 755 "${WORK}/ffmpeg/ffprobe" "${STAGE}/${TOPDIR}/bin/ffprobe"
printf 'ffmpeg %s (slim, musl static, commit %s)\nbuilt %s\n' \
    "${FFMPEG_VER}" "${FFMPEG_COMMIT}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "${STAGE}/${TOPDIR}/VERSION.txt"
mkdir -p "$(dirname "${OUT}")"
tar -C "${STAGE}" -cf - "${TOPDIR}" | xz -6 -T0 > "${OUT}"
say "✓ $(du -h "${OUT}" | cut -f1) → ${OUT}"
"${STAGE}/${TOPDIR}/bin/ffmpeg" -version 2>&1 | head -2 | sed 's/^/[slim-ffmpeg]   /'
