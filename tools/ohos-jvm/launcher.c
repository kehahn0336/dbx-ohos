// libdbx_jvm —— 鸿蒙上的 JVM 启动器（NCP 入口）
//
// 为什么需要它：鸿蒙沙箱不允许 execve 外来 ELF，官方 dbx 用 `java -jar agent.jar`
// 拉 JDBC agent 的方式在这里行不通；HNP 那条路在部分设备上装不上（实测 9568407）。
//
// 做法：把 JRE 当作**普通共享库**随 HAP 分发（libs/arm64-v8a/jre/），由 appspawn 起
// 同身份子进程 dlopen 本库并调用 Main → 进程内 dlopen libjvm → JNI_CreateJavaVM。
//
// 🔴 布局是硬约束：`-Djava.home=` 会被 HotSpot 忽略（java.home 由 libjvm.so 的**实际路径**
//    反推），所以磁盘上必须是
//        <jre>/lib/server/libjvm.so
//        <jre>/lib/modules
//    平铺或改名都会得到 "Failed setting boot class path."。
//
// entry_params 文本协议（由 Rust 侧 spawn_agent_process 生成）：
//     DBXJVM1
//     CWD\t<工作目录>
//     ENV\t<K=V>            （可多条）
//     ARG\t<参数>           （可多条，顺序即 java 参数顺序，含 `-jar <path>`）
// 参数里的 `-jar <path>` 由本程序解释：path 作为 Boot 的唯一应用参数，
// 其余参数全部原样交给 JVM。

#include <AbilityKit/native_child_process.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <link.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <pthread.h>

#include <hilog/log.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xD002
#define LOG_TAG "DBXJVM"

#define BOOT_CLASS "com/dbx/ohos/jvm/Boot"
#define MAX_ARGS 96

static char g_log[8192];
static size_t g_len;
#define LOG_PATH "/data/storage/el2/base/haps/entry/files/dbx/jvm-launcher.log"

static void say(const char *fmt, ...)
{
    char line[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if ((size_t)n > sizeof(g_log) - g_len - 2) n = (int)(sizeof(g_log) - g_len - 2);
    memcpy(g_log + g_len, line, (size_t)n);
    g_len += (size_t)n;
    g_log[g_len++] = '\n';
    g_log[g_len] = '\0';
    OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG, "%{public}s", line);
}

static void udp_send(const char *buf, size_t len)
{
    // 应用沙箱没有 /data/local/tmp，hilog 也不收子进程日志；
    // 改为把日志用 UDP 发回本机调试端口（后端本身就监听在 127.0.0.1，同一 netns）。
    if (len == 0) return;
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons(39999);
    a.sin_addr.s_addr = inet_addr("127.0.0.1");
    ssize_t ig = sendto(s, buf, len, 0, (struct sockaddr *)&a, sizeof(a));
    (void)ig;
    close(s);
}

static void udp_log(void)
{
    udp_send(g_log, g_len);
}

