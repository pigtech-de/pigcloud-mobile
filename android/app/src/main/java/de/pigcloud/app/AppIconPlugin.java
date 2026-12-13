package de.pigcloud.app;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.util.Log;

import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

@CapacitorPlugin(name = "AppIcon")
public class AppIconPlugin extends Plugin {

    private static final String TAG = "AppIconPlugin";
    private static final String PREFS = "pigcloud_app_icon";
    private static final String KEY_PENDING = "pending";
    private static final String MANIFEST_DEFAULT = ".LauncherLight";
    private static final Map<String, String> ALIASES = new HashMap<>();

    static {
        ALIASES.put("tinted", ".LauncherLight");
        ALIASES.put("light", ".LauncherLight");
        ALIASES.put("dark", ".LauncherDark");
        ALIASES.put("mocha", ".LauncherMocha");
        ALIASES.put("piggy", ".LauncherPiggy");
    }

    @PluginMethod
    public void select(PluginCall call) {
        String set = call.getString("set");
        String wanted = set == null ? null : ALIASES.get(set);
        if (wanted == null) {
            call.reject("unknown icon set");
            return;
        }
        boolean changed = apply(getContext(), wanted);
        JSObject result = new JSObject();
        result.put("set", set);
        result.put("changed", changed);
        call.resolve(result);
    }

    @PluginMethod
    public void stage(PluginCall call) {
        String set = call.getString("set");
        String wanted = set == null ? null : ALIASES.get(set);
        if (wanted == null) {
            call.reject("unknown icon set");
            return;
        }
        Context context = getContext();
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_PENDING, wanted).apply();
        JSObject result = new JSObject();
        result.put("set", set);
        result.put("changed", !isOnlyEnabled(context, wanted));
        call.resolve(result);
    }

    @PluginMethod
    public void restart(PluginCall call) {
        Activity activity = getActivity();
        String wanted = activity == null ? null : pendingAlias(activity);
        JSObject result = new JSObject();
        if (wanted == null || isOnlyEnabled(activity, wanted)) {
            result.put("restarted", false);
            call.resolve(result);
            return;
        }
        result.put("restarted", true);
        call.resolve(result);
        activity.runOnUiThread(() -> relaunch(activity, wanted));
    }

    static boolean relaunchForPendingIcon(Activity activity) {
        String wanted = pendingAlias(activity);
        Intent launch = activity.getIntent();
        if (wanted == null || launch == null || launch.getComponent() == null
            || !Intent.ACTION_MAIN.equals(launch.getAction()) || !launch.hasCategory(Intent.CATEGORY_LAUNCHER)
            || isOnlyEnabled(activity, wanted)) {
            return false;
        }
        String packageName = activity.getPackageName();
        String launched = launch.getComponent().getClassName();
        if (launched.equals(packageName + wanted)) {
            apply(activity, wanted);
            return false;
        }
        for (String alias : aliasSet()) {
            if (launched.equals(packageName + alias)) {
                return relaunch(activity, wanted);
            }
        }
        return false;
    }

    private static boolean relaunch(Activity activity, String wanted) {
        try {
            apply(activity, wanted);
            String packageName = activity.getPackageName();
            activity.startActivity(Intent.makeRestartActivityTask(new ComponentName(packageName, packageName + wanted)));
            return true;
        } catch (RuntimeException err) {
            Log.w(TAG, "icon relaunch failed", err);
            return false;
        }
    }

    private static String pendingAlias(Context context) {
        String stored = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_PENDING, null);
        return stored != null && aliasSet().contains(stored) ? stored : null;
    }

    private static Set<String> aliasSet() {
        return new LinkedHashSet<>(ALIASES.values());
    }

    private static boolean isEnabled(PackageManager packageManager, String packageName, String alias) {
        int state = packageManager.getComponentEnabledSetting(new ComponentName(packageName, packageName + alias));
        if (state == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT) {
            return MANIFEST_DEFAULT.equals(alias);
        }
        return state == PackageManager.COMPONENT_ENABLED_STATE_ENABLED;
    }

    private static boolean isOnlyEnabled(Context context, String wanted) {
        String packageName = context.getPackageName();
        PackageManager packageManager = context.getPackageManager();
        for (String alias : aliasSet()) {
            if (isEnabled(packageManager, packageName, alias) != alias.equals(wanted)) {
                return false;
            }
        }
        return true;
    }

    private static boolean apply(Context context, String wanted) {
        String packageName = context.getPackageName();
        PackageManager packageManager = context.getPackageManager();
        List<String> ordered = new ArrayList<>();
        ordered.add(wanted);
        for (String alias : aliasSet()) {
            if (!alias.equals(wanted) && !ordered.contains(alias)) {
                ordered.add(alias);
            }
        }
        boolean changed = false;
        for (String alias : ordered) {
            int state = alias.equals(wanted)
                ? PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                : PackageManager.COMPONENT_ENABLED_STATE_DISABLED;
            ComponentName component = new ComponentName(packageName, packageName + alias);
            if (packageManager.getComponentEnabledSetting(component) == state) {
                continue;
            }
            packageManager.setComponentEnabledSetting(component, state, PackageManager.DONT_KILL_APP);
            changed = true;
        }
        return changed;
    }
}
