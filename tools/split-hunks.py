#!/usr/bin/env python3
"""按 hunk 从 git diff 里挑出属于某条补丁的部分。

为什么需要它：多条补丁会改同一个上游文件（比如 main.rs 同时被 0001 和 0007 碰），
按「文件路径」切分做不到，必须按 hunk 切。归属判据是 hunk 里出现的
`OHOS-PATCH(<id>)` 标记 —— 这也是为什么规矩里要求每个上游改动点都必须带标记。

用法：
    split-hunks.py <diff文件> <id>          # 只输出含 OHOS-PATCH(<id>) 的 hunk
    split-hunks.py <diff文件> <id> --rest   # 输出不含任何 OHOS-PATCH 的 hunk
    split-hunks.py <diff文件> --list        # 列出每个 hunk 的归属，给人看

没有任何 hunk 命中时输出为空、退出码 1（调用方据此判断"这条补丁没有该文件的改动"）。
"""
import re
import sys

HUNK_MARK = re.compile(r"OHOS-PATCH\(([0-9]{4})\)")


def split(diff_text):
    """把 diff 拆成 [(文件头行列表, hunk文本)]。"""
    items = []
    header = []
    cur_hunk = None
    for line in diff_text.splitlines(keepends=True):
        if line.startswith("diff --git "):
            if cur_hunk is not None:
                items.append((header, cur_hunk))
                cur_hunk = None
            header = [line]
        elif line.startswith("@@"):
            if cur_hunk is not None:
                items.append((header, cur_hunk))
            cur_hunk = line
        elif cur_hunk is None:
            header.append(line)
        else:
            cur_hunk += line
    if cur_hunk is not None:
        items.append((header, cur_hunk))
    return items


def hunk_ids(hunk):
    return set(HUNK_MARK.findall(hunk))


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    path, target = sys.argv[1], sys.argv[2]
    rest = "--rest" in sys.argv[3:]
    listing = target == "--list"

    with open(path, encoding="utf-8", errors="surrogateescape") as fh:
        items = split(fh.read())

    if listing:
        for header, hunk in items:
            name = next((l.split(" b/")[-1].strip() for l in header if l.startswith("diff --git")), "?")
            head = hunk.splitlines()[0]
            print(f"{name:44s} {head[:60]:60s} ids={sorted(hunk_ids(hunk)) or '-'}")
        return 0

    picked_idx = 0
    out = []
    seen_headers = set()
    for header, hunk in items:
        ids = hunk_ids(hunk)
        keep = (not ids) if rest else (target in ids)
        if not keep:
            continue
        name = next((l for l in header if l.startswith("diff --git")), "")
        if name not in seen_headers:
            out.extend(header)
            seen_headers.add(name)
        out.append(hunk)
        picked_idx += 1

    text = "".join(out)
    sys.stdout.write(text)
    return 0 if picked_idx else 1


if __name__ == "__main__":
    sys.exit(main())