static void flush_log(void)
{
    int fd = open(LOG_PATH, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    if (fd >= 0) {
        ssize_t ig = write(fd, g_log, g_len);
        (void)ig;
        close(fd);
    }
    ssize_t ig2 = write(2, g_log, g_len);
    (void)ig2;
    udp_log();
}

// ---------------------------------------------------------------- fd 接线

static int name_is(const char *name, const char *a, const char *b)
{
    if (name == NULL) return 0;
    return strcmp(name, a) == 0 || strcmp(name, b) == 0;
}

static int move_above_std(int fd)
{
    if (fd > 2) return fd;
    return fcntl(fd, F_DUPFD, 3);
}

static void wire_stdio(NativeChildProcess_Args args)
{
    int in_fd = -1, out_fd = -1, idx = 0;
    for (NativeChildProcess_Fd *f = args.fdList.head; f != NULL; f = f->next, idx++) {
        if (name_is(f->fdName, "in", "stdin")) in_fd = f->fd;
        else if (name_is(f->fdName, "out", "stdout")) out_fd = f->fd;
        else if (idx == 0 && in_fd < 0) in_fd = f->fd;
        else if (idx == 1 && out_fd < 0) out_fd = f->fd;
    }
    if (in_fd < 0) in_fd = out_fd;
    if (out_fd < 0) out_fd = in_fd;

    int saved_in = in_fd >= 0 ? move_above_std(in_fd) : -1;
    int saved_out = out_fd >= 0 ? move_above_std(out_fd) : -1;
    if (saved_in >= 0) dup2(saved_in, 0);
    if (saved_out >= 0) dup2(saved_out, 1);
    if (saved_in > 2) close(saved_in);
    if (saved_out > 2 && saved_out != saved_in) close(saved_out);
    if (in_fd > 2 && in_fd != saved_in && in_fd != saved_out) close(in_fd);
    if (out_fd > 2 && out_fd != saved_out && out_fd != saved_in && out_fd != in_fd) close(out_fd);
}

// ---------------------------------------------------------------- 参数解析

static int starts_with(const char *s, const char *p)
{
    return strncmp(s, p, strlen(p)) == 0;
}

typedef struct {
    const char *args[MAX_ARGS];
    int nargs;
    const char *jar;
    const char *cwd;
} LaunchSpec;

static void parse_params(char *params, LaunchSpec *spec)
{
    spec->nargs = 0;
    spec->jar = NULL;
    spec->cwd = NULL;

    char *save = NULL;
    char *line = strtok_r(params, "\n", &save);
    if (line == NULL || !starts_with(line, "DBXJVM1")) {
        say("entry_params 格式不符（首行 %s）", line ? line : "(空)");
        return;
    }

    while ((line = strtok_r(NULL, "\n", &save)) != NULL) {
        char *tab = strchr(line, '\t');
        if (tab == NULL) continue;
        *tab = '\0';
        char *key = line;
        char *val = tab + 1;

        if (strcmp(key, "CWD") == 0) {
            spec->cwd = val;
        } else if (strcmp(key, "ENV") == 0) {
            char *eq = strchr(val, '=');
            if (eq != NULL) {
                *eq = '\0';
                setenv(val, eq + 1, 1);
            }
        } else if (strcmp(key, "ARG") == 0) {
            // `-jar <path>`：先把 -jar 当标记压进去，下一条 ARG 就是 jar，取走并弹出标记
            if (spec->nargs > 0 && strcmp(spec->args[spec->nargs - 1], "-jar") == 0) {
                spec->jar = val;
                spec->nargs--;
            } else if (spec->nargs < MAX_ARGS) {
                spec->args[spec->nargs++] = val;
            }
        }
    }
}

// ---------------------------------------------------------------- 主流程

typedef jint (*CreateJavaVMFn)(JavaVM **, void **, void *);

__attribute__((visibility("default"))) void Main(NativeChildProcess_Args args)
{
    g_len = 0; g_log[0] = '\0';
    say("=== dbx jvm launcher === pid=%d", (int)getpid());

    wire_stdio(args);

    // 一份副本：strtok 会改内容
    char *params = NULL;
    if (args.entryParams != NULL) {
        params = strdup(args.entryParams);
    }
    if (params == NULL) {
        say("没有 entryParams，无法启动");
        flush_log();
        return;
    }

    LaunchSpec spec;
    parse_params(params, &spec);
    say("jar=%s cwd=%s jvmArgs=%d", spec.jar ? spec.jar : "(无)",
        spec.cwd ? spec.cwd : "(无)", spec.nargs);
    if (spec.jar == NULL) { flush_log(); return; }

    if (spec.cwd != NULL && chdir(spec.cwd) != 0) {
        say("chdir(%s) 失败 errno=%d", spec.cwd, errno);
    }

    // 自身目录 = HAP 的 libs/arm64
    Dl_info info; memset(&info, 0, sizeof(info));
    const char *self = NULL;
    if (dladdr((void *)&Main, &info) != 0) self = info.dli_fname;
    if (self == NULL) { say("dladdr 失败"); flush_log(); return; }
    char libs_dir[768];
    snprintf(libs_dir, sizeof(libs_dir), "%s", self);
    char *sl = strrchr(libs_dir, '/');
    if (sl) *sl = '\0';
    say("libs=%s", libs_dir);

    char jre[1024];
    snprintf(jre, sizeof(jre), "%s/jre", libs_dir);

    // libz 的 SONAME 是 libz.so.1，而它在磁盘上叫 libz.so —— 先抢注，后续 NEEDED 就命中
    char z[1200];
    snprintf(z, sizeof(z), "%s/lib/libz.so", jre);
    if (dlopen(z, RTLD_NOW | RTLD_GLOBAL) == NULL) {
        say("预加载 libz 失败: %s（继续）", dlerror());
    }

    char jvm_path[1200];
    snprintf(jvm_path, sizeof(jvm_path), "%s/lib/server/libjvm.so", jre);
    void *jvm = dlopen(jvm_path, RTLD_NOW | RTLD_GLOBAL);
    if (jvm == NULL) { say("dlopen(libjvm) 失败: %s", dlerror()); flush_log(); return; }
    CreateJavaVMFn create = (CreateJavaVMFn)dlsym(jvm, "JNI_CreateJavaVM");
    if (create == NULL) { say("dlsym 失败: %s", dlerror()); flush_log(); return; }

    char cp[1200];
    snprintf(cp, sizeof(cp), "-Djava.class.path=%s/lib/dbx-boot.jar", jre);

    JavaVMOption opts[MAX_ARGS + 4];
    int n = 0;
    opts[n++].optionString = cp;

    int has_xmx = 0;
    for (int i = 0; i < spec.nargs; i++) {
        if (strncmp(spec.args[i], "-Xmx", 4) == 0) has_xmx = 1;
    }
    for (int i = 0; i < spec.nargs && n < MAX_ARGS + 1; i++) {
        opts[n++].optionString = (char *)spec.args[i];
    }
    // 兜底：即便 Rust 侧漏了，也保证有这几个。
    // -Xmx 放在**后面会覆盖用户值**，所以只在用户没给时才补。
    if (!has_xmx) opts[n++].optionString = (char *)"-Xmx256m";
    opts[n++].optionString = (char *)"-Dfile.encoding=UTF-8";
    opts[n++].optionString = (char *)"-XX:-UsePerfData";

    JavaVMInitArgs vm_args;
    vm_args.version = JNI_VERSION_1_8;
    vm_args.nOptions = n;
    vm_args.options = opts;
    vm_args.ignoreUnrecognized = JNI_TRUE;

    JavaVM *vm = NULL;
    JNIEnv *env = NULL;
    say("JNI_CreateJavaVM: %d 个选项", n);
    flush_log();
    jint rc = create(&vm, (void **)&env, &vm_args);
    if (rc != JNI_OK || vm == NULL || env == NULL) {
        say("JNI_CreateJavaVM 失败 rc=%d", (int)rc);
        flush_log();
        return;
    }
    say("JVM 已启动");

    jclass boot = (*env)->FindClass(env, BOOT_CLASS);
    if (boot == NULL) {
        say("找不到 %s", BOOT_CLASS);
        (*env)->ExceptionDescribe(env);
        flush_log();
        return;
    }
    jmethodID main_m = (*env)->GetStaticMethodID(env, boot, "main", "([Ljava/lang/String;)V");
    if (main_m == NULL) { say("找不到 Boot.main"); flush_log(); return; }

    jclass strClass = (*env)->FindClass(env, "java/lang/String");
    jobjectArray argv = (*env)->NewObjectArray(env, 1, strClass, NULL);
    (*env)->SetObjectArrayElement(env, argv, 0, (*env)->NewStringUTF(env, spec.jar));

    say("调用 Boot.main，开始跑 agent");
    flush_log();
    (*env)->CallStaticVoidMethod(env, boot, main_m, argv);
    if ((*env)->ExceptionCheck(env)) {
        say("agent 抛出未捕获异常");
        (*env)->ExceptionDescribe(env);
    }
    say("agent 退出，进程随 NCP 结束");
    flush_log();
}
