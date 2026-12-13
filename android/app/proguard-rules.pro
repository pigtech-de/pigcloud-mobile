-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile

-keepattributes RuntimeVisibleAnnotations,RuntimeVisibleParameterAnnotations,AnnotationDefault,Signature,InnerClasses,EnclosingMethod
-keep @interface com.getcapacitor.annotation.** { *; }
-keep @interface com.getcapacitor.PluginMethod { *; }
-keep @interface com.getcapacitor.NativePlugin { *; }
-keep @com.getcapacitor.annotation.CapacitorPlugin class de.pigcloud.app.** {
    public <init>();
    @com.getcapacitor.PluginMethod public <methods>;
    @com.getcapacitor.annotation.PermissionCallback <methods>;
    @com.getcapacitor.annotation.ActivityCallback <methods>;
}

-keepattributes JavascriptInterface
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}

-keep enum com.aparajita.capacitor.biometricauth.** { *; }

-keep class go.** { *; }
-keep class de.pigcloud.bind.** { *; }
-dontwarn go.**
-dontwarn de.pigcloud.bind.**

-keep class de.pigcloud.app.** extends androidx.work.ListenableWorker {
    public <init>(android.content.Context, androidx.work.WorkerParameters);
}
