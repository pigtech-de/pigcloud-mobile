package de.pigcloud.app;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.ConnectivityManager;
import android.os.BatteryManager;
import android.os.Build;
import com.getcapacitor.JSArray;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;
import com.getcapacitor.annotation.Permission;
import com.getcapacitor.annotation.PermissionCallback;
import java.util.ArrayList;
import java.util.List;
import de.pigcloud.bind.mobile.Enrolment;
import de.pigcloud.bind.mobile.Mobile;
import java.io.File;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONObject;

@CapacitorPlugin(
    name = "CameraRoll",
    permissions = {
        @Permission(alias = CameraRollPlugin.ALIAS_IMAGES, strings = { CameraRollPolicy.READ_MEDIA_IMAGES }),
        @Permission(alias = CameraRollPlugin.ALIAS_VIDEO, strings = { CameraRollPolicy.READ_MEDIA_VIDEO }),
        @Permission(alias = CameraRollPlugin.ALIAS_USER_SELECTED, strings = { CameraRollPolicy.READ_MEDIA_VISUAL_USER_SELECTED }),
        @Permission(alias = CameraRollPlugin.ALIAS_LEGACY, strings = { CameraRollPolicy.READ_EXTERNAL_STORAGE }),
        @Permission(alias = CameraRollPlugin.ALIAS_LOCATION, strings = { CameraRollPolicy.ACCESS_MEDIA_LOCATION }),
    }
)
public class CameraRollPlugin extends Plugin {

    static final String ALIAS_IMAGES = "mediaImages";
    static final String ALIAS_VIDEO = "mediaVideo";
    static final String ALIAS_USER_SELECTED = "mediaUserSelected";
    static final String ALIAS_LEGACY = "mediaLegacy";
    static final String ALIAS_LOCATION = "mediaLocation";

    static final String PREFS = "pigcloud_camera_roll";
    static final String PREF_UPLOAD_ENABLED = "upload_enabled";
    static final String PREF_ENDPOINT = "endpoint";
    static final String PREF_ACCOUNT = "account";
    static final String PREF_API_KEY_ID = "api_key_id";
    static final String PREF_KEY_EPOCH = "key_epoch";
    static final String PREF_STATE = "state";
    static final String PREF_PAUSE_REASON = "pause_reason";
    static final String PREF_REVOCATION_STRIKE_AT = "revocation_strike_at";
    static final String PREF_ATTEMPTS = "wake_attempts";
    static final String PREF_LAST_CHECK_AT = "last_check_at";
    static final String PREF_SIGNED_OUT = "signed_out";
    static final String STATE_SIGNED_OUT = "signedOut";
    private static final long DEFAULT_ENROL_TIMEOUT_SECONDS = 900;

    static final Object KEY_SWAP = new Object();
    private static final java.util.concurrent.atomic.AtomicReference<Enrolment> OPEN_ENROLMENT = new java.util.concurrent.atomic.AtomicReference<>();

    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private BackgroundKeyStore keys;
    private volatile Enrolment enrolment;
    private volatile String enrolEndpoint;

    static boolean enrolmentOpen() {
        return OPEN_ENROLMENT.get() != null;
    }

    static boolean uploadsAllowed(SharedPreferences prefs) {
        return prefs.getBoolean(PREF_UPLOAD_ENABLED, false) && !prefs.getBoolean(PREF_SIGNED_OUT, false);
    }

    @Override
    public void load() {
        keys = new BackgroundKeyStore(getContext());
        worker.execute(() -> {
            reconcileStore(getContext(), keys);
            SharedPreferences prefs = prefs();
            if (uploadsAllowed(prefs)
                && isEnrolled(prefs.getString(PREF_ENDPOINT, ""), prefs.getString(PREF_ACCOUNT, ""))) {
                CameraRollWakeWorker.schedule(getContext(), 0L);
                CameraRollUploadWorker.ensurePeriodic(getContext());
            } else if (keys.hasRetired()) {
                CameraRollWakeWorker.schedule(getContext(), 0L);
            }
        });
    }

