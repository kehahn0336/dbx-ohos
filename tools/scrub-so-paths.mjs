#!/usr/bin/env node
// ---------------------------------------------------------------------------
// dbx-ohos · 抹掉 .so 里残留的**本机构建路径**
//
// 为什么还需要这一步（Rust/Clang 的 remap 已经做了）：
//   `--remap-path-prefix` / `-ffile-prefix-map` 只能改「编译器生成」的路径串
//   （panic 文案、`__FILE__`、debug info）。下面三类它们**够不到**，实测仍在：
//     ① OpenSSL 的 MODULESDIR / ENGINESDIR —— Configure 生成的**宏值**，
//        值本身是 build 目录（openssl-sys 的 OUT_DIR），属于数据而非来源路径；
//     ② clang 命令回显里记的 compiler 绝对路径；
//     ③ `env!("CARGO_MANIFEST_DIR")`（agent_service.rs 的 dev 兜底分支）。
//   ①要根治得让 build 目录本身不含路径（换 CARGO_TARGET_DIR → 冷编约 30min），
//   性价比不足。关键是：这些串指向的都是**本机 host 路径，设备上根本不存在**，
//   抹掉不改变任何运行时行为（纯诊断/元数据字符串）。
//
// 做法：**等长字节替换**——长度不变，节偏移/重定位全部不受影响。
//   长度严格相等的自检在启动时执行，不等直接抛错。
//
// 用法（在打 HAP 之前跑；`hap/entry/libs/` 已被 .gitignore，改它不污染仓库）：
//   node tools/scrub-so-paths.mjs --check     # 只报告，不改
//   node tools/scrub-so-paths.mjs --scrub     # 就地抹除（幂等）
//   node tools/scrub-so-paths.mjs --scrub <file.so> [...]
// ---------------------------------------------------------------------------
import fs from 'node:fs';
import path from 'node:path';

const ROOT = '/storage/Users/currentUser/project/dbx-ohos';
const LIBS = path.join(ROOT, 'hap/entry/libs/arm64-v8a');

/** 等长替换表（长度必须一致 —— 启动时自检）。
 *  strictSegment：是否要求「前面紧跟 /」。
 *    · 裸词（如 hmcut）必须要求 —— 否则可能误伤哈希/常量里偶然出现的同名字节；
 *    · 绝对路径前缀（如 /storage/Users/...）**不能**要求 —— 字符串在 .rodata 里是首尾相接
 *      排布的，路径开头前面往往是引号、空格、冒号或上一个串的末字节（实测踩过：
 *      加了这条判据后 12 处一处都没改到）。
 */
const RULES = [
  { old: '/storage/Users/currentUser', neo: '/build/.redacted/.redacted', strictSegment: false },
  { old: 'hmcut', neo: 'tools', strictSegment: true },
];
for (const r of RULES) {
  const a = Buffer.byteLength(r.old);
  const b = Buffer.byteLength(r.neo);
  if (a !== b) throw new Error(`替换表长度不等：${r.old}(${a}) vs ${r.neo}(${b})`);
}

/** 统计出现位置，并标出「前面紧跟 /」的（= 路径段，只改这些）。 */
function scan(buf, needle) {
  const pat = Buffer.from(needle);
  const hits = [];
  let i = 0;
  while ((i = buf.indexOf(pat, i)) >= 0) {
    hits.push({ at: i, inPath: i > 0 && buf[i - 1] === 0x2f });
    i += pat.length;
  }
  return hits;
}

function process_(p, doScrub) {
  const before = fs.readFileSync(p);
  const buf = Buffer.from(before); // 就地改这份副本
  let changed = 0;
  const lines = [];
  for (const r of RULES) {
    const hits = scan(buf, r.old);
    const inPath = hits.filter((h) => !r.strictSegment || h.inPath);
    if (hits.length) {
      lines.push(`  ${r.old} → ${r.neo}：命中 ${hits.length}（路径段 ${inPath.length}，非路径段跳过 ${hits.length - inPath.length}）`);
      if (doScrub && inPath.length) {
        const s = inPath[0].at;
        lines.push(`     样例：…${buf.slice(Math.max(0, s - 55), s + 85).toString('latin1').replace(/[^\x20-\x7e]/g, '.')}…`);
        const neo = Buffer.from(r.neo);
        for (const h of inPath) neo.copy(buf, h.at);
        changed += inPath.length;
      }
    }
  }
  if (doScrub && changed) {
    if (buf.length !== before.length) throw new Error(`${p}: 长度变了`);
    fs.unlinkSync(p); // 产物目录属主是 file_manager：就地覆写 EPERM，必须先删再建
    fs.writeFileSync(p, buf);
    fs.chmodSync(p, 0o770);
  }
  const after = doScrub && changed ? buf : before;
  const remain = RULES.map((r) => `${r.old}=${scan(after, r.old).length}`).join('  ');
  console.log(`  ${path.basename(p)}：${doScrub ? `替换 ${changed} 处 / ` : ''}残留 ${remain}${RULES.some((r) => scan(after, r.old).length) ? ' ❌' : ' ✓'}`);
  for (const l of lines) console.log(l);
  return changed;
}

const argv = process.argv.slice(2);
const doScrub = argv.includes('--scrub');
const files = argv.filter((a) => !a.startsWith('--'));
const targets = files.length
  ? files
  : fs.readdirSync(LIBS).filter((f) => f.endsWith('.so')).map((f) => path.join(LIBS, f));

console.log(`${doScrub ? '抹除' : '检查'} ${targets.length} 个 .so\n`);
let total = 0;
let dirty = 0;
for (const f of targets) {
  const before = RULES.reduce((n, r) => n + scan(fs.readFileSync(f), r.old).length, 0);
  if (before) dirty++;
  total += process_(f, doScrub);
}
console.log(`\n${doScrub ? `已替换 ${total} 处` : `待处理文件 ${dirty} 个`}；完成`);
if (!doScrub && dirty) {
  console.log('（改成 --scrub 就地抹除；务必在打 HAP 之前执行，否则产物里仍带本机路径）');
}
