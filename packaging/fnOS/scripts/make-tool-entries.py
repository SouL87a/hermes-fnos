#!/usr/bin/env python3
"""按 pm 安装完的「最终形状」重建 npm / pnpm 的 entry 目录。

为什么需要它：这两个包的 pm 布局不是上游 tarball 的样子，直接解包会被 pm 判定
不符（digest 不匹配 → 重下）：
  npm :  tarball 是 package/{bin,lib,node_modules,…}，
         pm 装完是 entry/lib/node_modules/npm/… + entry/bin/{npm,npx} 两个软链，
         并且 npm 自己的 node_modules/.bin/* 是安装时生成的（tarball 里没有）。
  pnpm:  两个产物合并 —— @pnpm/exe（二进制 + LICENSE + package.json）
         与 pnpm（dist/ 那一坨），pm 把两者铺进同一个 entry。

用法:
  make-tool-entries.py npm  <npm.tgz>            <outdir>
  make-tool-entries.py pnpm <pnpm-exe.tgz> <pnpm-full.tgz> <outdir>
生成的是 entry 根目录内容（导入时由 install-runtime 原样铺到 tools/<entry>/）。
"""
import json
import os
import shutil
import sys
import tarfile


def _extract(tgz: str, dest: str) -> str:
    os.makedirs(dest, exist_ok=True)
    with tarfile.open(tgz) as tf:
        try:
            tf.extractall(dest, filter="data")   # Python ≥3.12
        except TypeError:
            tf.extractall(dest)
    tops = [n for n in os.listdir(dest) if os.path.isdir(os.path.join(dest, n))]
    if len(tops) != 1:
        raise SystemExit(f"{tgz}: 期望单一顶层目录，实际 {tops}")
    return os.path.join(dest, tops[0])


def _link_bins(pkg_root: str) -> int:
    """按各包 package.json 的 bin 字段生成 node_modules/.bin 软链（pm 安装时会做这步）。"""
    nm = os.path.join(pkg_root, "node_modules")
    bindir = os.path.join(nm, ".bin")
    made = 0
    if not os.path.isdir(nm):
        return 0
    os.makedirs(bindir, exist_ok=True)
    for entry in sorted(os.listdir(nm)):
        dirs = []
        if entry.startswith("@"):
            scope = os.path.join(nm, entry)
            if os.path.isdir(scope):
                dirs = [os.path.join(scope, x) for x in sorted(os.listdir(scope))]
        else:
            p = os.path.join(nm, entry)
            if os.path.isdir(p):
                dirs = [p]
        for pdir in dirs:
            manifest = os.path.join(pdir, "package.json")
            if not os.path.isfile(manifest):
                continue
            try:
                meta = json.load(open(manifest, encoding="utf-8"))
            except (OSError, ValueError):
                continue
            bins = meta.get("bin")
            if isinstance(bins, str):
                bins = {meta.get("name") or os.path.basename(pdir): bins}
            if not isinstance(bins, dict):
                continue
            for name, rel in bins.items():
                target = os.path.join(pdir, rel)
                if not os.path.isfile(target):
                    continue
                link = os.path.join(bindir, name)
                if os.path.lexists(link):
                    continue
                os.symlink(os.path.relpath(target, bindir), link)
                made += 1
    return made


def build_npm(tgz: str, out: str) -> None:
    tmp = os.path.join(out, ".tmp-npm")
    pkg = _extract(tgz, tmp)
    os.makedirs(os.path.join(out, "lib", "node_modules"), exist_ok=True)
    shutil.move(pkg, os.path.join(out, "lib", "node_modules", "npm"))
    os.makedirs(os.path.join(out, "bin"), exist_ok=True)
    for name in ("npm", "npx"):
        target = f"../lib/node_modules/npm/bin/{name}-cli.js"
        link = os.path.join(out, "bin", name)
        if not os.path.lexists(link):
            os.symlink(target, link)
    made = _link_bins(os.path.join(out, "lib", "node_modules", "npm"))
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"  npm entry: bin 软链 2 个 + node_modules/.bin {made} 个")


def build_pnpm(exe_tgz: str, full_tgz: str, out: str) -> None:
    tmp1 = os.path.join(out, ".tmp-exe")
    pkg = _extract(exe_tgz, tmp1)
    for name in os.listdir(pkg):
        shutil.move(os.path.join(pkg, name), os.path.join(out, name))
    shutil.rmtree(tmp1, ignore_errors=True)
    tmp2 = os.path.join(out, ".tmp-full")
    full = _extract(full_tgz, tmp2)
    dist = os.path.join(full, "dist")
    if not os.path.isdir(dist):
        raise SystemExit("pnpm 完整包里没有 dist/")
    shutil.copytree(dist, os.path.join(out, "dist"), dirs_exist_ok=True)
    shutil.rmtree(tmp2, ignore_errors=True)
    print("  pnpm entry: 二进制 + dist 已合并")


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "npm":
        build_npm(argv[2], argv[3])
        return 0
    if len(argv) == 5 and argv[1] == "pnpm":
        build_pnpm(argv[2], argv[3], argv[4])
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
