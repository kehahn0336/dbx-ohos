# dbx-ohos 工程维护手册

一句话：**上游只有一个干净镜像，我们的全部鸿蒙适配都在 7 条补丁和 `hap/` 壳里。**
升级 = 换锚点 + 重放补丁 + 核查接缝 + 重编构建，不靠回忆。

---

## 一、目录职责

| 路径 | 是什么 | 谁可以动 |
|---|---|---|
| `mirror/` | 上游 `t8y2/dbx` 的裸镜像（全历史，支撑 `work/` 的 worktree） | 仅 `tools/sync-upstream.sh` fetch；**禁止手动删除** |
| `work/` | 唯一源码工作树（`mirror/` 的 worktree：上游锚点 + 7 条补丁） | 改后端 Rust、Go agent、前端 Vue 源码都在这里 |
| `patches/` | 补丁栈（7 条补丁 + `series` + `REGISTRY.md`） | **唯一真源**；改动 `work/` 后必须用 `gen-patch.sh` 回写 |
| `hap/` | 鸿蒙壳工程（ArkTS + NAPI C++ + 图标与 `rawfile/webui.zip`） | 正常开发与直接提交 |
| `.cache/` | `hap-sign-tool.jar` 与内置 69 模块 JRE（`.cache/ohos-jre/`） | 签名与 JRE 注入必用，不要删 |
| `dist-frontend/` | 最新构建好的前端静态产物（由 `tools/build-frontend.sh` 产出） | `tools/pack-webui.py` 打包入 `hap/.../webui.zip` |
| `spike/bridge/` & `spike/ssh-probe/` | 宿主桥与 SSH 隧道回归验证脚本（`spike/offline-agents/` 仅作 JRE 模块校验） | 可选测试 |

> 历史说明：早期的 `dbx/`（v0.6.15 旧树）与 `spike/webpatch/`（改打包后 JS 字符串方案）均已退役，**不要再用**。前端改动现全部在 `work/apps/desktop/src/` 中以源码方式维护，并统一落入 `patches/0011-frontend-ohos-bridge.patch`。

---

## 二、日常开发与升级核心命令

### 1. 上游同步与补丁栈
```sh
# 切换/升级上游锚点（先 dry-run 试算）
sh tools/sync-upstream.sh v0.6.70 --dry-run
sh tools/sync-upstream.sh v0.6.70

# 接缝审计（硬阈值：后端 L3 ≤ 8、前端 L3 ≤ 12）
sh tools/check-seams.sh

# 版本一致性核查（work/dbx-web、tauri.conf、WEB_VERSION、.so mtime）
sh tools/check-versions.sh

# 回写补丁（多条补丁共享 main.rs 时用 --hunks 按 OHOS-PATCH(<id>) 切分）
sh tools/gen-patch.sh --hunks 0007-ohos-policy-gate \
  crates/dbx-web/src/main.rs crates/dbx-web/src/ohos_events.rs \
  crates/dbx-web/src/ohos_policy.rs crates/dbx-web/src/routes/app_settings.rs

sh tools/gen-patch.sh 0011-frontend-ohos-bridge <前端变更文件列表...>
```

### 2. 构建与打包（后端 / 前端 / 侧载 HAP / AGC Release `.app`）
```sh
# ① 后端 Rust FFI（编 libdbx_ohos_ffi.so + 真 dlopen 验签 + 同步进 hap/entry/libs）
sh build.sh ffi
sh build.sh sync

# ② 前端 Vue 构建 + 打包 webui.zip（每次改前端必须同步 bump backend.ets 的 WEB_VERSION！）
sh tools/build-frontend.sh
python3 tools/pack-webui.py dist-frontend hap/entry/src/main/resources/rawfile/webui.zip

# ③ 侧载包（内嵌 JRE 21 + 19 个 .so + debug 证书签名，可 hdc install）
# 注意：修改 webui.zip / WEB_VERSION 后先清 hap/entry/build；且不要与 sync-ffi.sh 放同一条复合命令
rm -rf hap/entry/build
bash tools/build-jre-hap.sh
hdc install -r .tmp/jre-hap/dbx-jre-signed.hap

# ④ AGC 提审正式包（发布证书签名，生成 release/NextDB-<ver>-release.app，不可 hdc 侧载）
rm -rf hap/entry/build hap/build
bash tools/build-release-app.sh
```

