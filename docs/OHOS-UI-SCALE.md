# 应用缩放（设置 → 外观 → 应用缩放）在鸿蒙上的实现

> 结论：**改根字号**。ArkWeb 没有 pageZoom，CSS `zoom` 会撑出视口，`controller.zoom()` 是视觉放大。
> 唯一可行的是利用 Tailwind v4 的 rem 体系，改 `documentElement.style.fontSize`。

## 一、链路

```
设置 → 外观 → 应用缩放（0.75 … 1.75）
  → App.vue  applyUiScale(scale)
  → getCurrentWebview().setZoom(scale)
  → invoke('plugin:webview|set_webview_zoom', { label, value })
  → 产物 assets/webview-*.js 的 setZoom()   ← 被我们的补丁接管
  → document.documentElement.style.fontSize = 16px * scale
```

宿主侧也有一环：`hostbridge.ets` 的 `TAURI_CMD['plugin:webview|set_webview_zoom']`
转调 `api:setWebviewZoom`，里面只做 `ctrl.zoom(1)`（把视觉缩放钉死为 1，防残留叠加），
**不再做窗口 resize**。

## 二、三条方案都试过，只有第三条成立

| # | 方案 | 结果 |
|---|---|---|
| ① | `controller.zoom(f)` + Web 组件 `zoomAccess(true)` | ArkWeb 的 `zoom()` 是**视觉放大**（只放大渲染、不重排），放大后顶部工具栏、左侧图标列直接被裁。SDK 里也没有 pageZoom 接口，只有 `zoom/zoomIn/zoomOut` |
| ② | `documentElement.style.zoom`（CSS zoom） | 内容按倍数**撑出视口**（`100%` 宽 → f 倍视口），横向溢出、右边被切；系统三键被挤到窗口外只露一半；`win.resize()` 还改不动窗口 |
| ③ | ✅ `documentElement.style.fontSize = 16px * f` | 字号/间距/圆角等比放大，百分比宽度仍按视口 → **布局自适应、不溢出、三键正常** |

**为什么 ③ 有效**：这个构建是 **Tailwind v4**，看 `dist/assets/index-*.css`：

```css
.p-4     { padding: calc(var(--spacing) * 4) }   /* --spacing: 0.25rem */
.text-sm { font-size: var(--text-sm) }           /* rem */
```

间距和字号全挂在 `--spacing` / `--text-*`（都是 rem），rem 又挂在根字号上。
改根字号 = 整体等比放大；`max-w-[95%]`、`w-full` 这类百分比不受影响，布局自己重排。
效果等价于 VS Code 的「放大 UI 尺寸」。

## 三、涉及的文件

| 文件 | 改动 | 属于谁 |
|---|---|---|
| `spike/webpatch/patch.mjs` | 发行版㉗（v49）规则：把 `setZoom` 的实现换掉（断言式 `pairs`，`expect: 1`） | **我们的补丁栈** |
| `hap/entry/src/main/ets/common/hostbridge.ets` | `BRIDGE_METHODS` 加 `api:setWebviewZoom`；`TAURI_CMD` 的 `set_webview_zoom` 转调它；实现里 `ctrl.zoom(1)` | hap 工程（不受上游影响） |
| `hap/entry/src/main/ets/pages/Index.ets` | Web 组件加 `.zoomAccess(true)` | hap 工程（不受上游影响） |
| `hap/entry/src/main/ets/common/backend.ets` | `WEB_VERSION` bump（v80） | hap 工程 |

## 四、重启是否保留：**保留**

- `uiScale` 存在 **IndexedDB**（`lib/backend/browserAppStateStorage.ts` 的 `withStore`，
  localStorage 只作兜底），不是内存态 → 重启不丢。
- 启动时 `App.vue` 会 `void applyUiScale(settingsStore.editorSettings.uiScale)`，
  走同一条 `setZoom` 链路重新应用根字号。
- 实测：设成 115% 后 `aa force-stop` + `aa start`，重启后字号仍是放大状态。

## 五、🔴 同步上游后必查（下次别忘了）

**只有一条会因上游升级而失效**：`patch.mjs` 发行版㉗ 的 `pairs.old` 依赖产物里的确切字符串。

```js
old: 'async setZoom(t){return e(`plugin:webview|set_webview_zoom`,{label:this.label,value:t})}'
```

上游改了这个函数的实现（换参数名、换调用方式、被 tree-shake）就会命中 0 次。

**好消息是它会大声失败**：`pairs` 是断言式的（`expect: 1`），`patch.mjs` 会打印失败项并
`process.exit(1)`，不会静默跳过。所以流程是：

```sh
sh tools/sync-upstream.sh <新版本>     # 换锚点 + 重放补丁
node spike/webpatch/rebuild.mjs        # 从干净产物重建 dist
node spike/webpatch/patch.mjs          # ← 看这条规则是否报「命中 0 次」
```

报错时：打开新的 `dist/assets/webview-*.js`，搜 `set_webview_zoom` 看新写法，
把 `pairs.old/new` 按新字符串改一遍即可（`new` 的内容不用变，还是设根字号那套）。

**另外两处不会失效**：`hostbridge.ets` 与 `Index.ets` 是 hap 工程自己的代码，
上游同步只动 `work/`（上游 worktree）和 `dist/`（前端产物），不碰 `hap/`。

## 六、已知限制

- 产物里约 **1200 处 px 单位**（边框、阴影、部分固定尺寸 `min-w-[...]`）**不随缩放变化**。
  放大到 150% 时会出现「字大了但边框还是 1px」的比例不齐，属预期。
- 窗口尺寸不随缩放变化（`win.resize()` 实测无效，且 `setWindowDecorVisible(false)`
  的窗口下会让系统三键错位）。放大后如需更多空间，由用户手动拉窗口。
