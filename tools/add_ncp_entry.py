#!/usr/bin/env python3
"""给一个 Go agent 加上 OHOS native child process 入口（幂等）。

用法：
    python3 tools/add_ncp_entry.py kingbase-go [hive-go ...]
    python3 tools/add_ncp_entry.py --all-go        # 所有还没接的 *-go / Go agent

做三件事（每个 agent 都一样，所以能不手工就别手工）：
  1. 把 `func main() { <body> }` 拆成 `main(){ runStdioAgent() }` + `runStdioAgent(){ <body> }`
     —— 协议循环一字不改，只是多了个可被 shim 调用的入口；
  2. 写入 `ohos_ncp.go`（`//go:build ohos_ncp` + `//export dbxAgentRun`）；
  3. 写入 `ohos_ncp_shim.c`（`Main(NativeChildProcess_Args)` + fd→0/1 + musl 的 g 存取）。

为什么可以这么机械：上游所有 agent 的入口都是同一形状
（`json.NewEncoder(os.Stdout)` + `bufio.NewScanner(os.Stdin)` 循环），差别只在
第一行的 runtime 构造函数。脚本会**先验证形状**（`func main() {` 唯一、且 body 第一行
是 runtime 构造），不匹配就报错退出 —— 宁可不改，也不要改出一个静默错误的入口。

幂等：已经接过（文件里有 runStdioAgent）就跳过。
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent
DRIVERS = REPO / "dbx" / "agents" / "drivers"

MAIN_OLD = "func main() {"
MAIN_NEW = """// main 是普通可执行入口（stdio 版 agent）。
func main() {
	runStdioAgent()
}

// runStdioAgent 跑 stdin/stdout 上的 JSON-RPC 循环。
//
// OHOS 的 native child process 版本（-tags ohos_ncp）会先把 appspawn 传进来的 fd
// dup2 到 0/1，再调用这里 —— 于是管道换成 socketpair，协议与代码一字不改。
func runStdioAgent() {"""

OHOS_GO = '''//go:build ohos_ncp

// OHOS native child process 版的入口（只在 -tags ohos_ncp 时参与编译）。
//
// 鸿蒙 6 的 BinSec 不允许应用沙箱 execve 一个"下载来的、不含应用身份的 ELF"，
// 平台正路是让 appspawn 起一个同应用身份的 native child process，由它 dlopen
// HAP libs/ 里的 .so 并调用导出的 Main(NativeChildProcess_Args)。
//
// 入口 Main 由同目录的 ohos_ncp_shim.c 提供：它把父进程经 fdList 传进来的 fd
// dup2 到 0/1，再调这里的 dbxAgentRun —— 原有的 stdin/stdout JSON-RPC 循环原样复用。
//
// 构建：sh tools/build_agent_cshared.sh <pkg> libdbx_agent_<key>.so
package main

/*
#include <stdbool.h>
#include <AbilityKit/native_child_process.h>
#include <unistd.h>

// 由本文件导出，供 shim 调用。
void dbxAgentRun(void);
*/
import "C"

//export dbxAgentRun
func dbxAgentRun() {
	runStdioAgent()
}
'''

SHIM_SOURCE = DRIVERS / "oracle-go" / "ohos_ncp_shim.c"


def split_main(path: pathlib.Path) -> str:
    text = path.read_text()
    if "runStdioAgent" in text:
        return "skip（已接过）"
    hits = text.count(MAIN_OLD)
    if hits != 1:
        raise SystemExit(f"{path}: 期望 `func main() {{` 出现 1 次，实际 {hits} 次 —— 手工看一遍")
    head, _, tail = text.partition(MAIN_OLD)
    # body 第一行必须是 runtime 构造（各 driver 只差构造函数名/字面量）
    m = re.match(r"\n(\t[^\n]*\n)", tail)
    if m is None:
        raise SystemExit(f"{path}: main() 第一行不是预期的 tab 缩进行，手工看一遍")
    body = tail[len(m.group(1)) :]
    path.write_text(f"{head}{MAIN_NEW}\n{m.group(1)}{body}")
    return "main() 已拆分"


def add_files(dirpath: pathlib.Path) -> list[str]:
    done = []
    go = dirpath / "ohos_ncp.go"
    if not go.exists():
        go.write_text(OHOS_GO)
        done.append("ohos_ncp.go")
    shim = dirpath / "ohos_ncp_shim.c"
    if not shim.exists():
        shim.write_text(SHIM_SOURCE.read_text())
        done.append("ohos_ncp_shim.c")
    return done


def targets(explicit: list[str], all_go: bool) -> list[str]:
    if explicit:
        return explicit
    if not all_go:
        raise SystemExit("要么给包名，要么加 --all-go")
    out = []
    for child in sorted(DRIVERS.iterdir()):
        if not child.is_dir():
            continue
        if not (child / "main.go").is_file() or not (child / "go.mod").is_file():
            continue
        # 只处理 Go agent（Rust agent 没有 main.go，Java 驱动走另一条线）
        if not (child / "main.go").read_text().startswith("package main"):
            continue
        out.append(child.name)
    return out


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("packages", nargs="*")
    parser.add_argument("--all-go", action="store_true", help="处理所有 Go agent")
    args = parser.parse_args()

    for name in targets(args.packages, args.all_go):
        dirpath = DRIVERS / name
        if not dirpath.is_dir():
            print(f"!! {name}: 目录不存在")
            continue
        status = split_main(dirpath / "main.go")
        added = add_files(dirpath)
        extra = f" + {', '.join(added)}" if added else ""
        print(f"{name}: {status}{extra}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
