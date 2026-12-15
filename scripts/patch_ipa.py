#!/usr/bin/env python3
"""
patch_ipa.py - Windows 零依赖 IPA 权限补全工具

功能：
  自动解压砸壳 IPA 中的 Payload/*.app/Info.plist（原生支持 Apple 二进制 plist），
  添加 NSMotionUsageDescription 运动权限声明，并重新打包为 *_patched.ipa。
  （在 Windows 上切勿用记事本直接改 Info.plist，会导致二进制 plist 损坏！）

用法：
  python scripts/patch_ipa.py "你的音乐App砸壳包.ipa"
"""

import os
import plistlib
import sys
import zipfile


DEFAULT_MOTION_DESC = "用于通过 AirPods 头部动作识别实现点头切下一首功能"


def find_app_info_plist(zf: zipfile.ZipFile) -> str:
    """定位 Payload/<AppName>.app/Info.plist（排除 PlugIns/Frameworks 里的 Info.plist）"""
    candidates = []
    for name in zf.namelist():
        parts = name.split("/")
        if (
            len(parts) == 3
            and parts[0] == "Payload"
            and parts[1].endswith(".app")
            and parts[2] == "Info.plist"
        ):
            candidates.append(name)

    if not candidates:
        raise FileNotFoundError("未在 IPA 中找到 Payload/*.app/Info.plist，请确认这是一个有效的 iOS IPA 文件。")
    return candidates[0]


def patch_ipa(input_path: str, output_path: str, description: str) -> None:
    if not os.path.isfile(input_path):
        raise FileNotFoundError(f"找不到输入文件: {input_path}")

    with zipfile.ZipFile(input_path, "r") as zin:
        plist_entry = find_app_info_plist(zin)
        print(f"[*] 找到主程序配置文件: {plist_entry}")

        raw_plist = zin.read(plist_entry)
        plist_data = plistlib.loads(raw_plist)

        existing = plist_data.get("NSMotionUsageDescription")
        if existing:
            print(f"[!] Info.plist 中已存在 NSMotionUsageDescription: {existing}")
            print("[*] 保留原值（如需覆盖请手动修改脚本）。")
            new_plist_bytes = raw_plist
        else:
            plist_data["NSMotionUsageDescription"] = description
            # 保持与 iOS 一致的 binary plist 格式
            new_plist_bytes = plistlib.dumps(plist_data, fmt=plistlib.FMT_BINARY)
            print(f"[+] 已添加 NSMotionUsageDescription = \"{description}\"")

        print(f"[*] 正在重新打包 IPA（文件较大时可能需要 10~30 秒）...")
        with zipfile.ZipFile(output_path, "w", compression=zipfile.ZIP_DEFLATED) as zout:
            for item in zin.infolist():
                if item.filename == plist_entry:
                    zout.writestr(item, new_plist_bytes)
                else:
                    # 保留原有权限位与压缩属性
                    zout.writestr(item, zin.read(item.filename))

    print(f"[OK] 完成！输出文件: {output_path}")
    print("[下一步] 打开 Sideloadly，拖入此 *_patched.ipa，并在 Advanced Options -> Inject dylibs 中选择 HeadNodNext.dylib。")


def main() -> None:
    if len(sys.argv) < 2:
        print("用法: python scripts/patch_ipa.py <原版砸壳IPA路径> [输出IPA路径]")
        sys.exit(1)

    input_ipa = sys.argv[1]
    if len(sys.argv) >= 3:
        output_ipa = sys.argv[2]
    else:
        base, ext = os.path.splitext(input_ipa)
        output_ipa = f"{base}_patched{ext or '.ipa'}"

    try:
        patch_ipa(input_ipa, output_ipa, DEFAULT_MOTION_DESC)
    except Exception as exc:
        print(f"[ERROR] 处理失败: {exc}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
