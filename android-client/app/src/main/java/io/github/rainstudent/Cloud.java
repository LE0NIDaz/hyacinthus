package io.github.rainstudent;

import android.content.Context;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * 自建云端客户端。地址对用户不可见：默认走域名，域名不可用时自动落到备用地址。
 * 只有用户在隐私说明里明确同意后，才会把雨课堂会话登记到云端。
 */
final class Cloud {
    private static final int CONSENT_UNKNOWN = 0;
    private static final int CONSENT_AGREE = 1;
    private static final int CONSENT_DECLINE = 2;

    record Job(String id, String status, int total, int verified, int ok, String grantReason) {}
    record Checkin(boolean ok, String lessonId, String classroomId, long at) {}
    record Answer(String choice, List<String> alternatives, double confidence,
                  String reason, String explain, String text) {}

    private Cloud() {}

    /** 当前构建是否有可用的云端地址（公开版需用户填写自建服务）。 */
    static boolean configured(Context context) {
        return !order(context).isEmpty();
    }

    /** 设置公开版的自建服务地址；传空串恢复未配置。 */
    static void setCustomServer(Context context, String url) {
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .putString("cloudCustom", url == null ? "" : url.trim())
                .remove("cloudPreferred")
                .apply();
    }

    static String customServer(Context context) {
        return context.getSharedPreferences("app", Context.MODE_PRIVATE)
                .getString("cloudCustom", "");
    }

    // ---------- 隐私授权 ----------

    static boolean consentDecided(Context context, String userId) {
        return consent(context, userId) != CONSENT_UNKNOWN;
    }

    static boolean consentAgreed(Context context, String userId) {
        return consent(context, userId) == CONSENT_AGREE;
    }

    static void setConsent(Context context, String userId, boolean agree) {
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .putInt("cloudConsent:" + userId, agree ? CONSENT_AGREE : CONSENT_DECLINE).apply();
    }

    private static int consent(Context context, String userId) {
        return context.getSharedPreferences("app", Context.MODE_PRIVATE)
                .getInt("cloudConsent:" + userId, CONSENT_UNKNOWN);
    }

    static void clearConsent(Context context, String userId) {
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .remove("cloudConsent:" + userId)
                .remove("cloudToken:" + userId)
                .apply();
    }

    /** 撤回共享：保留“仅本地”的选择，同时清掉本机令牌。 */
    static void revoke(Context context, String userId) {
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .putInt("cloudConsent:" + userId, CONSENT_DECLINE)
                .remove("cloudToken:" + userId)
                .apply();
    }

    /** 当前账号的客户端令牌（按账号隔离）。 */
    static String token(Context context, String userId) {
        return context.getSharedPreferences("app", Context.MODE_PRIVATE)
                .getString("cloudToken:" + userId, "");
    }

    private static void setToken(Context context, String userId, String value) {
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .putString("cloudToken:" + userId, value).apply();
    }

    static boolean registered(Context context, String userId) {
        return !token(context, userId).trim().isEmpty();
    }

    // ---------- 会话同步 ----------

    /** 同意共享后调用；每次登录/切换账号/启动都会刷新云端的 Cookie。 */
    static void syncSession(Context context, YktLogin.Session session, List<String> classroomIds)
            throws IOException {
        if (session == null || !consentAgreed(context, session.userId())) return;
        JSONObject body = new JSONObject();
        try {
            body.put("userId", session.userId());
            body.put("name", session.name());
            body.put("cookie", session.cookie());
            JSONArray ids = new JSONArray();
            for (String id : classroomIds) if (id != null && !id.trim().isEmpty()) ids.put(id);
            body.put("classroomIds", ids);
        } catch (Exception e) {
            throw new IOException("注册信息组装失败", e);
        }
        JSONObject response = request(context, "POST", "/api/users/self-register", body,
                token(context, session.userId()), 20000);
        String token = response.optString("clientToken", "");
        if (token.trim().isEmpty()) throw new IOException("服务端没有返回客户端令牌");
        setToken(context, session.userId(), token);
    }

