package io.github.rainstudent;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import android.widget.Toast;

import androidx.core.content.FileProvider;

import com.google.android.material.dialog.MaterialAlertDialogBuilder;

import org.json.JSONObject;

import java.io.File;

/** 云端 OTA：检查版本、下载 APK、交给系统安装。 */
final class Ota {
    private Ota() {}

    static void check(Activity activity) {
        if (!Cloud.configured(activity)) return;
        new Thread(() -> {
            try {
                JSONObject response = Cloud.otaLatest(activity.getApplicationContext());
                JSONObject ota = response.optJSONObject("ota");
                if (ota == null) return;
                int versionCode = ota.optInt("versionCode", 0);
                String apk = ota.optString("apk", "");
                if (versionCode <= BuildConfig.VERSION_CODE || apk.trim().isEmpty()) return;
                activity.runOnUiThread(() -> prompt(activity, ota, apk));
            } catch (Exception ignored) {
                // 离线或服务不可用时静默跳过
            }
        }, "ota-check").start();
    }

    private static void prompt(Activity activity, JSONObject ota, String apk) {
        if (activity.isFinishing() || activity.isDestroyed()) return;
        String version = ota.optString("versionName", "");
        String changelog = ota.optString("changelog", "");
        boolean force = ota.optBoolean("force", false);
        MaterialAlertDialogBuilder builder = new MaterialAlertDialogBuilder(activity)
                .setTitle("发现新版本 " + version)
                .setMessage(changelog.trim().isEmpty() ? "建议更新到最新版本。" : changelog)
                .setPositiveButton("下载并安装", (dialog, which) -> download(activity, apk));
        if (!force) builder.setNegativeButton("稍后", null);
        builder.setCancelable(!force).show();
    }

    private static void download(Activity activity, String apk) {
        File dir = new File(activity.getExternalFilesDir(null), "ota");
        if (!dir.exists() && !dir.mkdirs()) {
            Toast.makeText(activity, "无法创建下载目录", Toast.LENGTH_SHORT).show();
            return;
        }
        File target = new File(dir, "update.apk");
        MaterialAlertDialogBuilder progress = new MaterialAlertDialogBuilder(activity)
                .setTitle("正在下载更新")
                .setMessage("0%")
                .setCancelable(false);
        androidx.appcompat.app.AlertDialog dialog = progress.show();
        new Thread(() -> {
            try {
                Cloud.downloadOta(activity.getApplicationContext(), apk, target, (done, total) -> {
                    int percent = total > 0 ? Math.min(100, done * 100 / total) : 0;
                    activity.runOnUiThread(() -> dialog.setMessage(percent + "%"));
                });
                activity.runOnUiThread(() -> {
                    dialog.dismiss();
                    install(activity, target);
                });
            } catch (Exception e) {
                activity.runOnUiThread(() -> {
                    dialog.dismiss();
                    Toast.makeText(activity,
                            e.getMessage() == null ? "下载失败" : e.getMessage(),
                            Toast.LENGTH_LONG).show();
                });
            }
        }, "ota-download").start();
    }

    private static void install(Activity activity, File apk) {
        if (!activity.getPackageManager().canRequestPackageInstalls()) {
            try {
                Intent intent = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:" + activity.getPackageName()));
                activity.startActivity(intent);
                Toast.makeText(activity, "请允许安装未知应用后重新点击更新", Toast.LENGTH_LONG).show();
            } catch (Exception e) {
                Toast.makeText(activity, "请在系统设置中允许安装未知应用", Toast.LENGTH_LONG).show();
            }
            return;
        }
        Uri uri = FileProvider.getUriForFile(activity,
                activity.getPackageName() + ".files", apk);
        Intent intent = new Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        activity.startActivity(intent);
    }
}
