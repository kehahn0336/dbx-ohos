package com.dbx.ohos.jvm;

import java.io.File;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.PrintStream;
import java.io.PrintWriter;
import java.io.StringWriter;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.util.jar.JarFile;
import java.util.jar.Manifest;

/**
 * 替代 {@code java -jar} 的引导类。
 *
 * <p>鸿蒙上无法 exec 外部 java，JVM 是通过 JNI 嵌入进来的，所以没有 launcher 帮忙读
 * manifest、建 classloader。这个类只做那件事：从 jar 的 MANIFEST 里读 Main-Class，
 * 建一个隔离的 URLClassLoader，反射调用它的 main。
 *
 * <p><b>唯一的必需品</b>：{@code System.out} 必须用 {@link FileDescriptor#out} 重建。
 * 嵌入式 JVM（{@code JNI_CreateJavaVM}）里 {@code System.out} 默认没有绑到 fd 1，
 * agent 启动时要写的 {@code {"ready":true}} 会静默丢失，后端 {@code spawn()} 就一直等，
 * 30 秒后超时 —— 表现为「连不上数据库」，而真正原因跟数据库毫无关系。
 *
 * <p>另留一个**只在异常路径**触发的 UDP 出口（127.0.0.1:39999，没听众也无妨）：
 * appspawn 的 NCP 子进程不继承 stderr，出问题时这是唯一能拿到栈的通道。
 * 正常收发协议帧**不打任何日志**，避免常态化开销。
 *
 * <p>历史：这里曾挂过 stdout 逐帧 tap、心跳线程、驱动可见性探针和同 JVM 直连自检，
 * 用于定位「JRE 缺 java.desktop 导致达梦连不上」。问题已修（JRE 改全量模块），
 * 诊断代码随之移除，结论见 docs/OHOS-ENV-NOTES.md §21.6.8。
 */
public final class Boot {
    private Boot() {}

    private static void alert(String msg) {
        try (DatagramSocket s = new DatagramSocket()) {
            byte[] b = ("[Boot] " + msg + "\n").getBytes(StandardCharsets.UTF_8);
            s.send(new DatagramPacket(b, b.length, InetAddress.getByName("127.0.0.1"), 39999));
        } catch (Throwable ignored) {
        }
    }

    private static String stack(Throwable t) {
        StringWriter w = new StringWriter();
        t.printStackTrace(new PrintWriter(w));
        return w.toString();
    }

    public static void main(String[] args) throws Exception {
        Thread.setDefaultUncaughtExceptionHandler(
                (t, e) -> alert("UNCAUGHT in " + t.getName() + ": " + stack(e)));

        try {
            System.setOut(new PrintStream(
                    new FileOutputStream(FileDescriptor.out), true, "UTF-8"));
        } catch (Throwable e) {
            alert("rebuild System.out FAILED: " + e);
        }

        if (args.length < 1) {
            alert("usage: Boot <agent.jar> [args...]");
            System.exit(2);
        }
        File jar = new File(args[0]);
        if (!jar.isFile()) {
            alert("agent jar not found: " + jar);
            System.exit(2);
        }

        String mainClass;
        try (JarFile jf = new JarFile(jar)) {
            Manifest mf = jf.getManifest();
            mainClass = mf == null ? null : mf.getMainAttributes().getValue("Main-Class");
        }
        if (mainClass == null || mainClass.isEmpty()) {
            alert("no Main-Class in " + jar);
            System.exit(2);
        }

        URLClassLoader loader = new URLClassLoader(new URL[] {jar.toURI().toURL()},
                Boot.class.getClassLoader());
        Thread.currentThread().setContextClassLoader(loader);

        Class<?> target = Class.forName(mainClass, true, loader);
        Method main = target.getMethod("main", String[].class);

        String[] rest = new String[args.length - 1];
        System.arraycopy(args, 1, rest, 0, rest.length);

        try {
            main.invoke(null, (Object) rest);
        } catch (InvocationTargetException e) {
            Throwable cause = e.getCause() == null ? e : e.getCause();
            alert("agent main THREW: " + stack(cause));
            System.exit(1);
        }
        System.out.flush();
    }
}
