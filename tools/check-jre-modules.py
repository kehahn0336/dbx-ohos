#!/usr/bin/env python3
"""校验内嵌 JRE 的模块是否覆盖全部 agent jar 的真实依赖。

背景（2026-11-07）：
    精简 JRE 的模块表是**手写**的，当初只用 `java -version` + H2 驱动验证过，
    结果 H2 只吃 `java.sql`，看上去"够用"。但达梦驱动在 `DmDriver.getMajorVersion`
    → `Configuration.<clinit>` 里要 `java.beans.IntrospectionException`（属
    `java.desktop`），`<clinit>` 抛错后该类进入永久错误态，之后每次调用都直接
    `NoClassDefFoundError`，在开 socket 之前就失败 —— 表现为"连不上 + 零 TCP +
    卡满 30 秒超时"，把问题伪装成了网络/驱动故障。

    手动补模块治不了根：36 个驱动累计缺 14 个模块，达梦只是第一个撞上的。

本脚本的作用：
    把"该带哪些模块"从**人脑记忆**变成**可执行校验**。它用 JDK 自带的 `jdeps`
    从字节码反推每个 jar 需要的模块，再和 JRE 实际提供的模块求差集。
    差集非空 → 退出码 1，打包链路应当直接失败。

用法：
    # 1) 校验某个 JRE 是否覆盖 jar 依赖（CI / 打包前置）
    python3 tools/check-jre-modules.py --jars spike/offline-agents/jars --jre .cache/ohos-jre/jre

    # 2) 只算"应该带哪些模块"（喂给 jlink）
    python3 tools/check-jre-modules.py --jars spike/offline-agents/jars --emit-modules

    # 3) 校验 jmods 目录（还没 jlink 时）
    python3 tools/check-jre-modules.py --jars <dir> --jmods "$JDK/libexec/jmods"

    # 4) 额外探针：确认几个历史上踩过坑的类确实存在
    python3 tools/check-jre-modules.py --jars <dir> --jre <jre> --probe

退出码：0 = 覆盖完整；1 = 有缺口 / 用法错误；2 = 工具缺失。
"""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import subprocess
import sys

# 上游官方发布的 JRE 里的模块集，作为「基线」逐项纳入校验。
#
# 来源（可复核）：
#   https://github.com/t8y2/dbx/releases/download/agents-v0.2.112/dbx-jre-21-linux-aarch64.tar.zst
#   取包内 dbx-jre/release 的 MODULES="..."（JAVA_VERSION=21.0.12.1）
#
# 为什么必须单独维护这份基线，而不是只信 jdeps：
#   jdk.charsets 由 ServiceLoader 加载、jdk.crypto.ec 由 TLS 反射加载，
#   **两者都不会出现在任何 jar 的静态引用里**，jdeps 永远看不见。
#   但中文数据库（GBK/GB18030）和 SSL 连接一旦用到就直接炸。
#   上游这份是产品级验证过的，照抄它的下限比自己推演可靠。
UPSTREAM_BASELINE = {
    "java.base", "java.compiler", "java.datatransfer", "java.xml", "java.prefs",
    "java.desktop", "java.logging", "java.management", "java.security.sasl",
    "java.naming", "java.scripting", "java.security.jgss", "java.transaction.xa",
    "java.sql", "java.sql.rowset", "jdk.charsets", "jdk.crypto.ec",
    "jdk.security.auth", "jdk.security.jgss", "jdk.unsupported",
}
UPSTREAM_SOURCE = "agents-v0.2.112 / dbx-jre-21-linux-aarch64 (21.0.12.1)"

# 历史上真实踩过、且不会出现在 jdeps 输出里的点（模块在、类被裁 / 反射加载）
HISTORICAL_PROBES = {
    "java.beans.Introspector": "达梦 DM 驱动 Configuration.<clinit>",
    "java.beans.IntrospectionException": "达梦 DM 驱动 Configuration.<clinit>",
    "java.beans.PropertyDescriptor": "多种驱动的 Bean 拷贝逻辑",
    "javax.sql.rowset.spi.SyncProviderException": "达梦 / gbase8s / sqlserver-legacy",
    "sun.misc.Unsafe": "netty / ignite / 多种驱动（jdk.unsupported）",
    "java.rmi.server.UnicastRemoteObject": "rmi 依赖的驱动",
    "java.util.prefs.Preferences": "saphana 驱动",
}


