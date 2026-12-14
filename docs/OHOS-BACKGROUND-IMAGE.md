# 背景图片（设置 → 外观 → 背景图片）在鸿蒙上的实现

> 一条链路上踩了三个独立的问题，任何一个都会表现为「点了没反应」。
> 记下来是为了下次别再从"前端刷新逻辑"开始查。

## 一、链路

```
设置 → 外观 → 背景图片 → 「选择图片」
  → pickBackgroundImage()            EditorSettingsDialog.vue:1444
  → open({ filters: [{ extensions: [png,jpg,jpeg,webp,bmp,gif,heic,heif] }] })
       ↓ Tauri invoke 'plugin:dialog|open'（宿主注入脚本的 TAURI_CMD）
       ↓ H.call('dialog:pickFile', [[...suffixes]])
       ↓ DocumentViewPicker（带 fileSuffixFilters）
       ↓ describePicked() → **真实路径**（不是 URI）
  → stat(selected) 校验大小（失败忽略）
  → saveBackgroundImage(path)
       ↓ hostBridgeOrNull('api:saveBackgroundImage', [path])
       ↓ 宿主 saveBackgroundImageAsync()
       ↓ 普通格式：copyFile → <dataDir>/background-image.<ext>
       ↓ HEIC/HEIF：ImageKit 解码 → ImagePacker 编 PNG → background-image.png
       ↓ 回填 { storedPath, fileName }   ← **必须 camelCase**
  → editBackgroundImage.filePath = info.storedPath
```

## 二、三个坑（按踩到的顺序）

### 坑 1：返回字段 snake_case，界面毫无反应

`saveBackgroundImageImpl` 当时返回：

```ts
return { stored_path: target, file_name: fileName }
```

而前端类型是：

```ts
// http.ts:2752
export interface BackgroundImageInfo { storedPath: string; fileName: string }
```

于是 `info.storedPath` 是 `undefined` → `filePath: undefined` → **文件其实复制成功了，界面什么都不变**，
连报错都没有（前端拿到 `{storedPath: undefined}` 不抛异常）。

**规则**：桥接层 `*Impl` 返回的对象字段必须 **camelCase**，与前端 TS 接口逐字对齐。
同一条链上 `readBackgroundImage`（base64 字符串）、`checkBackgroundImage`（boolean）、
`clearBackgroundImage`（参数用 `storedPath`）都是对的，**只有 save 写错了**。

### 坑 2：HEIC 不能只加白名单，必须转码

ArkWeb 是 **Chromium 内核，不解 HEIF**。只把 `heic` 加进允许列表，文件能存进去，
但页面上是一块白 —— 等于把「保存失败」变成「保存成功但没显示」，更糟。

**做法**（`saveBackgroundImageAsync`）：

```ts
if (ext === 'heic' || ext === 'heif') {
  const source = image.createImageSource(sourcePath);
  const pixelMap = source.createPixelMapSync();        // 同步解码
  const buf = await image.createImagePacker()
    .packing(pixelMap, { format: 'image/png', quality: 100 });   // 只有 Promise 形态
  // 写 <dataDir>/background-image.png
}
```

**连带改动**：`ImagePacker.packing` 在 SDK 里**没有 `packingSync`**，所以
`api:saveBackgroundImage` 的能力形状从 **`sync` 改成 `async`**：

```ts
// BRIDGE_METHODS
'api:saveBackgroundImage': 'async',

// 调用即忘 + 回填（照抄 pickFile 的模式）
saveBackgroundImage(argsJson: string): void {
  this.saveBackgroundImageAsync(argsJson)
    .then((data) => this.push('api:saveBackgroundImage', this.ok(data)))
    .catch((error) => this.push('api:saveBackgroundImage', this.fail(error)));
}
```

前端不用改：`__DBX_HARMONY__.call` 对 async 能力本来就会等回填返回 Promise。
新增 `import { image } from '@kit.ImageKit';`

### 坑 3：加了后缀过滤反而把 heic 挡住

为了让选择器只列图片，`plugin:dialog|open` 会把前端 `filters[0].extensions` 传给
`dialog:pickFile`，后者设 `options.fileSuffixFilters`。

但**前端那个数组里本来没有 heic**：

```js
extensions: [`png`, `jpg`, `jpeg`, `webp`, `bmp`, `gif`]
```

于是出现自相矛盾的现象：宿主侧写着「支持 HEIC」，选择器里却选不到。

**修在前端那一侧**（`patch.mjs` 发行版㉘ / v50）：

```js
extensions: [`png`, `jpg`, `jpeg`, `webp`, `bmp`, `gif`, `heic`, `heif`]
```

**规则**：给 picker 加过滤时，必须把**后端已支持的全部格式**一起放进去。
宿主侧的 `fileSuffixFilters` 只是执行者，**真正的白名单在前端数组里**。

## 三、过滤为什么做成「可选」

`dialog:pickFile` 复用给驱动页的「Java 运行时路径」，那边文件叫 `java`、**没有后缀**，
加任何过滤都会把它滤掉（代码里有注释）。所以：

- `plugin:dialog|open` **只在 `filters` 存在时**才把 suffixes 传下去
- `pickFile(argsJson)` 解析不出后缀就**一律不过滤**
- 驱动页那条路一个字都没改

## 四、涉及文件

| 文件 | 改动 |
|---|---|
| `hap/entry/src/main/ets/common/hostbridge.ets` | `import { image }`；`api:saveBackgroundImage` 改 async；`saveBackgroundImageAsync`（含 HEIC 转码）；`pickFile(argsJson)` 解析后缀；`pickFileAsync(suffixes)` 设 `fileSuffixFilters`；`plugin:dialog|open` 透传 `filters` |
| `spike/webpatch/patch.mjs` | 发行版㉘（v50）：`EditorSettingsDialog-*.js` 的 extensions 加 `heic`/`heif` |
| `hap/entry/src/main/ets/common/backend.ets` | `WEB_VERSION` bump（v81） |

## 五、🔴 同步上游后的检查项

| 检查 | 失效表现 |
|---|---|
| `patch.mjs` 发行版㉘ 是否命中 1 次 | 上游改了那个数组 → 断言失败 exit 1（会大声报） |
| `pickFile` 的签名是否被上游影响 | **不受影响**（hap 自己的代码） |
| `EditorSettingsDialog-*.js` 的 hash 变了 | patch.mjs 用通配 `EditorSettingsDialog-*.js`，不受影响 |

## 六、已知限制

- 选择器是 **DocumentViewPicker**（文件选择器），不是相册选择器。即使过滤到只剩图片，
  也没有缩略图预览。想要相册体验需另接 `photoAccessHelper`。
- HEIC 解码依赖设备/系统的 ImageKit HEIF 支持；不支持时 `createPixelMapSync` 抛错，
  前端弹「无法读取 HEIC 图片」（比原来的「不支持的图片格式」更明确）。
- 背景图存成 `<dataDir>/background-image.<ext>`，换图会覆盖旧文件（不累积）。
