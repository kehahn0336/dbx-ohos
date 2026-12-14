#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 前端构建（源码 → webui.zip）
#
# 为什么需要这个脚本：鸿蒙沙箱里跑不了 pnpm/vite（没有 node 运行时权限、
# 且 hmdfs 不允许 exec），所以前端必须在**虚拟机**里构建，再把产物搬回来。
# 2026-10-31 这一整套是手工敲的（scp → ssh pnpm build → 拷回 → pack → bump），
# 每次都记错路径。这里固化下来。
#
# 前置：虚拟机已就绪（node 22 + pnpm + ~/dbx-build 里装好依赖），且宿主机能 ssh 过去。
#
# 用法：
#   sh tools/build-frontend.sh              # 构建 + 打 webui.zip + bump WEB_VERSION
#   sh tools/build-frontend.sh --no-pack    # 只构建，产物留在 dist-frontend/
#   sh tools/build-frontend.sh --no-bump    # 打包但不递增 WEB_VERSION
#
# 环境变量（一般不用改）：
#   DBX_VM_HOST   默认 hm@172.16.105.2
#   DBX_VM_DIR    默认 ~/dbx-build
#   DBX_VM_NODE   默认 /tmp/node-v22.13.0-linux-arm64/bin
#   DBX_VM_SHARE  默认 /mnt/linux_share（VM 里的宿主机共享目录挂载点）
#   DBX_VM_SSHKEY 默认 ~/.ssh/id_rsa
# ---------------------------------------------------------------------------
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
VM_HOST=${DBX_VM_HOST:-hm@172.16.105.2}
VM_DIR=${DBX_VM_DIR:-${BUILD_VM_HOME:-/home/builder}/dbx-build}
VM_NODE=${DBX_VM_NODE:-/tmp/node-v22.13.0-linux-arm64/bin}
VM_SHARE=${DBX_VM_SHARE:-/mnt/linux_share}
SSHKEY=${DBX_VM_SSHKEY:-$HOME/.ssh/id_rsa}
DIST_OUT=$R/dist-frontend

DO_PACK=1
DO_BUMP=1
for a in "$@"; do
  case "$a" in
    --no-pack) DO_PACK=0 ;;
    --no-bump) DO_BUMP=0 ;;
  esac
done

SSH="ssh -C -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i $SSHKEY"
SCP="scp -C -i $SSHKEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$1"; exit 1; }

# 0. 前置检查
[ -d "$R/work/apps/desktop/src" ] || die "缺 work/apps/desktop/src（先跑 sync-upstream.sh）"
$SSH "$VM_HOST" "true" 2>/dev/null || die "连不上虚拟机 $VM_HOST（检查 ssh / 地址 / 密钥）"

step "1/4 同步前端源码到虚拟机（work/ 是唯一真源，整目录覆盖）"
tar -C "$R/work/apps/desktop" -cf - src 2>/dev/null \
  | $SSH "$VM_HOST" "rm -rf $VM_DIR/apps/desktop/src && mkdir -p $VM_DIR/apps/desktop && tar -C $VM_DIR/apps/desktop -xf -" \
  || die "源码同步失败"
echo "  已覆盖 $VM_DIR/apps/desktop/src"

step "2/4 在虚拟机里构建（rolldown，约 25s）"
$SSH "$VM_HOST" "export PATH=$VM_NODE:\$HOME/.local/bin:\$PATH; cd $VM_DIR && pnpm build 2>&1 | tail -4" \
  || die "pnpm build 失败"

step "3/4 取回产物"
# ⚠️ 不要在这里接 `| head -1` / `| grep`：head 提前关闭管道会给 cp 发 SIGPIPE，
#    整步卡死不返回（2026-11-01 实测：dist 早已就绪，脚本却挂 7 分钟）。
#    `preserving times ... Operation not permitted` 是 hmdfs 共享目录的已知噪音，忽略即可。
$SSH "$VM_HOST" "rm -rf $VM_SHARE$R/dist-frontend && cp -a $VM_DIR/dist $VM_SHARE$R/dist-frontend 2>/dev/null; echo done" >/dev/null
[ -f "$R/dist-frontend/index.html" ] || die "产物没取回来（检查 $VM_SHARE 是否挂到了 $R）"
echo "  产物 $(du -sh "$R/dist-frontend" | cut -f1) → dist-frontend/"

[ "$DO_PACK" = 0 ] && { echo; echo "✓ 只构建（--no-pack）"; exit 0; }

step "4/4 打 webui.zip（并递增 WEB_VERSION）"
# ⚠️ 不要给 pack-webui 接 `| grep`：它会输出进度行，管道一缓冲，脚本看起来像卡死
#    （2026-11-01 实测：前 3 步 2 分钟做完，第 4 步挂在那不动）。
python3 "$R/tools/pack-webui.py" "$R/dist-frontend" \
  "$R/hap/entry/src/main/resources/rawfile/webui.zip" || die "pack-webui 失败"
ls -l "$R/hap/entry/src/main/resources/rawfile/webui.zip" | awk '{print "  webui.zip", $5, "bytes"}'

if [ "$DO_BUMP" = 1 ]; then
  python3 - "$R/hap/entry/src/main/ets/common/backend.ets" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
m = re.search(r"const WEB_VERSION = 'v(\d+)-self';", s)
if not m:
    print('  ⚠ 没找到 WEB_VERSION，跳过递增')
    sys.exit(0)
n = int(m.group(1)) + 1
s = s.replace(m.group(0), "const WEB_VERSION = 'v%d-self';" % n)
open(p, 'w', encoding='utf-8').write(s)
print('  WEB_VERSION → v%d-self（改了它必须清 hap/entry/build 再打 HAP）' % n)
PY
fi

printf '\n\033[32m✓ 前端产物就绪\033[0m\n'
echo "下一步：python3 -c \"import shutil;shutil.rmtree('hap/entry/build',True)\" && sh build.sh hap release"
echo "（必须清 build 缓存，否则 hvigor 会用旧的 WEB_VERSION 和旧的 rawfile）"
