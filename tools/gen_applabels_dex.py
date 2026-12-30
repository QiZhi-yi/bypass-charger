#!/usr/bin/env python3
"""
tools/gen_applabels_dex.py 鈥斺€?闆跺閮ㄤ緷璧栫敓鎴?lib/applabels.dex锛堟爣鍑?Dalvik DEX v035锛?
鐢ㄩ€旓細
  涓烘墍鏈変笉鏀寔鍘熺敓鍖呭悕/鍥炬爣鎺ュ彛鐨?WebUI 瀹夸富锛堢嫭绔嬬増 KsuWebUI銆丼ukiSU Ultra銆丮agisk銆丄Patch 绛夛級
  鎻愪緵鏋侀€熷師鐢熺殑涓枃搴旂敤鍚嶄笌 64x64 WebP 鍥炬爣鎻愬彇鑳藉姏锛堢洿鎺ヨ皟鐢?Android PackageManager锛夛細

  1) 鎷夊彇鍏ㄩ儴宸插畨瑁呭簲鐢ㄧ殑鏈湴鍖栦腑鏂囧悕锛?       CLASSPATH=lib/applabels.dex app_process /system/bin AppLabels
     杈撳嚭姣忚: <isSystem(0|1)>|<packageName>|<localizedLabel>

  2) 鎵归噺鎻愬彇鎸囧畾鍖呭悕鐨?64x64 WebP 鍥炬爣锛圔ase64 鏃犳崲琛岋級锛?       CLASSPATH=lib/applabels.dex app_process /system/bin AppLabels icons pkg1 pkg2 ...
     杈撳嚭姣忚: <packageName>|<base64_webp>
"""

import hashlib
import os
import struct
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_PATH = os.path.join(ROOT, "lib", "applabels.dex")


