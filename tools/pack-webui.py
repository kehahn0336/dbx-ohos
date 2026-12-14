#!/usr/bin/env python3
"""把 dbx 前端 dist/ 打包成 ArkTS 侧 zlib.decompressFile 能直接解开的 zip。

约定（与 entry/src/main/ets/common/backend.ets 严格对齐）：
  - zip 的**根**直接是 index.html / assets/ ...（不含 dist 这一层目录名），
    因为 ensureWebAssets() 会把 zip 解到 filesDir/dbx-webui/<WEB_VERSION>/，
    然后拿 <webDir>/index.html 当就绪标志，并把 webDir 作为 DBX_STATIC_DIR。
  - 因此 zip 内不得出现 dist 前缀，否则会变成 <webDir>/dist/index.html，就绪
    判断永远失败。

用法：
  python3 tools/pack-webui.py <distDir> <outZip>
"""
import hashlib
import os
import sys
import zipfile


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    dist, out = sys.argv[1], sys.argv[2]

    if not os.path.isfile(os.path.join(dist, "index.html")):
        print(f"【失败】{dist}/index.html 不存在 —— 这不是一个可用的前端产物目录")
        return 1

    # 必须用相对路径拼 arcname：本机 shell 的 getcwd 是坏的，chdir 不可用。
    entries = []
    for root, _dirs, files in os.walk(dist):
        for name in files:
            full = os.path.join(root, name)
            rel = os.path.relpath(full, dist).replace(os.sep, "/")
            entries.append((full, rel))
    entries.sort(key=lambda x: x[1])

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for full, rel in entries:
            zf.write(full, rel)

    size = os.path.getsize(out)
    digest = hashlib.sha256()
    with open(out, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)

    print(f"打包完成: {out}")
    print(f"  条目数 : {len(entries)}")
    print(f"  体积   : {size/1048576:.2f} MB")
    print(f"  sha256 : {digest.hexdigest()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
