package io.github.rainstudent;

import org.json.JSONException;
import org.json.JSONObject;

import android.util.Log;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.Locale;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SNIHostName;

/** Minimal WebSocket client for wss://<host>/wsapp/ using only platform APIs. */
final class YktSocket {
    private static final String WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    private static final int MAX_FRAME = 4 * 1024 * 1024;

    interface Listener {
        void onOpen();
        void onEvent(JSONObject event);
        void onClosed(String reason);
    }

    private final String site;
    private final String lessonId;
    private final String userId;
    private final String lessonToken;
    private final String cookie;
    private final Listener listener;
    private final SecureRandom random = new SecureRandom();
    private final Object writeLock = new Object();

    private volatile boolean closed;
    private volatile SSLSocket socket;
    private volatile OutputStream output;
    private ScheduledExecutorService heartbeat;

    YktSocket(String site, String lessonId, String userId, String lessonToken,
              String cookie, Listener listener) {
        this.site = site;
        this.lessonId = lessonId;
        this.userId = userId;
        this.lessonToken = lessonToken;
        this.cookie = cookie == null ? "" : cookie;
        this.listener = listener;
    }

    void connect() {
        Thread thread = new Thread(this::run, "ykt-ws");
        thread.setDaemon(true);
        thread.start();
    }

    void close() {
        closed = true;
        stopHeartbeat();
        SSLSocket current = socket;
        if (current == null) return;
        // Closing a Conscrypt TLS socket writes a close_notify packet, so it must not run
        // on the main thread (NetworkOnMainThreadException would kill the process).
        Thread thread = new Thread(() -> {
            try {
                current.close();
            } catch (Throwable ignored) {
            }
        }, "ykt-ws-close");
        thread.setDaemon(true);
        thread.start();
    }

    private void run() {
        String reason = "连接关闭";
        try {
            String host = new URI(site).getHost();
            SSLContext context = SSLContext.getInstance("TLS");
            context.init(null, null, null);
            SSLSocket ssl = (SSLSocket) context.getSocketFactory().createSocket();
            SSLParameters parameters = ssl.getSSLParameters();
            parameters.setServerNames(java.util.List.of(new SNIHostName(host)));
            // 裸 SSLSocket 默认只验证书链，不验证书是否签发给该主机名；必须显式开启 HTTPS 端点校验。
            parameters.setEndpointIdentificationAlgorithm("HTTPS");
            ssl.setSSLParameters(parameters);
            ssl.connect(new InetSocketAddress(host, 443), 10000);
            ssl.startHandshake();
            ssl.setSoTimeout(0);
            socket = ssl;
            output = ssl.getOutputStream();

            byte[] keyBytes = new byte[16];
            random.nextBytes(keyBytes);
            String key = Base64.getEncoder().encodeToString(keyBytes);
            StringBuilder request = new StringBuilder();
            request.append("GET /wsapp/ HTTP/1.1\r\n")
                    .append("Host: ").append(host).append("\r\n")
                    .append("Upgrade: websocket\r\n")
                    .append("Connection: Upgrade\r\n")
                    .append("Sec-WebSocket-Key: ").append(key).append("\r\n")
                    .append("Sec-WebSocket-Version: 13\r\n")
                    .append("Origin: ").append(site).append("\r\n")
                    .append("Referer: ").append(site).append("/lesson/fullscreen/v3/\r\n")
                    .append("User-Agent: Android\r\n");
            if (!cookie.trim().isEmpty()) request.append("Cookie: ").append(cookie).append("\r\n");
            request.append("\r\n");
            output.write(request.toString().getBytes(StandardCharsets.UTF_8));
            output.flush();

            InputStream input = new BufferedInputStream(ssl.getInputStream(), 32 * 1024);
            String headers = readHeaders(input);
            String statusLine = headers == null ? "" : headers.split("\r\n", 2)[0];
            if (!statusLine.contains(" 101")) {
                throw new IOException("WebSocket 握手失败：" + (statusLine.trim().isEmpty() ? "无响应" : statusLine.trim()));
            }
            String expectAccept = acceptFor(key);
            String actualAccept = headerValue(headers, "sec-websocket-accept");
            if (!actualAccept.equalsIgnoreCase(expectAccept)) {
                throw new IOException("WebSocket 握手校验失败");
            }

            notifyOpen();
            JSONObject hello = new JSONObject()
                    .put("op", "hello")
                    .put("userid", userId)
                    .put("avatar", "")
                    .put("role", "student")
                    .put("auth", lessonToken)
                    .put("lessonid", lessonId)
                    .put("ver", 1);
            sendText(hello.toString());
            startHeartbeat();
            readFrames(input);
        } catch (Exception e) {
            reason = e.getMessage() == null ? "连接异常" : e.getMessage();
        } finally {
            stopHeartbeat();
            closeSocket();
            notifyClosed(reason);
        }
    }

    /** Callback failures must never escape into the reader thread, where they would kill the app. */
    private void notifyOpen() {
        try {
            listener.onOpen();
        } catch (Throwable error) {
            Log.e("RainWs", "onOpen failed", error);
        }
    }

    private void notifyClosed(String reason) {
        try {
            listener.onClosed(reason);
        } catch (Throwable error) {
            Log.e("RainWs", "onClosed failed", error);
        }
    }

