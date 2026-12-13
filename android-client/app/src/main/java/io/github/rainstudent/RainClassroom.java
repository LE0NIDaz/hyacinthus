package io.github.rainstudent;

import android.content.Context;
import android.net.Uri;
import android.util.Log;
import android.webkit.CookieManager;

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
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;

final class RainClassroom {
    record Lesson(String id, String title, String classroomId) {
        Lesson(String id, String title) { this(id, title, ""); }
    }
    record AnswerResult(int code, String message) {}
    private record Response(int status, String body, Map<String, List<String>> headers) {}

    /** Raised when the short-lived lesson token is missing or expired. */
    static final class AuthException extends IOException {
        AuthException(String message) { super(message); }
    }

    /** 雨课堂要求扫描动态二维码；交给云端 fan-out 或扫码共享处理。 */
    static final class DynamicQrException extends IOException {
        final String lessonId;
        DynamicQrException(String lessonId, String message) {
            super(message);
            this.lessonId = lessonId;
        }
    }

    private static final String CHROME_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                    + "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";

    private RainClassroom() {}

    static List<Lesson> activeLessons(Context context, String site) throws IOException {
        String cookie = appCookie(context);
        return parseActiveLessons(request(site, "/api/v3/classroom/on-lesson", null, null, cookie).body());
    }

    /** 读取指定账号的进行中课堂，用于多账号课堂池同步。 */
    static List<Lesson> activeLessons(Context context, String site, YktLogin.Session session)
            throws IOException {
        if (session == null) return activeLessons(context, site);
        return parseActiveLessons(request(site, "/api/v3/classroom/on-lesson", null,
                session.userId(), session.cookie()).body());
    }

    /** Check in, then load the lesson token pair and the current courseware list if available. */
    static LessonSession.Entry enterLesson(Context context, String site, Lesson lesson) throws IOException {
        if (!lesson.id().matches("[0-9]{1,24}")) throw new IOException("课堂编号无效");
        String cookie = appCookie(context);
        try {
            JSONObject profile = new JSONObject(request(site, "/api/v3/user/basic-info", null, null, cookie).body());
            JSONObject account = profile.optJSONObject("data");
            String uid = account == null ? "" : account.optString("id");
            if (profile.optInt("code", -1) != 0 || !uid.matches("[0-9]{1,24}")) {
                throw new IOException("无法确认学生身份，请重新登录雨课堂");
            }
            LessonSession.Entry entry = new LessonSession.Entry(lesson.id(), "", "");
            checkIn(site, lesson.id(), uid, cookie, entry);
            Log.d("RainCheck", "tokens lesson=" + entry.lessonToken.length()
                    + " bearer=" + entry.bearerToken.length());
            try {
                loadLessonInfo(site, cookie, uid, entry);
            } catch (IOException | JSONException e) {
                Log.d("RainCheck", "lesson_info unavailable: " + e.getMessage());
                try {
                    refreshTokens(context, site, entry);
                    loadLessonInfo(site, cookie, uid, entry);
                } catch (IOException | JSONException retry) {
                    Log.d("RainCheck", "lesson_info retry failed: " + retry.getMessage());
                }
            }
            LessonSession.put(entry);
            return entry;
        } catch (JSONException e) {
            throw new IOException("无法确认签到结果，请先检查官方课堂的考勤状态", e);
        }
    }

    /** Re-run check-in to refresh both tokens without changing the lesson. */
    static void refreshTokens(Context context, String site, LessonSession.Entry entry) throws IOException {
        YktLogin.Session session = YktLogin.load(context);
        if (session == null) throw new IOException("请先登录雨课堂");
        try {
            checkIn(site, entry.lessonId, session.userId(), session.cookie(), entry);
        } catch (JSONException e) {
            throw new IOException("课堂令牌刷新失败", e);
        }
    }

