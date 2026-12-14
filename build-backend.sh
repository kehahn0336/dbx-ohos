#!/bin/sh
# dbx-ohos · 构建后端（dbx-web）为 aarch64-unknown-linux-ohos
# 用法: sh build-backend.sh
set -e
. /storage/Users/currentUser/project/dbx-ohos/env-ohos.sh
cd /storage/Users/currentUser/project/dbx-ohos/dbx 2>/dev/null
exec cargo build --release -p dbx-web \
  --no-default-features --features sqlite-bundled \
  --target aarch64-unknown-linux-ohos \
  --manifest-path /storage/Users/currentUser/project/dbx-ohos/dbx/Cargo.toml
