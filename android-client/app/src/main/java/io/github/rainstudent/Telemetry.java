package io.github.rainstudent;

import android.content.Context;
import android.os.Build;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * 轻量遥测：本地缓冲事件与崩溃栈，按批上传到自建服务。
 * 不采集页面内容、Cookie、输入文本；只记录版本、机型与错误栈。
 */
final class Telemetry {
    private static final String TAG = "Telemetry";
    private static final long MAX_BYTES = 512 * 1024;
    private static final long FLUSH_AT_BYTES = 64 * 1024;
    private static final Object LOCK = new Object();

    private static Context app;
    private static File file;
    private static Thread.UncaughtExceptionHandler previous;
    private static boolean uploading;

    private Telemetry() {}

    static void init(Context context) {
        synchronized (LOCK) {
            if (app != null) return;
            app = context.getApplicationContext();
            file = new File(app.getFilesDir(), "telemetry.jsonl");
            previous = Thread.getDefaultUncaughtExceptionHandler();
            Thread.setDefaultUncaughtExceptionHandler((thread, error) -> {
                error("crash", String.valueOf(error), error);
                flush(true);
                if (previous != null) previous.uncaughtException(thread, error);
            });
            event("app_start", "version " + BuildConfig.VERSION_NAME);
            flush(false);
        }
    }

    static void event(String name, String message) {
        record("info", name, message, "");
    }

    static void error(String name, String message, Throwable error) {
        record("error", name, message, error == null ? "" : Log.getStackTraceString(error));
    }

    private static void record(String level, String name, String message, String stack) {
        synchronized (LOCK) {
            if (file == null) return;
            try {
                JSONObject event = new JSONObject()
                        .put("at", System.currentTimeMillis())
                        .put("level", level)
                        .put("event", name)
                        .put("message", message == null ? "" : message)
                        .put("stack", stack == null ? "" : stack)
                        .put("device", device())
                        .put("appVersion", BuildConfig.VERSION_NAME);
                try (FileOutputStream out = new FileOutputStream(file, true)) {
                    out.write((event.toString() + "\n").getBytes(StandardCharsets.UTF_8));
                }
                if (file.length() > MAX_BYTES) rotate();
            } catch (Exception ignored) {
                // 遥测失败不允许影响业务
            }
        }
        if (file != null && file.length() > FLUSH_AT_BYTES) flush(false);
    }

    private static void rotate() {
        try {
            List<String> lines = readLines(file);
            int keep = lines.size() / 2;
            try (FileOutputStream out = new FileOutputStream(file, false)) {
                for (int i = lines.size() - keep; i < lines.size(); i++) {
                    out.write((lines.get(i) + "\n").getBytes(StandardCharsets.UTF_8));
                }
            }
        } catch (IOException ignored) {
            // 轮转失败就等下一条覆盖
        }
    }

    static void flush(boolean blocking) {
        synchronized (LOCK) {
            if (app == null || file == null || uploading) return;
            if (!file.exists() || file.length() == 0) return;
            File pending = new File(app.getFilesDir(), "telemetry.pending.jsonl");
            if (!file.renameTo(pending)) return;
            uploading = true;
            Runnable task = () -> {
                boolean ok = false;
                try {
                    JSONArray events = new JSONArray();
                    for (String line : readLines(pending)) {
                        try {
                            events.put(new JSONObject(line));
                        } catch (Exception ignored) {
                            // 跳过损坏行
                        }
                    }
                    if (events.length() > 0) {
                        Cloud.postTelemetry(app, events);
                        ok = true;
                    } else {
                        ok = true;
                    }
                } catch (Exception e) {
                    Log.d(TAG, "telemetry upload failed: " + e.getMessage());
                } finally {
                    synchronized (LOCK) {
                        uploading = false;
                        if (ok) {
                            //noinspection ResultOfMethodCallIgnored
                            pending.delete();
                        } else {
                            appendBack(pending);
                        }
                    }
                }
            };
            if (blocking) {
                task.run();
            } else {
                new Thread(task, "telemetry-flush").start();
            }
        }
    }

    private static void appendBack(File pending) {
        try (FileOutputStream out = new FileOutputStream(file, true);
             FileInputStream in = new FileInputStream(pending)) {
            byte[] buffer = new byte[8192];
            int count;
            while ((count = in.read(buffer)) > 0) out.write(buffer, 0, count);
        } catch (IOException ignored) {
            // 丢弃失败批次，避免无限堆积
        } finally {
            //noinspection ResultOfMethodCallIgnored
            pending.delete();
        }
    }

    private static List<String> readLines(File target) throws IOException {
        List<String> lines = new ArrayList<>();
        try (BufferedReader reader = new BufferedReader(
                new InputStreamReader(new FileInputStream(target), StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) if (!line.trim().isEmpty()) lines.add(line);
        }
        return lines;
    }

    private static String device() {
        return Build.MANUFACTURER + " " + Build.MODEL
                + "; Android " + Build.VERSION.RELEASE
                + "; SDK " + Build.VERSION.SDK_INT;
    }
}
