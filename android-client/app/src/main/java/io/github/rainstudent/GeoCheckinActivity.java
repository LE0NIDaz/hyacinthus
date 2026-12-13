package io.github.rainstudent;

import android.Manifest;
import android.app.Activity;
import android.content.pm.PackageManager;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.os.Bundle;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

import org.json.JSONObject;

import java.io.IOException;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

/** Location check-in flow: state, eligibility, locate, range check and submit. */
public final class GeoCheckinActivity extends Activity {
    private static final int PERMISSION = 1;

    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private TextView status;
    private TextView detail;
    private Button startButton;
    private ProgressBar progress;
    private LessonSession.Entry entry;
    private String site;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        Ui.applyTheme(this);
        site = getIntent().getStringExtra("site");
        String lessonId = getIntent().getStringExtra("lessonId");
        entry = lessonId == null ? null : LessonSession.get(lessonId);
        if (entry == null || site == null) {
            finish();
            return;
        }
        buildUi();
        if (hasPermission()) {
            startCheckIn();
        } else {
            requestPermissions(new String[]{Manifest.permission.ACCESS_FINE_LOCATION,
                    Manifest.permission.ACCESS_COARSE_LOCATION}, PERMISSION);
        }
    }

    private void buildUi() {
        Ui ui = Ui.of(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(20), dp(24), dp(20), dp(16));
        root.setBackgroundColor(ui.background);

        TextView title = new TextView(this);
        title.setText("位置签到（实验性）");
        title.setTextSize(20);
        title.setTextColor(ui.onSurface);
        root.addView(title);

        status = new TextView(this);
        status.setText("准备中…");
        status.setTextSize(16);
        status.setTextColor(ui.onSurface);
        status.setPadding(0, dp(20), 0, dp(8));
        root.addView(status);

        detail = new TextView(this);
        detail.setTextSize(14);
        detail.setTextColor(ui.onSurfaceVariant);
        root.addView(detail);

        progress = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        progress.setIndeterminate(true);
        progress.setVisibility(View.GONE);
        LinearLayout.LayoutParams progressParams = new LinearLayout.LayoutParams(-1, dp(4));
        progressParams.topMargin = dp(16);
        root.addView(progress, progressParams);

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER);
        bar.setPadding(0, dp(24), 0, 0);
        startButton = ui.filled(this, "开始签到", this::startCheckIn);
        bar.addView(startButton);
        bar.addView(ui.text(this, "关闭", this::finish));
        root.addView(bar);

        setContentView(root);
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(request, permissions, results);
        if (request != PERMISSION) return;
        if (hasPermission()) startCheckIn();
        else status.setText("未授予定位权限，无法完成位置签到");
    }

    private boolean hasPermission() {
        return checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
                || checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED;
    }

    private void startCheckIn() {
        if (!hasPermission()) {
            requestPermissions(new String[]{Manifest.permission.ACCESS_FINE_LOCATION,
                    Manifest.permission.ACCESS_COARSE_LOCATION}, PERMISSION);
            return;
        }
        startButton.setEnabled(false);
        progress.setVisibility(View.VISIBLE);
        detail.setText("");
        status.setText("正在获取签到状态…");
        io.execute(() -> {
            try {
                GeoCheckin.State state = GeoCheckin.state(getApplicationContext(), site, entry);
                if (!state.active()) {
                    finishWith(state.message());
                    return;
                }
                statusOnUi("正在检查签到资格…");
                GeoCheckin.Response eligibility =
                        GeoCheckin.eligibility(getApplicationContext(), site, entry);
                if (eligibility.body().optInt("code", -1) != 0) {
                    finishWith(GeoCheckin.describe(eligibility.body()));
                    return;
                }

                statusOnUi("正在获取定位…");
                Location location = locate();
                if (location == null) {
                    finishWith("无法获取定位，请检查系统定位开关和权限");
                    return;
                }
                double lat = location.getLatitude();
                double lng = location.getLongitude();
                double accuracy = location.getAccuracy();
                double distance = GeoCheckin.distanceMeters(lat, lng, state.centerLat(), state.centerLng());
                detailOnUi(String.format(java.util.Locale.CHINA,
                        "当前位置 %.6f, %.6f（精度约 %.0f 米）\n距签到中心约 %.0f 米，允许范围 %d 米",
                        lat, lng, accuracy, distance, state.radiusM()));

                statusOnUi("正在校验签到范围…");
                GeoCheckin.Response preview =
                        GeoCheckin.preview(getApplicationContext(), site, entry, lat, lng);

                if (distance > state.radiusM()) {
                    finishWith(String.format(java.util.Locale.CHINA,
                            "未进入签到范围（距离 %.0f 米，范围 %d 米）", distance, state.radiusM()));
                    return;
                }

                statusOnUi("正在提交签到…");
                GeoCheckin.Response submit = GeoCheckin.submit(getApplicationContext(), site, entry,
                        lat, lng, accuracy, "");
                if (submit.body().optInt("code", -1) == 0) {
                    statusOnUi("签到成功");
                    detailOnUi(String.format(java.util.Locale.CHINA,
                            "位置 %.6f, %.6f\n距中心 %.0f 米", lat, lng, distance));
                } else {
                    String message = GeoCheckin.describe(submit.body());
                    finishWith(message.trim().isEmpty() ? "签到失败（HTTP " + submit.status() + "）" : message);
                }
                if (preview.body().optInt("code", -1) != 0) {
                    // Server-side preview was unavailable; the local distance check above was used.
                    android.util.Log.d("RainGeo", "preview unavailable, used local range check");
                }
            } catch (IOException | RuntimeException e) {
                finishWith(e.getMessage() == null ? "位置签到失败" : e.getMessage());
            }
        });
    }

    private Location locate() {
        LocationManager manager = (LocationManager) getSystemService(LOCATION_SERVICE);
        if (manager == null) return null;
        Location best = null;
        long now = System.currentTimeMillis();
        for (String provider : new String[]{LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER}) {
            try {
                if (!manager.isProviderEnabled(provider)) continue;
                Location last = manager.getLastKnownLocation(provider);
                if (last != null && now - last.getTime() < 120000
                        && (best == null || last.getAccuracy() < best.getAccuracy())) {
                    best = last;
                }
            } catch (SecurityException ignored) {
            }
        }
        if (best != null) return best;

        CountDownLatch latch = new CountDownLatch(1);
        AtomicReference<Location> found = new AtomicReference<>();
        LocationListener listener = location -> {
            found.compareAndSet(null, location);
            latch.countDown();
        };
        for (String provider : new String[]{LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER}) {
            try {
                if (manager.isProviderEnabled(provider)) {
                    manager.requestSingleUpdate(provider, listener, Looper.getMainLooper());
                }
            } catch (SecurityException ignored) {
            }
        }
        try {
            latch.await(15, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        return found.get();
    }

    private void statusOnUi(String message) {
        runOnUiThread(() -> status.setText(message));
    }

    private void detailOnUi(String message) {
        runOnUiThread(() -> detail.setText(message));
    }

    private void finishWith(String message) {
        runOnUiThread(() -> {
            if (isFinishing() || isDestroyed()) return;
            status.setText(message);
            progress.setVisibility(View.GONE);
            startButton.setEnabled(true);
        });
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    @Override protected void onDestroy() {
        io.shutdownNow();
        super.onDestroy();
    }
}