    static void syncClassrooms(Context context, String userId, List<String> classroomIds)
            throws IOException {
        if (!registered(context, userId) || classroomIds.isEmpty()) return;
        JSONObject body = new JSONObject();
        try {
            JSONArray array = new JSONArray();
            for (String id : classroomIds) if (id != null && !id.trim().isEmpty()) array.put(id);
            body.put("classroomIds", array);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        request(context, "POST", "/api/me/classrooms", body, token(context, userId), 12000);
    }

    /** 同步 AI 自动答题偏好；云端按此决定是否代答。 */
    static void setPrefs(Context context, String userId, boolean autoAnswer) throws IOException {
        if (!registered(context, userId)) return;
        JSONObject body = new JSONObject();
        try {
            body.put("autoAnswer", autoAnswer);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        request(context, "POST", "/api/me/prefs", body, token(context, userId), 12000);
    }

    // ---------- 签到 ----------

    static String postQr(Context context, String userId, String classroomId, String qrContent)
            throws IOException {
        JSONObject body = new JSONObject();
        try {
            body.put("classroomId", classroomId);
            body.put("qrContent", qrContent);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        JSONObject response = request(context, "POST", "/api/qr", body, token(context, userId), 15000);
        String jobId = response.optString("jobId", "");
        if (jobId.trim().isEmpty()) throw new IOException("服务端没有返回任务号");
        return jobId;
    }

    static Job job(Context context, String userId, String jobId) throws IOException {
        JSONObject response = request(context, "GET", "/api/jobs/" + jobId, null,
                token(context, userId), 15000);
        JSONObject job = response.optJSONObject("job");
        if (job == null) throw new IOException("任务不存在");
        JSONObject grant = job.optJSONObject("grant");
        return new Job(job.optString("id"), job.optString("status"), job.optInt("total"),
                job.optInt("verified"), job.optInt("ok"),
                grant == null ? "" : (grant.optBoolean("granted") ? "granted" : grant.optString("reason")));
    }

    static Checkin lastCheckin(Context context, String userId) throws IOException {
        JSONObject response = request(context, "GET", "/api/me/checkin", null,
                token(context, userId), 12000);
        JSONObject checkin = response.optJSONObject("checkin");
        if (checkin == null) return null;
        return new Checkin(checkin.optBoolean("ok"), checkin.optString("lessonId"),
                checkin.optString("classroomId"), checkin.optLong("at"));
    }

    /** 撤回共享：删除服务端会话、课堂池与 AI 权限。 */
    static void revokeServer(Context context, String userId) throws IOException {
        if (!registered(context, userId)) return;
        request(context, "POST", "/api/me/revoke", new JSONObject(), token(context, userId), 12000);
    }

    /** 上报课堂结束，服务端会收回该课堂所有扫码用户的 AI 权限。 */
    static void reportLessonEnd(Context context, String userId, String lessonId) throws IOException {
        if (!registered(context, userId)) return;
        JSONObject body = new JSONObject();
        try {
            body.put("lessonId", lessonId);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        request(context, "POST", "/api/lessons/end", body, token(context, userId), 10000);
    }

    record AiStatus(boolean granted, boolean persistent, long until, long issuedAt,
                    String source) {}

    /** 当前账号是否有云端 AI 权限（常驻或本节课扫码获得）。 */
    static AiStatus aiStatus(Context context, String userId) throws IOException {
        if (!registered(context, userId)) return new AiStatus(false, false, 0, 0, "");
        JSONObject response = request(context, "GET", "/api/me/ai", null,
                token(context, userId), 10000);
        return new AiStatus(response.optBoolean("granted", false),
                response.optBoolean("persistent", false),
                response.optLong("until", 0),
                response.optLong("issuedAt", 0),
                response.optString("source", ""));
    }

    // ---------- AI ----------

    static Answer answer(Context context, String userId, String question, List<String> options,
                         String type, String imageBase64, String lessonId) throws IOException {
        JSONObject body = new JSONObject();
        try {
            body.put("mode", "answer");
            body.put("question", question);
            body.put("questionType", type);
            body.put("blankNum", 1);
            body.put("lessonId", lessonId == null ? "" : lessonId);
            if (imageBase64 != null && !imageBase64.trim().isEmpty()) body.put("image", imageBase64);
            JSONArray array = new JSONArray();
            for (String option : options) array.put(option);
            body.put("options", array);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        JSONObject response = request(context, "POST", "/api/ai/chat", body,
                token(context, userId), 120000);
        JSONObject answer = response.optJSONObject("answer");
        if (answer == null) throw new IOException("AI 没有返回结果");
        List<String> alternatives = new ArrayList<>();
        JSONArray array = answer.optJSONArray("alternatives");
        if (array != null) for (int i = 0; i < array.length(); i++) alternatives.add(array.optString(i));
        return new Answer(answer.optString("choice"), alternatives, answer.optDouble("confidence", 0),
                answer.optString("reason"), answer.optString("explain"), answer.optString("text"));
    }

    // ---------- 遥测与 OTA ----------

    static void postTelemetry(Context context, JSONArray events) throws IOException {
        JSONObject body = new JSONObject();
        try {
            body.put("events", events);
        } catch (Exception e) {
            throw new IOException("请求组装失败", e);
        }
        request(context, "POST", "/api/telemetry", body, null, 15000);
    }

    static JSONObject otaLatest(Context context) throws IOException {
        return request(context, "GET", "/api/ota/latest", null, null, 12000);
    }

    /** OTA 下载走同一套域名优先/备用地址逻辑。 */
    static void downloadOta(Context context, String name, File target, Progress progress)
            throws IOException {
        IOException last = null;
        for (String base : order(context)) {
            HttpURLConnection connection = null;
            try {
                connection = (HttpURLConnection) new URL(base + "/api/ota/file/" + name).openConnection();
                connection.setConnectTimeout(8000);
                connection.setReadTimeout(120000);
                int status = connection.getResponseCode();
                if (status != 200) throw new IOException("下载失败（HTTP " + status + "）");
                int total = connection.getContentLength();
                try (InputStream in = connection.getInputStream();
                     OutputStream out = new FileOutputStream(target)) {
                    byte[] buffer = new byte[16384];
                    int count;
                    int done = 0;
                    while ((count = in.read(buffer)) > 0) {
                        out.write(buffer, 0, count);
                        done += count;
                        if (progress != null) progress.onProgress(done, total);
                    }
                }
                markPreferred(context, base);
                return;
            } catch (IOException e) {
                last = e;
            } finally {
                if (connection != null) connection.disconnect();
            }
        }
        throw last == null ? new IOException("下载失败") : last;
    }

    interface Progress {
        void onProgress(int done, int total);
    }

    // ---------- 网络 ----------

    private static String primary(Context context) {
        String custom = customServer(context);
        return custom.trim().isEmpty() ? BuildConfig.CLOUD_DOMAIN : custom;
    }

    private static String fallback(Context context) {
        return customServer(context).trim().isEmpty() ? BuildConfig.CLOUD_FALLBACK : "";
    }

    private static List<String> order(Context context) {
        List<String> bases = new ArrayList<>();
        String primary = primary(context);
        if (primary.trim().isEmpty()) return bases;
        String fallback = fallback(context);
        int preferred = context.getSharedPreferences("app", Context.MODE_PRIVATE)
                .getInt("cloudPreferred", 0);
        if (preferred == 1 && !fallback.trim().isEmpty()) {
            bases.add(fallback);
            bases.add(primary);
        } else {
            bases.add(primary);
            if (!fallback.trim().isEmpty()) bases.add(fallback);
        }
        return bases;
    }

    private static void markPreferred(Context context, String base) {
        String fallback = fallback(context);
        int value = !fallback.trim().isEmpty() && base.equals(fallback) ? 1 : 0;
        context.getSharedPreferences("app", Context.MODE_PRIVATE).edit()
                .putInt("cloudPreferred", value).apply();
    }

    private static JSONObject request(Context context, String method, String path, JSONObject body,
                                      String token, int timeoutMs) throws IOException {
        List<String> bases = order(context);
        if (bases.isEmpty()) throw new IOException("未配置服务地址");
        IOException last = null;
        for (String base : bases) {
            try {
                JSONObject result = requestAt(base, method, path, body, token, timeoutMs);
                markPreferred(context, base);
                return result;
            } catch (ApiException e) {
                throw e;
            } catch (IOException e) {
                last = e;
            }
        }
        throw last == null ? new IOException("网络不可用") : last;
    }

    private static JSONObject requestAt(String base, String method, String path, JSONObject body,
                                        String token, int timeoutMs) throws IOException {
        HttpURLConnection connection = null;
        try {
            connection = (HttpURLConnection) new URL(base + path).openConnection();
            connection.setRequestMethod(method);
            connection.setConnectTimeout(5000);
            connection.setReadTimeout(timeoutMs);
            connection.setRequestProperty("Accept", "application/json");
            if (token != null && !token.trim().isEmpty()) connection.setRequestProperty("X-Client-Token", token);
            if (body != null) {
                connection.setDoOutput(true);
                connection.setRequestProperty("Content-Type", "application/json; charset=utf-8");
                try (OutputStream out = connection.getOutputStream()) {
                    out.write(body.toString().getBytes(StandardCharsets.UTF_8));
                }
            }
            int status = connection.getResponseCode();
            String text = read(status >= 400 ? connection.getErrorStream() : connection.getInputStream());
            JSONObject json;
            try {
                json = new JSONObject(text);
            } catch (Exception e) {
                throw new IOException("服务端返回异常（HTTP " + status + "）");
            }
            if (status >= 400 || json.optInt("code", -1) != 0) {
                String message = json.optString("msg", "");
                throw new ApiException(status, message.trim().isEmpty() ? "请求失败（HTTP " + status + "）" : message);
            }
            return json;
        } finally {
            if (connection != null) connection.disconnect();
        }
    }

    private static String read(InputStream input) throws IOException {
        if (input == null) return "";
        try (InputStream in = input; ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[8192];
            int count;
            while ((count = in.read(buffer)) > 0) out.write(buffer, 0, count);
            return out.toString(StandardCharsets.UTF_8.name());
        }
    }

    /** 业务错误不再切换地址，避免把 403 当成网络故障重试。 */
    static final class ApiException extends IOException {
        final int status;

        ApiException(int status, String message) {
            super(message);
            this.status = status;
        }
    }
}
