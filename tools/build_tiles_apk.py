#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
tools/build_tiles_apk.py —— 使用标准 Android SDK 34 工具链构建并签名无桌面图标伴生壳 APK。

产物：
  app/bypass_tiles.apk（~20-35 KB，minSdk=24，targetSdk=34，APK v1+v2+v3 签名）

密钥：
  使用固定持久证书 tools/tiles_release.jks（首次自动生成，后续版本沿用），
  保证模块升级时 pm install -r 覆盖更新伴生壳不丢失控制中心磁贴排版。
"""

import glob
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP_SRC = os.path.join(ROOT, "tiles_app")
OUT_APK = os.path.join(ROOT, "app", "bypass_tiles.apk")
KEYSTORE = os.path.join(ROOT, "tools", "tiles_release.jks")
KEY_ALIAS = "bypass_tiles"
KEY_PASS = "bypass_tiles_2026"


def find_sdk():
    candidates = [
        os.environ.get("ANDROID_SDK_ROOT", ""),
        os.environ.get("ANDROID_HOME", ""),
        r"C:\Y\opclaw\android-sdk",
        os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk"),
    ]
    for sdk in candidates:
        if not sdk or not os.path.isdir(sdk):
            continue
        bt_dirs = sorted(glob.glob(os.path.join(sdk, "build-tools", "*")), reverse=True)
        plat_dirs = sorted(glob.glob(os.path.join(sdk, "platforms", "android-*")), reverse=True)
        for bt in bt_dirs:
            aapt2 = os.path.join(bt, "aapt2.exe" if os.name == "nt" else "aapt2")
            d8_jar = os.path.join(bt, "lib", "d8.jar")
            apksigner_jar = os.path.join(bt, "lib", "apksigner.jar")
            zipalign = os.path.join(bt, "zipalign.exe" if os.name == "nt" else "zipalign")
            if os.path.isfile(aapt2) and os.path.isfile(d8_jar) and os.path.isfile(apksigner_jar):
                for pd in plat_dirs:
                    ajar = os.path.join(pd, "android.jar")
                    if os.path.isfile(ajar):
                        return {
                            "aapt2": aapt2,
                            "d8_jar": d8_jar,
                            "apksigner_jar": apksigner_jar,
                            "zipalign": zipalign if os.path.isfile(zipalign) else None,
                            "android_jar": ajar,
                        }
    raise RuntimeError("未找到 Android SDK（需 aapt2, d8.jar, apksigner.jar, android.jar）")


def run(cmd, cwd=None):
    print("+", " ".join(cmd))
    res = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    raw = res.stdout or b""
    try:
        out = raw.decode("utf-8")
    except UnicodeDecodeError:
        out = raw.decode("gbk", errors="replace")
    if res.returncode != 0:
        print(out, file=sys.stderr)
        raise RuntimeError(f"命令失败 (rc={res.returncode}): {' '.join(cmd)}")
    if out.strip():
        print(out.strip())


def ensure_keystore():
    if os.path.isfile(KEYSTORE):
        return
    os.makedirs(os.path.dirname(KEYSTORE), exist_ok=True)
    run([
        "keytool", "-genkeypair", "-v",
        "-keystore", KEYSTORE,
        "-storepass", KEY_PASS,
        "-keypass", KEY_PASS,
        "-alias", KEY_ALIAS,
        "-keyalg", "RSA",
        "-keysize", "2048",
        "-validity", "10000",
        "-dname", "CN=BypassTiles, OU=BypassCharger, O=QiZhiYi, L=CN, S=CN, C=CN",
    ])


def main():
    tools = find_sdk()
    ensure_keystore()

    with tempfile.TemporaryDirectory(prefix="bypass_tiles_build_") as tmp:
        res_zip = os.path.join(tmp, "res.zip")
        gen_dir = os.path.join(tmp, "gen")
        cls_dir = os.path.join(tmp, "classes")
        dex_dir = os.path.join(tmp, "dex")
        raw_apk = os.path.join(tmp, "raw.apk")
        aligned_apk = os.path.join(tmp, "aligned.apk")
        signed_apk = os.path.join(tmp, "signed.apk")
        os.makedirs(gen_dir, exist_ok=True)
        os.makedirs(cls_dir, exist_ok=True)
        os.makedirs(dex_dir, exist_ok=True)

        # 1. 编译资源
        run([
            tools["aapt2"], "compile",
            "--dir", os.path.join(APP_SRC, "res"),
            "-o", res_zip,
        ])

        # 2. 链接 Manifest 与资源，生成 R.java 与基础 APK
        run([
            tools["aapt2"], "link",
            "-o", raw_apk,
            "-I", tools["android_jar"],
            "--manifest", os.path.join(APP_SRC, "AndroidManifest.xml"),
            "--java", gen_dir,
            "--min-sdk-version", "24",
            "--target-sdk-version", "34",
            "--version-code", "3",
            "--version-name", "1.0.2",
            res_zip,
        ])

        # 3. 编译 Java 源码（含 R.java）
        java_files = []
        for root_dir in (os.path.join(APP_SRC, "src"), gen_dir):
            for dirpath, _, filenames in os.walk(root_dir):
                for fn in filenames:
                    if fn.endswith(".java"):
                        java_files.append(os.path.join(dirpath, fn))
        java_files.sort()
        run([
            "javac",
            "--release", "8",
            "-encoding", "UTF-8",
            "-classpath", tools["android_jar"],
            "-d", cls_dir,
        ] + java_files)

        # 4. 转换为 classes.dex（min-api 24，release 模式精简）
        class_files = []
        for dirpath, _, filenames in os.walk(cls_dir):
            for fn in filenames:
                if fn.endswith(".class"):
                    class_files.append(os.path.join(dirpath, fn))
        class_files.sort()
        run([
            "java", "-cp", tools["d8_jar"], "com.android.tools.r8.D8",
            "--release",
            "--min-api", "24",
            "--lib", tools["android_jar"],
            "--output", dex_dir,
        ] + class_files)

        dex_path = os.path.join(dex_dir, "classes.dex")
        if not os.path.isfile(dex_path):
            raise RuntimeError("d8 未生成 classes.dex")

        # 5. 将 classes.dex 写入 APK（保持 resources.arsc 非压缩以满足 Android 11+ targetSdk>=30 要求）
        with zipfile.ZipFile(raw_apk, "a", zipfile.ZIP_DEFLATED) as zf:
            zf.write(dex_path, "classes.dex")

        # 6. 4 字节对齐（zipalign）
        if tools["zipalign"]:
            run([tools["zipalign"], "-f", "-p", "4", raw_apk, aligned_apk])
        else:
            shutil.copyfile(raw_apk, aligned_apk)

        # 7. APK Signature Scheme v1 + v2 + v3 签名并验签
        run([
            "java", "-jar", tools["apksigner_jar"], "sign",
            "--ks", KEYSTORE,
            "--ks-key-alias", KEY_ALIAS,
            "--ks-pass", f"pass:{KEY_PASS}",
            "--key-pass", f"pass:{KEY_PASS}",
            "--v1-signing-enabled", "true",
            "--v2-signing-enabled", "true",
            "--v3-signing-enabled", "true",
            "--out", signed_apk,
            aligned_apk,
        ])
        run([
            "java", "-jar", tools["apksigner_jar"], "verify",
            "--verbose", signed_apk,
        ])

        os.makedirs(os.path.dirname(OUT_APK), exist_ok=True)
        shutil.copyfile(signed_apk, OUT_APK)

    with open(OUT_APK, "rb") as f:
        sha = hashlib.sha256(f.read()).hexdigest()[:16]
    print(f"构建成功: {OUT_APK} ({os.path.getsize(OUT_APK)} 字节, sha256={sha})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