    static void reconcileStore(android.content.Context context, BackgroundKeyStore keys) {
        synchronized (KEY_SWAP) {
            if (enrolmentOpen()) {
                return;
            }
            SharedPreferences prefs = context.getSharedPreferences(PREFS, android.content.Context.MODE_PRIVATE);
            String current = BackgroundKeyStore.scope(prefs.getString(PREF_ENDPOINT, ""), prefs.getString(PREF_ACCOUNT, ""));
            String liveKeyId = "";
            if (keys.isEnrolled(current)) {
                BackgroundKeyStore.Enrolled live;
                try {
                    live = keys.load(current);
                } catch (Exception unreadable) {
                    return;
                }
                if (live != null) {
                    liveKeyId = live.apiKeyId;
                    if (!liveKeyId.equals(prefs.getString(PREF_API_KEY_ID, "")) || live.keyEpoch != prefs.getLong(PREF_KEY_EPOCH, 0L)) {
                        prefs.edit().putString(PREF_API_KEY_ID, liveKeyId).putLong(PREF_KEY_EPOCH, live.keyEpoch).commit();
                    }
                }
            }
            keys.settlePending(liveKeyId);
            for (String stored : keys.scopes()) {
                if (stored.equals(current)) {
                    continue;
                }
                try {
                    keys.retire(stored);
                } catch (Exception unwritable) {
                    android.util.Log.w("CameraRoll", "orphan enrolment not retired");
                }
            }
        }
    }

    @PluginMethod
    public void capabilities(PluginCall call) {
        SharedPreferences prefs = prefs();
        String account = prefs.getString(PREF_ACCOUNT, "");
        String endpoint = prefs.getString(PREF_ENDPOINT, "");

        JSObject result = new JSObject();
        result.put("cameraRoll", true);
        result.put("platform", "capacitor");
        result.put("host", "capacitor");
        result.put("backgroundKeys", true);
        result.put("biometricGate", false);
        result.put("oneWay", true);
        result.put("wifiOnly", true);
        result.put("chargingOnly", true);
        result.put("queue", true);
        result.put("pairs", false);
        result.put("enrolled", isEnrolled(endpoint, account));
        result.put("account", account);
        result.put("keyEpoch", prefs.getLong(PREF_KEY_EPOCH, 0));
        result.put("uploadEnabled", prefs.getBoolean(PREF_UPLOAD_ENABLED, false));
        call.resolve(result);
    }