    private static void checkIn(String site, String lessonId, String uid, String cookie,
                                LessonSession.Entry entry) throws IOException, JSONException {
        JSONObject payload = new JSONObject()
                .put("lessonId", lessonId)
                .put("source", 21)
                .put("joinIfNotIn", true);
        Response response = request(site, "/api/v3/lesson/checkin", payload, uid, cookie, entry);
        JSONObject result = new JSONObject(response.body());
        int code = result.optInt("code", -1);
        Log.d("RainCheck", "checkin code=" + code);
        if (code != 0) {
            if (code == 50070) throw new DynamicQrException(lessonId, "雨课堂要求扫描动态二维码");
            throw new IOException(switch (code) {
                case 50004 -> "课堂已结束";
                case 401, 403, 50000 -> "签到未获授权，请在官方课堂页检查登录和签到要求（" + code + "）";
                default -> "雨课堂未接受签到（" + code + "），请在官方课堂页查看要求";
            });
        }
        JSONObject data = result.optJSONObject("data");
        String lessonToken = data == null ? "" : data.optString("lessonToken", data.optString("lesson_token"));
        if (!lessonToken.trim().isEmpty()) entry.lessonToken = lessonToken;
        String bearer = header(response.headers(), "set-auth");
        if (!bearer.trim().isEmpty()) entry.bearerToken = bearer;
    }

    /**
     * 扫码后本机立即用 ticket 完成签到，返回可用于进入课堂的会话。
     * 云端 fan-out 由调用方并行触发。
     */
    static LessonSession.Entry joinByDynamicQr(Context context, String site, String qrContent)
            throws IOException {
        YktLogin.Session session = YktLogin.load(context);
        if (session == null) throw new IOException("请先登录雨课堂");
        String uid = session.userId();
        String cookie = session.cookie();
        try {
            JSONObject verifyBody = new JSONObject()
                    .put("qrContent", qrContent)
                    .put("qrTime", System.currentTimeMillis());
            Response verify = request(site, "/api/v3/app/qr-code/verify", verifyBody, uid, cookie,
                    null, true);
            JSONObject verified = new JSONObject(verify.body());
            int code = verified.optInt("code", -1);
            if (code != 0) throw new IOException("动态码校验失败（" + code + "）");
            JSONObject data = verified.optJSONObject("data");
            String lessonId = data == null ? "" : data.optString("lessonId",
                    data.optString("lesson_id", ""));
            String ticket = data == null ? "" : data.optString("ticket", "");
            if (!lessonId.matches("[0-9]{1,24}") || ticket.trim().isEmpty()) {
                throw new IOException("动态码响应不完整");
            }
            LessonSession.Entry entry = new LessonSession.Entry(lessonId, "", "");
            JSONObject payload = new JSONObject()
                    .put("source", 21)
                    .put("lessonId", lessonId)
                    .put("joinIfNotIn", true)
                    .put("ticket", ticket);
            Response checkin = request(site, "/api/v3/lesson/checkin", payload, uid, cookie,
                    entry, true);
            JSONObject checked = new JSONObject(checkin.body());
            int checkCode = checked.optInt("code", -1);
            if (checkCode != 0) throw new IOException("签到未通过（" + checkCode + "）");
            JSONObject checkData = checked.optJSONObject("data");
            String lessonToken = checkData == null ? ""
                    : checkData.optString("lessonToken", checkData.optString("lesson_token", ""));
            if (!lessonToken.trim().isEmpty()) entry.lessonToken = lessonToken;
            String bearer = header(checkin.headers(), "set-auth");
            if (!bearer.trim().isEmpty()) entry.bearerToken = bearer;
            try {
                loadLessonInfo(site, cookie, uid, entry);
            } catch (IOException | JSONException ignored) {
                // 课件稍后由课堂页再拉
            }
            LessonSession.put(entry);
            return entry;
        } catch (JSONException e) {
            throw new IOException("动态码结果无法解析", e);
        }
    }