    private static String readHeaders(InputStream input) throws IOException {
        ByteArrayOutputStream buffer = new ByteArrayOutputStream();
        int matched = 0;
        int value;
        while ((value = input.read()) != -1) {
            buffer.write(value);
            if ((matched == 0 || matched == 2) && value == '\r') matched++;
            else if ((matched == 1 || matched == 3) && value == '\n') matched++;
            else matched = 0;
            if (matched == 4) break;
            if (buffer.size() > 16384) throw new IOException("握手响应过大");
        }
        if (buffer.size() == 0) return null;
        return buffer.toString(StandardCharsets.UTF_8.name());
    }

    /** RFC 6455：服务端必须回传 SHA-1(key + GUID) 的 Base64，否则可能被中间人替换连接。 */
    private static String acceptFor(String key) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-1");
        byte[] hashed = digest.digest((key + WS_GUID).getBytes(StandardCharsets.US_ASCII));
        return Base64.getEncoder().encodeToString(hashed);
    }

    private static String headerValue(String headers, String name) {
        if (headers == null) return "";
        String prefix = name.toLowerCase(Locale.ROOT) + ":";
        for (String line : headers.split("\r\n")) {
            String lower = line.toLowerCase(Locale.ROOT);
            if (!lower.startsWith(prefix)) continue;
            return line.substring(prefix.length()).trim();
        }
        return "";
    }

    private void readFrames(InputStream input) throws IOException {
        ByteArrayOutputStream fragmented = new ByteArrayOutputStream();
        int fragmentOpcode = -1;
        while (!closed) {
            int first = input.read();
            if (first == -1) break;
            int second = input.read();
            if (second == -1) break;
            boolean fin = (first & 0x80) != 0;
            int opcode = first & 0x0f;
            boolean masked = (second & 0x80) != 0;
            long length = second & 0x7f;
            if (length == 126) {
                length = ((long) readByte(input) << 8) | readByte(input);
            } else if (length == 127) {
                length = 0;
                for (int i = 0; i < 8; i++) length = (length << 8) | readByte(input);
            }
            // 64 位长度最高位为 1 时 long 会变成负数，必须同时拦下，避免 NegativeArraySizeException。
            if (length < 0 || length > MAX_FRAME) throw new IOException("WS 帧过大");
            byte[] mask = null;
            if (masked) {
                mask = new byte[4];
                readFully(input, mask);
            }
            byte[] payload = new byte[(int) length];
            readFully(input, payload);
            if (mask != null) {
                for (int i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
            }
            if (opcode == 0x8) break;
            if (opcode == 0x9) {
                sendFrame(0xA, payload);
                continue;
            }
            if (opcode == 0xA) continue;
            if (opcode == 0x1 || opcode == 0x2) {
                fragmented.reset();
                fragmentOpcode = opcode;
                fragmented.write(payload);
            } else if (opcode == 0x0) {
                if (fragmentOpcode == -1) continue;
                fragmented.write(payload);
                if (fragmented.size() > MAX_FRAME) throw new IOException("WS 分片过大");
            } else {
                continue;
            }
            if (fin && fragmentOpcode == 0x1) {
                dispatch(new String(fragmented.toByteArray(), StandardCharsets.UTF_8));
                fragmented.reset();
                fragmentOpcode = -1;
            }
        }
    }

    private void dispatch(String text) {
        try {
            listener.onEvent(new JSONObject(text));
        } catch (JSONException ignored) {
        } catch (Throwable error) {
            Log.e("RainWs", "event handler failed", error);
        }
    }

    private void startHeartbeat() {
        heartbeat = Executors.newSingleThreadScheduledExecutor(runnable -> {
            Thread thread = new Thread(runnable, "ykt-ws-heartbeat");
            thread.setDaemon(true);
            return thread;
        });
        heartbeat.scheduleAtFixedRate(() -> {
            if (closed) return;
            try {
                sendText(new JSONObject().put("op", "xintiao").put("lessonid", lessonId).toString());
            } catch (Exception ignored) {
            }
        }, 30, 30, TimeUnit.SECONDS);
    }

    private void stopHeartbeat() {
        ScheduledExecutorService current = heartbeat;
        heartbeat = null;
        if (current != null) current.shutdownNow();
    }

    private void sendText(String text) {
        sendFrame(0x1, text.getBytes(StandardCharsets.UTF_8));
    }

    private void sendFrame(int opcode, byte[] payload) {
        OutputStream stream = output;
        if (stream == null) return;
        try {
            synchronized (writeLock) {
                ByteArrayOutputStream frame = new ByteArrayOutputStream();
                frame.write(0x80 | opcode);
                int length = payload.length;
                if (length < 126) {
                    frame.write(0x80 | length);
                } else if (length < 65536) {
                    frame.write(0x80 | 126);
                    frame.write((length >> 8) & 0xff);
                    frame.write(length & 0xff);
                } else {
                    frame.write(0x80 | 127);
                    for (int i = 7; i >= 0; i--) frame.write((int) ((long) length >> (8 * i)) & 0xff);
                }
                byte[] mask = new byte[4];
                random.nextBytes(mask);
                frame.write(mask);
                for (int i = 0; i < payload.length; i++) frame.write(payload[i] ^ mask[i % 4]);
                stream.write(frame.toByteArray());
                stream.flush();
            }
        } catch (IOException e) {
            close();
        }
    }

    private void closeSocket() {
        SSLSocket current = socket;
        if (current != null) {
            try {
                current.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private static int readByte(InputStream input) throws IOException {
        int value = input.read();
        if (value == -1) throw new IOException("WS 连接中断");
        return value;
    }

    private static void readFully(InputStream input, byte[] target) throws IOException {
        int offset = 0;
        while (offset < target.length) {
            int count = input.read(target, offset, target.length - offset);
            if (count == -1) throw new IOException("WS 连接中断");
            offset += count;
        }
    }
}