    @PluginMethod
    public void status(PluginCall call) {
        SharedPreferences prefs = prefs();
        String account = prefs.getString(PREF_ACCOUNT, "");
        String endpoint = prefs.getString(PREF_ENDPOINT, "");
        boolean enrolled = isEnrolled(endpoint, account);
        boolean uploadEnabled = enrolled && prefs.getBoolean(PREF_UPLOAD_ENABLED, false);
        String stored = prefs.getString(PREF_STATE, "");
        String state;
        if (!enrolled) {
            state = CameraRollWakeWorker.STATE_REENROL_NEEDED.equals(stored) ? CameraRollWakeWorker.STATE_REENROL_NEEDED : "notEnrolled";
        } else if (prefs.getBoolean(PREF_SIGNED_OUT, false)) {
            state = STATE_SIGNED_OUT;
        } else if (uploadEnabled && CameraRollWakeWorker.STATE_PAUSED.equals(stored)) {
            state = CameraRollWakeWorker.STATE_PAUSED;
        } else {
            state = CameraRollWakeWorker.STATE_IDLE;
        }

        if (enrolled && !account.equals(call.getString("account", ""))) {
            JSObject other = new JSObject();
            other.put("enrolled", true);
            other.put("otherAccount", true);
            other.put("uploadEnabled", uploadEnabled);
            other.put("state", state);
            call.resolve(other);
            return;
        }

        JSObject result = new JSObject();
        result.put("enrolled", enrolled);
        result.put("uploadEnabled", uploadEnabled);
        result.put("account", account);
        result.put("apiKeyId", prefs.getString(PREF_API_KEY_ID, ""));
        result.put("keyEpoch", prefs.getLong(PREF_KEY_EPOCH, 0));
        result.put("state", state);
        result.put("pauseReason", prefs.getString(PREF_PAUSE_REASON, ""));
        result.put("lastCheckedAt", prefs.getLong(PREF_LAST_CHECK_AT, 0L));

        CameraRollAssetStore assets = CameraRollAssetStore.get(getContext());
        CameraRollAssetStore.Counts counts = assets.counts();
        JSObject countsJson = new JSObject();
        countsJson.put("pending", counts.pending);
        countsJson.put("uploaded", counts.uploaded);
        countsJson.put("failed", counts.failed);
        result.put("counts", countsJson);
        result.put("adopted", prefs.getInt(CameraRollUploadWorker.PREF_ADOPTED, 0));
        result.put("pendingBytes", assets.pendingBytes());
        result.put("measuredBytesPerSecond", prefs.getLong(CameraRollUploadWorker.PREF_MEASURED_RATE, 0L));
        result.put("uploadsPerHour", CameraRollPolicy.PACE_UPLOADS_PER_HOUR);
        result.put("rateLimitedUntil", prefs.getLong(CameraRollUploadWorker.PREF_RATE_LIMITED_UNTIL, 0L));
        result.put("queueState", prefs.getString(CameraRollUploadWorker.PREF_QUEUE_STATE, CameraRollUploadWorker.QUEUE_IDLE));
        result.put("queueReason", prefs.getString(CameraRollUploadWorker.PREF_QUEUE_REASON, ""));
        result.put("quotaReached", prefs.getBoolean(CameraRollUploadWorker.PREF_QUOTA_STOPPED, false));
        result.put("access", CameraRollScanner.access(getContext()));
        result.put("network", network());
        result.put("charging", charging());
        result.put("requiresCharging", prefs.getBoolean(CameraRollUploadWorker.PREF_REQUIRES_CHARGING, false));
        call.resolve(result);
    }

    @PluginMethod
    public void importKnownTags(final PluginCall call) {
        SharedPreferences prefs = prefs();
        String endpoint = prefs.getString(PREF_ENDPOINT, "");
        String account = prefs.getString(PREF_ACCOUNT, "");
        if (!uploadsAllowed(prefs) || !isEnrolled(endpoint, account) || account.equals("") || !account.equals(call.getString("account", ""))) {
            call.reject("not_enrolled");
            return;
        }
        if (prefs.getLong(CameraRollUploadWorker.PREF_TAGS_HOLD_UNTIL, 0L) <= System.currentTimeMillis()) {
            call.reject("import_closed");
            return;
        }
        final List<String[]> tags = new ArrayList<>();
        try {
            JSArray page = call.getArray("tags", new JSArray());
            if (page.length() > CameraRollPolicy.CLOUD_TAGS_PAGE_MAX) {
                call.reject("page_too_large");
                return;
            }
            for (int i = 0; i < page.length(); i++) {
                JSONObject entry = page.getJSONObject(i);
                String tag = entry.optString("tag", "");
                String nodeId = entry.optString("nodeId", "");
                if (CameraRollPolicy.isCloudTag(tag, nodeId)) {
                    tags.add(new String[] { tag, nodeId });
                }
            }
        } catch (Exception malformed) {
            call.reject("bad_input");
            return;
        }
        final boolean done = Boolean.TRUE.equals(call.getBoolean("done", false));
        final String scope = BackgroundKeyStore.scope(endpoint, account);
        worker.execute(() -> {
            int imported = CameraRollAssetStore.get(getContext()).importTags(scope, tags, CameraRollPolicy.CLOUD_TAGS_MAX_ROWS);
            if (done) {
                prefs().edit().remove(CameraRollUploadWorker.PREF_TAGS_HOLD_UNTIL).commit();
                CameraRollUploadWorker.startByUser(getContext());
            }
            JSObject result = new JSObject();
            result.put("imported", imported);
            call.resolve(result);
        });
    }