def die(msg: str, code: int = 1):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


def run(cmd: list[str], timeout: int = 300) -> tuple[int, str]:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except FileNotFoundError:
        return 127, "not found"
    except subprocess.TimeoutExpired:
        return 124, "timeout"


def find_tool(jdk: str, name: str) -> str:
    for cand in (
        os.path.join(jdk, "bin", name),
        os.path.join(jdk, "..", "bin", name),
    ):
        cand = os.path.abspath(cand)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    rc, _ = run([name, "--version"], timeout=20)
    if rc == 0:
        return name
    die(f"找不到 {name}；用 --jdk 指定一个 JDK21 目录", 2)


def modules_of_jar_set(jdeps: str, jars: list[str], workers: int) -> tuple[dict[str, set[str]], list[str]]:
    """并行跑 jdeps --print-module-deps，返回 {jar: {modules}} 以及解析失败列表。"""

    def one(jar: str) -> tuple[str, set[str], str]:
        rc, out = run([jdeps, "--print-module-deps", "--ignore-missing-deps",
                       "--multi-release", "21", jar], timeout=300)
        text = out.strip().splitlines()
        mods: set[str] = set()
        err = ""
        for line in text:
            line = line.strip()
            if not line:
                continue
            if re.fullmatch(r"[A-Za-z0-9_.$]+(,[A-Za-z0-9_.$]+)*", line):
                mods |= {m.strip() for m in line.split(",") if m.strip()}
            else:
                err = line
        if rc != 0 and not mods:
            return jar, set(), err or f"jdeps rc={rc}"
        return jar, mods, ""

    result: dict[str, set[str]] = {}
    failed: list[str] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for jar, mods, err in pool.map(one, jars):
            result[jar] = mods
            if err:
                failed.append(f"{os.path.basename(jar)}: {err}")
    return result, failed


def modules_of_jre(jimage: str, jre: str) -> set[str]:
    """优先读 release 的 MODULES=，回落到 jimage list。"""
    rel = os.path.join(jre, "release")
    if os.path.isfile(rel):
        try:
            with open(rel, encoding="utf-8", errors="replace") as f:
                for line in f:
                    m = re.match(r'^MODULES="?([^"\n]+)"?\s*$', line.strip())
                    if m:
                        return {x.strip() for x in m.group(1).split() if x.strip()}
        except OSError:
            pass
    img = os.path.join(jre, "lib", "modules")
    if not os.path.isfile(img):
        die(f"{jre} 既没有 release 也没有 lib/modules，不是合法 JRE")
    rc, out = run([jimage, "list", img], timeout=300)
    if rc != 0:
        die(f"jimage list 失败：{out.strip()[:300]}")
    mods = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            mods.add(parts[1])
    mods.discard("Module")
    return mods


def modules_of_jmods(jmods: str) -> set[str]:
    if not os.path.isdir(jmods):
        die(f"{jmods} 不是目录")
    return {f[:-5] for f in os.listdir(jmods) if f.endswith(".jmod")}


def class_present(jimage: str, jre: str, binary_name: str) -> bool:
    img = os.path.join(jre, "lib", "modules")
    if not os.path.isfile(img):
        return False
    rc, out = run([jimage, "list", img], timeout=300)
    if rc != 0:
        return False
    want = binary_name.replace(".", "/") + ".class"
    return any(line.rstrip().endswith(want) for line in out.splitlines())


