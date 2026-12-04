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
