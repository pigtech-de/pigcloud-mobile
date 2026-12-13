import type { CapacitorConfig } from '@capacitor/cli';

const config: CapacitorConfig = {
  appId: 'de.pigcloud.app',
  appName: 'PigCloud',
  webDir: 'www',
  server: {
    url: 'https://pigcloud.de/cloud/',
    allowNavigation: ['pigcloud.de'],
    cleartext: false,
    errorPath: 'error.html',
  },
  android: {
    appendUserAgent: 'PigCloudApp',
    allowMixedContent: false,
    captureInput: true,
    webContentsDebuggingEnabled: false,
    includePlugins: [
      '@aparajita/capacitor-biometric-auth',
      '@capacitor/app',
      '@capacitor/camera',
      '@capacitor/filesystem',
      '@capacitor/splash-screen',
    ],
  },
  ios: {
    appendUserAgent: 'PigCloudApp',
    contentInset: 'never',
    allowsLinkPreview: false,
    webContentsDebuggingEnabled: false,
  },
  plugins: {
    SplashScreen: {
      launchAutoHide: true,
      launchShowDuration: 0,
    },
    StatusBar: {
      style: 'DARK',
    },
    BiometricAuth: {
      androidBiometryStrength: 'weak',
    },
  },
};

export default config;
