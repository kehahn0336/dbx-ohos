#!/bin/sh
# dbx-ohos · 一键构建（Rust 后端 → 校验签名 → 同步进 HAP → 打包 HAP）
#
# 用法：
#   sh build.sh              全流程
#   sh build.sh ffi          只构建并校验 Rust 后端 cdylib
#   sh build.sh hap [mode]   只打包轻量 HAP（不含内嵌 JRE；用 entry/libs 里已有的 .so）
#                            mode = debug（默认）| release；release 会吞 hilog.info
#                            产物同时拷成 NextDB-<版本号>-<mode>.hap 放进 release/
#   sh build.sh jre [--no-build]
#                            打包含内嵌 JRE 的侧载 HAP（JDBC 驱动可用，调用 tools/build-jre-hap.sh）
#   sh build.sh sign         只生成/刷新调试签名材料（需 devecocli 已登录）
#   sh build.sh install      构建 + 装机（自动探测在线 hdc 设备，可用 HDC_TARGET=<id> 指定）
#
# 前置：devecocli 已登录（devecocli auth status）。没登录时装不进设备，
#      但前两步仍能跑通。
set -e
R=/storage/Users/currentUser/project/dbx-ohos
. $R/env-ohos.sh

STEP=${1:-all}

do_sign_now() {
  echo "=== 生成调试签名材料（devecocli signature generate）==="
  # 这条命令不需要 DevEco Studio：只要 devecocli 登录过，就会一条龙
  # 生成 p12 → csr → 证书 → profile，并把 signingConfigs 写进 build-profile.json5。
  # profile 的 bundle-name 取自 AppScope/app.json5，证书链到 Huawei CBG Root CA G2
  # （设备信任的就是这个根）。
  node /storage/Users/currentUser/.workbuddy/tools/deveco-run.js $R/hap signature generate
}

do_ffi() {
  sh $R/build-ffi.sh
}

do_sync() {
  sh $R/sync-ffi.sh
}

do_hap() {
  # 第二个参数是构建模式：debug（默认）/ release。
  # release 会做优化、并**吞掉 hilog.info**（见技能 harmonyos-toolchain），
  # 所以日常排障用 debug、出交付包用 release。
  MODE=${2:-debug}
  echo "=== 打包 HAP（build-mode=${MODE}）==="
  # 打包前抹掉 .so 里残留的本机构建路径（OpenSSL 宏值 / 工具链回显 / CARGO_MANIFEST_DIR
  # 这三类 remap 够不到；详见 tools/scrub-so-paths.mjs 头部）。幂等，libs/ 已被 gitignore。
  node $R/tools/scrub-so-paths.mjs --scrub
  node /storage/Users/currentUser/.workbuddy/tools/deveco-run.js $R/hap build --build-mode $MODE
  HAP=$R/hap/entry/build/default/outputs/default/entry-default-signed.hap
  UNSIGNED=$R/hap/entry/build/default/outputs/default/entry-default-unsigned.hap
  if [ ! -f "$HAP" ]; then
    # 改过 bundleName 后本机签不出包（hvigor 00303074：app.json5 的 bundleName 与
    # 签名 profile 不匹配，而 profile 只能由 AGC 按包名重出）。这种场景要的是
    # 「未签名包交给 AGC 签」，所以显式开 DBX_ALLOW_UNSIGNED=1 时放行。
    if [ "${DBX_ALLOW_UNSIGNED:-0}" = "1" ] && [ -f "$UNSIGNED" ]; then
      echo "! 未产出签名包（多因 bundleName 与签名 profile 不匹配）—— 按 DBX_ALLOW_UNSIGNED=1 交付未签名包"
      ls -l "$UNSIGNED"
      node $R/tools/make-release.mjs --mode $MODE --unsigned
      return 0
    fi
    echo "【失败】没有产出已签名 HAP：$HAP" >&2
    echo "  常见原因：① 签名被跳过（SignHap <20ms）→ 删 entry/build 全量重建：" >&2
    echo "    node -e \"require('fs').rmSync('$R/hap/entry/build',{recursive:true,force:true})\"" >&2
    echo "  ② 改过 bundleName（签名 profile 不匹配）→ 用 DBX_ALLOW_UNSIGNED=1 出未签名包" >&2
    exit 1
  fi
  ls -l "$HAP"
  # 对外交付名：NextDB-<版本号>-<模式>.hap（版本号取自 AppScope/app.json5）
  node $R/tools/make-release.mjs --mode $MODE
  echo "提示：此 HAP 未注入内嵌 JRE（不含 JDBC 运行时）；需带 JRE 请用 \`sh build.sh jre\` 或 \`bash tools/build-release-app.sh\`。"
}

do_jre() {
  shift 2>/dev/null || true
  bash $R/tools/build-jre-hap.sh "$@"
}

do_install() {
  HAP=${1:-$R/hap/entry/build/default/outputs/default/entry-default-signed.hap}
  echo "=== 装机（hdc）==="
  TARGET=${HDC_TARGET:-}
  if command -v hdc >/dev/null 2>&1; then
    if [ -z "$TARGET" ]; then
      TARGET=$(hdc list targets -v 2>/dev/null | awk '$3=="Connected"{print $1; exit}')
    fi
    if [ -z "$TARGET" ]; then
      echo "【失败】未检测到在线 hdc 设备（请检查 hdc list targets -v 或指定 HDC_TARGET）" >&2
      exit 1
    fi
    echo "目标设备：$TARGET"
    hdc -t "$TARGET" install -r "$HAP"
  else
    BRIDGE="node /storage/Users/currentUser/.workbuddy/tools/hdc-bridge.js"
    $BRIDGE ping
    if [ -z "$TARGET" ]; then
      TARGET=$($BRIDGE call hdc list targets -v 2>/dev/null | awk '$3=="Connected"{print $1; exit}')
    fi
    if [ -z "$TARGET" ]; then
      echo "【失败】未检测到在线 hdc 设备（请指定 HDC_TARGET）" >&2
      exit 1
    fi
    echo "目标设备：$TARGET"
    $BRIDGE call hdc -t "$TARGET" install -r "$HAP"
  fi
}

case "$STEP" in
  ffi)     do_ffi ;;
  sync)    do_sync ;;
  hap)     do_hap "$1" "$2" ;;
  jre)     do_jre "$@" ;;
  sign)    do_sign_now ;;
  install) do_ffi; do_sync; do_hap "$1" "$2"; do_install ;;
  all)     do_ffi; do_sync; do_hap "$1" "$2" ;;
  *) echo "未知步骤：$STEP（可用：ffi|sync|hap|jre|sign|install|all）" >&2; exit 2 ;;
esac

echo
echo "=== 完成（$STEP）==="
