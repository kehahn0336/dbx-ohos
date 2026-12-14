/*
 * dbx-so-check —— 后端 .so 的「能不能真加载」验证器
 *
 * 为什么不能只看 .codesign 段：
 *   实测（2026-09-17）用 SDK 的 clang 直链（完全不走 ohos-link-wrapper）产出的
 *   .so【也带 .codesign 段】—— 那是 lld 插的占位段，鸿蒙装载时照样
 *   "Permission denied"。所以「有 .codesign 段 == 已签名」是错的判据，
 *   唯一可信的判据是：**真去 dlopen 它**。
 *
 * 用法: dbx-so-check <so路径>
 *   0 = 加载成功且 ABI 版本符号可调用
 *   1 = dlopen / dlsym 失败（签名无效、依赖缺失、ABI 不匹配）
 */

#include <dlfcn.h>
#include <stdio.h>

typedef int (*abi_fn)(void);

int main(int argc, char **argv) {
    if (argc < 2) {
        printf("usage: dbx-so-check <so>\n");
        return 2;
    }

    void *h = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        printf("FAIL dlopen: %s\n", dlerror());
        return 1;
    }
    printf("OK   dlopen\n");

    void *sym = dlsym(h, "dbx_ohos_abi_version");
    if (!sym) {
        printf("FAIL dlsym dbx_ohos_abi_version: %s\n", dlerror());
        return 1;
    }

    abi_fn fn = (abi_fn)sym;
    int v = fn();
    printf("OK   dbx_ohos_abi_version() = %d\n", v);

    if (v != 1) {
        printf("FAIL ABI 版本不是 1，NAPI 桥与后端不匹配\n");
        return 1;
    }

    printf("PASS\n");
    return 0;
}
