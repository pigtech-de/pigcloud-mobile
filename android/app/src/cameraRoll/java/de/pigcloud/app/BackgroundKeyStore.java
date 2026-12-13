package de.pigcloud.app;

import android.content.Context;
import android.os.Build;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import android.security.keystore.StrongBoxUnavailableException;
import android.util.Base64;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.List;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.JSONObject;

final class BackgroundKeyStore {

    static final int PAYLOAD_VERSION = 1;

    private static final String KEYSTORE = "AndroidKeyStore";
    private static final String ALIAS_PREFIX = "pigcloud_camera_roll_v1|";
    private static final String STORE_DIR = "camera-roll";
    private static final String RETIRED_ALIAS_PREFIX = "pigcloud_camera_roll_retired_v1|";
    private static final String RETIRED_DIR = "camera-roll-retired";
    private static final String TRANSFORM =
        KeyProperties.KEY_ALGORITHM_AES + "/" + KeyProperties.BLOCK_MODE_GCM + "/" + KeyProperties.ENCRYPTION_PADDING_NONE;
    private static final int TAG_BITS = 128;

    static final class Enrolled {
        final String material;
        final String apiKey;
        final String apiKeyId;
        final String endpoint;
        final String account;
        final long keyEpoch;

        Enrolled(String material, String apiKey, String apiKeyId, String endpoint, String account, long keyEpoch) {
            this.material = material;
            this.apiKey = apiKey;
            this.apiKeyId = apiKeyId;
            this.endpoint = endpoint;
            this.account = account;
            this.keyEpoch = keyEpoch;
        }
    }

    private final Context context;

    BackgroundKeyStore(Context context) {
        this.context = context.getApplicationContext();
    }