def main() -> int:
    ap = argparse.ArgumentParser(description="校验内嵌 JRE 是否覆盖 agent jar 的模块依赖")
    ap.add_argument("--jars", required=True, help="agent jar 的目录，或单个 .jar")
    ap.add_argument("--jre", help="待校验的 JRE 目录（含 lib/modules）")
    ap.add_argument("--jmods", help="待校验的 jmods 目录（与 --jre 二选一）")
    ap.add_argument("--jdk", default=os.environ.get("OHOS_JRE_JDK", ""),
                    help="提供 jdeps/jimage 的 JDK21（默认取 $OHOS_JRE_JDK，再回落 PATH）")
    ap.add_argument("--emit-modules", action="store_true",
                    help="只打印应传给 jlink --add-modules 的模块串")
    ap.add_argument("--probe", action="store_true",
                    help="额外确认历史踩坑类是否真实存在")
    ap.add_argument("--no-baseline", action="store_true",
                    help="只按 jdeps 反推校验，不并入上游基线（不推荐）")
    ap.add_argument("--jobs", type=int, default=min(16, (os.cpu_count() or 4)))
    args = ap.parse_args()

    jdk = args.jdk or os.environ.get("JAVA_HOME", "")
    jdeps = find_tool(jdk, "jdeps")

    if os.path.isdir(args.jars):
        jars = sorted(
            os.path.join(dp, f)
            for dp, _, fs in os.walk(args.jars)
            for f in fs if f.endswith(".jar")
        )
    else:
        jars = [args.jars]
    if not jars:
        die(f"{args.jars} 下没有 .jar")

    per_jar, failed = modules_of_jar_set(jdeps, jars, args.jobs)
    union: set[str] = set()
    for mods in per_jar.values():
        union |= mods

    if not union:
        die("jdeps 没有解析出任何模块，检查 jar 是否有效 / JDK 是否可用", 2)

    print(f"扫描 {len(jars)} 个 jar，jdeps 反推模块 {len(union)} 个：")
    print("  " + ",".join(sorted(union)))
    if failed:
        print(f"\n⚠ {len(failed)} 个 jar 解析异常（已跳过其模块）：")
        for f in failed[:10]:
            print("   " + f)

    # 校验目标 = jdeps 反推 ∪ 上游基线。
    # 只做 jdeps 会漏掉 SPI/反射加载的模块（jdk.charsets、jdk.crypto.ec），
    # 只抄上游会漏掉部分驱动的静态依赖（java.rmi、jdk.httpserver 等）。
    required = set(union)
    if not args.no_baseline:
        required |= UPSTREAM_BASELINE
        print(f"\n并入上游基线 {len(UPSTREAM_BASELINE)} 个（{UPSTREAM_SOURCE}）"
              f"→ 校验目标 {len(required)} 个")
        beyond = sorted(set(union) - UPSTREAM_BASELINE)
        if beyond:
            print("  其中上游没有、但我们驱动静态引用的：" + ",".join(beyond))

    if args.emit_modules:
        print("\n" + ",".join(sorted(required)))
        return 0

    if args.jmods:
        provided = modules_of_jmods(args.jmods)
        where = args.jmods
    elif args.jre:
        jimage = find_tool(jdk, "jimage")
        provided = modules_of_jre(jimage, args.jre)
        where = args.jre
    else:
        die("必须给 --jre 或 --jmods（或用 --emit-modules 只算模块）")

    missing = sorted(required - provided)
    print(f"\n{where} 提供 {len(provided)} 个模块。")

    if missing:
        print(f"\n❌ 缺 {len(missing)} 个模块：{','.join(missing)}")
        print("   这些驱动会在运行时才炸（静态初始化失败 → 表现为连接超时）：")
        for mod in missing:
            owners = [os.path.basename(j) for j, m in per_jar.items() if mod in m]
            if owners:
                print(f"     {mod:22} ← {', '.join(owners[:4])}"
                      + (f" 等 {len(owners)} 个" if len(owners) > 4 else ""))
            else:
                print(f"     {mod:22} ← 上游基线要求（驱动不静态引用，但运行时会加载）")
        print("\n   修复：jlink 时把上述模块加入 --add-modules，或直接用")
        print("   `--emit-modules` 输出的完整清单。")
    else:
        print("✅ 模块覆盖完整。")

    if args.probe and args.jre:
        jimage = find_tool(jdk, "jimage")
        print("\n历史踩坑类探针：")
        bad = 0
        for cls, why in HISTORICAL_PROBES.items():
            ok = class_present(jimage, args.jre, cls)
            print(f"  {'✅' if ok else '❌'} {cls:46} {why}")
            if not ok:
                bad += 1
        if bad:
            print(f"\n❌ {bad} 个探针类缺失。")
            return 1

    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())
