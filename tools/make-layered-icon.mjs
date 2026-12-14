// 用上游 DBX 的 logo 生成鸿蒙「分层图标」资源。
//
// 为什么需要这个脚本：
//   ① 鸿蒙的应用图标是**分层图标**（layered_image.json 指向 foreground/background 两张图），
//      不是单张 png；
//   ② 系统会对前景做缩放/裁切，前景内容应落在画布**中间的安全区**（约 60%），
//      否则桌面图标会把 logo 边缘啃掉；
//   ③ 资源目录属主是 file_manager(20001006)，我们不在该组 → **必须 unlink 再新建**
//      （就地覆写会 EPERM，见 docs / 用户级记忆里的构建产物坑）。
//
// 做法：把 logo 原尺寸居中放进 1024 画布（纯像素搬运，**不重采样**，所以不会糊）。
// 背景用纯白（DBX logo 在浅色底上是设计意图的用法）。
//
// 用法：node tools/make-layered-icon.mjs [logo.png 路径]
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const ROOT = path.join(HERE, '..');
const LOGO = process.argv[2] || path.join(ROOT, 'dbx/apps/desktop/public/logo.png');
const CANVAS = 1024;

const CRC_TABLE = (() => {
  const t = new Int32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c;
  }
  return t;
})();

const crc32 = (buf) => {
  let c = -1;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ -1) >>> 0;
};

const chunk = (type, data) => {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length);
  const t = Buffer.from(type, 'latin1');
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([t, data])));
  return Buffer.concat([len, t, data, crc]);
};

/** 解 PNG（只支持 8bit RGBA、非隔行 —— 上游 logo 就是这种；其它形态直接报错）。 */
function decodePng(buf) {
  if (buf.slice(1, 4).toString() !== 'PNG') throw new Error('不是 PNG');
  const width = buf.readUInt32BE(16);
  const height = buf.readUInt32BE(20);
  const bitDepth = buf[24];
  const colorType = buf[25];
  const interlace = buf[28];
  if (bitDepth !== 8 || colorType !== 6 || interlace !== 0) {
    throw new Error(`暂不支持该 PNG 形态：bitDepth=${bitDepth} colorType=${colorType} interlace=${interlace}`);
  }
  let pos = 8;
  const idat = [];
  while (pos + 8 <= buf.length) {
    const len = buf.readUInt32BE(pos);
    const type = buf.slice(pos + 4, pos + 8).toString('latin1');
    if (type === 'IDAT') idat.push(buf.slice(pos + 8, pos + 8 + len));
    pos += 12 + len;
    if (type === 'IEND') break;
  }
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const bpp = 4;
  const stride = width * bpp;
  const out = Buffer.alloc(height * stride);
  let prev = Buffer.alloc(stride);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const line = Buffer.from(raw.slice(y * (stride + 1) + 1, y * (stride + 1) + 1 + stride));
    for (let x = 0; x < stride; x++) {
      const a = x >= bpp ? line[x - bpp] : 0;
      const b = prev[x];
      const c = x >= bpp ? prev[x - bpp] : 0;
      let v = line[x];
      if (filter === 1) v += a;
      else if (filter === 2) v += b;
      else if (filter === 3) v += (a + b) >> 1;
      else if (filter === 4) {
        const p = a + b - c;
        const pa = Math.abs(p - a);
        const pb = Math.abs(p - b);
        const pc = Math.abs(p - c);
        v += pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
      }
      line[x] = v & 0xff;
    }
    line.copy(out, y * stride);
    prev = line;
  }
  return { width, height, pixels: out };
}

