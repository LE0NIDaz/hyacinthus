package io.github.rainstudent;

import android.content.ContentResolver;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ImageDecoder;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.pdf.PdfDocument;
import android.net.Uri;
import android.webkit.CookieManager;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.List;

final class SlidePdf {
    interface Progress {
        void onPage(int done, int total);
    }

    private static final int MAX_EDGE = 2048;
    private static final int MAX_IMAGE_BYTES = 20 * 1024 * 1024;
    private static final long CACHE_TTL = 12 * 60 * 60 * 1000L;

    private SlidePdf() {}

    static boolean rainHost(Uri uri) {
        String host = uri.getHost();
        return "https".equals(uri.getScheme()) && host != null
                && (host.equals("yuketang.cn") || host.endsWith(".yuketang.cn"))
                && uri.getUserInfo() == null && (uri.getPort() == -1 || uri.getPort() == 443);
    }

    static Bitmap load(Context context, Uri uri) throws IOException {
        if (ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            return decode(ImageDecoder.createSource(context.getContentResolver(), uri));
        }
        if (!rainHost(uri)) throw new IOException("此图片地址无法读取");
        File cached = cacheFile(context, uri);
        if (!cached.isFile() || System.currentTimeMillis() - cached.lastModified() > CACHE_TTL) {
            File temporary = File.createTempFile("slide-", ".img", context.getCacheDir());
            try {
                download(uri, temporary);
                copy(temporary, cached);
            } finally {
                temporary.delete();
            }
        }
        try {
            Bitmap bitmap = decode(ImageDecoder.createSource(cached));
            cached.setLastModified(System.currentTimeMillis());
            return bitmap;
        } catch (IOException error) {
            cached.delete();
            throw error;
        }
    }

    private static Bitmap decode(ImageDecoder.Source source) throws IOException {
        return ImageDecoder.decodeBitmap(source, (decoder, info, ignored) -> {
            int width = info.getSize().getWidth();
            int height = info.getSize().getHeight();
            float scale = Math.min(1f, MAX_EDGE / (float) Math.max(width, height));
            decoder.setTargetSize(Math.max(1, Math.round(width * scale)),
                    Math.max(1, Math.round(height * scale)));
            decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
        });
    }

    /** Keep a disk copy keyed by URL path, so refreshed auth keys reuse the same image. */
    private static File cacheFile(Context context, Uri uri) {
        String path = uri.getPath() == null ? uri.toString() : uri.getPath();
        File directory = new File(context.getCacheDir(), "slides");
        if (!directory.isDirectory()) directory.mkdirs();
        return new File(directory, md5(path) + ".img");
    }

    private static String md5(String text) {
        try {
            java.security.MessageDigest digest = java.security.MessageDigest.getInstance("MD5");
            byte[] bytes = digest.digest(text.getBytes(java.nio.charset.StandardCharsets.UTF_8));
            StringBuilder hex = new StringBuilder();
            for (byte value : bytes) hex.append(String.format("%02x", value));
            return hex.toString();
        } catch (java.security.NoSuchAlgorithmException error) {
            return Integer.toHexString(text.hashCode());
        }
    }

    private static void copy(File from, File to) throws IOException {
        try (InputStream input = new java.io.FileInputStream(from);
             OutputStream output = new FileOutputStream(to)) {
            pump(input, output);
        }
    }

    /** InputStream.transferTo 是 API 33 才有的方法，Android 12 上会抛 NoSuchMethodError。 */
    private static void pump(InputStream input, OutputStream output) throws IOException {
        byte[] buffer = new byte[8192];
        int count;
        while ((count = input.read(buffer)) != -1) output.write(buffer, 0, count);
    }