    @PluginMethod
    public void backUpNow(PluginCall call) {
        SharedPreferences prefs = prefs();
        if (!prefs.getBoolean(PREF_UPLOAD_ENABLED, false) || !isEnrolled(prefs.getString(PREF_ENDPOINT, ""), prefs.getString(PREF_ACCOUNT, ""))) {
            call.reject("not_enrolled");
            return;
        }
        if (prefs.getBoolean(PREF_SIGNED_OUT, false)) {
            call.reject("signed_out");
            return;
        }
        CameraRollUploadWorker.backUpNow(getContext());
        call.resolve();
    }

    @PluginMethod
    public void signOut(PluginCall call) {
        SharedPreferences prefs = prefs();
        boolean enrolled = isEnrolled(prefs.getString(PREF_ENDPOINT, ""), prefs.getString(PREF_ACCOUNT, ""));
        if (enrolled) {
            prefs.edit().putBoolean(PREF_SIGNED_OUT, true).commit();
            CameraRollWakeWorker.cancel(getContext());
            CameraRollUploadWorker.cancelAll(getContext());
        }
        JSObject result = new JSObject();
        result.put("signedOut", enrolled);
        call.resolve(result);
    }

    @PluginMethod
    public void signIn(PluginCall call) {
        SharedPreferences prefs = prefs();
        String endpoint = prefs.getString(PREF_ENDPOINT, "");
        String account = prefs.getString(PREF_ACCOUNT, "");
        if (!CameraRollPolicy.pageAgrees(call.getString("endpoint", ""), endpoint.equals("") ? configuredEndpoint() : endpoint)) {
            call.reject("bad_endpoint");
            return;
        }
        String held = endpoint.equals(configuredEndpoint()) ? endpoint : "";
        String claimed = call.getString("account", "");
        if (isEnrolled(endpoint, account) && CameraRollPolicy.pausesOnSignIn(endpoint, account, held, claimed)) {
            prefs.edit().putBoolean(PREF_SIGNED_OUT, true).commit();
            CameraRollUploadWorker.cancelAll(getContext());
            CameraRollWakeWorker.schedule(getContext(), 0L);
            JSObject paused = new JSObject();
            paused.put("resumed", false);
            paused.put("paused", true);
            call.resolve(paused);
            return;
        }
        boolean resumed = CameraRollPolicy.resumesAfterSignIn(
            prefs.getBoolean(PREF_SIGNED_OUT, false),
            endpoint,
            account,
            held,
            claimed
        );
        if (resumed) {
            prefs.edit().putBoolean(PREF_SIGNED_OUT, false).commit();
            if (uploadsAllowed(prefs) && isEnrolled(endpoint, account)) {
                CameraRollWakeWorker.schedule(getContext(), 0L);
                CameraRollUploadWorker.ensurePeriodic(getContext());
            }
        }
        JSObject result = new JSObject();
        result.put("resumed", resumed);
        call.resolve(result);
    }

    @PluginMethod
    public void setRequiresCharging(PluginCall call) {
        Boolean enabled = call.getBoolean("enabled", Boolean.FALSE);
        boolean wanted = enabled != null && enabled;
        SharedPreferences prefs = prefs();
        prefs.edit().putBoolean(CameraRollUploadWorker.PREF_REQUIRES_CHARGING, wanted).apply();
        if (uploadsAllowed(prefs)) {
            CameraRollUploadWorker.ensurePeriodic(getContext());
        }
        JSObject result = new JSObject();
        result.put("requiresCharging", wanted);
        call.resolve(result);
    }

    @PluginMethod
    public void requestMediaAccess(PluginCall call) {
        List<String> aliases = new ArrayList<>();
        for (String permission : CameraRollPolicy.permissions(Build.VERSION.SDK_INT)) {
            aliases.add(aliasFor(permission));
        }
        requestPermissionForAliases(aliases.toArray(new String[0]), call, "mediaAccessCallback");
    }

