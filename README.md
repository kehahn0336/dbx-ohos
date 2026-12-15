# dbx-ohos — NextDB (from dbx) for HarmonyOS / OpenHarmony

**English** | [中文](README.zh-CN.md)

Community port of the open-source multi-database client [t8y2/dbx](https://github.com/t8y2/dbx) (Rust + Vue 3, Apache-2.0) to **HarmonyOS / OpenHarmony** (PC, tablet, and landscape phone). Distributed on AppGallery as **NextDB(from dbx)**, currently at **v1.3.5** (tracking upstream `v0.6.61`).

> This repository maintains **only the patch stack (`patches/`), the HarmonyOS host shell (`hap/`), and the build/verification toolchain (`tools/`)**, rather than forking upstream source code directly. Every upstream change is explicitly tracked as an auditable patch so upstream upgrades can be replayed cleanly.

---

## Key Features

- **80+ Databases Supported**: Retains full upstream support for MySQL, PostgreSQL, SQLite, Redis, MongoDB, Oracle, Dameng (DM8), Kingbase, ClickHouse, TDengine, DuckDB, ZooKeeper, Kafka, and more via native protocols and agent drivers.
- **In-Process Rust Backend + Native Child Process (NCP)**:
  - Because the HarmonyOS sandbox prohibits `execve` on bundled ELF binaries, `dbx-web` (Axum) is compiled into `libdbx_ohos_ffi.so` and launched in-process by ArkTS through a C++ NAPI bridge (`libdbxshell.so`), listening on pinned loopback ports (`127.0.0.1:38920–38922`).
  - 15 Go drivers and 2 Rust drivers (DuckDB / TDengine) run as NCP shared libraries (`.so`), while JDBC-based agents run out of the box on a bundled **full 69-module JRE 21** launched via `libdbx_jvm.so`.
- **Concurrent SSH Tunnels & Full Interactive Auth**: Uses a multiplexed SSE endpoint (`GET /api/ohos/events`) to eliminate ArkWeb's HTTP/1.1 6-connection-per-origin pool starvation when connecting multiple SSH-tunneled servers concurrently, and bridges first-time host-key verification (TOFU) and `keyboard-interactive` prompts natively.
- **Local Loopback MCP (Streamable HTTP)**: Optional built-in `/mcp` endpoint (disabled by default; enable in **Settings → MCP**) protected by a 64-char Bearer token and Host allowlist for local AI tools.
- **Native HarmonyOS Experience**: Layered day/night app icons, cold-start dark/light theme synchronization following the in-app theme setting (zero white flash in dark mode), native system file picker integration, PC freeform windows, and landscape immersive layout on phones.

---

## Architecture

```text
┌──────────────────── HAP Process (NextDB / com.kehahn.dbx) ─────────────────────┐
│                                                                                │
│   ArkTS (Index.ets + hostbridge.ets)                                           │
│      │  1. Unpack rawfile/webui.zip → filesDir/dbx-webui/<WEB_VERSION>/        │
│      │  2. Launch in-process backend via NAPI (127.0.0.1:38920)                │
│      ▼                                                                         │
│   libdbxshell.so (C++ NAPI Bridge) ──DT_NEEDED──▶ libdbx_ohos_ffi.so (Rust)    │
│                                                        │                       │
│                                                        ▼                       │
│                                                 dbx_web::serve() (Axum)        │
│                                                  ├── /api/** & /api/ohos/events│
│                                                  ├── /mcp (optional local MCP) │
│                                                  ├── NCP Agents (.so) & JRE 21 │
│                                                  └── ServeDir (static Vue UI)  │
│                                                        ▲                       │
│   ArkWeb <Web src="http://127.0.0.1:<port>/"> ─────────┘ (same-origin + bridge)│
└────────────────────────────────────────────────────────────────────────────────┘
```

---

## Repository Layout

```text
dbx-ohos/
├── patches/                 # 7 structured patches against t8y2/dbx + series + REGISTRY.md
├── hap/                     # HarmonyOS / OpenHarmony Stage-mode host project
│   ├── AppScope/            # App metadata, version, layered day/night icons & display name
│   ├── build-profile.example.json5  # Signing config template (copy to build-profile.json5)
│   └── entry/src/main/
│       ├── cpp/             # C++ NAPI bridge (dbx_bridge.cpp / dbx_ohos_ffi.h)
│       ├── ets/             # ArkTS lifecycle, host bridge, theme & safe-area adaptation
│       └── resources/       # Icons and packaged rawfile/webui.zip
├── tools/                   # Upstream sync, patch gen, seam audit, JRE & signing scripts
├── build.sh                 # All-in-one build entry (ffi | sync | hap | jre | sign | install)
├── build-ffi.sh             # Build Rust FFI cdylib + real dlopen verification
├── sync-ffi.sh              # Sync libdbx_ohos_ffi.so into hap/entry/libs/arm64-v8a/
├── env-ohos.sh              # OpenHarmony Rust / LLVM cross-compilation environment
├── MAINTENANCE.md           # Engineering maintenance & upstream upgrade handbook (ZH)
└── LICENSE                  # Apache-2.0 (matching upstream)
```

---

## Quick Build Guide

### 1. Prerequisites

- **OpenHarmony / HarmonyOS SDK** (API 12+, including `hvigorw` and native sysroot)
- **Rust toolchain** targeting `aarch64-unknown-linux-ohos` (see `env-ohos.sh` and `cargo-home/config.toml`)
- **OpenJDK 21** (for `hap-sign-tool.jar` signing and JRE module verification)
- **Signing config**: Copy `hap/build-profile.example.json5` to `hap/build-profile.json5` and fill in your own HarmonyOS debug/release signing materials (`hap/build-profile.json5` is gitignored).

### 2. Sync Upstream & Apply Patches

```sh
# Checkout upstream t8y2/dbx anchor (v0.6.61) and apply the 7 patches in patches/series
sh tools/sync-upstream.sh v0.6.61

# Audit upstream patch seams (Backend L3 <= 8, Frontend L3 <= 12)
sh tools/check-seams.sh
```

### 3. Build Backend, Frontend & Package

```sh
# 1) Build the in-process Rust backend and sync it into hap/entry/libs
sh build.sh ffi
sh build.sh sync

# 2) Build frontend assets and pack rawfile/webui.zip
#    (Always bump WEB_VERSION in hap/entry/src/main/ets/common/backend.ets when UI changes)
sh tools/build-frontend.sh
python3 tools/pack-webui.py dist-frontend hap/entry/src/main/resources/rawfile/webui.zip

# 3) Build a sideloadable JRE-bundled HAP and install via hdc
rm -rf hap/entry/build
bash tools/build-jre-hap.sh
hdc install -r .tmp/jre-hap/dbx-jre-signed.hap

# 4) Build an AppGallery release-signed .app (requires release signing config)
rm -rf hap/entry/build hap/build
bash tools/build-release-app.sh
```

For patch-stack engineering rules and upstream upgrade workflows, see [MAINTENANCE.md](MAINTENANCE.md) and [patches/REGISTRY.md](patches/REGISTRY.md).

---

## Credits & License

- Upstream project: [t8y2/dbx](https://github.com/t8y2/dbx) — huge thanks to the upstream author and community.
- Licensed under **Apache License 2.0**, matching upstream (see [LICENSE](LICENSE)).
