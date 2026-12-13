package io.github.rainstudent;

import android.content.Context;
import android.content.SharedPreferences;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** In-memory lesson tokens and courseware for the current session. */
final class LessonSession {
    record Option(String label, String text) {}
    record Problem(String id, int type, String typeName, String body, List<Option> options,
                   long dt, String coverUrl) {
        /** Official numeric types: 1 single, 2 multiple, 3 vote, 4 blank, 5 subjective. */
        boolean isMultiple() { return type == 2; }
        boolean isText() { return type >= 4; }
    }
    record Slide(String id, String coverUrl, Problem problem) {
        Slide(String id, String coverUrl) { this(id, coverUrl, null); }
    }
    record Presentation(String id, String title, List<Slide> slides) {}
    record CachedLesson(String lessonId, String title, long saved, int slides) {}

    private static final String PREFS = "lesson_cache";
    private static final long CACHE_TTL = 12 * 60 * 60 * 1000L;
    private static final int CACHE_LIMIT = 5;
    private static final int SCHEMA = 2;

    static final class Entry {
        final String lessonId;
        volatile String lessonToken;
        volatile String bearerToken;
        final long time = System.currentTimeMillis();
        volatile String activePresentationId = "";
        volatile Presentation presentation;

        Entry(String lessonId, String lessonToken, String bearerToken) {
            this.lessonId = lessonId;
            this.lessonToken = lessonToken == null ? "" : lessonToken;
            this.bearerToken = bearerToken == null ? "" : bearerToken;
        }

        boolean fresh() {
            return System.currentTimeMillis() - time < 4 * 60 * 60 * 1000L;
        }
    }

    private static final Map<String, Entry> CACHE = new HashMap<>();

    private LessonSession() {}

    static synchronized void put(Entry entry) {
        CACHE.put(entry.lessonId, entry);
    }

    static synchronized Entry get(String lessonId) {
        Entry entry = CACHE.get(lessonId);
        if (entry == null || !entry.fresh()) {
            CACHE.remove(lessonId);
            return null;
        }
        return entry;
    }

    static synchronized void clear(String lessonId) {
        CACHE.remove(lessonId);
    }

    static synchronized void clearAll() {
        CACHE.clear();
    }

    /** Persist courseware by presentation id and link it to the current lesson. */
    static synchronized void savePresentation(Context context, Entry entry) {
        Presentation presentation = entry.presentation;
        if (presentation == null || presentation.slides().isEmpty()) return;
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        ensureSchema(prefs);
        long now = System.currentTimeMillis();
        try {
            JSONObject root = new JSONObject();
            root.put("id", presentation.id());
            root.put("title", presentation.title());
            root.put("saved", now);
            JSONArray slides = new JSONArray();
            for (Slide slide : presentation.slides()) {
                JSONObject row = new JSONObject().put("id", slide.id()).put("cover", slide.coverUrl());
                if (slide.problem() != null) row.put("problem", problemJson(slide.problem()));
                slides.put(row);
            }
            root.put("slides", slides);
            JSONObject index = new JSONObject().put("pres", presentation.id()).put("saved", now);
            prefs.edit()
                    .putString(presKey(presentation.id()), root.toString())
                    .putString(lessonKey(entry.lessonId), index.toString())
                    .putInt("schema", SCHEMA)
                    .apply();
            prune(prefs);
        } catch (JSONException ignored) {
        }
    }

    /** Restore cached courseware for this lesson when it is still fresh. */
    static synchronized void loadPresentation(Context context, Entry entry) {
        Presentation presentation = readCached(context, entry.lessonId);
        if (presentation == null) return;
        entry.activePresentationId = presentation.id();
        entry.presentation = presentation;
    }

