package io.github.rainstudent;

import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Official app-style login: QR pre-info, long-poll login and cookie collection.
 * A web session is not enough for lesson/checkin; the app login adds cookies such as sid.
 */
final class YktLogin {
    record Qr(String token, String imageUrl) {}
    record Session(String cookie, String userId, String name, String school, String server) {}
    private record Response(JSONObject json, Map<String, List<String>> headers) {}

    static final class ExpiredException extends IOException {
        ExpiredException() { super("二维码已失效，请刷新"); }
    }

    private static final String PREFS = "session";

    private YktLogin() {}

    static Session load(Context context) {
        List<Session> list = accounts(context);
        if (list.isEmpty()) return null;
        String active = prefs(context).get("activeUid", "");
        for (Session session : list) {
            if (session.userId().equals(active)) return session;
        }
        return list.get(0);
    }

    private static SecureStore prefs(Context context) {
        return new SecureStore(context, PREFS);
    }

    /** All accounts stored on this device, most recently used first. */
    static List<Session> accounts(Context context) {
        SecureStore prefs = prefs(context);
        List<Session> list = new ArrayList<>();
        String raw = prefs.get("accounts", "");
        if (!raw.trim().isEmpty()) {
            try {
                JSONArray rows = new JSONArray(raw);
                for (int i = 0; i < rows.length(); i++) {
                    JSONObject row = rows.optJSONObject(i);
                    if (row == null) continue;
                    String cookie = row.optString("cookie", "");
                    String uid = row.optString("uid", "");
                    if (cookie.trim().isEmpty() || uid.trim().isEmpty()) continue;
                    list.add(new Session(cookie, uid, row.optString("name", ""),
                            row.optString("school", ""), row.optString("server", "yuketang")));
                }
            } catch (JSONException ignored) {
            }
        }
        if (list.isEmpty()) {
            // Migrate the single-account layout written by earlier versions.
            String cookie = prefs.get("cookie", "");
            String uid = prefs.get("uid", "");
            if (!cookie.trim().isEmpty() && !uid.trim().isEmpty()) {
                Session legacy = new Session(cookie, uid, prefs.get("name", ""),
                        prefs.get("school", ""), prefs.get("server", "yuketang"));
                list.add(legacy);
                write(context, list, uid);
            }
        }
        return list;
    }

    static void setActive(Context context, String userId) {
        List<Session> list = accounts(context);
        write(context, list, userId);
    }

    static void remove(Context context, String userId) {
        List<Session> list = accounts(context);
        list.removeIf(session -> session.userId().equals(userId));
        String active = prefs(context).get("activeUid", "");
        String next = userId.equals(active) && !list.isEmpty() ? list.get(0).userId() : active;
        write(context, list, next);
    }

    static void clear(Context context) {
        prefs(context).clear();
    }

    private static void write(Context context, List<Session> list, String activeUid) {
        JSONArray rows = new JSONArray();
        Session active = null;
        for (Session session : list) {
            try {
                rows.put(new JSONObject()
                        .put("uid", session.userId())
                        .put("name", session.name())
                        .put("school", session.school())
                        .put("cookie", session.cookie())
                        .put("server", session.server()));
            } catch (JSONException ignored) {
            }
            if (session.userId().equals(activeUid)) active = session;
        }
        SecureStore prefs = prefs(context);
        prefs.put("accounts", rows.toString());
        prefs.putPlain("activeUid", active == null ? "" : active.userId());
        if (active == null) {
            prefs.remove("cookie");
            prefs.remove("uid");
            prefs.remove("name");
            prefs.remove("school");
            prefs.remove("server");
        } else {
            prefs.put("cookie", active.cookie());
            prefs.putPlain("uid", active.userId());
            prefs.putPlain("name", active.name());
            prefs.putPlain("school", active.school());
            prefs.putPlain("server", active.server());
        }
    }

    static Qr start(String site) throws IOException {
        Response response = get(site, "/api/v3/user/login/pre-info", null);
        int code = response.json().optInt("code", -1);
        JSONObject data = response.json().optJSONObject("data");
        String token = data == null ? "" : data.optString("token");
        String image = data == null ? "" : data.optString("qrImage");
        if (code != 0 || token.trim().isEmpty() || image.trim().isEmpty()) {
            throw new IOException("无法生成登录二维码（" + code + "）");
        }
        return new Qr(token, image);
    }

