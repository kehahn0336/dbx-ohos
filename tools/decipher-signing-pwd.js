#!/usr/bin/env node
/*
 * 解出 DevEco 加密保存的签名口令（storePassword / keyPassword）。
 *
 * 背景：`build-profile.json5` 里的口令是 DevEco 用 `~/.ohos/config/material/` 下
 * 的密钥材料加密的密文（AES-128-GCM），命令行 `hap-sign-tool` 只吃明文。
 * 本脚本是 hvigor 内部 `DecipherUtil.decryptPwd()` 的独立复刻（不依赖 @ohos/hvigor）。
 *
 * 用法：
 *   node tools/decipher-signing-pwd.js <configDir> <加密hex>
 *   node tools/decipher-signing-pwd.js ~/.ohos/config 0000001a1288...
 *
 * 只往 stdout 打明文口令，不落盘。**别把它写进日志或提交。**
 * 算法要点（对应 decipher-util.js）：
 *   key      = pbkdf2_sha256(xor(fd/0, fd/1, fd/2, COMPONENT).toString(), salt=ac, 1e4, 16)
 *   subKey   = AES-128-GCM(key, ce)         // ce 是工作密钥密文
 *   pwd      = AES-128-GCM(subKey, hexPwd)  // 载荷布局：[4B ctLen][IV][CT][16B tag]
 * 注意长度字段是 **ciphertext+tag** 的总长（ivLen = len-4-ctLen），读反了会 GCM 校验失败。
 */
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const COMPONENT = Buffer.from([49, 243, 9, 115, 214, 175, 91, 184, 211, 190, 177, 88, 101, 131, 192, 119]);

function readDirBytes(dir) {
  const files = fs.readdirSync(dir).filter((f) => f !== '.DS_Store');
  if (files.length !== 1) throw new Error(`material dir ${dir} 内文件数 != 1`);
  return fs.readFileSync(path.resolve(dir, files[0]));
}

function xorBuf(a, b) {
  const out = Buffer.alloc(a.length);
  for (let i = 0; i < a.length; i++) out[i] = a[i] ^ b[i];
  return out;
}

function gcmDecrypt(key, data) {
  const ctTotal = data.readUInt32BE(0);
  const ivLen = data.length - 4 - ctTotal;
  const d = crypto.createDecipheriv('aes-128-gcm', key, data.subarray(4, 4 + ivLen));
  d.setAuthTag(data.subarray(data.length - 16));
  return Buffer.concat([d.update(data.subarray(4 + ivLen, data.length - 16)), d.final()]);
}

function decryptPwd(configDir, hexPwd) {
  const base = path.resolve(configDir, 'material');
  const subs = fs.readdirSync(path.resolve(base, 'fd')).filter((f) => f !== '.DS_Store');
  const parts = subs.map((d) => readDirBytes(path.resolve(base, 'fd', d))).concat([COMPONENT]);
  parts.forEach((p) => {
    if (p.length !== 16) throw new Error(`material 片段长度 ${p.length} != 16`);
  });
  let acc = xorBuf(parts[0], parts[1]);
  for (let i = 2; i < parts.length; i++) acc = xorBuf(acc, parts[i]);
  const rootKey = crypto.pbkdf2Sync(acc.toString(), readDirBytes(path.resolve(base, 'ac')), 10000, 16, 'sha256');
  const subKey = gcmDecrypt(rootKey, readDirBytes(path.resolve(base, 'ce')));
  return gcmDecrypt(subKey, Buffer.from(hexPwd, 'hex')).toString('utf8');
}

const [configDir, hexPwd] = process.argv.slice(2);
if (!configDir || !hexPwd) {
  console.error('用法: node tools/decipher-signing-pwd.js <configDir> <加密hex>');
  process.exit(2);
}
process.stdout.write(decryptPwd(configDir, hexPwd));