> 注意：`sh build.sh hap` 只出不含 JRE 的裸 HAP（无法运行 JDBC 类驱动）；侧载请一律用 `bash tools/build-jre-hap.sh`（或 `sh build.sh jre`），上架请一律用 `bash tools/build-release-app.sh`。

### 3. 双轨远程同步（私有备份 + 公开开源）
```sh
# 轨道 A：推送完整 master 历史到私有备份仓（backup-github / backup-gitee / backup-gitcode）
sh tools/sync-private.sh

# 轨道 B：导出脱敏干净快照并推送三端公开仓（GitHub 自动默认英文 README，Gitee/GitCode 默认中文 README）
# 自动剥离 build-profile.json5 签名密文、AGC 内部材料、个人绝对路径与实验残留，并通过涉敏门禁
sh tools/sync-public.sh --push
```

---

## 三、升级上游锚点标准流程

1. 先看 `patches/REGISTRY.md` 的「失效条件」列，确认新版本是否能净减负或带来关键修复。
2. 跑 `sh tools/sync-upstream.sh <tag> --dry-run` 查看 7 条补丁的 apply 情况：
   - 仅行号漂移 → 在 `work/` 手工对齐后 `gen-patch.sh` 回写；
   - 上游已原生实现 → 删掉对应补丁、从 `patches/series` 移除并在 `REGISTRY.md` 标明取代版本。
3. 跑 `sh tools/check-seams.sh` 确保接缝数未超阈值，且每条补丁 `git -C work apply --check --reverse` 通过。
4. 依次重编后端（`build.sh ffi && build.sh sync`）、前端（`build-frontend.sh` + `pack-webui.py` + bump `WEB_VERSION`）、侧载验证（`build-jre-hap.sh`）与上架包（`build-release-app.sh`）。

---

## 四、硬规则

1. **只钉接缝，不搬逻辑**：对上游既有文件的改动尽量 ≤3 行，新增逻辑一律外挂到独立新文件/新 crate。
2. **所有上游改动点必须带 `// OHOS-PATCH(<id>)`**（TOML 用 `# OHOS-PATCH(<id>)`），供 `check-seams.sh` 对账与 `gen-patch.sh --hunks` 切分。
3. **补丁数只减不增**：当前固定 7 条，接缝上限 **后端 L3 ≤ 8、前端 L3 ≤ 12**。
4. **不用 `git rebase` / `git subtree`**：上游高频迭代，补丁栈可精确定位每条失效原因。
5. **`Cargo.lock` 不进补丁**；真实签名文件 `hap/build-profile.json5` 与证书材料 **绝不进入公开仓库**。

---

## 五、当前发布基线

| 项 | 值 |
|---|---|
| 应用显示名 / 包名 | **NextDB(from dbx)** / `com.kehahn.dbx` |
| 当前版本 | **1.3.5 / versionCode 1000035**（上游 `t8y2/dbx v0.6.61`） |
| 产品形态 | 统一 `self` 档（AI + 本机回环 HTTP MCP 默认关闭按需开启），当前 `WEB_VERSION = v91-self` |
| 驱动运行时 | 15 个 Go NCP `.so` + 2 个 Rust `.so`（DuckDB / TDengine）+ 内嵌全量 69 模块 JRE 21（`libdbx_jvm.so` 启动） |
| 签名脚本 JDK | `tools/sign-hap.sh` / `tools/sign-release.sh` 优先使用 `PATH` 中的 OpenJDK 21（支持 `DBX_SIGN_JAVA` 覆盖） |
