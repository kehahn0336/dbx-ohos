#!/usr/bin/env python3
"""把 Go agent 的 `func main()` 拆成 `main()` + `runStdioAgent()`。

为什么需要拆：鸿蒙上 agent 不能 execve，只能编成 c-shared .so 由 appspawn 的
native child process dlopen 后调 `Main()`。`Main` 里 shim 会把传进来的 fd dup2 到
0/1，然后要调"原来 main 里的那套 stdio 循环"。但 Go 规定 `main` 函数不可被引用，
所以只能把函数体挪进一个普通函数（`runStdioAgent`），让 `main` 成为它的调用者。

自动化的原因：15 个 agent 的 main 结构完全同构（`newRuntimeServer()` → 读 stdin 循环），
手改 15 遍只会引入手误。

用法：split-agent-main.py <main.go 路径> [--check]
    幂等：已经拆过（文件里已有 runStdioAgent）则直接返回 0。
    --check 只报告是否需要拆，不写文件。
"""
import re
import sys

ANCHOR = "func main() {"
HELPER = "runStdioAgent"


def find_func_span(text, start_idx):
    """从 `func main() {` 的 { 位置开始，返回匹配的 } 之后的位置。"""
    brace = text.index("{", start_idx)
    depth = 0
    i = brace
    while i < len(text):
        ch = text[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return brace, i
        i += 1
    raise ValueError("花括号不配对")


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    path = sys.argv[1]
    check_only = "--check" in sys.argv[2:]

    with open(path, encoding="utf-8") as fh:
        text = fh.read()

    if "func " + HELPER + "(" in text:
        print(f"skip   {path}（已拆过）")
        return 0

    m = re.search(r"^func main\(\) \{", text, re.MULTILINE)
    if not m:
        print(f"skip   {path}（找不到 func main()）")
        return 0

    brace, close = find_func_span(text, m.start())
    body = text[brace + 1 : close]

    replacement = (
        "func main() { " + HELPER + "() }\n"
        "\n"
        "// " + HELPER + " 跑 stdin/stdout 上的 JSON-RPC 循环。\n"
        "//\n"
        "// OHOS-PATCH(0004) 的 native child process 版（-tags ohos_ncp）会先把 appspawn\n"
        "// 传进来的 fd dup2 到 0/1，再由 ohos_ncp.go 调这里 —— 于是管道换成 socketpair，\n"
        "// 协议与代码一字不改。非 ohos 构建下 main 直接把调用转给这里，行为不变。\n"
        "func " + HELPER + "() {" + body + "}"
    )

    if check_only:
        print(f"would  {path}（main 函数体 {len(body)} 字节可拆）")
        return 0

    new_text = text[: m.start()] + replacement + text[close + 1 :]
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(new_text)
    print(f"done   {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