    /** Drop cached slides when they grow too large or are older than a day. */
    static void prune(Context context) {
        File directory = new File(context.getCacheDir(), "slides");
        File[] files = directory.listFiles();
        if (files == null || files.length == 0) return;
        long now = System.currentTimeMillis();
        long total = 0;
        for (File file : files) total += file.length();
        java.util.Arrays.sort(files, (left, right) ->
                Long.compare(left.lastModified(), right.lastModified()));
        // 剩余数量必须随删除递减；原来固定用 files.length 判断，导致超过 300 张时连未过期的一起删光。
        int remaining = files.length;
        for (File file : files) {
            boolean expired = now - file.lastModified() > CACHE_TTL;
            boolean overCap = remaining > 300 || total > 200L * 1024 * 1024;
            if (!expired && !overCap) break;
            long size = file.length();
            if (file.delete()) {
                remaining--;
                total -= size;
            }
        }
    }

    private static void download(Uri uri, File file) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) new URL(uri.toString()).openConnection();
        connection.setInstanceFollowRedirects(false);
        connection.setConnectTimeout(10000);
        connection.setReadTimeout(15000);
        connection.setRequestProperty("Accept", "image/*");
        String cookie = CookieManager.getInstance().getCookie(uri.toString());
        if (cookie != null && !cookie.trim().isEmpty()) connection.setRequestProperty("Cookie", cookie);
        try {
            int status = connection.getResponseCode();
            if (status != 200) throw new IOException("课件图片返回 HTTP " + status);
            String type = connection.getContentType();
            if (type == null || !(type.startsWith("image/") || type.equals("application/octet-stream"))) {
                throw new IOException("课件地址没有返回图片");
            }
            if (connection.getContentLengthLong() > MAX_IMAGE_BYTES) throw new IOException("单张图片超过 20 MB");
            try (InputStream input = connection.getInputStream(); OutputStream output = new FileOutputStream(file)) {
                byte[] buffer = new byte[8192];
                int total = 0;
                int count;
                while ((count = input.read(buffer)) != -1) {
                    total += count;
                    if (total > MAX_IMAGE_BYTES) throw new IOException("单张图片超过 20 MB");
                    output.write(buffer, 0, count);
                }
            }
        } finally {
            connection.disconnect();
        }
    }

    static void write(Context context, List<Uri> pages, Uri target) throws IOException {
        write(context, pages, target, null);
    }

    static void write(Context context, List<Uri> pages, Uri target, Progress progress) throws IOException {
        File temporary = File.createTempFile("slides-", ".pdf", context.getCacheDir());
        try {
            PdfDocument pdf = new PdfDocument();
            try {
                Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
                for (int index = 0; index < pages.size(); index++) {
                    Bitmap bitmap = load(context, pages.get(index));
                    try {
                        int width = bitmap.getWidth();
                        int height = bitmap.getHeight();
                        float scale = 842f / Math.max(width, height);
                        int pdfWidth = Math.max(1, Math.round(width * scale));
                        int pdfHeight = Math.max(1, Math.round(height * scale));
                        PdfDocument.Page page = pdf.startPage(
                                new PdfDocument.PageInfo.Builder(pdfWidth, pdfHeight, index + 1).create());
                        Canvas canvas = page.getCanvas();
                        try {
                            canvas.drawColor(Color.WHITE);
                            canvas.drawBitmap(bitmap, null, new RectF(0, 0, pdfWidth, pdfHeight), paint);
                        } finally {
                            pdf.finishPage(page);
                        }
                    } finally {
                        bitmap.recycle();
                    }
                    if (progress != null) progress.onPage(index + 1, pages.size());
                }
                try (OutputStream output = new FileOutputStream(temporary)) {
                    pdf.writeTo(output);
                }
            } finally {
                pdf.close();
            }
            try (InputStream input = new java.io.FileInputStream(temporary);
                 OutputStream output = context.getContentResolver().openOutputStream(target, "wt")) {
                if (output == null) throw new IOException("无法写入所选文件");
                pump(input, output);
            }
        } finally {
            temporary.delete();
        }
    }
}
