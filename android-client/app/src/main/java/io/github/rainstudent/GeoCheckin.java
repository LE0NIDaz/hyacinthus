package io.github.rainstudent;

import android.content.Context;
import android.net.Uri;
import android.util.Log;
import android.webkit.CookieManager;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;

/**
 * Location check-in client. Field names on the official service are only partly known,
 * so requests include both common aliases and responses are logged by status/code only.
 */
final class GeoCheckin {
    record State(boolean active, double centerLat, double centerLng, int radiusM, long endMs, String message) {}
    record Response(int status, JSONObject body) {}

    private GeoCheckin() {}

    static State state(Context context, String site, LessonSession.Entry entry) throws IOException {
        Response response = get(context, site, entry, "/api/v3/lesson/location-checkin/teacher-state", "");
        return parseState(response);
    }

    static Response eligibility(Context context, String site, LessonSession.Entry entry) throws IOException {
        return get(context, site, entry, "/api/v3/lesson/location-checkin/eligibility", "");
    }

    static Response preview(Context context, String site, LessonSession.Entry entry, double lat, double lng)
            throws IOException {
        String params = "lat=" + lat + "&lng=" + lng
                + "&latitude=" + lat + "&longitude=" + lng;
        return get(context, site, entry, "/api/v3/lesson/location-checkin/preview", params);
    }

    static Response submit(Context context, String site, LessonSession.Entry entry,
                           double lat, double lng, double accuracy, String address) throws IOException {
        JSONObject first = new JSONObject();
        try {
            first.put("lessonId", entry.lessonId)
                    .put("latitude", lat)
                    .put("longitude", lng)
                    .put("accuracy", accuracy)
                    .put("address", address);
        } catch (JSONException e) {
            throw new IOException("无法构造签到请求", e);
        }
        Response response = post(context, site, entry, "/api/v3/lesson/location-checkin/submit", first);
        if (!isValidationError(response)) return response;

        JSONObject second = new JSONObject();
        try {
            second.put("lesson_id", entry.lessonId)
                    .put("lat", lat)
                    .put("lng", lng)
                    .put("accuracy", accuracy)
                    .put("address", address);
        } catch (JSONException e) {
            return response;
        }
        Log.d("RainGeo", "retrying submit with alternate field names");
        return post(context, site, entry, "/api/v3/lesson/location-checkin/submit", second);
    }

    private static boolean isValidationError(Response response) {
        return response.status == 400 || response.status == 422;
    }

    private static String lessonParams(LessonSession.Entry entry) {
        return "lesson_id=" + entry.lessonId + "&lessonId=" + entry.lessonId;
    }

    private static Response get(Context context, String site, LessonSession.Entry entry,
                                String path, String extra) throws IOException {
        String query = lessonParams(entry);
        if (extra != null && !extra.trim().isEmpty()) query += "&" + extra;
        return request(context, site, entry, path + "?" + query, null);
    }

    private static Response post(Context context, String site, LessonSession.Entry entry,
                                 String path, JSONObject body) throws IOException {
        return request(context, site, entry, path + "?" + lessonParams(entry), body);
    }

    private static Response request(Context context, String site, LessonSession.Entry entry,
                                    String pathWithQuery, JSONObject body) throws IOException {
        String address = site + pathWithQuery;
        if (!SlidePdf.rainHost(Uri.parse(address))) throw new IOException("雨课堂节点地址无效");
        YktLogin.Session session = YktLogin.load(context);
        String cookie = session == null ? null : session.cookie();
        if (cookie == null || cookie.trim().isEmpty()) {
            cookie = CookieManager.getInstance().getCookie(address);
        }
        if (cookie == null || cookie.trim().isEmpty()) throw new IOException("请先登录雨课堂");

        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Cookie", cookie);
        connection.setRequestProperty("Referer", site + "/lesson/fullscreen/v3/");
        if (!entry.bearerToken.trim().isEmpty()) {
            connection.setRequestProperty("Authorization", "Bearer " + entry.bearerToken);
        }
        try {
            if (body != null) {
                connection.setRequestMethod("POST");
                connection.setRequestProperty("Content-Type", "application/json");
                byte[] bytes = body.toString().getBytes(StandardCharsets.UTF_8);
                connection.setDoOutput(true);
                connection.setFixedLengthStreamingMode(bytes.length);
                try (OutputStream output = connection.getOutputStream()) {
                    output.write(bytes);
                }
            }
            int status = connection.getResponseCode();
            InputStream input = status >= 400 ? connection.getErrorStream() : connection.getInputStream();
            JSONObject parsed = new JSONObject();
            if (input != null) {
                ByteArrayOutputStream output = new ByteArrayOutputStream();
                byte[] buffer = new byte[8192];
                int count;
                while ((count = input.read(buffer)) != -1) {
                    if (output.size() + count > 512 * 1024) throw new IOException("位置签到响应过大");
                    output.write(buffer, 0, count);
                }
                try {
                    parsed = new JSONObject(new String(output.toByteArray(), StandardCharsets.UTF_8));
                } catch (JSONException ignored) {
                }
            }
            int code = parsed.optInt("code", Integer.MIN_VALUE);
            Log.d("RainGeo", pathWithQuery.split("\\?")[0] + " http=" + status + " code=" + code);
            return new Response(status, parsed);
        } finally {
            connection.disconnect();
        }
    }

    private static State parseState(Response response) {
        JSONObject data = response.body.optJSONObject("data");
        int code = response.body.optInt("code", -1);
        String message = response.body.optString("message", response.body.optString("msg", ""));
        if (code != 0 || data == null) {
            return new State(false, 0, 0, 0, 0, message.trim().isEmpty() ? "无法获取位置签到状态（" + code + "）" : message);
        }
        JSONObject session = data.optJSONObject("session");
        if (session == null) session = data.optJSONObject("locationCheckInSession");
        if (session == null) session = data;
        double lat = session.optDouble("centerLat", session.optDouble("latitude", 0));
        double lng = session.optDouble("centerLng", session.optDouble("longitude", 0));
        int radius = session.optInt("radiusM", session.optInt("radius", 0));
        long end = session.optLong("endMs", session.optLong("endTime", 0));
        String status = session.optString("status", "");
        boolean active = lat != 0 && lng != 0 && radius > 0
                && (end == 0 || end > System.currentTimeMillis())
                && !status.equalsIgnoreCase("ended");
        return new State(active, lat, lng, radius, end,
                active ? "" : "老师未开启位置签到或签到已结束");
    }

    static double distanceMeters(double lat1, double lng1, double lat2, double lng2) {
        double earth = 6371000;
        double dLat = Math.toRadians(lat2 - lat1);
        double dLng = Math.toRadians(lng2 - lng1);
        double a = Math.sin(dLat / 2) * Math.sin(dLat / 2)
                + Math.cos(Math.toRadians(lat1)) * Math.cos(Math.toRadians(lat2))
                * Math.sin(dLng / 2) * Math.sin(dLng / 2);
        return earth * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
    }

    static String describe(JSONObject body) {
        int code = body.optInt("code", -1);
        String message = body.optString("message", body.optString("msg", body.optString("m", "")));
        if (code == 0) return "";
        return message.trim().isEmpty() ? "服务端返回 code=" + code : message + "（" + code + "）";
    }
}
