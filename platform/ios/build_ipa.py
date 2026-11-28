#!/usr/bin/env python3
"""Builds an unsigned arm64 iOS .ipa for Super3DX+ (run on macOS with Xcode Command Line Tools).

    python platform/ios/build_ipa.py --out Super3DXPlus-iOS.ipa [--pkg com.wmmt.port --label "Super3DX+"] [--embed <data folder>]

Requires:
  - macOS with Xcode (xcrun --sdk iphoneos clang)
  - Generated sources (python build.py gensrc <arcade folder>)
Produces an unsigned .ipa ready to sideload from Windows using Sideloadly or AltStore.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MIN_IOS = "13.0"
C_SRCS = (
    "platform/sdl2/bgm.c src/app.c src/render.c src/hud.c src/car.c src/collide.c src/sound.c src/anm.c "
    "src/menu.c src/bind.c src/lights.c src/spark.c src/haptic.c src/ffb.c src/net.c src/vs_host.c src/nat.c src/title.c src/phys/rc_runtime.c"
).split()
FRAMEWORKS = (
    "UIKit Foundation QuartzCore OpenGLES AudioToolbox AVFoundation CoreMotion CoreMedia GameController"
).split()


def say(*a):
    print(*a, flush=True)


def run(cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], cwd=kw.pop("cwd", ROOT), **kw)
    if r.returncode:
        raise SystemExit("build command failed (exit %d): %s" % (r.returncode, " ".join(str(c) for c in cmd[:4])))


def xcrun(*args):
    return subprocess.check_output(["xcrun"] + list(args), text=True).strip()


def build(out_ipa, pkg=None, label=None, embed=None, work=None):
    for f in ("src/phys/phys_rc.c", "src/phys/rc_addr.h", "src/cardb.h"):
        if not os.path.isfile(os.path.join(ROOT, f)):
            raise SystemExit("missing %s: run `python build.py gensrc <arcade folder>` first" % f)

    sdk_path = xcrun("--sdk", "iphoneos", "--show-sdk-path")
    clang = xcrun("--sdk", "iphoneos", "--find", "clang")
    base_flags = [
        clang, "-arch", "arm64", "-isysroot", sdk_path,
        f"-miphoneos-version-min={MIN_IOS}", "-O2", "-DRC_FPT=double", "-DWMMT_IOS",
    ]

    work = work or os.path.join(ROOT, "build", "ios")
    app_dir = os.path.join(work, "Payload", "Super3DXPlus.app")
    obj_dir = os.path.join(work, "obj")
    shutil.rmtree(os.path.join(work, "Payload"), ignore_errors=True)
    os.makedirs(app_dir, exist_ok=True)
    os.makedirs(obj_dir, exist_ok=True)

    phys_o = os.path.join(obj_dir, "phys_rc.o")
    if not os.path.exists(phys_o) or os.path.getmtime(os.path.join(ROOT, "src/phys/phys_rc.c")) > os.path.getmtime(phys_o):
        say("compiling arcade physics...")
        run(base_flags + ["-ffp-contract=off", "-w", "-Isrc/phys", "-c", "src/phys/phys_rc.c", "-o", phys_o])

    objs = [phys_o]
    inc = ["-Isrc", "-Iplatform/ios", "-Iplatform/sdl2", "-Ithird_party/stb"]

    say("compiling C sources...")
    for src in C_SRCS:
        obj = os.path.join(obj_dir, os.path.basename(src) + ".o")
        run(base_flags + ["-std=gnu99", "-Wall", "-Wno-unused-function"] + inc + ["-c", src, "-o", obj])
        objs.append(obj)

    say("compiling Objective-C frontend...")
    ios_o = os.path.join(obj_dir, "main_ios.o")
    run(base_flags + ["-fobjc-arc", "-Wall"] + inc + ["-c", "platform/ios/main_ios.m", "-o", ios_o])
    objs.append(ios_o)

    say("linking Super3DXPlus...")
    exe = os.path.join(app_dir, "Super3DXPlus")
    fw_flags = []
    for fw in FRAMEWORKS:
        fw_flags += ["-framework", fw]
    run(base_flags + ["-fobjc-arc"] + objs + ["-o", exe] + fw_flags + ["-lz", "-lm"])

    plist_src = os.path.join(ROOT, "platform", "ios", "Info.plist")
    plist_text = open(plist_src, encoding="utf-8").read()
    if pkg:
        plist_text = plist_text.replace("<string>com.wmmt.port</string>", f"<string>{pkg}</string>")
    if label:
        plist_text = re.sub(
            r"(<key>CFBundleDisplayName</key>\s*<string>)[^<]*(</string>)",
            rf"\g<1>{label}\g<2>",
            plist_text,
        )
    open(os.path.join(app_dir, "Info.plist"), "w", encoding="utf-8").write(plist_text)

    icon = os.path.join(ROOT, "data", "icon", "Icon-76@2x.png")
    if not os.path.isfile(icon):
        os.makedirs(os.path.dirname(icon), exist_ok=True)
        run([sys.executable, os.path.join(ROOT, "tools", "dev", "placeholder_icon.py"), icon])
    shutil.copy(icon, os.path.join(app_dir, "AppIcon.png"))

    if embed:
        say("embedding game data (%s)..." % embed)
        dest_data = os.path.join(app_dir, "data")
        shutil.copytree(embed, dest_data, ignore=shutil.ignore_patterns("save", "save-run", "*.wmv", "*.log", "*.part"))

    os.makedirs(os.path.dirname(os.path.abspath(out_ipa)), exist_ok=True)
    say("packaging %s..." % out_ipa)
    payload_root = os.path.join(work, "Payload")
    with zipfile.ZipFile(out_ipa, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for dp, _, fn in os.walk(payload_root):
            for f in fn:
                full = os.path.join(dp, f)
                arc = os.path.relpath(full, work).replace(os.sep, "/")
                z.write(full, arc)

    say("built %s (%.1f MB)" % (out_ipa, os.path.getsize(out_ipa) / 1e6))
    return out_ipa


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default="Super3DXPlus-iOS.ipa", help="output .ipa path")
    ap.add_argument("--pkg", help="override CFBundleIdentifier (default: com.wmmt.port)")
    ap.add_argument("--label", help="override CFBundleDisplayName (default: Super3DX+)")
    ap.add_argument("--embed", help="optional converted data folder to embed inside the .ipa")
    a = ap.parse_args()
    build(a.out, a.pkg, a.label, a.embed)


if __name__ == "__main__":
    main()