    @PermissionCallback
    private void mediaAccessCallback(PluginCall call) {
        String access = CameraRollScanner.access(getContext());
        if (!CameraRollPolicy.ACCESS_NONE.equals(access) && uploadsAllowed(prefs())) {
            CameraRollUploadWorker.startByUser(getContext());
        }
        JSObject result = new JSObject();
        result.put("access", access);
        call.resolve(result);
    }

    static String aliasFor(String permission) {
        switch (permission) {
            case CameraRollPolicy.READ_MEDIA_IMAGES:
                return ALIAS_IMAGES;
            case CameraRollPolicy.READ_MEDIA_VIDEO:
                return ALIAS_VIDEO;
            case CameraRollPolicy.READ_MEDIA_VISUAL_USER_SELECTED:
                return ALIAS_USER_SELECTED;
            case CameraRollPolicy.ACCESS_MEDIA_LOCATION:
                return ALIAS_LOCATION;
            default:
                return ALIAS_LEGACY;
        }
    }

    private String network() {
        ConnectivityManager manager = getContext().getSystemService(ConnectivityManager.class);
        if (manager == null || manager.getActiveNetwork() == null) {
            return "none";
        }
        return manager.isActiveNetworkMetered() ? "metered" : "unmetered";
    }

    private boolean charging() {
        BatteryManager battery = getContext().getSystemService(BatteryManager.class);
        return battery != null && battery.isCharging();
    }

    @PluginMethod
    public void setUploadEnabled(PluginCall call) {
        Boolean enabled = call.getBoolean("enabled", Boolean.FALSE);
        boolean wanted = enabled != null && enabled;
        SharedPreferences prefs = prefs();
        if (wanted && !isEnrolled(prefs.getString(PREF_ENDPOINT, ""), prefs.getString(PREF_ACCOUNT, ""))) {
            call.reject("not_enrolled");
            return;
        }
        prefs.edit().putBoolean(PREF_UPLOAD_ENABLED, wanted).apply();
        if (wanted && uploadsAllowed(prefs)) {
            CameraRollWakeWorker.schedule(getContext(), 0L);
            CameraRollUploadWorker.ensurePeriodic(getContext());
        } else if (!wanted) {
            CameraRollWakeWorker.cancel(getContext());
            CameraRollUploadWorker.cancelAll(getContext());
        }
        JSObject result = new JSObject();
        result.put("uploadEnabled", wanted);
        call.resolve(result);
    }

    @PluginMethod
    public void enrolBegin(final PluginCall call) {
        final String endpoint = configuredEndpoint();
        final String deviceLabel = call.getString("deviceLabel", "");
        if (endpoint == null || !CameraRollPolicy.pageAgrees(call.getString("endpoint", ""), endpoint)) {
            call.reject("bad_endpoint");
            return;
        }
        worker.execute(() -> {
            try {
                closeEnrolment();
                JSONObject config = new JSONObject();
                config.put("endpoint", endpoint);
                config.put("config_dir", new File(getContext().getFilesDir(), "pigcloud").getAbsolutePath());
                enrolEndpoint = endpoint;
                enrolment = Mobile.newEnrolment(config.toString());
                OPEN_ENROLMENT.set(enrolment);
                JSONObject request = new JSONObject(enrolment.request(deviceLabel == null ? "" : deviceLabel));

                JSObject result = new JSObject();
                result.put("userCode", request.optString("user_code"));
                result.put("verificationUri", request.optString("verification_uri"));
                result.put("verificationUriComplete", request.optString("verification_uri_complete"));
                result.put("commitment", request.optString("commitment"));
                result.put("interval", request.optInt("interval"));
                result.put("expiresIn", request.optInt("expires_in"));
                call.resolve(result);
            } catch (Exception e) {
                closeEnrolment();
                call.reject("enrol_failed");
            }
        });
    }

