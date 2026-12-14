// 批量编译内置 agent 的 c-shared .so，逐个报告自检结果。
// 用法：node tools/build_all_agents.mjs [hive-go:libdbx_agent_hive.so ...]
// 不带参数则用下面的默认清单（已接 NCP 入口的全部 Go agent）。
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = '/storage/Users/currentUser/project/dbx-ohos';
const LIBS = `${ROOT}/hap/entry/libs/arm64-v8a`;

const DEFAULT = [
  ['hive-go', 'libdbx_agent_hive.so'],
  ['vastbase-go', 'libdbx_agent_vastbase.so'],
  ['neo4j-go', 'libdbx_agent_neo4j.so'],
  ['cassandra-go', 'libdbx_agent_cassandra.so'],
  ['etcd-go', 'libdbx_agent_etcd.so'],
  ['etcd2-go', 'libdbx_agent_etcd2.so'],
  ['argo-go', 'libdbx_agent_argo.so'],
  ['xugu', 'libdbx_agent_xugu.so'],
  ['iotdb', 'libdbx_agent_iotdb.so'],
  ['zookeeper', 'libdbx_agent_zookeeper.so'],
  ['rocketmq', 'libdbx_agent_rocketmq.so'],
  ['rabbitmq', 'libdbx_agent_rabbitmq.so'],
];

const list = process.argv.slice(2).length
  ? process.argv.slice(2).map((s) => s.split(':'))
  : DEFAULT;

const ok = [];
const bad = [];
for (const [pkg, outName] of list) {
  const target = `${LIBS}/${outName}`;
  // libs 目录里的文件属主是 file_manager，就地覆盖会 EPERM → 先 unlink 再让 go build 新建
  if (fs.existsSync(target)) fs.unlinkSync(target);
  const started = Date.now();
  try {
    const out = execFileSync('sh', [`${ROOT}/tools/build_agent_cshared.sh`, pkg, outName], {
      cwd: ROOT,
      encoding: 'utf8',
      env: { ...process.env, GOPROXY: process.env.GOPROXY || 'https://mirrors.aliyun.com/goproxy/,direct' },
      maxBuffer: 64 * 1024 * 1024,
    });
    const size = fs.existsSync(target) ? (fs.statSync(target).size / 1048576).toFixed(1) : '?';
    const secs = ((Date.now() - started) / 1000).toFixed(1);
    console.log(`✓ ${pkg.padEnd(13)} → ${outName}  ${size}MB  ${secs}s`);
    ok.push(pkg);
  } catch (err) {
    const detail = (err.stdout || '') + (err.stderr || '');
    const tail = detail.trim().split('\n').slice(-3).join(' | ');
    console.log(`✗ ${pkg.padEnd(13)} → 失败：${String(err.message).split('\n')[0]}\n    ${tail}`);
    bad.push(pkg);
  }
}
console.log(`\n成功 ${ok.length} / 失败 ${bad.length}${bad.length ? '：' + bad.join(', ') : ''}`);
process.exit(bad.length ? 1 : 0);
