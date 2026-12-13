package io.github.rainstudent;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.util.Log;

import java.nio.charset.StandardCharsets;
import java.security.KeyStore;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/**
 * 会话等敏感字段的落盘封装：AES-256-GCM 加密，密钥由 Android Keystore 托管，不出安全硬件。
 * 旧版本写入的明文值仍可读取，并在下一次写入时自动加密覆盖。
 */
final class SecureStore {
    private static final String TAG = "RainSecure";
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final String KEY_ALIAS = "hyacinthus.session.v1";
    private static final String PREFIX = "v1:";
    private static final int GCM_TAG_BITS = 128;

    private final SharedPreferences prefs;

    SecureStore(Context context, String name) {
        this.prefs = context.getSharedPreferences(name, Context.MODE_PRIVATE);
    }

    SharedPreferences raw() {
        return prefs;
    }

    String get(String key, String fallback) {
        String stored = prefs.getString(key, "");
        if (stored == null || stored.isEmpty()) return fallback;
        if (!stored.startsWith(PREFIX)) {
            // 旧版本明文：读出来，等下次写回时加密
            return stored;
        }
        try {
            return decrypt(stored.substring(PREFIX.length()));
        } catch (Exception e) {
            Log.w(TAG, "解密失败，已丢弃旧凭证: " + e.getClass().getSimpleName());
            prefs.edit().remove(key).apply();
            return fallback;
        }
    }

    void put(String key, String value) {
        try {
            prefs.edit().putString(key, PREFIX + encrypt(value == null ? "" : value)).apply();
        } catch (Exception e) {
            // Keystore 不可用时宁可清空，也不把明文写回磁盘
            Log.w(TAG, "加密失败，改为清除该字段: " + e.getClass().getSimpleName());
            prefs.edit().remove(key).apply();
        }
    }

    void putPlain(String key, String value) {
        prefs.edit().putString(key, value == null ? "" : value).apply();
    }

    void remove(String key) {
        prefs.edit().remove(key).apply();
    }

    void clear() {
        prefs.edit().clear().apply();
    }

    private static SecretKey key() throws Exception {
        KeyStore store = KeyStore.getInstance(KEYSTORE);
        store.load(null);
        if (store.containsAlias(KEY_ALIAS)) {
            return (SecretKey) store.getKey(KEY_ALIAS, null);
        }
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        generator.init(new KeyGenParameterSpec.Builder(KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build());
        return generator.generateKey();
    }

    private static String encrypt(String plain) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key());
        byte[] iv = cipher.getIV();
        byte[] data = cipher.doFinal(plain.getBytes(StandardCharsets.UTF_8));
        return Base64.encodeToString(iv, Base64.NO_WRAP) + ":"
                + Base64.encodeToString(data, Base64.NO_WRAP);
    }

    private static String decrypt(String payload) throws Exception {
        int split = payload.indexOf(':');
        if (split <= 0) throw new IllegalArgumentException("密文格式无效");
        byte[] iv = Base64.decode(payload.substring(0, split), Base64.NO_WRAP);
        byte[] data = Base64.decode(payload.substring(split + 1), Base64.NO_WRAP);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(GCM_TAG_BITS, iv));
        return new String(cipher.doFinal(data), StandardCharsets.UTF_8);
    }
}
