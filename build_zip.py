#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
打包自动旁路供电模块为 Magisk / KernelSU / APatch 可安装的 zip。

用法:
    python build_zip.py

输出:
    dist/bypass-charger-<版本>.zip

安全与质量保障:
  - zip 内一律使用正斜杠与 Unix 权限位（脚本 0755，普通文件 0644）
  - 自动拦截含 CRLF (\\r\\n) 的文本文件，杜绝 Android mksh 语法报错
  - 版本号字符白名单消毒，防止路径穿越溢出 dist/
"""

import os
import re
import sys
import zipfile

BASE = os.path.dirname(os.path.abspath(__file__))

# (zip 内路径, 仓库内相对路径, Unix 权限)
FILES = [
    ("META-INF/com/google/android/update-binary",  "META-INF/com/google/android/update-binary",  0o755),
    ("META-INF/com/google/android/updater-script", "META-INF/com/google/android/updater-script", 0o644),
    ("module.prop",        "module.prop",        0o644),
    ("customize.sh",       "customize.sh",       0o755),
    ("service.sh",         "service.sh",         0o755),
    ("supervise.sh",       "supervise.sh",       0o755),
    ("bypassd.sh",         "bypassd.sh",         0o755),
    ("webui.sh",           "webui.sh",           0o755),
    ("tile_bridge.sh",     "tile_bridge.sh",     0o755),
    ("uninstall.sh",       "uninstall.sh",       0o755),
    ("lib/common.sh",      "lib/common.sh",      0o644),
    ("lib/applabels.dex",  "lib/applabels.dex",  0o444),
    ("app/bypass_tiles.apk", "app/bypass_tiles.apk", 0o644),
    ("webroot/index.html", "webroot/index.html", 0o644),
]


def read_prop(key, default=""):
    path = os.path.join(BASE, "module.prop")
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith(key + "="):
                    return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return default


def is_beta_release(version, name):
    return bool(re.search(r"(?:beta|alpha|rc|test)", version, re.IGNORECASE)) or ("测试版" in name)


def safe_version(v):
    v = re.sub(r"[^A-Za-z0-9._-]", "_", v).strip(".")
    return v or "dev"


def main():
    raw_ver = read_prop("version", "dev")
    mod_name = read_prop("name", "")
    version = safe_version(raw_ver)
    beta = is_beta_release(raw_ver, mod_name)
    dist = os.path.join(BASE, "dist")
    os.makedirs(dist, exist_ok=True)
    prefix = "测试版-" if beta else ""
    out = os.path.join(dist, "%sbypass-charger-%s.zip" % (prefix, version))

    entries = []
    for arc, rel, perm in FILES:
        src = os.path.join(BASE, rel.replace("/", os.sep))
        if not os.path.isfile(src):
            print("缺少必要文件: %s" % rel, file=sys.stderr)
            return 1
        with open(src, "rb") as f:
            data = f.read()
        if arc.endswith(".dex"):
            if not data.startswith(b"dex\n035\x00"):
                print("错误: 非法 DEX 文件头: %s" % rel, file=sys.stderr)
                return 1
        elif arc.endswith(".apk"):
            if not data.startswith(b"PK\x03\x04"):
                print("错误: 非法 APK 文件头: %s" % rel, file=sys.stderr)
                return 1
        elif b"\r" in data:
            print("错误: 文件包含 CR (\\r) 换行符，Android mksh 将报错: %s" % rel, file=sys.stderr)
            return 1
        entries.append((arc, perm, data))

    if os.path.exists(out):
        os.remove(out)

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for arc, perm, data in entries:
            zi = zipfile.ZipInfo(arc)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = perm << 16
            zi.create_system = 3  # Unix
            z.writestr(zi, data)

    print("打包完成: %s (%d 字节)" % (os.path.basename(out), os.path.getsize(out)))
    for arc, perm, data in entries:
        print("  %04o  %-46s %7d" % (perm, arc, len(data)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