    @PluginMethod
    public void enrolAwait(final PluginCall call) {
        final Enrolment pending = enrolment;
        final String endpoint = enrolEndpoint;
        if (pending == null || endpoint == null) {
            call.reject("no_enrolment");
            return;
        }
        if (!CameraRollPolicy.pageAgrees(call.getString("endpoint", ""), endpoint)) {
            call.reject("bad_endpoint");
            return;
        }
        final String claimedAccount = call.getString("account", "");
        if (claimedAccount == null || claimedAccount.equals("")) {
            call.reject("account_required");
            return;
        }
        final Integer epoch = call.getInt("keyEpoch", 0);
        final Integer seconds = call.getInt("timeoutSeconds", (int) DEFAULT_ENROL_TIMEOUT_SECONDS);
        final long keyEpoch = epoch == null ? 0L : epoch.longValue();
        final long timeout = seconds == null ? DEFAULT_ENROL_TIMEOUT_SECONDS : seconds.longValue();

        worker.execute(() -> {
            try {
                JSONObject outcome = new JSONObject(pending.await(timeout));
                if (!outcome.optBoolean("ok")) {
                    closeEnrolment();
                    call.reject("enrol_refused");
                    return;
                }
                final String account = outcome.optString("account");
                final String username = outcome.optString("username");
                final String newKey = outcome.optString("api_key");
                final String newKeyId = outcome.optString("api_key_id");
                synchronized (KEY_SWAP) {
                    try {
                        keys.setAside(new BackgroundKeyStore.Enrolled("", newKey, newKeyId, endpoint, "", 0L), true);
                    } catch (Exception unwritable) {
                        android.util.Log.w("CameraRoll", "new credential not recorded");
                    }
                }
                if (account.equals("") || username.equals("") || !account.equals(claimedAccount)) {
                    abandonCredential(pending, endpoint, newKey, newKeyId);
                    closeEnrolment();
                    call.reject("account_mismatch");
                    return;
                }
                if (!confirmedByUser(username, CameraRollPolicy.hostOf(endpoint))) {
                    abandonCredential(pending, endpoint, newKey, newKeyId);
                    closeEnrolment();
                    call.reject("declined");
                    return;
                }
                final long sealedEpoch = outcome.optLong("key_epoch", keyEpoch);
                final String scope = BackgroundKeyStore.scope(endpoint, account);
                synchronized (KEY_SWAP) {
                    final BackgroundKeyStore.Enrolled previous = keys.loadOrNull(scope);
                    try {
                        if (previous != null && !previous.apiKeyId.equals(newKeyId)) {
                            keys.setAside(previous, true);
                        }
                        keys.store(scope, endpoint, account, sealedEpoch, outcome.optString("material"), newKey, newKeyId);
                    } catch (Exception storeFailed) {
                        pending.release(outcome.optString("api_key"), outcome.optString("api_key_id"));
                        keys.settlePending(previous == null ? "" : previous.apiKeyId);
                        CameraRollWakeWorker.schedule(getContext(), 0L);
                        throw storeFailed;
                    }
                    CameraRollUploadWorker.adoptAccount(getContext(), scope);
                    long enrolledAt = System.currentTimeMillis();
                    prefs()
                        .edit()
                        .putString(PREF_ENDPOINT, endpoint == null ? "" : endpoint)
                        .putString(PREF_ACCOUNT, account)
                        .putString(PREF_API_KEY_ID, outcome.optString("api_key_id"))
                        .putLong(PREF_KEY_EPOCH, sealedEpoch)
                        .putBoolean(PREF_UPLOAD_ENABLED, true)
                        .putBoolean(PREF_SIGNED_OUT, false)
                        .putString(PREF_STATE, CameraRollWakeWorker.STATE_IDLE)
                        .putString(PREF_PAUSE_REASON, "")
                        .putLong(PREF_REVOCATION_STRIKE_AT, 0L)
                        .putInt(PREF_ATTEMPTS, 0)
                        .putLong(CameraRollUploadWorker.PREF_TAGS_HOLD_UNTIL, enrolledAt + CameraRollPolicy.CLOUD_TAGS_HOLD_MILLIS)
                        .putLong(CameraRollUploadWorker.PREF_TAGS_CUTOFF, enrolledAt / 1000L)
                        .commit();
                    keys.settlePending(newKeyId);
                    retireOthers(scope);
                }
                closeEnrolment();
                CameraRollWakeWorker.schedule(getContext(), 0L);
                CameraRollUploadWorker.startByUser(getContext());

                JSObject result = new JSObject();
                result.put("enrolled", true);
                result.put("account", account);
                result.put("apiKeyId", outcome.optString("api_key_id"));
                call.resolve(result);
            } catch (Exception e) {
                closeEnrolment();
                call.reject("enrol_failed");
            }
        });
    }