    /**
     * Read the presentation list through the student web endpoint. It returns the active
     * presentation, slide covers and embedded problems in one response.
     */
    private static boolean loadLessonInfo(String site, String cookie, String uid, LessonSession.Entry entry)
            throws IOException, JSONException {
        String referer = site + "/lesson/fullscreen/v3/" + entry.lessonId;
        Response response = getJson(site, "/v/lesson/lesson_info_v2?lesson_id=" + entry.lessonId,
                cookie, referer, entry, uid);
        JSONObject data = new JSONObject(response.body()).optJSONObject("data");
        if (data == null) return false;
        String active = data.optString("activePresentationID",
                data.optString("active_presentation_id", ""));
        JSONArray rows = data.optJSONArray("presentationList");
        if (rows == null) rows = data.optJSONArray("presentation_list");
        if (rows == null || rows.length() == 0) return false;
        if (!active.matches("[0-9]{1,24}")) active = presentationId(rows.optJSONObject(0));
        if (!active.matches("[0-9]{1,24}")) return false;

        entry.activePresentationId = active;
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            if (!active.equals(presentationId(row))) continue;
            String title = row.optString("Title", row.optString("title", "课堂课件"));
            List<LessonSession.Slide> slides = parseSlides(row.optJSONArray("Slides"),
                    row.optJSONArray("slides"));
            if (!slides.isEmpty()) {
                entry.presentation = new LessonSession.Presentation(active, title, slides);
            }
            break;
        }
        return true;
    }

    /** Retry the courseware lookup, refreshing short-lived tokens when the server rejects them. */
    static boolean refreshLessonInfo(Context context, String site, LessonSession.Entry entry)
            throws IOException {
        YktLogin.Session session = YktLogin.load(context);
        if (session == null) throw new IOException("请先登录雨课堂");
        try {
            if (loadLessonInfo(site, session.cookie(), session.userId(), entry)) return true;
        } catch (JSONException e) {
            throw new IOException("课件列表格式不受支持", e);
        } catch (IOException e) {
            Log.d("RainCheck", "lesson_info failed: " + e.getMessage());
        }
        refreshTokens(context, site, entry);
        try {
            return loadLessonInfo(site, session.cookie(), session.userId(), entry);
        } catch (JSONException e) {
            throw new IOException("课件列表格式不受支持", e);
        }
    }

    private static Response getJson(String site, String path, String cookie, String referer,
                                    LessonSession.Entry entry, String uid) throws IOException {
        String address = site + path;
        if (!SlidePdf.rainHost(Uri.parse(address))) throw new IOException("雨课堂节点地址无效");
        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(10000);
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Cookie", cookie);
        connection.setRequestProperty("Referer", referer);
        connection.setRequestProperty("User-Agent", CHROME_UA);
        connection.setRequestProperty("X-Client", "h5");
        connection.setRequestProperty("xtbz", "ykt");
        if (uid != null && !uid.trim().isEmpty()) connection.setRequestProperty("X-UID", uid);
        if (entry != null && !entry.bearerToken.trim().isEmpty()) {
            connection.setRequestProperty("Authorization", "Bearer " + entry.bearerToken);
        }
        try {
            int status = connection.getResponseCode();
            if (status == 401 || status == 403) throw new AuthException("课堂令牌已失效");
            if (status != 200) throw new IOException("雨课堂请求失败，HTTP " + status);
            Map<String, List<String>> headers = connection.getHeaderFields();
            captureTokens(headers, entry);
            try (InputStream input = connection.getInputStream()) {
                return new Response(status, readResponse(input), headers);
            }
        } finally {
            connection.disconnect();
        }
    }

    static LessonSession.Presentation fetchPresentation(Context context, String site,
                                                        LessonSession.Entry entry, String presentationId)
            throws IOException {
        YktLogin.Session session = YktLogin.load(context);
        String cookie = session == null ? null : session.cookie();
        String uid = session == null ? "" : session.userId();
        try {
            return fetchPresentationOnce(site, entry, presentationId, uid, cookie);
        } catch (AuthException e) {
            Log.d("RainCheck", "presentation token expired, refreshing");
            refreshTokens(context, site, entry);
            return fetchPresentationOnce(site, entry, presentationId, uid, cookie);
        }
    }

    private static LessonSession.Presentation fetchPresentationOnce(String site,
                                                                    LessonSession.Entry entry,
                                                                    String presentationId,
                                                                    String uid, String cookie)
            throws IOException {
        if (!presentationId.matches("[0-9]{1,24}")) throw new IOException("课件编号无效");
        // 已校验为纯数字，无需再做 URL 编码；URLEncoder.encode(String, Charset) 在 Android 12 上不可用。
        String path = "/api/v3/lesson/presentation/fetch?presentation_id=" + presentationId;
        Response response = request(site, path, null, uid, cookie, entry);
        try {
            JSONObject result = new JSONObject(response.body());
            int code = result.optInt("code", -1);
            if (code == 50000 || code == 401) throw new AuthException("课堂令牌已失效");
            if (code != 0) throw new IOException("无法加载课件（" + code + "）");
            JSONObject data = result.optJSONObject("data");
            if (data == null) throw new IOException("课件数据为空");
            String title = data.optString("title", data.optString("Title", "课堂课件"));
            List<LessonSession.Slide> slides = parseSlides(data.optJSONArray("slides"),
                    data.optJSONArray("Slides"));
            return new LessonSession.Presentation(presentationId, title, slides);
        } catch (JSONException e) {
            throw new IOException("课件格式不受支持", e);
        }
    }

    /**
     * Choice questions expect a JSON array of option labels (for example ["B"]), while
     * fill-in and subjective questions expect a plain string.
     */
    static AnswerResult answerProblem(Context context, String site, LessonSession.Entry entry,
                                      String problemId, int problemType,
                                      List<String> labels, String text, long dt)
            throws IOException {
        YktLogin.Session session = YktLogin.load(context);
        if (session == null) throw new IOException("请先登录雨课堂");
        Object result = problemType >= 4 ? text : new JSONArray(labels);
        long problemDt = dt > 0 ? dt : System.currentTimeMillis() / 1000;
        for (int attempt = 0; attempt < 2; attempt++) {
            try {
                JSONObject payload = new JSONObject()
                        .put("problemId", problemId)
                        .put("dt", problemDt)
                        .put("problemType", problemType)
                        .put("result", result);
                Response response = postWeb(site, "/api/v3/lesson/problem/answer", payload,
                        session.userId(), session.cookie(), entry);
                JSONObject json = new JSONObject(response.body());
                int code = json.optInt("code", -1);
                if ((code == 50000 || response.status() == 401) && attempt == 0) {
                    refreshTokens(context, site, entry);
                    continue;
                }
                if (code == 50026) {
                    // The teacher closed the question; the makeup channel still accepts answers
                    // while the lesson is running.
                    return retryProblem(site, session, entry, problemId, problemType,
                            result, problemDt);
                }
                return new AnswerResult(code, answerMessage(code, json));
            } catch (AuthException e) {
                if (attempt == 0) {
                    refreshTokens(context, site, entry);
                    continue;
                }
                return new AnswerResult(401, "课堂令牌已失效，请稍后重试");
            } catch (IOException e) {
                // 请求可能已经被服务端受理（例如读超时），此时自动补交会造成重复提交；
                // 只有明确的 HTTP 拒绝才走补交通道。
                if (e instanceof SocketTimeoutException) {
                    throw new IOException("提交结果未知（网络超时），请先确认是否已提交", e);
                }
                try {
                    return retryProblem(site, session, entry, problemId, problemType,
                            result, problemDt);
                } catch (IOException retryError) {
                    if (retryError instanceof SocketTimeoutException) {
                        throw new IOException("补交结果未知（网络超时），请稍后核对", retryError);
                    }
                    throw e;
                }
            } catch (JSONException e) {
                throw new IOException("答题结果无法解析", e);
            }
        }
        return new AnswerResult(-1, "答题失败，请重试");
    }

    /** Official makeup channel; accepts answers after the teacher stops collecting. */
    private static AnswerResult retryProblem(String site, YktLogin.Session session,
                                             LessonSession.Entry entry, String problemId,
                                             int problemType, Object result, long dt)
            throws IOException {
        try {
            JSONObject item = new JSONObject()
                    .put("problemId", problemId)
                    .put("dt", dt)
                    .put("problemType", problemType)
                    .put("result", result)
                    .put("retry_times", JSONObject.NULL);
            JSONObject payload = new JSONObject().put("problems", new JSONArray().put(item));
            Response response = postWeb(site, "/api/v3/lesson/problem/retry", payload,
                    session.userId(), session.cookie(), entry);
            JSONObject json = new JSONObject(response.body());
            int code = json.optInt("code", -1);
            if (code == 0) return new AnswerResult(0, "作答补交成功");
            if (code == 50028) return new AnswerResult(50028, "该题已在其他端作答");
            String message = json.optString("msg", json.optString("message", ""));
            return new AnswerResult(code, message.trim().isEmpty() ? "补交失败（" + code + "）" : message);
        } catch (JSONException e) {
            throw new IOException("补交结果无法解析", e);
        }
    }

    private static Response postWeb(String site, String path, JSONObject body, String uid,
                                    String cookie, LessonSession.Entry entry) throws IOException {
        String address = site + path;
        if (!SlidePdf.rainHost(Uri.parse(address))) throw new IOException("雨课堂节点地址无效");
        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestMethod("POST");
        connection.setRequestProperty("Content-Type", "application/json");
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Cookie", cookie);
        connection.setRequestProperty("Referer", site + "/");
        connection.setRequestProperty("User-Agent", CHROME_UA);
        connection.setRequestProperty("X-Client", "h5");
        connection.setRequestProperty("xtbz", "ykt");
        if (uid != null && !uid.trim().isEmpty()) connection.setRequestProperty("X-UID", uid);
        if (entry != null && !entry.bearerToken.trim().isEmpty()) {
            connection.setRequestProperty("Authorization", "Bearer " + entry.bearerToken);
        }
        byte[] bytes = body.toString().getBytes(StandardCharsets.UTF_8);
        connection.setDoOutput(true);
        connection.setFixedLengthStreamingMode(bytes.length);
        try {
            try (OutputStream output = connection.getOutputStream()) {
                output.write(bytes);
            }
            int status = connection.getResponseCode();
            Map<String, List<String>> headers = connection.getHeaderFields();
            if (status == 401 || status == 403) throw new AuthException("课堂令牌已失效");
            captureTokens(headers, entry);
            if (status != 200) {
                try (InputStream error = connection.getErrorStream()) {
                    String text = error == null ? "" : readResponse(error);
                    if (BuildConfig.DEBUG) {
                        Log.d("RainCheck", "answer HTTP " + status + " body="
                                + (text.length() > 200 ? text.substring(0, 200) : text));
                    }
                }
                throw new IOException("答题请求失败，HTTP " + status);
            }
            try (InputStream input = connection.getInputStream()) {
                return new Response(status, readResponse(input), headers);
            }
        } finally {
            connection.disconnect();
        }
    }

    private static String answerMessage(int code, JSONObject json) {
        return switch (code) {
            case 0 -> "作答已提交";
            case 50028 -> "该题目已在其他客户端作答";
            case 50026 -> "题目已结束";
            case 50004 -> "课堂已结束";
            case 50000 -> "课堂令牌已失效，请稍后重试";
            default -> {
                String message = json.optString("msg", json.optString("message", ""));
                yield message.trim().isEmpty() ? "提交失败（" + code + "）" : message;
            }
        };
    }

    private static List<LessonSession.Slide> parseSlides(JSONArray primary, JSONArray fallback) {
        JSONArray rows = primary != null ? primary : fallback;
        List<LessonSession.Slide> slides = new ArrayList<>();
        if (rows == null) return slides;
        for (int i = 0; i < rows.length(); i++) {
            JSONObject row = rows.optJSONObject(i);
            if (row == null) continue;
            String cover = row.optString("Cover", row.optString("cover",
                    row.optString("cover_url", row.optString("coverUrl", ""))));
            if (cover.trim().isEmpty() || cover.startsWith("rain://")) continue;
            if (cover.startsWith("//")) {
                cover = "https:" + cover;
            } else if (!cover.startsWith("http")) {
                cover = "https://qn-scd1.yuketang.cn/" + (cover.startsWith("/") ? cover.substring(1) : cover);
            }
            String id = row.optString("lessonSlideID", row.optString("lessonSlideId",
                    row.optString("id", row.optString("slide_id", ""))));
            JSONObject node = row.optJSONObject("Problem");
            if (node == null) node = row.optJSONObject("problem");
            if (node == null) node = row.optJSONObject("problemData");
            LessonSession.Problem problem = parseProblem(node, 0, cover);
            slides.add(new LessonSession.Slide(id, cover, problem));
        }
        return slides;
    }

    static LessonSession.Problem parseProblem(JSONObject node, long fallbackDt, String coverUrl) {
        if (node == null) return null;
        String id = text(node, "ProblemID", "problemID", "problemId", "problemid", "prob", "id");
        if (!id.matches("[0-9A-Za-z_-]{1,32}")) return null;
        String typeName = text(node, "Type", "type", "problemType", "problemtype");
        int type = mapType(typeName, 1);
        String body = text(node, "Body", "body", "Content", "content", "Title", "title");
        long dt = node.optLong("Dt", node.optLong("dt",
                node.optLong("Timestamp", node.optLong("timestamp", fallbackDt))));
        // "options" carries key/value text; "bullets" is only the layout geometry.
        JSONArray bullets = node.optJSONArray("options");
        if (bullets == null) bullets = node.optJSONArray("Options");
        if (bullets == null) bullets = node.optJSONArray("Bullets");
        if (bullets == null) bullets = node.optJSONArray("bullets");
        List<LessonSession.Option> options = new ArrayList<>();
        if (bullets != null) {
            for (int i = 0; i < bullets.length(); i++) {
                Object raw = bullets.opt(i);
                if (raw instanceof String text) {
                    options.add(new LessonSession.Option(letter(i), text));
                } else if (raw instanceof JSONObject bullet) {
                    String label = text(bullet, "Label", "label", "Key", "key");
                    if (label.trim().isEmpty()) label = letter(i);
                    String value = text(bullet, "Value", "value", "Text", "text",
                            "Content", "content", "Body", "body");
                    options.add(new LessonSession.Option(label, value));
                }
            }
        }
        return new LessonSession.Problem(id, type, typeLabel(type), body, options, dt,
                coverUrl == null ? "" : coverUrl);
    }

    private static String text(JSONObject node, String... keys) {
        for (String key : keys) {
            String value = node.optString(key, "");
            if (!value.trim().isEmpty()) return value;
        }
        return "";
    }

    private static String letter(int index) {
        return index >= 0 && index < 26 ? String.valueOf((char) ('A' + index)) : String.valueOf(index + 1);
    }

    private static int mapType(String name, int fallback) {
        if (name == null || name.trim().isEmpty()) return fallback;
        String value = name.trim().toLowerCase(Locale.ROOT);
        if (value.matches("\\d{1,2}")) {
            try {
                return Integer.parseInt(value);
            } catch (NumberFormatException ignored) {
                return fallback;
            }
        }
        if (value.contains("multiplechoicema") || value.contains("multi")) return 2;
        if (value.contains("multiplechoice")) return 1;
        if (value.contains("poll")) return 3;
        if (value.contains("blank") || value.contains("fill")) return 4;
        if (value.contains("shortanswer") || value.contains("subjective") || value.contains("essay")) return 5;
        return fallback;
    }

    private static String typeLabel(int type) {
        return switch (type) {
            case 2 -> "多选题";
            case 3 -> "投票";
            case 4 -> "填空题";
            case 5 -> "主观题";
            default -> "单选题";
        };
    }

    private static String presentationId(JSONObject row) {
        if (row == null) return "";
        String id = row.optString("presentationID", row.optString("presentationId",
                row.optString("presentation_id", row.optString("id", ""))));
        return id.matches("[0-9]{1,24}") ? id : "";
    }

    private static String appCookie(Context context) {
        YktLogin.Session session = YktLogin.load(context);
        if (session != null && !session.cookie().trim().isEmpty()) return session.cookie();
        return null;
    }

    private static Response request(String site, String path, JSONObject body, String uid, String cookieOverride)
            throws IOException {
        return request(site, path, body, uid, cookieOverride, null);
    }

    private static Response request(String site, String path, JSONObject body, String uid,
                                    String cookieOverride, LessonSession.Entry entry) throws IOException {
        return request(site, path, body, uid, cookieOverride, entry, false);
    }

    private static Response request(String site, String path, JSONObject body, String uid,
                                    String cookieOverride, LessonSession.Entry entry, boolean appFlow)
            throws IOException {
        String address = site + path;
        if (!SlidePdf.rainHost(Uri.parse(address))) throw new IOException("雨课堂节点地址无效");
        String cookie = cookieOverride == null ? CookieManager.getInstance().getCookie(address) : cookieOverride;
        if (cookie == null || cookie.trim().isEmpty()) throw new IOException("请先登录雨课堂");

        HttpURLConnection connection = (HttpURLConnection) new URL(address).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestProperty("Accept", "application/json");
        connection.setRequestProperty("Cookie", cookie);
        connection.setRequestProperty("Referer", site + "/lesson/fullscreen/v3/");
        connection.setRequestProperty("xtbz", "ykt");
        if (appFlow) connection.setRequestProperty("X-App-Flow", "v3");
        if (uid != null && !uid.trim().isEmpty()) connection.setRequestProperty("X-UID", uid);
        if (entry != null && !entry.bearerToken.trim().isEmpty()) {
            connection.setRequestProperty("Authorization", "Bearer " + entry.bearerToken);
        }
        try {
            if (body != null) {
                connection.setRequestMethod("POST");
                connection.setRequestProperty("Content-Type", "application/json");
                connection.setRequestProperty("x-client", "app");
                connection.setRequestProperty("User-Agent", "Android");
                connection.setRequestProperty("brand", "google Pixel 9 Pro");
                connection.setRequestProperty("uuid", "");
                connection.setRequestProperty("buildnumber", "1610");
                connection.setRequestProperty("systemversion", "16");
                connection.setRequestProperty("incremental", "14624737");
                connection.setRequestProperty("isphysicaldevice", "true");
                connection.setRequestProperty("xtua", "client=app&tag=1.3.3&platform=Android");
                copyCookieToHeader(connection, cookie, "sessionid", "sessionid");
                copyCookieToHeader(connection, cookie, "csrftoken", "x-csrftoken");
                byte[] bytes = body.toString().getBytes(StandardCharsets.UTF_8);
                connection.setDoOutput(true);
                connection.setFixedLengthStreamingMode(bytes.length);
                try (OutputStream output = connection.getOutputStream()) {
                    output.write(bytes);
                }
            }
            int status = connection.getResponseCode();
            Map<String, List<String>> headers = connection.getHeaderFields();
            if (status == 401 || status == 403 || status >= 300 && status < 400) {
                if (status == 401 || status == 403) throw new AuthException("课堂令牌已失效");
                throw new IOException("请检查雨课堂登录状态");
            }
            if (status != 200) throw new IOException("雨课堂请求失败，HTTP " + status);
            captureTokens(headers, entry);
            try (InputStream input = connection.getInputStream()) {
                return new Response(status, readResponse(input), headers);
            }
        } finally {
            connection.disconnect();
        }
    }

    /** Every web response may refresh the short-lived token through the set-auth header. */
    private static void captureTokens(Map<String, List<String>> headers, LessonSession.Entry entry) {
        if (entry == null) return;
        String auth = header(headers, "set-auth");
        if (auth != null && !auth.trim().isEmpty()) entry.bearerToken = auth;
    }

    private static String header(Map<String, List<String>> headers, String name) {
        if (headers == null) return "";
        for (Map.Entry<String, List<String>> entry : headers.entrySet()) {
            if (entry.getKey() != null && entry.getKey().equalsIgnoreCase(name)
                    && entry.getValue() != null && !entry.getValue().isEmpty()) {
                return entry.getValue().get(0);
            }
        }
        return "";
    }

    private static void copyCookieToHeader(HttpURLConnection connection, String cookies, String name, String header) {
        String prefix = name + "=";
        for (String pair : cookies.split(";")) {
            String field = pair.trim();
            if (field.startsWith(prefix)) {
                connection.setRequestProperty(header, field.substring(prefix.length()));
                return;
            }
        }
    }

    private static String readResponse(InputStream input) throws IOException {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        byte[] buffer = new byte[8192];
        int count;
        while ((count = input.read(buffer)) != -1) {
            if (output.size() + count > 1024 * 1024) throw new IOException("课堂列表响应过大");
            output.write(buffer, 0, count);
        }
        return new String(output.toByteArray(), StandardCharsets.UTF_8);
    }

    static List<Lesson> parseActiveLessons(String response) throws IOException {
        try {
            JSONObject result = new JSONObject(response);
            int code = result.optInt("code", -1);
            if (code != 0) throw new IOException("无法加载课堂，请检查登录状态（" + code + "）");
            JSONArray rows = result.getJSONObject("data").getJSONArray("onLessonClassrooms");
            List<Lesson> lessons = new ArrayList<>();
            for (int i = 0; i < rows.length(); i++) {
                JSONObject row = rows.optJSONObject(i);
                if (row == null) continue;
                String id = row.optString("lessonId");
                if (!id.matches("[0-9]{1,24}")) continue;
                String title = row.optString("courseName");
                if (title.trim().isEmpty()) title = row.optString("className");
                if (title.trim().isEmpty()) title = row.optString("classroomName");
                lessons.add(new Lesson(id, title.trim().isEmpty() ? "课堂 " + id : title,
                        row.optString("classroomId", row.optString("classroom_id", ""))));
            }
            return lessons;
        } catch (JSONException e) {
            throw new IOException("课堂列表格式不受支持，请从官方网页进入课堂", e);
        }
    }
}
