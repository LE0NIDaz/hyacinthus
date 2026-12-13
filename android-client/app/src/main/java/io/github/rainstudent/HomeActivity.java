package io.github.rainstudent;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.webkit.CookieManager;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.appcompat.app.AppCompatActivity;
import androidx.core.content.ContextCompat;

import com.google.android.material.dialog.MaterialAlertDialogBuilder;
import com.google.android.material.materialswitch.MaterialSwitch;

import java.io.IOException;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Main shell: lessons, cached courseware and settings in a Material 3 style. */
public final class HomeActivity extends AppCompatActivity {
    private static final String DEFAULT_SITE = "https://www.yuketang.cn";
    private static final int MODE_LESSON = 0;
    private static final int MODE_CHECKIN = 1;
    private static final int MODE_GEO = 2;

    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private Ui ui;
    private String site;
    private FrameLayout content;
    private View lessonsPage;
    private View coursewarePage;
    private View settingsPage;
    private LinearLayout lessonsList;
    private LinearLayout coursewareList;
    private TextView lessonStatus;
    private TextView coursewareStatus;
    private TextView accountTitle;
    private TextView accountDetail;
    private TextView nodeDetail;
    private TextView cloudDetail;
    private TextView selfServerDetail;
    private MaterialSwitch aiSwitch;
    private TextView aiHint;
    private boolean aiBinding;
    private final List<View> tabs = new ArrayList<>();
    private int currentTab;
    private boolean busy;
    /** 课堂列表请求序号：切号或重新刷新后，旧请求的结果一律丢弃。 */
    private int lessonsGeneration;
    /** 当前列表对应的账号，用于在点击卡片时复核。 */
    private String lessonsAccount = "";
    private boolean consentChecked;
    private final Set<String> cloudPolling = new HashSet<>();
    private QrScanDialog scanDialog;
    private RainClassroom.Lesson pendingScanLesson;
    private String pendingScanSite;

    @Override protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        Telemetry.init(this);
        Ui.applyTheme(this);
        ui = Ui.of(this);
        site = getSharedPreferences("app", MODE_PRIVATE)
                .getString("site", DEFAULT_SITE);
        syncCookies();
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(ui.background);
        root.setOnApplyWindowInsetsListener((view, inset) -> {
            Insets safe = inset.getInsets(WindowInsets.Type.systemBars()
                    | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom);
            return inset;
        });
        setContentView(root);
        root.requestApplyInsets();

        root.addView(buildHeader(), new LinearLayout.LayoutParams(-1, Ui.dp(this, 72)));

        content = new FrameLayout(this);
        root.addView(content, new LinearLayout.LayoutParams(-1, 0, 1));
        lessonsPage = buildLessonsPage();
        coursewarePage = buildCoursewarePage();
        settingsPage = buildSettingsPage();
        content.addView(lessonsPage);
        content.addView(coursewarePage);
        content.addView(settingsPage);