    private void abandonCredential(Enrolment pending, String endpoint, String apiKey, String apiKeyId) {
        try {
            String aside;
            synchronized (KEY_SWAP) {
                aside = keys.setAside(new BackgroundKeyStore.Enrolled("", apiKey, apiKeyId, endpoint, "", 0L), false);
            }
            if (aside != null) {
                CameraRollWakeWorker.schedule(getContext(), 0L);
                return;
            }
        } catch (Exception unwritable) {
            android.util.Log.w("CameraRoll", "abandoned credential not set aside");
        }
        pending.release(apiKey, apiKeyId);
    }

    private void retireOthers(String scope) {
        for (String replaced : keys.scopes()) {
            if (replaced.equals(scope)) {
                continue;
            }
            try {
                keys.retire(replaced);
            } catch (Exception unwritable) {
                android.util.Log.w("CameraRoll", "replaced enrolment not retired");
            }
        }
    }

    private boolean confirmedByUser(String username, String host) throws InterruptedException {
        final android.app.Activity activity = getActivity();
        if (activity == null || host == null || activity.isFinishing() || activity.isDestroyed()) {
            return false;
        }
        final java.util.concurrent.CountDownLatch answered = new java.util.concurrent.CountDownLatch(1);
        final java.util.concurrent.atomic.AtomicBoolean yes = new java.util.concurrent.atomic.AtomicBoolean(false);
        final java.util.concurrent.atomic.AtomicReference<android.app.AlertDialog> shown = new java.util.concurrent.atomic.AtomicReference<>();
        final android.app.Application.ActivityLifecycleCallbacks gone = new ActivityGone(activity, () -> {
            if (answered.getCount() > 0) {
                yes.set(false);
                answered.countDown();
            }
        });
        activity.getApplication().registerActivityLifecycleCallbacks(gone);
        try {
            activity.runOnUiThread(() -> {
                if (activity.isFinishing() || activity.isDestroyed()) {
                    answered.countDown();
                    return;
                }
                try {
                    android.app.AlertDialog dialog = new android.app.AlertDialog.Builder(activity)
                        .setTitle(R.string.camera_roll_channel_name)
                        .setMessage(activity.getString(R.string.camera_roll_confirm_account, username, host))
                        .setPositiveButton(R.string.camera_roll_confirm_yes, (d, which) -> yes.set(true))
                        .setNegativeButton(R.string.camera_roll_confirm_no, null)
                        .setOnDismissListener(d -> answered.countDown())
                        .create();
                    shown.set(dialog);
                    dialog.show();
                    dialog.getButton(android.content.DialogInterface.BUTTON_POSITIVE).setFilterTouchesWhenObscured(true);
                } catch (RuntimeException unshowable) {
                    yes.set(false);
                    answered.countDown();
                }
            });
            boolean settled = answered.await(CameraRollPolicy.CONFIRM_WAIT_SECONDS, java.util.concurrent.TimeUnit.SECONDS);
            if (!settled) {
                yes.set(false);
            }
            return yes.get();
        } finally {
            activity.getApplication().unregisterActivityLifecycleCallbacks(gone);
            activity.runOnUiThread(() -> {
                android.app.AlertDialog dialog = shown.get();
                if (dialog != null && dialog.isShowing() && !activity.isDestroyed()) {
                    try {
                        dialog.dismiss();
                    } catch (RuntimeException detached) {
                        android.util.Log.w("CameraRoll", "confirmation dialog already detached");
                    }
                }
            });
        }
    }

