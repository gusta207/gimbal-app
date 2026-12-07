"""Ajusta os arquivos Android gerados pelo `flutter create` (permissões, minSdk, nome)."""
import pathlib
import re

root = pathlib.Path(__file__).resolve().parent.parent
android = root / "android"

# --- AndroidManifest: permissões ---
manifest = android / "app" / "src" / "main" / "AndroidManifest.xml"
m = manifest.read_text(encoding="utf-8")
perms = """
    <uses-permission android:name="android.permission.CAMERA" />
    <uses-permission android:name="android.permission.RECORD_AUDIO" />
    <uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" />
    <uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
    <uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28" />
    <uses-feature android:name="android.hardware.bluetooth_le" android:required="false" />
    <uses-feature android:name="android.hardware.camera" android:required="false" />
"""
if "BLUETOOTH_SCAN" not in m:
    m = re.sub(r"(<manifest[^>]*>)", r"\1" + perms, m, count=1)
m = re.sub(r'android:label="[^"]*"', 'android:label="Gimbal"', m, count=1)
manifest.write_text(m, encoding="utf-8")
print("Manifest ajustado")

# --- build.gradle(.kts): minSdk 24 e sem encolhimento no release ---
for name in ("build.gradle.kts", "build.gradle"):
    g = android / "app" / name
    if not g.exists():
        continue
    t = g.read_text(encoding="utf-8")
    t = t.replace("minSdk = flutter.minSdkVersion", "minSdk = 24")
    t = t.replace("minSdkVersion flutter.minSdkVersion", "minSdkVersion 24")
    if name.endswith(".kts"):
        t = t.replace(
            'signingConfig = signingConfigs.getByName("debug")',
            'signingConfig = signingConfigs.getByName("debug")\n'
            "            isMinifyEnabled = false\n"
            "            isShrinkResources = false",
            1,
        )
    else:
        t = t.replace(
            "signingConfig signingConfigs.debug",
            "signingConfig signingConfigs.debug\n"
            "            minifyEnabled false\n"
            "            shrinkResources false",
            1,
        )
    g.write_text(t, encoding="utf-8")
    print("Gradle ajustado:", name)

# --- Força as bibliotecas (plugins) a compilar com o Android SDK 36 ---
root_kts = android / "build.gradle.kts"
root_groovy = android / "build.gradle"
marker = "// patch: compileSdk dos plugins"
if root_kts.exists():
    t = root_kts.read_text(encoding="utf-8")
    if marker not in t:
        t += """
""" + marker + """
subprojects {
    val forceSdk: Project.() -> Unit = {
        val ext = extensions.findByName("android")
        if (ext != null && name != "app") {
            try {
                ext.javaClass.getMethod("setCompileSdk", Int::class.javaObjectType).invoke(ext, 36)
            } catch (e: Exception) {
                try {
                    ext.javaClass.getMethod("compileSdkVersion", Int::class.javaPrimitiveType).invoke(ext, 36)
                } catch (e2: Exception) {
                }
            }
        }
    }
    if (state.executed) forceSdk() else afterEvaluate { forceSdk() }
}
"""
        root_kts.write_text(t, encoding="utf-8")
        print("compileSdk dos plugins forçado (kts)")
elif root_groovy.exists():
    t = root_groovy.read_text(encoding="utf-8")
    if marker not in t:
        t += """
""" + marker + """
subprojects { p ->
    def force = {
        if (p.name != 'app' && p.hasProperty('android')) {
            p.android.compileSdkVersion 36
        }
    }
    if (p.state.executed) { force() } else { p.afterEvaluate { force() } }
}
"""
        root_groovy.write_text(t, encoding="utf-8")
        print("compileSdk dos plugins forçado (groovy)")

# --- Tela sempre acesa enquanto o app está aberto ---
for act in (android / "app" / "src" / "main").rglob("MainActivity.*"):
    src = act.read_text(encoding="utf-8")
    if "FLAG_KEEP_SCREEN_ON" in src:
        continue
    pkg = re.search(r"^package\s+([\w.]+)", src, re.M)
    pkg = pkg.group(1) if pkg else "com.gimbalapp.gimbal_app"
    if act.suffix == ".kt":
        act.write_text(f"""package {pkg}

import android.os.Bundle
import android.view.KeyEvent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {{
    private var keys: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {{
        super.onCreate(savedInstanceState)
        // não deixa a tela apagar enquanto o app está aberto
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }}

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {{
        super.configureFlutterEngine(flutterEngine)
        keys = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "gimbal/keys")
    }}

    // Volume/câmera (do celular ou do botão do gimbal) viram disparador e não mexem no volume.
    // O Flutter não recebe essas teclas sozinho (teste ao vivo v0.38).
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {{
        val c = event.keyCode
        if (c == KeyEvent.KEYCODE_VOLUME_UP || c == KeyEvent.KEYCODE_VOLUME_DOWN || c == KeyEvent.KEYCODE_CAMERA) {{
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {{
                keys?.invokeMethod("key", mapOf("code" to c, "device" to (event.device?.name ?: "")))
            }}
            return true
        }}
        return super.dispatchKeyEvent(event)
    }}
}}
""", encoding="utf-8")
    else:
        act.write_text(f"""package {pkg};

import android.os.Bundle;
import android.view.WindowManager;
import io.flutter.embedding.android.FlutterActivity;

public class MainActivity extends FlutterActivity {{
    @Override
    protected void onCreate(Bundle savedInstanceState) {{
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    }}
}}
""", encoding="utf-8")
    print("Tela sempre acesa:", act.name)