def uleb128(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def mutf8(s: str) -> bytes:
    raw = s.encode("utf-8")
    return uleb128(len(s)) + raw + b"\x00"


class DexBuilder:
    def __init__(self):
        self.strings = set()
        self.types = set()
        self.protos = set()
        self.fields = set()
        self.methods = set()
        self.type_lists = set()

    def add_str(self, s: str):
        self.strings.add(s)

    def add_type(self, t: str):
        self.add_str(t)
        self.types.add(t)

    @staticmethod
    def shorty_char(t: str) -> str:
        return "L" if t[0] in ("L", "[") else t[0]

    def add_proto(self, ret: str, params):
        params = tuple(params)
        shorty = self.shorty_char(ret) + "".join(self.shorty_char(p) for p in params)
        self.add_str(shorty)
        self.add_type(ret)
        for p in params:
            self.add_type(p)
        if params:
            self.type_lists.add(params)
        self.protos.add((shorty, ret, params))
        return (shorty, ret, params)

    def add_field(self, cls: str, ftype: str, name: str):
        self.add_type(cls)
        self.add_type(ftype)
        self.add_str(name)
        self.fields.add((cls, ftype, name))

    def add_method(self, cls: str, name: str, ret: str, params):
        self.add_type(cls)
        self.add_str(name)
        self.add_proto(ret, params)
        self.methods.add((cls, name, ret, tuple(params)))

    def finalize_tables(self):
        self.str_list = sorted(self.strings, key=lambda x: x.encode("utf-8"))
        self.str_idx = {s: i for i, s in enumerate(self.str_list)}

        self.type_list = sorted(self.types, key=lambda t: self.str_idx[t])
        self.type_idx = {t: i for i, t in enumerate(self.type_list)}

        def proto_key(p):
            _, ret, params = p
            return (self.type_idx[ret], tuple(self.type_idx[x] for x in params))

        self.proto_list = sorted(self.protos, key=proto_key)
        self.proto_idx = {p: i for i, p in enumerate(self.proto_list)}

        def field_key(f):
            cls, ft, nm = f
            return (self.type_idx[cls], self.str_idx[nm], self.type_idx[ft])

        self.field_list = sorted(self.fields, key=field_key)
        self.field_idx = {f: i for i, f in enumerate(self.field_list)}

        def method_key(m):
            cls, nm, ret, params = m
            shorty = self.shorty_char(ret) + "".join(self.shorty_char(p) for p in params)
            return (self.type_idx[cls], self.str_idx[nm], self.proto_idx[(shorty, ret, params)])

        self.method_list = sorted(self.methods, key=method_key)
        self.method_idx = {m: i for i, m in enumerate(self.method_list)}

    def s(self, val): return self.str_idx[val]
    def t(self, val): return self.type_idx[val]
    def f(self, cls, ftype, name): return self.field_idx[(cls, ftype, name)]
    def m(self, cls, name, ret, params): return self.method_idx[(cls, name, ret, tuple(params))]


class CodeAsm:
    """Minimal Dalvik bytecode emitter with symbolic labels and non-overlapping try/catch tables."""
    def __init__(self, reg_count: int, ins_size: int, outs_size: int):
        self.reg_count = reg_count
        self.ins_size = ins_size
        self.outs_size = outs_size
        self.units = []
        self.labels = {}
        self.fixups = []
        self.tries = []

    def pos(self) -> int:
        return len(self.units)

    def label(self, name: str):
        self.labels[name] = self.pos()

    def add_try(self, start_lbl: str, end_lbl: str, catch_type_idx: int, handler_lbl: str):
        self.tries.append((start_lbl, end_lbl, catch_type_idx, handler_lbl))

    def emit(self, *u16s):
        for u in u16s:
            self.units.append(u & 0xFFFF)

    def return_void(self):
        self.emit(0x000E)

    def move_result(self, vA):
        self.emit(0x000A | (vA << 8))

    def move_result_object(self, vA):
        self.emit(0x000C | (vA << 8))

    def move_object(self, vA, vB):
        assert vA < 16 and vB < 16
        self.emit(0x0007 | (vA << 8) | (vB << 12))

    def const_4(self, vA, lit4):
        assert vA < 16 and -8 <= lit4 <= 7
        self.emit(0x0012 | (vA << 8) | ((lit4 & 0xF) << 12))

    def const_16(self, vAA, lit16):
        self.emit(0x0013 | (vAA << 8), lit16 & 0xFFFF)

    def const_string(self, vAA, str_idx):
        self.emit(0x001A | (vAA << 8), str_idx)

    def check_cast(self, vAA, type_idx):
        self.emit(0x001F | (vAA << 8), type_idx)

    def array_length(self, vA, vB):
        assert vA < 16 and vB < 16
        self.emit(0x0021 | (vA << 8) | (vB << 12))

    def new_instance(self, vAA, type_idx):
        self.emit(0x0022 | (vAA << 8), type_idx)

    def new_array(self, vA, vB, type_idx):
        assert vA < 16 and vB < 16
        self.emit(0x0023 | (vA << 8) | (vB << 12), type_idx)

    def goto_16(self, lbl):
        base = self.pos()
        self.emit(0x0029, 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def if_lt(self, vA, vB, lbl):
        assert vA < 16 and vB < 16
        base = self.pos()
        self.emit(0x0034 | (vA << 8) | (vB << 12), 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def if_ge(self, vA, vB, lbl):
        assert vA < 16 and vB < 16
        base = self.pos()
        self.emit(0x0035 | (vA << 8) | (vB << 12), 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def if_eqz(self, vAA, lbl):
        base = self.pos()
        self.emit(0x0038 | (vAA << 8), 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def if_nez(self, vAA, lbl):
        base = self.pos()
        self.emit(0x0039 | (vAA << 8), 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def if_lez(self, vAA, lbl):
        base = self.pos()
        self.emit(0x003D | (vAA << 8), 0)
        self.fixups.append((base + 1, "i16", lbl, base))

    def aget_object(self, vAA, vBB, vCC):
        self.emit(0x0046 | (vAA << 8), (vBB & 0xFF) | ((vCC & 0xFF) << 8))

    def iget(self, vA, vB, field_idx):
        assert vA < 16 and vB < 16
        self.emit(0x0052 | (vA << 8) | (vB << 12), field_idx)

    def iget_object(self, vA, vB, field_idx):
        assert vA < 16 and vB < 16
        self.emit(0x0054 | (vA << 8) | (vB << 12), field_idx)

    def sget_object(self, vAA, field_idx):
        self.emit(0x0062 | (vAA << 8), field_idx)

    def _invoke(self, op, meth_idx, regs):
        n = len(regs)
        assert 0 <= n <= 5 and all(r < 16 for r in regs)
        c = regs[0] if n > 0 else 0
        d = regs[1] if n > 1 else 0
        e = regs[2] if n > 2 else 0
        f = regs[3] if n > 3 else 0
        g = regs[4] if n > 4 else 0
        self.emit(op | (g << 8) | (n << 12), meth_idx, c | (d << 4) | (e << 8) | (f << 12))

    def invoke_virtual(self, meth_idx, *regs):   self._invoke(0x6E, meth_idx, regs)
    def invoke_direct(self, meth_idx, *regs):    self._invoke(0x70, meth_idx, regs)
    def invoke_static(self, meth_idx, *regs):    self._invoke(0x71, meth_idx, regs)
    def invoke_interface(self, meth_idx, *regs): self._invoke(0x72, meth_idx, regs)

    def add_int_lit8(self, vAA, vBB, lit8):
        self.emit(0x00D8 | (vAA << 8), (vBB & 0xFF) | ((lit8 & 0xFF) << 8))

    def and_int_lit8(self, vAA, vBB, lit8):
        self.emit(0x00DD | (vAA << 8), (vBB & 0xFF) | ((lit8 & 0xFF) << 8))

    def build_code_item(self) -> bytes:
        for pos, kind, lbl, base in self.fixups:
            delta = self.labels[lbl] - base
            assert -32768 <= delta <= 32767
            self.units[pos] = delta & 0xFFFF

        insns_bytes = b"".join(struct.pack("<H", u) for u in self.units)
        tries_size = len(self.tries)
        hdr = struct.pack(
            "<HHHHII",
            self.reg_count,
            self.ins_size,
            self.outs_size,
            tries_size,
            0,
            len(self.units),
        )
        out = bytearray(hdr)
        out.extend(insns_bytes)

        if tries_size > 0:
            if len(self.units) & 1:
                out.extend(b"\x00\x00")
            handlers_blob = bytearray()
            handlers_blob.extend(uleb128(tries_size))
            try_entries = []
            for start_lbl, end_lbl, catch_type_idx, handler_lbl in self.tries:
                h_off = len(handlers_blob)
                handlers_blob.extend(uleb128(1))
                handlers_blob.extend(uleb128(catch_type_idx))
                handlers_blob.extend(uleb128(self.labels[handler_lbl]))
                start_addr = self.labels[start_lbl]
                insn_cnt = self.labels[end_lbl] - start_addr
                assert insn_cnt > 0
                try_entries.append((start_addr, insn_cnt, h_off))
            try_entries.sort(key=lambda x: x[0])
            for start_addr, insn_cnt, h_off in try_entries:
                out.extend(struct.pack("<IHH", start_addr, insn_cnt, h_off))
            out.extend(handlers_blob)
        return bytes(out)


def build_applabels_dex() -> bytes:
    db = DexBuilder()

    T_SELF  = "LAppLabels;"
    T_OBJ   = "Ljava/lang/Object;"
    T_CLS   = "Ljava/lang/Class;"
    T_CLSA  = "[Ljava/lang/Class;"
    T_OBJA  = "[Ljava/lang/Object;"
    T_STR   = "Ljava/lang/String;"
    T_STRA  = "[Ljava/lang/String;"
    T_BA    = "[B"
    T_CS    = "Ljava/lang/CharSequence;"
    T_SB    = "Ljava/lang/StringBuilder;"
    T_SYS   = "Ljava/lang/System;"
    T_PS    = "Ljava/io/PrintStream;"
    T_OS    = "Ljava/io/OutputStream;"
    T_BAOS  = "Ljava/io/ByteArrayOutputStream;"
    T_THR   = "Ljava/lang/Throwable;"
    T_MTH   = "Ljava/lang/reflect/Method;"
    T_LIST  = "Ljava/util/List;"
    T_LOOP  = "Landroid/os/Looper;"
    T_CTX   = "Landroid/content/Context;"
    T_PM    = "Landroid/content/pm/PackageManager;"
    T_AI    = "Landroid/content/pm/ApplicationInfo;"
    T_PII   = "Landroid/content/pm/PackageItemInfo;"
    T_DRW   = "Landroid/graphics/drawable/Drawable;"
    T_BM    = "Landroid/graphics/Bitmap;"
    T_BMCFG = "Landroid/graphics/Bitmap$Config;"
    T_BMFMT = "Landroid/graphics/Bitmap$CompressFormat;"
    T_CV    = "Landroid/graphics/Canvas;"
    T_B64   = "Landroid/util/Base64;"

    for t in [T_SELF, T_OBJ, T_CLS, T_CLSA, T_OBJA, T_STR, T_STRA, T_BA, T_CS, T_SB,
              T_SYS, T_PS, T_OS, T_BAOS, T_THR, T_MTH, T_LIST, T_LOOP, T_CTX, T_PM,
              T_AI, T_PII, T_DRW, T_BM, T_BMCFG, T_BMFMT, T_CV, T_B64, "V", "I", "C", "Z"]:
        db.add_type(t)

    db.add_str("android.app.ActivityThread")
    db.add_str("systemMain")
    db.add_str("getSystemContext")
    db.add_str("icons")

    db.add_field(T_SYS, T_PS, "out")
    db.add_field(T_PII, T_STR, "packageName")
    db.add_field(T_AI, "I", "flags")
    db.add_field(T_BMCFG, T_BMCFG, "ARGB_8888")
    db.add_field(T_BMFMT, T_BMFMT, "WEBP")

    db.add_method(T_SELF, "main", "V", [T_STRA])
    db.add_method(T_SELF, "dumpIcons", "V", [T_PM, T_STRA])
    db.add_method(T_LOOP, "prepareMainLooper", "V", [])
    db.add_method(T_CLS, "forName", T_CLS, [T_STR])
    db.add_method(T_CLS, "getMethod", T_MTH, [T_STR, T_CLSA])
    db.add_method(T_MTH, "invoke", T_OBJ, [T_OBJ, T_OBJA])
    db.add_method(T_CTX, "getPackageManager", T_PM, [])
    db.add_method(T_PM, "getInstalledApplications", T_LIST, ["I"])
    db.add_method(T_PM, "getApplicationIcon", T_DRW, [T_STR])
    db.add_method(T_LIST, "size", "I", [])
    db.add_method(T_LIST, "get", T_OBJ, ["I"])
    db.add_method(T_PII, "loadLabel", T_CS, [T_PM])
    db.add_method(T_CS, "toString", T_STR, [])
    db.add_method(T_STR, "length", "I", [])
    db.add_method(T_STR, "equals", "Z", [T_OBJ])
    db.add_method(T_STR, "replace", T_STR, ["C", "C"])
    db.add_method(T_SB, "<init>", "V", [])
    db.add_method(T_SB, "append", T_SB, ["I"])
    db.add_method(T_SB, "append", T_SB, ["C"])
    db.add_method(T_SB, "append", T_SB, [T_STR])
    db.add_method(T_SB, "toString", T_STR, [])
    db.add_method(T_PS, "println", "V", [T_STR])
    db.add_method(T_SYS, "exit", "V", ["I"])
    db.add_method(T_BM, "createBitmap", T_BM, ["I", "I", T_BMCFG])
    db.add_method(T_BM, "eraseColor", "V", ["I"])
    db.add_method(T_BM, "compress", "Z", [T_BMFMT, "I", T_OS])
    db.add_method(T_BM, "recycle", "V", [])
    db.add_method(T_CV, "<init>", "V", [T_BM])
    db.add_method(T_DRW, "setBounds", "V", ["I", "I", "I", "I"])
    db.add_method(T_DRW, "draw", "V", [T_CV])
    db.add_method(T_BAOS, "<init>", "V", [])
    db.add_method(T_BAOS, "reset", "V", [])
    db.add_method(T_BAOS, "toByteArray", T_BA, [])
    db.add_method(T_B64, "encodeToString", T_STR, [T_BA, "I"])

    db.finalize_tables()

    # ---------- Method 1: private static void dumpIcons(PackageManager pm, String[] args) ----------
    # Registers (13 total: v0..v10 locals, v11 = pm, v12 = args)
    #   v0  = out (PrintStream)
    #   v1  = bm (Bitmap 64x64)
    #   v2  = cv (Canvas)
    #   v3  = baos (ByteArrayOutputStream)
    #   v4  = fmt (Bitmap.CompressFormat.WEBP)
    #   v5  = n (args.length)
    #   v6  = i (loop index, starts at 1)
    #   v7  = pkg (String)
    #   v8  = tmp1 (Drawable / byte[] / b64 / sb)
    #   v9  = tmp2 (0 / quality / flags / '|')
    #   v10 = tmp3 (64)
    #   v11 = pm (param 0)
    #   v12 = args (param 1)
    ico = CodeAsm(reg_count=13, ins_size=2, outs_size=5)

    ico.sget_object(0, db.f(T_SYS, T_PS, "out"))
    ico.sget_object(4, db.f(T_BMFMT, T_BMFMT, "WEBP"))
    ico.sget_object(8, db.f(T_BMCFG, T_BMCFG, "ARGB_8888"))
    ico.const_16(10, 64)
    ico.invoke_static(db.m(T_BM, "createBitmap", T_BM, ["I", "I", T_BMCFG]), 10, 10, 8)
    ico.move_result_object(1)  # v1 = bm

    ico.new_instance(2, db.t(T_CV))
    ico.invoke_direct(db.m(T_CV, "<init>", "V", [T_BM]), 2, 1)  # v2 = new Canvas(bm)

    ico.new_instance(3, db.t(T_BAOS))
    ico.invoke_direct(db.m(T_BAOS, "<init>", "V", []), 3)       # v3 = new ByteArrayOutputStream()

    ico.array_length(5, 12)    # v5 = args.length
    ico.const_4(6, 1)          # v6 = 1

    ico.label("ico_loop")
    ico.if_ge(6, 5, "ico_end")
    ico.aget_object(7, 12, 6)  # v7 = args[i]
    ico.if_eqz(7, "ico_next")

    ico.label("try_ico_s")
    ico.invoke_virtual(db.m(T_PM, "getApplicationIcon", T_DRW, [T_STR]), 11, 7)
    ico.move_result_object(8)  # v8 = Drawable
    ico.if_eqz(8, "ico_next")

    ico.const_4(9, 0)
    ico.invoke_virtual(db.m(T_BM, "eraseColor", "V", ["I"]), 1, 9)
    ico.const_16(10, 64)
    ico.invoke_virtual(db.m(T_DRW, "setBounds", "V", ["I", "I", "I", "I"]), 8, 9, 9, 10, 10)
    ico.invoke_virtual(db.m(T_DRW, "draw", "V", [T_CV]), 8, 2)

    ico.invoke_virtual(db.m(T_BAOS, "reset", "V", []), 3)
    ico.const_16(9, 78)  # WebP quality 78
    ico.invoke_virtual(db.m(T_BM, "compress", "Z", [T_BMFMT, "I", T_OS]), 1, 4, 9, 3)
    ico.invoke_virtual(db.m(T_BAOS, "toByteArray", T_BA, []), 3)
    ico.move_result_object(8)  # v8 = byte[]
    ico.if_eqz(8, "ico_next")
    ico.array_length(9, 8)
    ico.if_lez(9, "ico_next")

    ico.const_4(9, 2)  # Base64.NO_WRAP = 2
    ico.invoke_static(db.m(T_B64, "encodeToString", T_STR, [T_BA, "I"]), 8, 9)
    ico.move_result_object(8)  # v8 = b64
    ico.if_eqz(8, "ico_next")

    # println(pkg + "|" + b64)
    ico.new_instance(9, db.t(T_SB))
    ico.invoke_direct(db.m(T_SB, "<init>", "V", []), 9)
    ico.invoke_virtual(db.m(T_SB, "append", T_SB, [T_STR]), 9, 7)
    ico.const_16(10, ord("|"))
    ico.invoke_virtual(db.m(T_SB, "append", T_SB, ["C"]), 9, 10)
    ico.invoke_virtual(db.m(T_SB, "append", T_SB, [T_STR]), 9, 8)
    ico.invoke_virtual(db.m(T_SB, "toString", T_STR, []), 9)
    ico.move_result_object(9)
    ico.invoke_virtual(db.m(T_PS, "println", "V", [T_STR]), 0, 9)
    ico.label("try_ico_e")
    ico.goto_16("ico_next")
    ico.label("catch_ico")
    ico.add_try("try_ico_s", "try_ico_e", db.t(T_THR), "catch_ico")

    ico.label("ico_next")
    ico.add_int_lit8(6, 6, 1)
    ico.goto_16("ico_loop")

    ico.label("ico_end")
    ico.invoke_virtual(db.m(T_BM, "recycle", "V", []), 1)
    ico.return_void()

    ico_code_item = ico.build_code_item()

    # ---------- Method 2: public static void main(String[] args) ----------
    asm = CodeAsm(reg_count=13, ins_size=1, outs_size=3)

    asm.label("try_looper_s")
    asm.invoke_static(db.m(T_LOOP, "prepareMainLooper", "V", []))
    asm.label("try_looper_e")
    asm.goto_16("after_looper")
    asm.label("catch_looper")
    asm.add_try("try_looper_s", "try_looper_e", db.t(T_THR), "catch_looper")

    asm.label("after_looper")

    asm.label("try_main_s")
    asm.const_string(9, db.s("android.app.ActivityThread"))
    asm.invoke_static(db.m(T_CLS, "forName", T_CLS, [T_STR]), 9)
    asm.move_result_object(9)

    asm.const_4(10, 0)
    asm.new_array(10, 10, db.t(T_CLSA))
    asm.const_4(11, 0)
    asm.new_array(11, 11, db.t(T_OBJA))

    asm.const_string(0, db.s("systemMain"))
    asm.invoke_virtual(db.m(T_CLS, "getMethod", T_MTH, [T_STR, T_CLSA]), 9, 0, 10)
    asm.move_result_object(0)
    asm.const_4(1, 0)
    asm.invoke_virtual(db.m(T_MTH, "invoke", T_OBJ, [T_OBJ, T_OBJA]), 0, 1, 11)
    asm.move_result_object(1)

    asm.const_string(0, db.s("getSystemContext"))
    asm.invoke_virtual(db.m(T_CLS, "getMethod", T_MTH, [T_STR, T_CLSA]), 9, 0, 10)
    asm.move_result_object(0)
    asm.invoke_virtual(db.m(T_MTH, "invoke", T_OBJ, [T_OBJ, T_OBJA]), 0, 1, 11)
    asm.move_result_object(0)
    asm.check_cast(0, db.t(T_CTX))

    asm.invoke_virtual(db.m(T_CTX, "getPackageManager", T_PM, []), 0)
    asm.move_result_object(0)  # v0 = pm

    # Branch: if (args != null && args.length >= 2 && "icons".equals(args[0])) { dumpIcons(pm, args); goto loop_end; }
    asm.if_eqz(12, "do_labels")
    asm.array_length(1, 12)
    asm.const_4(2, 2)
    asm.if_lt(1, 2, "do_labels")
    asm.const_4(1, 0)
    asm.aget_object(1, 12, 1)  # v1 = args[0]
    asm.const_string(2, db.s("icons"))
    asm.invoke_virtual(db.m(T_STR, "equals", "Z", [T_OBJ]), 2, 1)
    asm.move_result(1)
    asm.if_eqz(1, "do_labels")
    asm.invoke_static(db.m(T_SELF, "dumpIcons", "V", [T_PM, T_STRA]), 0, 12)
    asm.goto_16("loop_end")

    asm.label("do_labels")
    asm.const_4(1, 0)
    asm.invoke_virtual(db.m(T_PM, "getInstalledApplications", T_LIST, ["I"]), 0, 1)
    asm.move_result_object(1)

    asm.invoke_interface(db.m(T_LIST, "size", "I", []), 1)
    asm.move_result(2)

    asm.sget_object(4, db.f(T_SYS, T_PS, "out"))
    asm.const_4(3, 0)

    asm.label("loop_cond")
    asm.if_ge(3, 2, "loop_end")

    asm.invoke_interface(db.m(T_LIST, "get", T_OBJ, ["I"]), 1, 3)
    asm.move_result_object(5)
    asm.check_cast(5, db.t(T_AI))

    asm.iget_object(6, 5, db.f(T_PII, T_STR, "packageName"))
    asm.if_eqz(6, "loop_next")

    asm.iget(7, 5, db.f(T_AI, "I", "flags"))
    asm.and_int_lit8(7, 7, 1)

    asm.move_object(8, 6)

    asm.label("try_lbl_s")
    asm.invoke_virtual(db.m(T_PII, "loadLabel", T_CS, [T_PM]), 5, 0)
    asm.move_result_object(9)
    asm.if_eqz(9, "after_lbl")
    asm.invoke_interface(db.m(T_CS, "toString", T_STR, []), 9)
    asm.move_result_object(9)
    asm.if_eqz(9, "after_lbl")
    asm.invoke_virtual(db.m(T_STR, "length", "I", []), 9)
    asm.move_result(10)
    asm.if_lez(10, "after_lbl")

    asm.const_16(11, ord(" "))
    for ch in (ord("\n"), ord("\r"), ord("\t"), ord(";"), ord("|")):
        asm.const_16(10, ch)
        asm.invoke_virtual(db.m(T_STR, "replace", T_STR, ["C", "C"]), 9, 10, 11)
        asm.move_result_object(9)
    asm.move_object(8, 9)
    asm.label("try_lbl_e")
    asm.goto_16("after_lbl")
    asm.label("catch_lbl")
    asm.add_try("try_lbl_s", "try_lbl_e", db.t(T_THR), "catch_lbl")

    asm.label("after_lbl")
    asm.new_instance(9, db.t(T_SB))
    asm.invoke_direct(db.m(T_SB, "<init>", "V", []), 9)
    asm.invoke_virtual(db.m(T_SB, "append", T_SB, ["I"]), 9, 7)
    asm.const_16(10, ord("|"))
    asm.invoke_virtual(db.m(T_SB, "append", T_SB, ["C"]), 9, 10)
    asm.invoke_virtual(db.m(T_SB, "append", T_SB, [T_STR]), 9, 6)
    asm.invoke_virtual(db.m(T_SB, "append", T_SB, ["C"]), 9, 10)
    asm.invoke_virtual(db.m(T_SB, "append", T_SB, [T_STR]), 9, 8)
    asm.invoke_virtual(db.m(T_SB, "toString", T_STR, []), 9)
    asm.move_result_object(9)
    asm.invoke_virtual(db.m(T_PS, "println", "V", [T_STR]), 4, 9)

    asm.label("loop_next")
    asm.add_int_lit8(3, 3, 1)
    asm.goto_16("loop_cond")

    asm.label("loop_end")
    asm.label("try_main_e")
    asm.goto_16("do_exit")
    asm.label("catch_main")
    asm.add_try("try_main_s", "try_lbl_s", db.t(T_THR), "catch_main")
    asm.add_try("try_lbl_e", "try_main_e", db.t(T_THR), "catch_main")

    asm.label("do_exit")
    asm.const_4(0, 0)
    asm.invoke_static(db.m(T_SYS, "exit", "V", ["I"]), 0)
    asm.return_void()

    main_code_item = asm.build_code_item()

    # ---------- Assemble DEX v035 ----------
    header_size = 0x70
    str_ids_off = header_size
    typ_ids_off = str_ids_off + 4 * len(db.str_list)
    pro_ids_off = typ_ids_off + 4 * len(db.type_list)
    fld_ids_off = pro_ids_off + 12 * len(db.proto_list)
    mth_ids_off = fld_ids_off + 8 * len(db.field_list)
    cls_def_off = mth_ids_off + 8 * len(db.method_list)
    data_off = cls_def_off + 32

    data = bytearray()

    def cur_off() -> int:
        return data_off + len(data)

    def align4():
        rem = len(data) & 3
        if rem:
            data.extend(b"\x00" * (4 - rem))

    # 1. type_lists
    align4()
    type_list_sec_off = cur_off()
    tl_sorted = sorted(db.type_lists, key=lambda ps: tuple(db.t(p) for p in ps))
    tl_offsets = {}
    for ps in tl_sorted:
        align4()
        tl_offsets[ps] = cur_off()
        data.extend(struct.pack("<I", len(ps)))
        for p in ps:
            data.extend(struct.pack("<H", db.t(p)))

    # 2. code_items (2 items, each 4-byte aligned)
    align4()
    code_sec_off = cur_off()
    ico_code_off = cur_off()
    data.extend(ico_code_item)
    align4()
    main_code_off = cur_off()
    data.extend(main_code_item)

    # 3. string_data_items
    str_data_sec_off = cur_off()
    str_offsets = []
    for s in db.str_list:
        str_offsets.append(cur_off())
        data.extend(mutf8(s))

    # 4. class_data_item (2 direct methods sorted strictly by method_idx!)
    cls_data_sec_off = cur_off()
    direct_methods = sorted([
        (db.m(T_SELF, "dumpIcons", "V", [T_PM, T_STRA]), 0x000A, ico_code_off),   # ACC_PRIVATE | ACC_STATIC
        (db.m(T_SELF, "main", "V", [T_STRA]),            0x0009, main_code_off),  # ACC_PUBLIC | ACC_STATIC
    ], key=lambda x: x[0])
    cls_data = bytearray(uleb128(0) + uleb128(0) + uleb128(len(direct_methods)) + uleb128(0))
    prev_mid = 0
    for mid, acc, coff in direct_methods:
        cls_data.extend(uleb128(mid - prev_mid))
        cls_data.extend(uleb128(acc))
        cls_data.extend(uleb128(coff))
        prev_mid = mid
    data.extend(cls_data)

    # 5. map_list (strictly ascending offsets)
    align4()
    map_off = cur_off()
    map_items = [
        (0x0000, 1, 0),
        (0x0001, len(db.str_list), str_ids_off),
        (0x0002, len(db.type_list), typ_ids_off),
        (0x0003, len(db.proto_list), pro_ids_off),
        (0x0004, len(db.field_list), fld_ids_off),
        (0x0005, len(db.method_list), mth_ids_off),
        (0x0006, 1, cls_def_off),
        (0x1001, len(tl_sorted), type_list_sec_off),
        (0x2001, 2, code_sec_off),
        (0x2002, len(db.str_list), str_data_sec_off),
        (0x2000, 1, cls_data_sec_off),
        (0x1000, 1, map_off),
    ]
    map_items.sort(key=lambda x: x[2])
    data.extend(struct.pack("<I", len(map_items)))
    for mtype, msize, moff in map_items:
        data.extend(struct.pack("<HHII", mtype, 0, msize, moff))

    str_ids = b"".join(struct.pack("<I", o) for o in str_offsets)
    typ_ids = b"".join(struct.pack("<I", db.s(t)) for t in db.type_list)
    pro_ids = b"".join(
        struct.pack("<III", db.s(sh), db.t(ret), tl_offsets[ps] if ps else 0)
        for sh, ret, ps in db.proto_list
    )
    fld_ids = b"".join(
        struct.pack("<HHI", db.t(c), db.t(ft), db.s(nm))
        for c, ft, nm in db.field_list
    )
    mth_ids = b"".join(
        struct.pack("<HHI", db.t(c), db.proto_idx[(db.shorty_char(ret) + "".join(db.shorty_char(p) for p in ps), ret, ps)], db.s(nm))
        for c, nm, ret, ps in db.method_list
    )
    cls_defs = struct.pack(
        "<IIIIIIII",
        db.t(T_SELF),
        0x0001,
        db.t(T_OBJ),
        0,
        0xFFFFFFFF,
        0,
        cls_data_sec_off,
        0,
    )

    data_size = len(data)
    file_size = data_off + data_size

    body_after_sha1 = struct.pack(
        "<IIIIIIIIIIIIIIIIIIII",
        file_size,
        header_size,
        0x12345678,
        0, 0,
        map_off,
        len(db.str_list), str_ids_off,
        len(db.type_list), typ_ids_off,
        len(db.proto_list), pro_ids_off,
        len(db.field_list), fld_ids_off,
        len(db.method_list), mth_ids_off,
        1, cls_def_off,
        data_size, data_off,
    ) + str_ids + typ_ids + pro_ids + fld_ids + mth_ids + cls_defs + bytes(data)

    sha1 = hashlib.sha1(body_after_sha1).digest()
    for_adler = sha1 + body_after_sha1
    checksum = zlib.adler32(for_adler) & 0xFFFFFFFF
    dex = b"dex\n035\x00" + struct.pack("<I", checksum) + for_adler
    assert len(dex) == file_size
    return dex


if __name__ == "__main__":
    dex = build_applabels_dex()
    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    with open(OUT_PATH, "wb") as fp:
        fp.write(dex)
    print(f"Generated {OUT_PATH} ({len(dex)} bytes, sha256={hashlib.sha256(dex).hexdigest()[:16]})")