    private static final class ActivityGone implements android.app.Application.ActivityLifecycleCallbacks {
        private final android.app.Activity host;
        private final Runnable onGone;

        ActivityGone(android.app.Activity host, Runnable onGone) {
            this.host = host;
            this.onGone = onGone;
        }

        @Override
        public void onActivityDestroyed(@androidx.annotation.NonNull android.app.Activity activity) {
            if (activity == host) {
                onGone.run();
            }
        }

        @Override
        public void onActivityCreated(@androidx.annotation.NonNull android.app.Activity activity, android.os.Bundle state) {}

        @Override
        public void onActivityStarted(@androidx.annotation.NonNull android.app.Activity activity) {}

        @Override
        public void onActivityResumed(@androidx.annotation.NonNull android.app.Activity activity) {}

        @Override
        public void onActivityPaused(@androidx.annotation.NonNull android.app.Activity activity) {}

        @Override
        public void onActivityStopped(@androidx.annotation.NonNull android.app.Activity activity) {}

        @Override
        public void onActivitySaveInstanceState(@androidx.annotation.NonNull android.app.Activity activity, @androidx.annotation.NonNull android.os.Bundle state) {}
    }

    @PluginMethod
    public void enrolCancel(PluginCall call) {
        Enrolment pending = enrolment;
        if (pending != null) {
            pending.cancel();
        }
        worker.execute(this::closeEnrolment);
        call.resolve();
    }

    @PluginMethod
    public void revoke(PluginCall call) {
        SharedPreferences prefs = prefs();
        String endpoint = prefs.getString(PREF_ENDPOINT, "");
        String account = prefs.getString(PREF_ACCOUNT, "");
        if (!CameraRollPolicy.pageAgrees(call.getString("endpoint", ""), endpoint)) {
            call.reject("bad_endpoint");
            return;
        }
        CameraRollWakeWorker.cancel(getContext());
        CameraRollUploadWorker.cancelAll(getContext());
        synchronized (KEY_SWAP) {
            keys.clear(BackgroundKeyStore.scope(endpoint, account));
            CameraRollUploadWorker.dropQueuedWork(getContext(), null);
            prefs.edit()
                .putBoolean(PREF_UPLOAD_ENABLED, false)
                .remove(PREF_SIGNED_OUT)
                .remove(PREF_API_KEY_ID)
                .remove(PREF_KEY_EPOCH)
                .remove(PREF_STATE)
                .remove(PREF_PAUSE_REASON)
                .remove(PREF_REVOCATION_STRIKE_AT)
                .remove(PREF_ATTEMPTS)
                .commit();
        }

        JSObject result = new JSObject();
        result.put("enrolled", false);
        call.resolve(result);
    }

    @Override
    protected void handleOnDestroy() {
        closeEnrolment();
        worker.shutdownNow();
        super.handleOnDestroy();
    }

    private SharedPreferences prefs() {
        return getContext().getSharedPreferences(PREFS, android.content.Context.MODE_PRIVATE);
    }

    private boolean isEnrolled(String endpoint, String account) {
        return keys != null && keys.isEnrolled(BackgroundKeyStore.scope(endpoint, account));
    }

    private String configuredEndpoint() {
        return CameraRollPolicy.enrolmentEndpoint(getBridge().getConfig().getServerUrl());
    }

    private void closeEnrolment() {
        Enrolment pending = enrolment;
        enrolment = null;
        enrolEndpoint = null;
        if (pending != null) {
            OPEN_ENROLMENT.compareAndSet(pending, null);
            pending.close();
        }
    }
}
