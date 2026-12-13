package de.pigcloud.app;

import android.os.Bundle;
import androidx.core.view.WindowCompat;
import androidx.webkit.WebSettingsCompat;
import androidx.webkit.WebViewFeature;
import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {

    private static volatile boolean foreground = false;

    static boolean isInForeground() {
        return foreground;
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        String launchBase = ThemePlugin.launchBase(this);
        if (ThemePlugin.BASE_LIGHT.equals(launchBase)) {
            setTheme(R.style.AppTheme_NoActionBarLaunch_Light);
        } else if (ThemePlugin.BASE_DARK.equals(launchBase)) {
            setTheme(R.style.AppTheme_NoActionBarLaunch_Dark);
        }
        registerPlugin(MediaSaverPlugin.class);
        registerPlugin(ShareReceiverPlugin.class);
        registerPlugin(PushPlugin.class);
        registerPlugin(KeyVaultPlugin.class);
        registerPlugin(AppIconPlugin.class);
        registerPlugin(ThemePlugin.class);
        registerPlugin(PlayBillingPlugin.class);
        CameraRollFeature.register(this);
        boolean relaunching = savedInstanceState == null && AppIconPlugin.relaunchForPendingIcon(this);
        super.onCreate(savedInstanceState);
        if (relaunching) {
            finish();
            return;
        }
        WindowCompat.setDecorFitsSystemWindows(getWindow(), false);
        enableWebAuthentication();
    }

    @Override
    public void onResume() {
        super.onResume();
        foreground = true;
    }

    @Override
    public void onPause() {
        foreground = false;
        super.onPause();
    }

    private void enableWebAuthentication() {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_AUTHENTICATION)) {
            return;
        }
        WebSettingsCompat.setWebAuthenticationSupport(
            getBridge().getWebView().getSettings(),
            WebSettingsCompat.WEB_AUTHENTICATION_SUPPORT_FOR_APP
        );
    }
}