    static String scope(String endpoint, String account) {
        String raw = (endpoint == null ? "" : endpoint) + "|" + (account == null ? "" : account);
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(raw.getBytes(StandardCharsets.UTF_8));
            StringBuilder out = new StringBuilder(32);
            for (int i = 0; i < 16; i++) {
                out.append(String.format("%02x", digest[i]));
            }
            return out.toString();
        } catch (Exception e) {
            return "default";
        }
    }

    static final class Retired {
        final String id;
        final String endpoint;
        final String apiKey;
        final String apiKeyId;
        final int rejected;
        final boolean pending;

        Retired(String id, String endpoint, String apiKey, String apiKeyId, int rejected, boolean pending) {
            this.id = id;
            this.endpoint = endpoint;
            this.apiKey = apiKey;
            this.apiKeyId = apiKeyId;
            this.rejected = rejected;
            this.pending = pending;
        }
    }

    boolean isEnrolled(String scope) {
        return blobFile(scope).exists();
    }

    List<String> scopes() {
        return names(new File(context.getFilesDir(), STORE_DIR));
    }

    void store(String scope, String endpoint, String account, long keyEpoch, String material, String apiKey, String apiKeyId)
        throws Exception {
        JSONObject secrets = new JSONObject();
        secrets.put("material", material);
        secrets.put("api_key", apiKey);
        secrets.put("api_key_id", apiKeyId == null ? "" : apiKeyId);
        write(blobFile(scope), ALIAS_PREFIX + scope, endpoint, account, keyEpoch, secrets);
    }

    void retire(String scope) throws Exception {
        setAside(loadOrNull(scope));
        clear(scope);
    }

    Enrolled loadOrNull(String scope) {
        try {
            return load(scope);
        } catch (Exception unreadable) {
            return null;
        }
    }

    void setAside(Enrolled old) throws Exception {
        setAside(old, false);
    }

    String setAside(Enrolled old, boolean pending) throws Exception {
        if (old == null || old.apiKey.isEmpty() || old.apiKeyId.isEmpty()) {
            return null;
        }
        String id = scope(old.endpoint, old.apiKeyId);
        writeRetired(id, old.endpoint, old.apiKey, old.apiKeyId, 0, pending);
        return id;
    }

    void settlePending(String liveKeyId) {
        for (Retired item : retired()) {
            if (!item.pending) {
                continue;
            }
            if (item.apiKeyId.equals(liveKeyId)) {
                dropRetired(item.id);
                continue;
            }
            try {
                writeRetired(item.id, item.endpoint, item.apiKey, item.apiKeyId, item.rejected, false);
            } catch (Exception unwritable) {
                android.util.Log.w("CameraRoll", "pending credential not activated");
            }
        }
    }

    private void writeRetired(String id, String endpoint, String apiKey, String apiKeyId, int rejected, boolean pending) throws Exception {
        JSONObject secrets = new JSONObject();
        secrets.put("api_key", apiKey);
        secrets.put("api_key_id", apiKeyId);
        secrets.put("rejected", rejected);
        secrets.put("pending", pending);
        write(retiredFile(id), RETIRED_ALIAS_PREFIX + id, endpoint, "", 0L, secrets);
    }

    List<Retired> retired() {
        List<Retired> out = new ArrayList<>();
        for (String id : names(new File(context.getFilesDir(), RETIRED_DIR))) {
            Opened opened;
            try {
                opened = open(retiredFile(id), RETIRED_ALIAS_PREFIX + id);
            } catch (javax.crypto.AEADBadTagException
                | java.security.InvalidAlgorithmParameterException
                | IllegalArgumentException
                | org.json.JSONException undecodable) {
                opened = null;
            } catch (Exception transientFault) {
                continue;
            }
            if (opened == null) {
                dropRetired(id);
                continue;
            }
            out.add(new Retired(
                id,
                opened.endpoint,
                opened.secrets.optString("api_key", ""),
                opened.secrets.optString("api_key_id", ""),
                opened.secrets.optInt("rejected", 0),
                opened.secrets.optBoolean("pending", false)
            ));
        }
        return out;
    }

    void noteRejected(Retired item) {
        int seen = item.rejected + 1;
        if (seen >= CameraRollPolicy.RETIRED_REJECTED_LIMIT) {
            dropRetired(item.id);
            return;
        }
        try {
            writeRetired(item.id, item.endpoint, item.apiKey, item.apiKeyId, seen, item.pending);
        } catch (Exception unwritable) {
            return;
        }
    }

    boolean hasRetired() {
        return !names(new File(context.getFilesDir(), RETIRED_DIR)).isEmpty();
    }

    void dropRetired(String id) {
        wipe(retiredFile(id), RETIRED_ALIAS_PREFIX + id);
    }

    private void write(File target, String alias, String endpoint, String account, long keyEpoch, JSONObject secrets) throws Exception {
        SecretKey key = loadKey(alias, true);
        if (key == null) {
            throw new IllegalStateException("keystore_unavailable");
        }
        Cipher cipher = Cipher.getInstance(TRANSFORM);
        cipher.init(Cipher.ENCRYPT_MODE, key);
        cipher.updateAAD(header(endpoint, account, keyEpoch));
        byte[] sealed = cipher.doFinal(secrets.toString().getBytes(StandardCharsets.UTF_8));

        JSONObject record = new JSONObject();
        record.put("v", PAYLOAD_VERSION);
        record.put("endpoint", endpoint == null ? "" : endpoint);
        record.put("account", account == null ? "" : account);
        record.put("key_epoch", keyEpoch);
        record.put("iv", Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP));
        record.put("blob", Base64.encodeToString(sealed, Base64.NO_WRAP));

        File parent = target.getParentFile();
        if (parent != null && !parent.exists() && !parent.mkdirs()) {
            throw new IllegalStateException("store_dir_unavailable");
        }
        File temp = new File(target.getParentFile(), target.getName() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(temp)) {
            out.write(record.toString().getBytes(StandardCharsets.UTF_8));
            out.getFD().sync();
        }
        if (!temp.renameTo(target)) {
            temp.delete();
            throw new IllegalStateException("store_write_failed");
        }
    }

    Enrolled load(String scope) throws Exception {
        Opened opened = open(blobFile(scope), ALIAS_PREFIX + scope);
        if (opened == null) {
            if (blobFile(scope).exists()) {
                clear(scope);
            }
            return null;
        }
        return new Enrolled(
            opened.secrets.optString("material", ""),
            opened.secrets.optString("api_key", ""),
            opened.secrets.optString("api_key_id", ""),
            opened.endpoint,
            opened.account,
            opened.keyEpoch
        );
    }

    private static final class Opened {
        String endpoint;
        String account;
        long keyEpoch;
        JSONObject secrets;
    }

    private Opened open(File source, String alias) throws Exception {
        if (!source.exists()) {
            return null;
        }
        JSONObject record = new JSONObject(new String(Files.readAllBytes(source.toPath()), StandardCharsets.UTF_8));
        if (record.optInt("v") != PAYLOAD_VERSION) {
            return null;
        }
        SecretKey key = loadKey(alias, false);
        if (key == null) {
            return null;
        }
        String endpoint = record.optString("endpoint", "");
        String account = record.optString("account", "");
        long keyEpoch = record.optLong("key_epoch", 0);
        byte[] plain;
        try {
            Cipher cipher = Cipher.getInstance(TRANSFORM);
            cipher.init(
                Cipher.DECRYPT_MODE,
                key,
                new GCMParameterSpec(TAG_BITS, Base64.decode(record.getString("iv"), Base64.NO_WRAP))
            );
            cipher.updateAAD(header(endpoint, account, keyEpoch));
            plain = cipher.doFinal(Base64.decode(record.getString("blob"), Base64.NO_WRAP));
        } catch (KeyPermanentlyInvalidatedException e) {
            return null;
        }
        Opened opened = new Opened();
        opened.endpoint = endpoint;
        opened.account = account;
        opened.keyEpoch = keyEpoch;
        opened.secrets = new JSONObject(new String(plain, StandardCharsets.UTF_8));
        java.util.Arrays.fill(plain, (byte) 0);
        return opened;
    }

    private static byte[] header(String endpoint, String account, long keyEpoch) {
        String canonical = PAYLOAD_VERSION
            + "\u0000" + (endpoint == null ? "" : endpoint)
            + "\u0000" + (account == null ? "" : account)
            + "\u0000" + keyEpoch;
        return canonical.getBytes(StandardCharsets.UTF_8);
    }

    void clear(String scope) {
        wipe(blobFile(scope), ALIAS_PREFIX + scope);
    }

    private static void wipe(File target, String alias) {
        if (target.exists() && !target.delete()) {
            try (FileOutputStream out = new FileOutputStream(target)) {
                out.write(new byte[0]);
            } catch (Exception ignored) {
            }
            target.delete();
        }
        try {
            KeyStore store = KeyStore.getInstance(KEYSTORE);
            store.load(null);
            store.deleteEntry(alias);
        } catch (Exception ignored) {
        }
    }

    private File blobFile(String scope) {
        return new File(new File(context.getFilesDir(), STORE_DIR), scope + ".bin");
    }

    private File retiredFile(String id) {
        return new File(new File(context.getFilesDir(), RETIRED_DIR), id + ".bin");
    }

    private static List<String> names(File dir) {
        List<String> out = new ArrayList<>();
        File[] files = dir.listFiles();
        if (files == null) {
            return out;
        }
        for (File file : files) {
            String name = file.getName();
            if (name.endsWith(".bin")) {
                out.add(name.substring(0, name.length() - 4));
            }
        }
        return out;
    }

    private SecretKey loadKey(String alias, boolean createIfMissing) throws Exception {
        KeyStore store = KeyStore.getInstance(KEYSTORE);
        store.load(null);
        SecretKey existing = (SecretKey) store.getKey(alias, null);
        if (existing != null || !createIfMissing) {
            return existing;
        }
        return generateKey(alias, hasStrongBox());
    }

    private boolean hasStrongBox() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
            && context.getPackageManager().hasSystemFeature("android.hardware.strongbox_keystore");
    }

    private SecretKey generateKey(String alias, boolean strongBox) throws Exception {
        try {
            KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
            KeyGenParameterSpec.Builder builder = new KeyGenParameterSpec.Builder(
                alias,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setUserAuthenticationRequired(false);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                builder.setUnlockedDeviceRequired(false);
            }
            if (strongBox && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                builder.setIsStrongBoxBacked(true);
            }
            generator.init(builder.build());
            return generator.generateKey();
        } catch (StrongBoxUnavailableException e) {
            return strongBox ? generateKey(alias, false) : null;
        }
    }
}