        root.addView(buildNavigation(), new LinearLayout.LayoutParams(-1, Ui.dp(this, 72)));
        showTab(0);
    }

    @Override protected void onResume() {
        super.onResume();
        if (consentChecked) return;
        consentChecked = true;
        YktLogin.Session session = YktLogin.load(this);
        if (session != null) {
            if (!Cloud.consentDecided(this, session.userId())) {
                showConsentDialog(session, null);
            } else if (Cloud.consentAgreed(this, session.userId())) {
                syncSessionSilently(session);
            }
        }
        Ota.check(this);
    }

    /** Restore the saved app session into the WebView cookie store after a process restart. */
    private void syncCookies() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) return;
        CookieManager manager = CookieManager.getInstance();
        for (String pair : session.cookie().split("; ")) {
            if (pair.contains("=")) manager.setCookie(site, pair.trim());
        }
        manager.flush();
    }

    private View buildHeader() {
        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        header.setPadding(Ui.dp(this, 24), 0, Ui.dp(this, 24), 0);

        android.widget.ImageView logo = new android.widget.ImageView(this);
        logo.setImageResource(R.drawable.ic_logo);
        logo.setScaleType(android.widget.ImageView.ScaleType.FIT_CENTER);
        LinearLayout.LayoutParams logoParams =
                new LinearLayout.LayoutParams(Ui.dp(this, 44), Ui.dp(this, 44));
        logoParams.rightMargin = Ui.dp(this, 12);
        header.addView(logo, logoParams);

        LinearLayout titles = new LinearLayout(this);
        titles.setOrientation(LinearLayout.VERTICAL);
        titles.addView(ui.title(this, "风信子", 24));
        TextView subtitle = ui.body(this, "更好的雨课堂体验", ui.onSurfaceVariant, 13);
        titles.addView(subtitle);
        header.addView(titles);
        return header;
    }

    private View buildNavigation() {
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER);
        bar.setPadding(Ui.dp(this, 12), Ui.dp(this, 8), Ui.dp(this, 12), Ui.dp(this, 8));
        bar.setBackgroundColor(ui.surface);
        String[] labels = {"上课", "课件", "设置"};
        for (int i = 0; i < labels.length; i++) {
            final int index = i;
            TextView item = new TextView(this);
            item.setText(labels[i]);
            item.setTextSize(14);
            item.setGravity(Gravity.CENTER);
            item.setPadding(Ui.dp(this, 22), Ui.dp(this, 10), Ui.dp(this, 22), Ui.dp(this, 10));
            item.setOnClickListener(view -> showTab(index));
            LinearLayout holder = new LinearLayout(this);
            holder.setGravity(Gravity.CENTER);
            holder.addView(item);
            bar.addView(holder, new LinearLayout.LayoutParams(0, -1, 1));
            tabs.add(item);
        }
        return bar;
    }

    private void showTab(int index) {
        currentTab = index;
        lessonsPage.setVisibility(index == 0 ? View.VISIBLE : View.GONE);
        coursewarePage.setVisibility(index == 1 ? View.VISIBLE : View.GONE);
        settingsPage.setVisibility(index == 2 ? View.VISIBLE : View.GONE);
        for (int i = 0; i < tabs.size(); i++) {
            TextView item = (TextView) tabs.get(i);
            if (i == index) {
                item.setBackground(ui.rounded(ui.primaryContainer, 20, this));
                item.setTextColor(ui.onPrimaryContainer);
                item.setTypeface(android.graphics.Typeface.create("sans-serif-medium",
                        android.graphics.Typeface.NORMAL));
            } else {
                item.setBackgroundColor(Color.TRANSPARENT);
                item.setTextColor(ui.onSurfaceVariant);
                item.setTypeface(android.graphics.Typeface.create("sans-serif",
                        android.graphics.Typeface.NORMAL));
            }
        }
        if (index == 0) refreshLessons();
        else if (index == 1) refreshCourseware();
        else refreshSettings();
    }

    private View buildLessonsPage() {
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(Ui.dp(this, 20), Ui.dp(this, 8), Ui.dp(this, 20), Ui.dp(this, 24));

        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.addView(ui.title(this, "正在上课", 20), new LinearLayout.LayoutParams(0, -2, 1));
        row.addView(ui.text(this, "刷新", this::refreshLessons));
        page.addView(row);

        lessonStatus = ui.body(this, "正在读取登录状态…", ui.onSurfaceVariant, 13);
        lessonStatus.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 12));
        page.addView(lessonStatus);

        lessonsList = new LinearLayout(this);
        lessonsList.setOrientation(LinearLayout.VERTICAL);
        page.addView(lessonsList);
        scroll.addView(page);
        return scroll;
    }

    private View buildCoursewarePage() {
        ScrollView scroll = new ScrollView(this);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(Ui.dp(this, 20), Ui.dp(this, 8), Ui.dp(this, 20), Ui.dp(this, 24));
        page.addView(ui.title(this, "已缓存课件", 20));
        coursewareStatus = ui.body(this, "缓存保留 12 小时，最多 5 节", ui.onSurfaceVariant, 13);
        coursewareStatus.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 12));
        page.addView(coursewareStatus);
        coursewareList = new LinearLayout(this);
        coursewareList.setOrientation(LinearLayout.VERTICAL);
        page.addView(coursewareList);
        scroll.addView(page);
        return scroll;
    }

    private View buildSettingsPage() {
        ScrollView scroll = new ScrollView(this);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(Ui.dp(this, 20), Ui.dp(this, 8), Ui.dp(this, 20), Ui.dp(this, 24));

        page.addView(section("账号"));
        LinearLayout account = card();
        accountTitle = ui.title(this, "未登录", 17);
        account.addView(accountTitle);
        accountDetail = ui.body(this, "扫码登录后可使用签到与实时课堂", ui.onSurfaceVariant, 13);
        accountDetail.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 12));
        account.addView(accountDetail);
        LinearLayout accountActions = new LinearLayout(this);
        accountActions.setOrientation(LinearLayout.VERTICAL);
        LinearLayout accountRow1 = new LinearLayout(this);
        accountRow1.setGravity(Gravity.CENTER_VERTICAL);
        accountRow1.addView(ui.filled(this, "扫码登录", this::login));
        // Phone login is kept in the code base but hidden until the mobile captcha
        // renders correctly inside a plain WebView.
        LinearLayout accountRow2 = new LinearLayout(this);
        accountRow2.setGravity(Gravity.CENTER_VERTICAL);
        accountRow2.addView(ui.text(this, "切换账号", this::switchAccount));
        accountRow2.addView(ui.text(this, "退出登录", this::logout));
        accountActions.addView(accountRow1);
        accountActions.addView(accountRow2);
        account.addView(accountActions);
        page.addView(account);

        page.addView(section("服务器"));
        LinearLayout node = card();
        nodeDetail = ui.body(this, site, ui.onSurface, 15);
        node.addView(nodeDetail);
        LinearLayout nodeActions = new LinearLayout(this);
        nodeActions.setGravity(Gravity.CENTER_VERTICAL);
        nodeActions.setPadding(0, Ui.dp(this, 8), 0, 0);
        nodeActions.addView(ui.text(this, "切换节点", this::chooseSite));
        node.addView(nodeActions);
        page.addView(node);

        page.addView(section("云端共享"));
        LinearLayout cloud = card();
        cloudDetail = ui.body(this, "仅本地模式", ui.onSurface, 15);
        cloud.addView(cloudDetail);
        TextView cloudHint = ui.body(this,
                "共享后，当前账号的雨课堂会话会加密保存在自建服务；同学扫到动态码时，"
                        + "云端会为同课堂成员自动签到，同时解锁 AI 辅助。可随时撤回，撤回后只保留本地功能。",
                ui.onSurfaceVariant, 12);
        cloudHint.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 10));
        cloud.addView(cloudHint);
        LinearLayout cloudRow = new LinearLayout(this);
        cloudRow.setGravity(Gravity.CENTER_VERTICAL);
        cloudRow.addView(ui.filled(this, "隐私说明", this::showPrivacy));
        cloudRow.addView(ui.text(this, "撤回共享", this::revokeSharing));
        cloud.addView(cloudRow);
        page.addView(cloud);

        if (!BuildConfig.CLOUD_BUILTIN) {
            page.addView(section("自建服务"));
            LinearLayout self = card();
            selfServerDetail = ui.body(this, "未配置", ui.onSurface, 15);
            self.addView(selfServerDetail);
            TextView selfHint = ui.body(this,
                    "开源版不内置任何服务地址。部署 server/ 后填写你的服务地址即可启用云端签到。",
                    ui.onSurfaceVariant, 12);
            selfHint.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 8));
            self.addView(selfHint);
            self.addView(ui.text(this, "设置地址", this::editCustomServer));
            page.addView(self);
        }

        page.addView(section("AI 辅助"));
        LinearLayout ai = card();
        LinearLayout aiRow = new LinearLayout(this);
        aiRow.setGravity(Gravity.CENTER_VERTICAL);
        aiRow.addView(ui.body(this, "自动答题", ui.onSurface, 15),
                new LinearLayout.LayoutParams(0, -2, 1));
        aiSwitch = new MaterialSwitch(this);
        aiRow.addView(aiSwitch);
        ai.addView(aiRow);
        aiHint = ui.body(this, "开启后，云端会在你未打开风信子时用本账号自动作答。"
                + "需要云端 AI 权限（用动态码扫码入课后自动获得）。"
                + "可能答错、提交过快或触发风控，请自行评估风险。", ui.onSurfaceVariant, 12);
        aiHint.setPadding(0, Ui.dp(this, 4), 0, 0);
        ai.addView(aiHint);
        aiSwitch.setOnCheckedChangeListener((button, checked) -> setAiAuto(checked));
        page.addView(ai);

        page.addView(section("网页"));
        LinearLayout web = card();
        web.addView(ui.body(this, "官方网页仅用于查看原始页面，日常功能都在本应用内。",
                ui.onSurfaceVariant, 13));
        LinearLayout webActions = new LinearLayout(this);
        webActions.setPadding(0, Ui.dp(this, 8), 0, 0);
        webActions.addView(ui.text(this, "打开雨课堂网页", this::openWeb));
        web.addView(webActions);
        page.addView(web);

        page.addView(section("存储"));
        LinearLayout storage = card();
        storage.addView(ui.body(this, "缓存课件可离线查看和导出 PDF。", ui.onSurfaceVariant, 13));
        LinearLayout storageActions = new LinearLayout(this);
        storageActions.setPadding(0, Ui.dp(this, 8), 0, 0);
        storageActions.addView(ui.text(this, "清空课件缓存", this::clearCache));
        storage.addView(storageActions);
        page.addView(storage);

        page.addView(section("关于"));
        LinearLayout about = card();
        about.addView(ui.body(this, "风信子 " + BuildConfig.VERSION_NAME
                + "（" + BuildConfig.VERSION_CODE + "）", ui.onSurface, 14));
        about.addView(ui.body(this, "GitHub 开源：ZYTEric/hyacinthus（AGPL-3.0）\n"
                        + "公开版不含自建服务、私密密钥与答题密钥。",
                ui.onSurfaceVariant, 12));
        about.addView(ui.body(this, "第三方组件：ZXing（Apache-2.0）、"
                        + "AndroidX / CameraX / Material Components（Apache-2.0）。\n"
                        + "图标：Rednotes Moonlight。\n"
                        + "雨课堂为学堂在线旗下产品，本项目与其无隶属关系。",
                ui.onSurfaceVariant, 12));
        LinearLayout aboutActions = new LinearLayout(this);
        aboutActions.setPadding(0, Ui.dp(this, 8), 0, 0);
        aboutActions.addView(ui.text(this, "打开开源项目", this::openRepo));
        about.addView(aboutActions);
        page.addView(about);

        scroll.addView(page);
        return scroll;
    }

    private TextView section(String text) {
        TextView view = ui.title(this, text, 15);
        view.setTextColor(ui.primary);
        view.setPadding(Ui.dp(this, 4), Ui.dp(this, 18), 0, Ui.dp(this, 8));
        return view;
    }

    private LinearLayout card() {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(Ui.dp(this, 18), Ui.dp(this, 16), Ui.dp(this, 18), Ui.dp(this, 16));
        card.setBackground(ui.outlined(ui.surface, ui.outline, 20, this));
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.bottomMargin = Ui.dp(this, 4);
        card.setLayoutParams(params);
        return card;
    }

    private void refreshLessons() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            lessonStatus.setText("未登录。请到「设置」扫码登录后再查看课堂。");
            lessonsList.removeAllViews();
            return;
        }
        lessonStatus.setText("正在加载课堂…");
        String activeSite = site;
        String accountKey = session.userId();
        int generation = ++lessonsGeneration;
        io.execute(() -> {
            try {
                List<RainClassroom.Lesson> lessons =
                        RainClassroom.activeLessons(getApplicationContext(), activeSite);
                runOnUiThread(() -> {
                    if (isFinishing() || isDestroyed() || !site.equals(activeSite)) return;
                    if (generation != lessonsGeneration) return;
                    YktLogin.Session current = YktLogin.load(this);
                    if (current == null || !current.userId().equals(accountKey)) return;
                    lessonsAccount = accountKey;
                    lessonsList.removeAllViews();
                    if (lessons.isEmpty()) {
                        lessonStatus.setText("当前没有正在授课的课堂");
                        return;
                    }
                    lessonStatus.setText("共 " + lessons.size() + " 节课堂");
                    for (RainClassroom.Lesson lesson : lessons) {
                        lessonsList.addView(lessonCard(lesson));
                    }
                    syncClassrooms(lessons);
                });
            } catch (IOException e) {
                runOnUiThread(() -> {
                    if (generation != lessonsGeneration) return;
                    lessonStatus.setText(
                            e.getMessage() == null ? "课堂加载失败" : e.getMessage());
                });
            }
        });
    }

    private View lessonCard(RainClassroom.Lesson lesson) {
        LinearLayout card = card();
        card.addView(ui.title(this, lesson.title(), 17));
        TextView id = ui.body(this, "课堂编号 " + lesson.id(), ui.onSurfaceVariant, 12);
        id.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 12));
        card.addView(id);
        LinearLayout actions = new LinearLayout(this);
        actions.setGravity(Gravity.CENTER_VERTICAL);
        actions.addView(ui.filled(this, "进入课堂", () -> enterLesson(lesson, MODE_LESSON)));
        actions.addView(ui.tonal(this, "签到", () -> enterLesson(lesson, MODE_CHECKIN)));
        actions.addView(ui.text(this, "位置签到（实验性）", () -> enterLesson(lesson, MODE_GEO)));
        actions.addView(ui.text(this, "网页", () -> openUrl(site + "/lesson/student/v3/" + lesson.id())));
        android.widget.HorizontalScrollView actionScroll = new android.widget.HorizontalScrollView(this);
        actionScroll.setHorizontalScrollBarEnabled(false);
        actionScroll.addView(actions);
        card.addView(actionScroll);
        return card;
    }

    private void enterLesson(RainClassroom.Lesson lesson, int mode) {
        if (busy) return;
        YktLogin.Session current = YktLogin.load(this);
        if (current == null) {
            toast("请先在设置中扫码登录");
            showTab(2);
            return;
        }
        if (!lessonsAccount.isEmpty() && !current.userId().equals(lessonsAccount)) {
            // 列表来自上一个账号：先刷新，避免用新账号操作旧列表里的课堂。
            toast("账号已切换，正在刷新课堂");
            refreshLessons();
            return;
        }
        busy = true;
        String activeSite = site;
        io.execute(() -> {
            if (mode == MODE_CHECKIN && alreadyCheckedIn(lesson)) {
                runOnUiThread(() -> {
                    busy = false;
                    showCheckedInDialog(lesson, activeSite);
                });
                return;
            }
            try {
                LessonSession.Entry entry =
                        RainClassroom.enterLesson(getApplicationContext(), activeSite, lesson);
                runOnUiThread(() -> {
                    busy = false;
                    if (isFinishing() || isDestroyed() || !site.equals(activeSite)) return;
                    if (entry == null) return;
                    if (mode == MODE_CHECKIN) {
                        new AlertDialog.Builder(this).setTitle("签到结果")
                                .setMessage("雨课堂已接受签到请求，可以在教师名单核对考勤。")
                                .setPositiveButton("知道了", null)
                                .setNeutralButton("打开网页", (dialog, which) -> openUrl(
                                        activeSite + "/lesson/student/v3/" + lesson.id()))
                                .show();
                    } else {
                        Intent intent = new Intent(this,
                                mode == MODE_GEO ? GeoCheckinActivity.class : LessonActivity.class);
                        intent.putExtra("site", activeSite);
                        intent.putExtra("lessonId", lesson.id());
                        startActivity(intent);
                    }
                });
            } catch (RainClassroom.DynamicQrException e) {
                runOnUiThread(() -> {
                    busy = false;
                    showQrScanDialog(lesson, activeSite);
                });
            } catch (IOException e) {
                String message = e.getMessage() == null ? "操作失败" : e.getMessage();
                runOnUiThread(() -> {
                    busy = false;
                    new AlertDialog.Builder(this).setTitle("操作失败").setMessage(message)
                            .setPositiveButton("知道了", null).show();
                });
            }
        });
    }

    /** 云端记录里当前课堂已经签到成功（15 分钟内）。 */
    private boolean alreadyCheckedIn(RainClassroom.Lesson lesson) {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null || !Cloud.registered(this, session.userId())) return false;
        try {
            Cloud.Checkin checkin = Cloud.lastCheckin(getApplicationContext(), session.userId());
            return checkin != null && checkin.ok()
                    && lesson.id().equals(checkin.classroomId())
                    && System.currentTimeMillis() - checkin.at() < 15 * 60 * 1000L;
        } catch (IOException e) {
            return false;
        }
    }

    private void showCheckedInDialog(RainClassroom.Lesson lesson, String activeSite) {
        new MaterialAlertDialogBuilder(this)
                .setTitle("已签到")
                .setMessage("云端已为当前账号完成签到。")
                .setNegativeButton("知道了", null)
                .setPositiveButton("仍要扫码签到", (dialog, which) -> showQrScanDialog(lesson, activeSite))
                .show();
    }

    private void refreshCourseware() {
        List<LessonSession.CachedLesson> lessons = LessonSession.cachedLessons(this);
        coursewareList.removeAllViews();
        if (lessons.isEmpty()) {
            coursewareStatus.setText("还没有缓存课件。进入实时课堂加载一次后会自动保存。");
            return;
        }
        coursewareStatus.setText("共 " + lessons.size() + " 份，保留 12 小时");
        SimpleDateFormat format = new SimpleDateFormat("MM-dd HH:mm", Locale.CHINA);
        for (LessonSession.CachedLesson lesson : lessons) {
            LinearLayout card = card();
            card.addView(ui.title(this, lesson.title(), 17));
            String lessonId = lesson.lessonId();
            String tail = lessonId.length() > 6 ? lessonId.substring(lessonId.length() - 6) : lessonId;
            TextView detail = ui.body(this, lesson.slides() + " 页 · "
                    + format.format(new Date(lesson.saved())) + " · 课堂 " + tail,
                    ui.onSurfaceVariant, 12);
            detail.setPadding(0, Ui.dp(this, 4), 0, Ui.dp(this, 12));
            card.addView(detail);
            LinearLayout actions = new LinearLayout(this);
            actions.setGravity(Gravity.CENTER_VERTICAL);
            actions.addView(ui.filled(this, "查看", () -> {
                Intent intent = new Intent(this, LessonActivity.class);
                intent.putExtra("site", site);
                intent.putExtra("lessonId", lesson.lessonId());
                startActivity(intent);
            }));
            actions.addView(ui.text(this, "删除", () -> {
                LessonSession.removeCached(this, lesson.lessonId());
                refreshCourseware();
            }));
            card.addView(actions);
            coursewareList.addView(card);
        }
    }

    private void refreshSettings() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            accountTitle.setText("未登录");
            accountDetail.setText("扫码登录后可使用签到与实时课堂");
        } else {
            accountTitle.setText(session.name().trim().isEmpty() ? session.userId() : session.name());
            String school = session.school().trim().isEmpty() ? "未绑定学校" : session.school();
            int count = YktLogin.accounts(this).size();
            accountDetail.setText(school + " · " + session.userId()
                    + (count > 1 ? " · 本机 " + count + " 个账号" : ""));
        }
        nodeDetail.setText(site);
        YktLogin.Session current = YktLogin.load(this);
        if (current == null) {
            cloudDetail.setText("未登录");
        } else if (Cloud.consentAgreed(this, current.userId())) {
            cloudDetail.setText(Cloud.registered(this, current.userId())
                    ? "已共享到云端" : "已同意共享，等待同步…");
        } else if (Cloud.consentDecided(this, current.userId())) {
            cloudDetail.setText("仅本地模式");
        } else {
            cloudDetail.setText("尚未选择共享方式");
        }
        if (selfServerDetail != null) {
            String custom = Cloud.customServer(this);
            selfServerDetail.setText(custom.trim().isEmpty() ? "未配置" : custom);
        }
        if (aiSwitch != null) {
            boolean usable = current != null && Cloud.consentAgreed(this, current.userId())
                    && Cloud.registered(this, current.userId());
            boolean enabled = current != null && getSharedPreferences("app", MODE_PRIVATE)
                    .getBoolean("aiAuto:" + current.userId(), false);
            aiBinding = true;
            aiSwitch.setEnabled(usable);
            aiSwitch.setChecked(usable && enabled);
            aiBinding = false;
            if (current == null) {
                aiHint.setText("登录后可设置云端自动答题。");
            } else if (!Cloud.consentAgreed(this, current.userId())) {
                aiHint.setText("需先开启云端共享，自动答题才能由云端执行。");
            } else if (!Cloud.registered(this, current.userId())) {
                aiHint.setText("正在同步会话，稍后即可开启。");
            } else {
                aiHint.setText("开启后，云端会在你未打开风信子时用本账号自动作答。"
                        + "需要云端 AI 权限（用动态码扫码入课后自动获得）。"
                        + "可能答错、提交过快或触发风控，请自行评估风险。");
                fetchAiStatus(current.userId());
            }
        }
    }

    /** 查询云端 AI 权限并更新说明文字。 */
    private void fetchAiStatus(String userId) {
        io.execute(() -> {
            try {
                Cloud.AiStatus status = Cloud.aiStatus(getApplicationContext(), userId);
                runOnUiThread(() -> {
                    if (aiHint == null) return;
                    YktLogin.Session session = YktLogin.load(this);
                    if (session == null || !session.userId().equals(userId)) return;
                    if (status.granted()) {
                        String detail = "";
                        if (!status.persistent() && status.issuedAt() > 0) {
                            SimpleDateFormat clock = new SimpleDateFormat("HH:mm", Locale.CHINA);
                            detail = "（" + clock.format(new Date(status.issuedAt())) + " 扫码获得"
                                    + (status.until() > 0
                                    ? "，" + clock.format(new Date(status.until())) + " 到期" : "")
                                    + "）";
                        }
                        String scope = status.persistent() ? "常驻云端 AI 权限" : "本节课云端 AI 权限";
                        aiHint.setText("当前已获得" + scope + detail + "。开启后，云端会在你未打开风信子时"
                                + "用本账号自动作答。可能答错、提交过快或触发风控，请自行评估风险。");
                    } else {
                        aiHint.setText("当前未获得云端 AI 权限，扫码入课后自动获得。"
                                + "开启后，云端会在你未打开风信子时用本账号自动作答。"
                                + "可能答错、提交过快或触发风控，请自行评估风险。");
                    }
                });
            } catch (IOException ignored) {
                // 离线时保留通用说明
            }
        });
    }

    private void setAiAuto(boolean enabled) {
        if (aiBinding) return;
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) return;
        getSharedPreferences("app", MODE_PRIVATE).edit()
                .putBoolean("aiAuto:" + session.userId(), enabled).apply();
        toast(enabled ? "已开启云端自动答题" : "已关闭云端自动答题");
        io.execute(() -> {
            try {
                Cloud.setPrefs(getApplicationContext(), session.userId(), enabled);
            } catch (IOException ignored) {
                // 网络恢复后下次切换会再同步
            }
        });
    }

    private void editCustomServer() {
        EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_TEXT_VARIATION_URI);
        input.setSingleLine(true);
        input.setHint("https://your-server.example");
        input.setText(Cloud.customServer(this));
        input.setPadding(Ui.dp(this, 16), Ui.dp(this, 8), Ui.dp(this, 16), Ui.dp(this, 8));
        new MaterialAlertDialogBuilder(this)
                .setTitle("自建服务地址")
                .setView(input)
                .setNegativeButton("取消", null)
                .setNeutralButton("清除", (dialog, which) -> applyCustomServer(""))
                .setPositiveButton("保存", (dialog, which) ->
                        applyCustomServer(input.getText().toString()))
                .show();
    }

    private void applyCustomServer(String raw) {
        String url = raw == null ? "" : raw.trim();
        if (!url.isEmpty() && !url.matches("https?://[^\\s]+")) {
            toast("地址需以 http:// 或 https:// 开头");
            return;
        }
        while (url.endsWith("/")) url = url.substring(0, url.length() - 1);
        Cloud.setCustomServer(this, url);
        android.content.SharedPreferences prefs = getSharedPreferences("app", MODE_PRIVATE);
        android.content.SharedPreferences.Editor editor = prefs.edit();
        for (String key : prefs.getAll().keySet()) {
            if (key.startsWith("cloudToken:")) editor.remove(key);
        }
        editor.apply();
        toast(url.isEmpty() ? "已清除自建服务" : "已保存自建服务");
        refreshSettings();
        YktLogin.Session session = YktLogin.load(this);
        if (session != null && Cloud.consentAgreed(this, session.userId())) {
            syncSessionSilently(session);
        }
    }

    private void login() {
        QrLoginDialog.show(this, site, session -> {
            applySession("登录成功：" + displayName(session));
        });
    }

    private static String displayName(YktLogin.Session session) {
        String name = session.name().trim().isEmpty() ? session.userId() : session.name();
        String tail = session.userId().length() > 6
                ? session.userId().substring(session.userId().length() - 6) : session.userId();
        return name + "（" + tail + "）";
    }

    /** Activate the stored session, refresh cookies and clear account-scoped lesson state. */
    private void applySession(String message) {
        syncCookies();
        LessonSession.clearAll();
        // 切号后立刻清空旧账号的课堂列表，避免界面在新账号下仍显示上一账号的数据。
        lessonsGeneration++;
        lessonsAccount = "";
        lessonsList.removeAllViews();
        lessonStatus.setText("正在加载课堂…");
        toast(message);
        refreshSettings();
        refreshLessons();
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) return;
        if (!Cloud.consentDecided(this, session.userId())) {
            showConsentDialog(session, null);
        } else if (Cloud.consentAgreed(this, session.userId())) {
            syncSessionSilently(session);
        }
    }

    private void switchAccount() {
        List<YktLogin.Session> accounts = YktLogin.accounts(this);
        if (accounts.size() <= 1) {
            toast("只有一个账号，请先扫码登录添加");
            return;
        }
        YktLogin.Session active = YktLogin.load(this);
        String[] labels = new String[accounts.size()];
        for (int i = 0; i < accounts.size(); i++) {
            YktLogin.Session session = accounts.get(i);
            labels[i] = displayName(session)
                    + (active != null && session.userId().equals(active.userId()) ? " · 当前" : "");
        }
        new AlertDialog.Builder(this).setTitle("切换账号")
                .setItems(labels, (dialog, which) -> {
                    YktLogin.Session target = accounts.get(which);
                    if (active != null && target.userId().equals(active.userId())) return;
                    YktLogin.setActive(this, target.userId());
                    applySession("已切换到 " + displayName(target));
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private void logout() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            toast("当前未登录");
            return;
        }
        boolean more = YktLogin.accounts(this).size() > 1;
        new AlertDialog.Builder(this).setTitle("退出当前账号")
                .setMessage(more
                        ? "退出后将自动切换到本机保存的其他账号。"
                        : "将清除本机保存的雨课堂会话，网页 Cookie 也会被清空。")
                .setNegativeButton("取消", null)
                .setPositiveButton("退出", (dialog, which) -> {
                    YktLogin.remove(this, session.userId());
                    YktLogin.Session next = YktLogin.load(this);
                    if (next != null) {
                        applySession("已切换到 " + displayName(next));
                    } else {
                        CookieManager.getInstance().removeAllCookies(null);
                        CookieManager.getInstance().flush();
                        LessonSession.clearAll();
                        toast("已退出登录");
                        refreshSettings();
                        refreshLessons();
                    }
                }).show();
    }

    private void syncClassrooms(List<RainClassroom.Lesson> lessons) {
        List<String> base = new ArrayList<>();
        collectClassroomIds(lessons, base);
        syncCloudPool(base);
    }

    /**
     * 把一组课堂登记到本机所有已同意共享的账号名下。
     * 关键点：并集而不是各账号各拉各的列表——小号常常还没进过这节课，
     * 各自拉 on-lesson 拿到空列表就会退出，云端代签池里因此只剩扫码者本人。
     */
    private void syncCloudPool(List<String> baseIds) {
        io.execute(() -> {
            YktLogin.Session active = YktLogin.load(this);
            for (YktLogin.Session account : YktLogin.accounts(this)) {
                if (!Cloud.consentAgreed(this, account.userId())) continue;
                List<String> ids = new ArrayList<>(baseIds);
                if (active == null || !account.userId().equals(active.userId())) {
                    try {
                        List<String> own = new ArrayList<>();
                        collectClassroomIds(RainClassroom.activeLessons(
                                getApplicationContext(), site, account), own);
                        for (String id : own) {
                            if (!ids.contains(id)) ids.add(id);
                        }
                    } catch (IOException ignored) {
                        // 该账号自己的列表拿不到，仍用并集登记
                    }
                }
                try {
                    // 即使这次的列表为空也注册一次：没有 clientToken 的账号永远不会被代签。
                    Cloud.syncSession(getApplicationContext(), account, ids);
                } catch (IOException ignored) {
                    // 网络恢复后下次刷新课堂会再同步
                }
            }
        });
    }

    private static void collectClassroomIds(List<RainClassroom.Lesson> lessons, List<String> ids) {
        for (RainClassroom.Lesson lesson : lessons) {
            ids.add(lesson.id());
            if (!lesson.classroomId().trim().isEmpty()) ids.add(lesson.classroomId());
        }
    }

    /** 直接在当前页弹出扫码框；同时继续等待云端代签。 */
    private void showQrScanDialog(RainClassroom.Lesson lesson, String activeSite) {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            toast("请先登录雨课堂");
            return;
        }
        if (ContextCompat.checkSelfPermission(this, android.Manifest.permission.CAMERA)
                != PackageManager.PERMISSION_GRANTED) {
            pendingScanLesson = lesson;
            pendingScanSite = activeSite;
            requestPermissions(new String[]{android.Manifest.permission.CAMERA}, 9);
            return;
        }
        openScanDialog(lesson, activeSite);
        waitCloudCheckin(lesson, MODE_LESSON);
    }

    private void openScanDialog(RainClassroom.Lesson lesson, String activeSite) {
        if (scanDialog != null) return;
        // 扫码发起云端 fan-out 之前，先把这节课登记到本机所有已同意共享的账号名下，
        // 否则云端只认识扫码者，其他账号不会被代签。
        List<String> base = new ArrayList<>();
        base.add(lesson.id());
        if (!lesson.classroomId().trim().isEmpty()) base.add(lesson.classroomId());
        syncCloudPool(base);
        scanDialog = QrScanDialog.show(this, activeSite, lesson.id(), lessonId -> {
            scanDialog = null;
            if (lessonId == null || lessonId.trim().isEmpty()) return;
            Intent intent = new Intent(this, LessonActivity.class);
            intent.putExtra("site", activeSite);
            intent.putExtra("lessonId", lessonId);
            startActivity(intent);
        });
    }

    @Override public void onRequestPermissionsResult(int requestCode, String[] permissions,
                                                    int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (requestCode != 9) return;
        if (results.length > 0 && results[0] == PackageManager.PERMISSION_GRANTED) {
            RainClassroom.Lesson lesson = pendingScanLesson;
            String activeSite = pendingScanSite;
            pendingScanLesson = null;
            pendingScanSite = null;
            if (lesson != null && activeSite != null) {
                openScanDialog(lesson, activeSite);
                waitCloudCheckin(lesson, MODE_LESSON);
            }
        } else {
            toast("需要相机权限才能扫码");
        }
    }

    /** 非扫码用户：后台轮询云端代签结果，成功即入课。 */
    private void waitCloudCheckin(RainClassroom.Lesson lesson, int mode) {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) return;
        String key = lesson.id();
        if (!cloudPolling.add(key)) return;
        long started = System.currentTimeMillis();
        new Thread(() -> {
            try {
                for (int i = 0; i < 30; i++) {
                    Thread.sleep(2000);
                    Cloud.Checkin checkin = Cloud.lastCheckin(getApplicationContext(),
                            session.userId());
                    // 只认本次等待之后产生的签到，避免把上一节课的结果当成这节
                    if (checkin != null && checkin.ok() && checkin.at() >= started - 120_000L) {
                        runOnUiThread(() -> {
                            if (isFinishing() || isDestroyed()) return;
                            if (scanDialog != null && scanDialog.isShowing()) {
                                // 扫码弹窗自己会收尾并进入课堂，避免提前关闭打断多轮补签
                                return;
                            }
                            if (scanDialog != null) {
                                scanDialog.dismiss();
                                scanDialog = null;
                            }
                            toast("已签到");
                            if (mode == MODE_LESSON) enterLesson(lesson, mode);
                        });
                        return;
                    }
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } catch (IOException ignored) {
                // 网络恢复后由下一次扫码或手动重试处理
            } finally {
                cloudPolling.remove(key);
            }
        }, "cloud-poll").start();
    }

    private void showPrivacy() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            toast("请先登录雨课堂");
            return;
        }
        showConsentDialog(session, null);
    }

    /** 首次登录或首次切换到此账号时弹出；也可从设置里再次打开。 */
    private void showConsentDialog(YktLogin.Session session, Runnable after) {
        boolean agreed = Cloud.consentAgreed(this, session.userId());
        new MaterialAlertDialogBuilder(this)
                .setTitle("云端共享说明")
                .setMessage("开启共享后：\n\n"
                        + "• 当前账号的雨课堂会话会被加密保存在自建服务；\n"
                        + "• 同学扫到动态码时，云端会为同课堂成员自动签到；\n"
                        + "• 共享会话可解锁 AI 辅助答题；\n"
                        + "• 每次登录或切换账号都会自动同步最新会话；\n"
                        + "• 可随时在设置里撤回，撤回后只保留本地功能。\n\n"
                        + "不同意也可以继续使用本机签到、课件和 PDF 导出。")
                .setNegativeButton("仅本地", (dialog, which) -> {
                    Cloud.setConsent(this, session.userId(), false);
                    refreshSettings();
                    toast("已选择仅本地模式");
                    if (after != null) after.run();
                })
                .setPositiveButton(agreed ? "保持共享" : "同意共享", (dialog, which) -> {
                    Cloud.setConsent(this, session.userId(), true);
                    syncSessionSilently(session);
                    if (after != null) after.run();
                })
                .show();
    }

    private void syncSessionSilently(YktLogin.Session session) {
        io.execute(() -> {
            try {
                Cloud.syncSession(getApplicationContext(), session, List.of());
                runOnUiThread(() -> {
                    toast("云端会话已同步");
                    refreshSettings();
                });
            } catch (IOException e) {
                String message = e.getMessage() == null ? "云端同步失败" : e.getMessage();
                runOnUiThread(() -> toast(message));
            }
        });
    }

    private void revokeSharing() {
        YktLogin.Session session = YktLogin.load(this);
        if (session == null) {
            toast("请先登录雨课堂");
            return;
        }
        if (!Cloud.consentAgreed(this, session.userId())) {
            toast("当前未开启共享");
            return;
        }
        new MaterialAlertDialogBuilder(this).setTitle("撤回共享")
                .setMessage("撤回后本机只保留本地功能，服务器上的加密会话、课堂池和 AI 权限会一并删除。")
                .setNegativeButton("取消", null)
                .setPositiveButton("撤回", (dialog, which) -> {
                    String uid = session.userId();
                    io.execute(() -> {
                        try {
                            Cloud.revokeServer(getApplicationContext(), uid);
                        } catch (IOException ignored) {
                            // 离线时至少清掉本机令牌
                        }
                        runOnUiThread(() -> {
                            Cloud.revoke(this, uid);
                            refreshSettings();
                            toast("已撤回共享");
                        });
                    });
                }).show();
    }

    private void chooseSite() {
        EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        input.setSingleLine(true);
        input.setText(site);
        new AlertDialog.Builder(this).setTitle("雨课堂节点").setView(input)
                .setNegativeButton("取消", null)
                .setPositiveButton("保存", (dialog, which) -> {
                    String value = input.getText().toString().trim();
                    Uri uri = Uri.parse(value.contains("://") ? value : "https://" + value);
                    if (!SlidePdf.rainHost(uri)) {
                        toast("请输入雨课堂官方 HTTPS 域名");
                        return;
                    }
                    site = "https://" + uri.getHost();
                    getSharedPreferences("app", MODE_PRIVATE).edit()
                            .putString("site", site).apply();
                    refreshSettings();
                    refreshLessons();
                }).show();
    }

    private void openWeb() {
        openUrl(site + "/web");
    }

    private void openUrl(String url) {
        Intent intent = new Intent(this, MainActivity.class);
        intent.putExtra("url", url);
        startActivity(intent);
    }

    private void openRepo() {
        openUrl("https://github.com/ZYTEric/hyacinthus");
    }

    private void clearCache() {
        LessonSession.clearCache(this);
        toast("课件缓存已清空");
        refreshCourseware();
    }

    private void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }

    @Override public void onBackPressed() {
        if (currentTab != 0) {
            showTab(0);
        } else {
            super.onBackPressed();
        }
    }

    @Override protected void onDestroy() {
        io.shutdownNow();
        super.onDestroy();
    }
}