    static Bitmap image(String address) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestProperty("User-Agent", "Android");
        try {
            if (connection.getResponseCode() != 200) {
                throw new IOException("二维码图片加载失败，HTTP " + connection.getResponseCode());
            }
            try (InputStream input = connection.getInputStream()) {
                Bitmap bitmap = BitmapFactory.decodeStream(input);
                if (bitmap == null) throw new IOException("二维码图片无法解析");
                return bitmap;
            }
        } finally {
            connection.disconnect();
        }
    }

    static Session poll(Context context, String site, String token, AtomicBoolean cancelled)
            throws IOException {
        while (!cancelled.get()) {
            Response response = postLogin(site, token);
            int code = response.json().optInt("code", -1);
            if (code == 0) return finish(context, site, response);
            if (code == 50400) throw new ExpiredException();
            if (code != 50001 && code != 50002 && code != 50000 && code != -1) {
                throw new IOException("登录失败（" + code + "）");
            }
            sleep(1500);
        }
        throw new IOException("已取消登录");
    }

    private static Response postLogin(String site, String token) throws IOException {
        HttpURLConnection connection = open(site, "/api/v3/user/login");
        connection.setRequestMethod("POST");
        connection.setRequestProperty("Content-Type", "application/json");
        connection.setRequestProperty("x-client", "app");
        connection.setRequestProperty("xtbz", "ykt");
        connection.setReadTimeout(45000);
        byte[] body;
        try {
            body = new JSONObject().put("token", token).toString().getBytes(StandardCharsets.UTF_8);
        } catch (JSONException e) {
            throw new IOException("无法构造登录请求", e);
        }
        connection.setDoOutput(true);
        connection.setFixedLengthStreamingMode(body.length);
        try (OutputStream output = connection.getOutputStream()) {
            output.write(body);
        }
        return read(connection);
    }

    private static Session finish(Context context, String site, Response login) throws IOException {
        Map<String, String> jar = new LinkedHashMap<>();
        collect(login.headers(), jar);

        JSONObject data = null;
        try {
            Response info = get(site, "/v/course_meta/user_info", build(jar));
            collect(info.headers(), jar);
            data = info.json().optJSONObject("data");
        } catch (IOException ignored) {
            // Profile cookies are optional; the login response cookie is authoritative.
        }
        JSONObject profile = data == null ? null
                : data.optJSONObject("user_profile") != null ? data.optJSONObject("user_profile")
                : data.optJSONObject("user");
        JSONObject loginData = login.json().optJSONObject("data");
        String userId = profile == null ? "" : profile.optString("user_id", profile.optString("id"));
        if (userId.trim().isEmpty() && loginData != null) {
            userId = loginData.optString("user_id", loginData.optString("id"));
        }
        if (userId.trim().isEmpty()) throw new IOException("登录成功但无法确认账号，请重新扫码");
        String cookie = build(jar);
        if (cookie.trim().isEmpty()) throw new IOException("登录未返回会话 Cookie，请重新扫码");
        String school = profile == null ? "" : profile.optString("school");
        if (school.trim().isEmpty() && data != null) school = data.optString("school_name");
        Session session = new Session(cookie, userId,
                profile == null ? "" : profile.optString("name", profile.optString("nickname")),
                school, "yuketang");
        save(context, session);
        return session;
    }

    private static void save(Context context, Session session) {
        List<Session> list = accounts(context);
        list.removeIf(item -> item.userId().equals(session.userId()));
        list.add(0, session);
        write(context, list, session.userId());
    }

    private static Response get(String site, String path, String cookie) throws IOException {
        HttpURLConnection connection = open(site, path);
        if (cookie != null && !cookie.trim().isEmpty()) connection.setRequestProperty("Cookie", cookie);
        return read(connection);
    }

    private static HttpURLConnection open(String site, String path) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) new URL(site + path).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Referer", site + "/");
        connection.setRequestProperty("User-Agent", "Android");
        connection.setRequestProperty("brand", "google Pixel 9 Pro");
        connection.setRequestProperty("uuid", "");
        connection.setRequestProperty("buildnumber", "1610");
        connection.setRequestProperty("xtua", "client=app&tag=1.3.3&platform=Android");
        connection.setRequestProperty("systemversion", "16");
        connection.setRequestProperty("incremental", "14624737");
        connection.setRequestProperty("isphysicaldevice", "true");
        return connection;
    }

    private static Response read(HttpURLConnection connection) throws IOException {
        try {
            int status = connection.getResponseCode();
            InputStream input = status >= 400 ? connection.getErrorStream() : connection.getInputStream();
            if (input == null) throw new IOException("雨课堂未返回内容，HTTP " + status);
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int count;
            while ((count = input.read(buffer)) != -1) {
                if (output.size() + count > 1024 * 1024) throw new IOException("登录响应过大");
                output.write(buffer, 0, count);
            }
            if (status >= 300 && status < 400) throw new IOException("登录接口返回重定向，HTTP " + status);
            // ByteArrayOutputStream.toString(Charset) 是 API 33 才有的方法，
            // Android 12 上会抛 NoSuchMethodError，这里手动按 UTF-8 解码。
            JSONObject json = new JSONObject(new String(output.toByteArray(), StandardCharsets.UTF_8));
            return new Response(json, connection.getHeaderFields());
        } catch (JSONException e) {
            throw new IOException("登录响应格式不受支持", e);
        } catch (SocketTimeoutException e) {
            throw new IOException("登录请求超时，请重试", e);
        } finally {
            connection.disconnect();
        }
    }

    private static void collect(Map<String, List<String>> headers, Map<String, String> jar) {
        if (headers == null) return;
        for (Map.Entry<String, List<String>> entry : headers.entrySet()) {
            if (entry.getKey() == null || !entry.getKey().equalsIgnoreCase("set-cookie")) continue;
            for (String line : entry.getValue()) {
                for (String piece : line.split(",(?=[^;]+=[^;]+)")) {
                    String pair = piece.split(";", 2)[0].trim();
                    int index = pair.indexOf('=');
                    if (index > 0) jar.put(pair.substring(0, index).trim(), pair.substring(index + 1).trim());
                }
            }
        }
    }

    private static String build(Map<String, String> jar) {
        StringBuilder cookie = new StringBuilder();
        for (Map.Entry<String, String> entry : jar.entrySet()) {
            if (cookie.length() > 0) cookie.append("; ");
            cookie.append(entry.getKey()).append('=').append(entry.getValue());
        }
        return cookie.toString();
    }

    private static void sleep(long millis) {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }
}