/** 编 PNG（8bit RGBA，filter 全 0）。 */
function encodePng({ width, height, pixels }) {
  const stride = width * 4;
  const rows = [];
  for (let y = 0; y < height; y++) {
    rows.push(Buffer.from([0]));
    rows.push(pixels.slice(y * stride, (y + 1) * stride));
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = 6;
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', zlib.deflateSync(Buffer.concat(rows), { level: 9 })),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

/** 纯色画布。 */
function solid(width, height, [r, g, b]) {
  const pixels = Buffer.alloc(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    pixels[i * 4] = r;
    pixels[i * 4 + 1] = g;
    pixels[i * 4 + 2] = b;
    pixels[i * 4 + 3] = 255;
  }
  return { width, height, pixels };
}

/** 计算非透明内容边界（alpha>16 视为有内容）。 */
function alphaBBox(src) {
  let minx = src.width, miny = src.height, maxx = -1, maxy = -1;
  for (let y = 0; y < src.height; y++) {
    for (let x = 0; x < src.width; x++) {
      if (src.pixels[(y * src.width + x) * 4 + 3] > 16) {
        if (x < minx) minx = x;
        if (x > maxx) maxx = x;
        if (y < miny) miny = y;
        if (y > maxy) maxy = y;
      }
    }
  }
  if (maxx < 0) throw new Error('logo 全透明？');
  return { minx, miny, maxx, maxy, w: maxx - minx + 1, h: maxy - miny + 1 };
}

/** 最近邻缩放（整数像素映射，不插值 → 渐变图标不会糊）。 */
function nearestResize(src, dw, dh) {
  const pixels = Buffer.alloc(dw * dh * 4);
  for (let y = 0; y < dh; y++) {
    const sy = Math.min(src.height - 1, Math.floor((y * src.height) / dh));
    for (let x = 0; x < dw; x++) {
      const sx = Math.min(src.width - 1, Math.floor((x * src.width) / dw));
      const s = (sy * src.width + sx) * 4;
      const d = (y * dw + x) * 4;
      pixels[d] = src.pixels[s];
      pixels[d + 1] = src.pixels[s + 1];
      pixels[d + 2] = src.pixels[s + 2];
      pixels[d + 3] = src.pixels[s + 3];
    }
  }
  return { width: dw, height: dh, pixels };
}

/** 把源图居中放进画布（纯搬运）。 */
function centerInto(src, size) {
  const pixels = Buffer.alloc(size * size * 4); // 全透明
  const ox = Math.floor((size - src.width) / 2);
  const oy = Math.floor((size - src.height) / 2);
  for (let y = 0; y < src.height; y++) {
    const dstStart = ((oy + y) * size + ox) * 4;
    src.pixels.copy(pixels, dstStart, y * src.width * 4, (y + 1) * src.width * 4);
  }
  return { width: size, height: size, pixels };
}

const logo = decodePng(fs.readFileSync(LOGO));
console.log(`源 logo：${logo.width}x${logo.height}`);

// ── 版面：直接用应用「外观设置」里的 Logo 样式（icon-preview-default.png）整图铺满画布 ──
// 该资产自带圆角白底 + 图案，比例是上游设计好的成品图标样式；256→1024 为整数 4× 最近邻，零损。
const APPICON = path.join(ROOT, 'dbx/apps/desktop/public/icon-preview-default.png');
const appicon = decodePng(fs.readFileSync(APPICON));
console.log(`图标源（外观设置 Logo 样式）：${appicon.width}x${appicon.height}`);
if (CANVAS % appicon.width !== 0) throw new Error('图标源尺寸不是画布的整数约数，最近邻放大会有不均匀像素');
const k = CANVAS / appicon.width;

const design = centerInto(nearestResize(appicon, CANVAS, CANVAS), CANVAS);
const foreground = design;
const background = solid(CANVAS, CANVAS, [255, 255, 255]);
const fgBuf = encodePng(foreground);
const bgBuf = encodePng(background);
const startBuf = encodePng(design);

const targets = [
  ['hap/AppScope/resources/base/media/foreground.png', fgBuf],
  ['hap/AppScope/resources/base/media/background.png', bgBuf],
  ['hap/entry/src/main/resources/base/media/foreground.png', fgBuf],
  ['hap/entry/src/main/resources/base/media/background.png', bgBuf],
  ['hap/entry/src/main/resources/base/media/startIcon.png', startBuf],
];

for (const [rel, buf] of targets) {
  const abs = path.join(ROOT, rel);
  const existed = fs.existsSync(abs);
  // 关键：**先删再建**。这些文件属主是 file_manager，就地覆写会 EPERM。
  if (existed) fs.unlinkSync(abs);
  fs.writeFileSync(abs, buf);
  fs.chmodSync(abs, 0o660);
  console.log(`  ✓ ${rel}  ${(buf.length / 1024).toFixed(1)} KB${existed ? '（原文件已替换）' : '（新建）'}`);
}
console.log(`\n完成：${CANVAS}x${CANVAS}（外观设置 Logo 样式整图 ${k}x 放大），桌面/启动窗同一张图`);