    /** Read cached courseware for a lesson without requiring an active token. */
    static synchronized Presentation readCached(Context context, String lessonId) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        ensureSchema(prefs);
        String presId = indexPres(prefs, lessonId);
        if (presId.trim().isEmpty()) return null;
        return readPresentation(prefs, presId);
    }

    /** One entry per presentation, so identical decks reused across lessons are stored once. */
    static synchronized List<CachedLesson> cachedLessons(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        ensureSchema(prefs);
        Map<String, CachedLesson> byPres = new HashMap<>();
        for (Map.Entry<String, ?> item : prefs.getAll().entrySet()) {
            String name = item.getKey();
            if (!name.startsWith("lesson_") || !(item.getValue() instanceof String)) continue;
            String lessonId = name.substring("lesson_".length());
            try {
                JSONObject index = new JSONObject((String) item.getValue());
                String presId = index.optString("pres");
                long saved = index.optLong("saved");
                Presentation presentation = readPresentation(prefs, presId);
                if (presentation == null) continue;
                CachedLesson existing = byPres.get(presId);
                if (existing == null || saved > existing.saved()) {
                    byPres.put(presId, new CachedLesson(lessonId, presentation.title(),
                            saved, presentation.slides().size()));
                }
            } catch (JSONException ignored) {
            }
        }
        List<CachedLesson> lessons = new ArrayList<>(byPres.values());
        lessons.sort((left, right) -> Long.compare(right.saved(), left.saved()));
        return lessons;
    }

    static synchronized void clearCache(Context context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit().clear().putInt("schema", SCHEMA).apply();
    }

    static synchronized void removeCached(Context context, String lessonId) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        ensureSchema(prefs);
        String presId = indexPres(prefs, lessonId);
        prefs.edit().remove(lessonKey(lessonId)).apply();
        if (!presId.trim().isEmpty() && !referenced(prefs, presId)) {
            prefs.edit().remove(presKey(presId)).apply();
        }
    }

    private static String presKey(String presentationId) {
        return "pres_" + presentationId;
    }

    private static String lessonKey(String lessonId) {
        return "lesson_" + lessonId;
    }

    private static String indexPres(SharedPreferences prefs, String lessonId) {
        String raw = prefs.getString(lessonKey(lessonId), "");
        if (raw == null || raw.trim().isEmpty()) return "";
        try {
            JSONObject index = new JSONObject(raw);
            if (System.currentTimeMillis() - index.optLong("saved") > CACHE_TTL) {
                prefs.edit().remove(lessonKey(lessonId)).apply();
                return "";
            }
            return index.optString("pres");
        } catch (JSONException e) {
            prefs.edit().remove(lessonKey(lessonId)).apply();
            return "";
        }
    }

    private static Presentation readPresentation(SharedPreferences prefs, String presentationId) {
        if (presentationId == null || presentationId.trim().isEmpty()) return null;
        String raw = prefs.getString(presKey(presentationId), "");
        if (raw == null || raw.trim().isEmpty()) return null;
        try {
            JSONObject root = new JSONObject(raw);
            if (System.currentTimeMillis() - root.optLong("saved") > CACHE_TTL) {
                prefs.edit().remove(presKey(presentationId)).apply();
                return null;
            }
            JSONArray rows = root.optJSONArray("slides");
            List<Slide> slides = new ArrayList<>();
            if (rows != null) {
                for (int i = 0; i < rows.length(); i++) {
                    JSONObject row = rows.optJSONObject(i);
                    if (row == null) continue;
                    String cover = row.optString("cover");
                    if (!cover.trim().isEmpty()) {
                        slides.add(new Slide(row.optString("id"), cover,
                                problemFromJson(row.optJSONObject("problem"))));
                    }
                }
            }
            if (slides.isEmpty()) return null;
            return new Presentation(presentationId, root.optString("title", "课堂课件"), slides);
        } catch (JSONException e) {
            prefs.edit().remove(presKey(presentationId)).apply();
            return null;
        }
    }

    private static JSONObject problemJson(Problem problem) throws JSONException {
        JSONObject row = new JSONObject()
                .put("id", problem.id())
                .put("type", problem.type())
                .put("typeName", problem.typeName())
                .put("body", problem.body())
                .put("dt", problem.dt())
                .put("cover", problem.coverUrl());
        JSONArray options = new JSONArray();
        for (Option option : problem.options()) {
            options.put(new JSONObject().put("label", option.label()).put("text", option.text()));
        }
        return row.put("options", options);
    }

    private static Problem problemFromJson(JSONObject row) {
        if (row == null) return null;
        String id = row.optString("id", "");
        if (id.trim().isEmpty()) return null;
        JSONArray rows = row.optJSONArray("options");
        List<Option> options = new ArrayList<>();
        if (rows != null) {
            for (int i = 0; i < rows.length(); i++) {
                JSONObject option = rows.optJSONObject(i);
                if (option == null) continue;
                options.add(new Option(option.optString("label"), option.optString("text")));
            }
        }
        return new Problem(id, row.optInt("type", 1), row.optString("typeName", "单选题"),
                row.optString("body"), options, row.optLong("dt"), row.optString("cover", ""));
    }

    private static boolean referenced(SharedPreferences prefs, String presentationId) {
        for (Map.Entry<String, ?> item : prefs.getAll().entrySet()) {
            if (!item.getKey().startsWith("lesson_") || !(item.getValue() instanceof String)) continue;
            try {
                if (presentationId.equals(new JSONObject((String) item.getValue()).optString("pres"))) {
                    return true;
                }
            } catch (JSONException ignored) {
            }
        }
        return false;
    }

    /** Keep at most five distinct presentations; drop their lesson links as well. */
    private static void prune(SharedPreferences prefs) {
        Map<String, Long> presSaved = new HashMap<>();
        for (Map.Entry<String, ?> item : prefs.getAll().entrySet()) {
            if (!item.getKey().startsWith("lesson_") || !(item.getValue() instanceof String)) continue;
            try {
                JSONObject index = new JSONObject((String) item.getValue());
                String presId = index.optString("pres");
                if (presId.trim().isEmpty()) continue;
                long saved = index.optLong("saved");
                presSaved.merge(presId, saved, Math::max);
            } catch (JSONException ignored) {
            }
        }
        if (presSaved.size() <= CACHE_LIMIT) return;
        List<Map.Entry<String, Long>> ordered = new ArrayList<>(presSaved.entrySet());
        ordered.sort(Map.Entry.comparingByValue());
        int remove = ordered.size() - CACHE_LIMIT;
        SharedPreferences.Editor editor = prefs.edit();
        for (int i = 0; i < remove; i++) {
            String presId = ordered.get(i).getKey();
            editor.remove(presKey(presId));
            for (Map.Entry<String, ?> item : prefs.getAll().entrySet()) {
                if (!item.getKey().startsWith("lesson_") || !(item.getValue() instanceof String)) continue;
                try {
                    if (presId.equals(new JSONObject((String) item.getValue()).optString("pres"))) {
                        editor.remove(item.getKey());
                    }
                } catch (JSONException ignored) {
                }
            }
        }
        editor.apply();
    }

    /** Migrate the first schema (courseware keyed by lesson id) to presentation-keyed entries. */
    private static void ensureSchema(SharedPreferences prefs) {
        if (prefs.getInt("schema", 1) >= SCHEMA) return;
        SharedPreferences.Editor editor = prefs.edit();
        for (Map.Entry<String, ?> item : prefs.getAll().entrySet()) {
            String name = item.getKey();
            if (!name.startsWith("pres_") || !(item.getValue() instanceof String)) continue;
            String suffix = name.substring("pres_".length());
            if (!suffix.matches("[0-9]{1,24}")) continue;
            try {
                JSONObject root = new JSONObject((String) item.getValue());
                String presId = root.optString("id");
                if (!presId.matches("[0-9]{1,24}") || presId.equals(suffix)) continue;
                long saved = root.optLong("saved");
                editor.putString(presKey(presId), root.toString());
                editor.putString(lessonKey(suffix),
                        new JSONObject().put("pres", presId).put("saved", saved).toString());
                editor.remove(name);
            } catch (JSONException ignored) {
            }
        }
        editor.putInt("schema", SCHEMA).apply();
    }
}
