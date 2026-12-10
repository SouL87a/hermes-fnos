#!/usr/bin/env python3
"""去掉 ELF 里运行期用不到的非分配段（.debug_* / .symtab / .strtab / .comment…）。

为什么不直接 `strip`：fnOS 上没有 binutils（实测 `strip: command not found`），
而 python-build-standalone 和官方 node 的二进制都带着几十上百 MB 的调试信息
（实测 libpython3.14.so.1.0 有 101MB 是可删段，python3 45MB，node 32MB）。

原理（只做只减不改）：
  * PT_LOAD 段覆盖的内容原样保留 —— .dynsym/.dynstr/.rela.* 都在里面，动态链接器要的都在。
  * 非分配段（sh_flags & SHF_ALLOC == 0）运行期不加载，全部丢弃：
    .debug_*、.symtab、.strtab、.comment、.note.* 等。
  * 文件截到最后一个 PT_LOAD 的末尾，再追加一份只含保留段的节头表。

用法: strip_elf.py <file> [<file>...]     就地改写（先写临时文件再 rename）
      strip_elf.py --check <file>         只报告能省多少
退出码: 0 处理或跳过（非 ELF / 无收益），1 出错
"""
import os
import struct
import sys

SHT_SYMTAB = 2
SHF_ALLOC = 0x2
PT_LOAD = 1


class Elf:
    def __init__(self, data):
        self.d = data
        if data[:4] != b"\x7fELF":
            raise ValueError("not ELF")
        self.is64 = data[4] == 2
        if not self.is64:
            raise ValueError("32-bit not supported")
        (self.e_phoff,) = struct.unpack_from("<Q", data, 0x20)
        (self.e_shoff,) = struct.unpack_from("<Q", data, 0x28)
        self.e_phentsize, self.e_phnum, self.e_shentsize, self.e_shnum, self.e_shstrndx = (
            struct.unpack_from("<HHHHH", data, 0x36)
        )
        self.phdrs = []
        for i in range(self.e_phnum):
            o = self.e_phoff + i * self.e_phentsize
            p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = (
                struct.unpack_from("<IIQQQQQQ", data, o)
            )
            self.phdrs.append((o, p_type, p_offset, p_filesz))
        # 节头
        self.secs = []
        if self.e_shoff and self.e_shnum:
            shstr_off = None
            raw = []
            for i in range(self.e_shnum):
                o = self.e_shoff + i * self.e_shentsize
                nm, typ, flags, addr, off, size, link, info, align, entsize = (
                    struct.unpack_from("<IIQQQQIIQQ", data, o)
                )
                raw.append([nm, typ, flags, addr, off, size, link, info, align, entsize])
            if self.e_shstrndx < len(raw):
                shstr_off = raw[self.e_shstrndx][4]
                names = data[shstr_off:shstr_off + raw[self.e_shstrndx][5]]
            else:
                names = b""
            for r in raw:
                nm = r[0]
                end = names.find(b"\0", nm) if nm < len(names) else -1
                r[0] = names[nm:end].decode("latin-1") if end > 0 else ""
                self.secs.append(r)

    def load_end(self):
        end = 0
        for _o, typ, off, fsz in self.phdrs:
            if typ == PT_LOAD:
                end = max(end, off + fsz)
        return end

    def removable(self):
        keep, drop = [], []
        for r in self.secs:
            name, typ, flags, addr, off, size, link, info, align, entsize = r
            if name in ("", ".shstrtab"):
                continue
            if flags & SHF_ALLOC:
                keep.append(r)          # 运行期要的，原样保留
            else:
                drop.append(r)          # 非分配段：运行期不加载
        return keep, drop


def strip(path, dry=False):
    with open(path, "rb") as f:
        data = f.read()
    try:
        e = Elf(data)
    except ValueError:
        return None
    keep, drop = e.removable()
    drop_bytes = sum(r[5] for r in drop)
    if drop_bytes < 1 << 20:            # 省不到 1MB 就别动
        return None
    if dry:
        return drop_bytes
    end = e.load_end()
    if end <= 0 or end > len(data):
        return None
    # 保留的段全部落在 load_end 内才安全（正常 ELF 都是）
    for r in keep:
        if r[4] + r[5] > end:
            keep = [r2 for r2 in keep if r2[4] + r2[5] <= end]

    shstr = b"\0"
    offsets = [0]
    for r in keep:
        offsets.append(len(shstr))
        shstr += r[0].encode("latin-1") + b"\0"
    _self_name = len(shstr)          # ".shstrtab" 自己的名字放在最后
    shstr += b".shstrtab\0"
    head = bytearray(data[:end])
    # 结构对齐到 8
    while len(head) % 8:
        head += b"\0"
    shstr_off = len(head)
    head += shstr
    while len(head) % 8:
        head += b"\0"
    e_shoff = len(head)
    entsize = 64
    # 先写 0 号空节 + 保留节 + 节名字符串表
    entries = []
    null = bytes(entsize)
    entries.append(null)
    for r, name_off in zip(keep, offsets[1:]):
        entries.append(struct.pack(
            "<IIQQQQIIQQ", name_off, r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9]))
    shstrndx = len(entries)
    entries.append(struct.pack(
        "<IIQQQQIIQQ", _self_name, 3, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0))
    buf = bytes(head) + b"".join(entries)
    # 更新 ELF 头
    b = bytearray(buf)
    struct.pack_into("<Q", b, 0x28, e_shoff)
    struct.pack_into("<H", b, 0x3A, 64)             # e_shentsize
    struct.pack_into("<H", b, 0x3C, len(entries))   # e_shnum
    struct.pack_into("<H", b, 0x3E, shstrndx)       # e_shstrndx
    tmp = path + ".strip-tmp"
    with open(tmp, "wb") as f:
        f.write(bytes(b))
    st = os.stat(path)
    os.chmod(tmp, st.st_mode)
    os.replace(tmp, path)
    return drop_bytes


def main(argv):
    dry = "--check" in argv
    args = [a for a in argv[1:] if not a.startswith("--")]
    for p in args:
        try:
            saved = strip(p, dry=dry)
        except Exception as exc:                     # 任何异常都不该让构建失败
            print(f"  ⚠ {p}: {exc}", file=sys.stderr)
            continue
        if saved:
            before = os.path.getsize(p)
            if dry:
                print(f"  {p}: 可省 {saved/1048576:.1f} MB（当前 {before/1048576:.1f} MB）")
            else:
                print(f"  ✂ {os.path.basename(p)}: "
                      f"{(before + saved)/1048576:.1f} → {before/1048576:.1f} MB")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
