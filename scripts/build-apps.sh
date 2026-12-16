#!/usr/bin/env bash
# Builds the three Talkory apps (user, partner, admin) (installable APK + Play Store bundle). Run from anywhere; needs the Flutter SDK + Android SDK.
# Set APK_ONLY=1 to skip the Play Store bundle. Output: dist/Talkory.apk and "dist/Talkory Partner.apk" (64-bit phones),
# plus "dist/Talkory 32-bit.apk" and "dist/Talkory Partner 32-bit.apk" for older phones.
# Usage:  API_URL=https://api.yourdomain.com [SENTRY_DSN=...] [ORG=com.yourcompany] bash scripts/build-apps.sh
set -euo pipefail
cd "$(dirname "$0")/.."
: "${API_URL:?Set API_URL, e.g. API_URL=https://api.yourdomain.com}"
ORG="${ORG:-com.example}"
SENTRY_DSN="${SENTRY_DSN:-}"
SKIP_FLUTTER="${SKIP_FLUTTER:-}" # set to 1 to only apply the file patches (used for testing the script)

# Secrets pasted into GitHub often carry a hidden trailing newline or space, which breaks the flutter command line.
# None of these values may contain whitespace, so strip it all.
strip_ws() { printf '%s' "$1" | tr -d '[:space:]'; }
API_URL="$(strip_ws "$API_URL")"
SENTRY_DSN="$(strip_ws "$SENTRY_DSN")"
FIREBASE_API_KEY="$(strip_ws "${FIREBASE_API_KEY:-}")"
FIREBASE_APP_ID="$(strip_ws "${FIREBASE_APP_ID:-}")"
FIREBASE_SENDER_ID="$(strip_ws "${FIREBASE_SENDER_ID:-}")"
FIREBASE_PROJECT_ID="$(strip_ws "${FIREBASE_PROJECT_ID:-}")"
FIREBASE_USER_APP_ID="$(strip_ws "${FIREBASE_USER_APP_ID:-}")" # the Talkory (user) Android app has its own Firebase app id

if [[ -z "$SKIP_FLUTTER" ]] && ! command -v flutter >/dev/null; then
  echo "Flutter SDK not found. Install it (https://docs.flutter.dev/get-started/install), run 'flutter doctor', then try again."; exit 1
fi
[[ "$API_URL" == https://* ]] || echo "WARNING: API_URL is not https. Release Android builds refuse plain http."

# Adds permissions, app name and minSdk (Android) and usage texts + background modes (iOS). Safe to run repeatedly.
patch_platforms() { # app_dir label "PERMISSIONS" "ios background modes"
python3 - "$@" <<'PY'
import os, re, sys, plistlib
d, label, perms, modes = sys.argv[1], sys.argv[2], sys.argv[3].split(), sys.argv[4].split()

m = os.path.join(d, 'android/app/src/main/AndroidManifest.xml')
if os.path.exists(m):
    s = open(m).read()
    add = ''.join(f'    <uses-permission android:name="android.permission.{p}"/>\n' for p in perms if f'android.permission.{p}"' not in s)
    if add: s = s.replace('<application', add + '    <application', 1)
    s = re.sub(r'android:label="[^"]*"', f'android:label="{label}"', s, count=1)
    open(m, 'w').write(s)

# Signs every release build with one fixed key, so a new version installs over the old one.
# Without TALKORY_KEYSTORE the build falls back to a throwaway debug key, as before.
SIGNING_KTS = '''
    // Talkory release signing: see BUILD.md > Signing key.
    val talkoryStore = System.getenv("TALKORY_KEYSTORE")?.takeIf { it.isNotBlank() && file(it).exists() }
    signingConfigs {
        create("talkory") {
            if (talkoryStore != null) {
                storeFile = file(talkoryStore)
                storePassword = System.getenv("TALKORY_KEYSTORE_PASSWORD") ?: ""
                keyAlias = System.getenv("TALKORY_KEY_ALIAS")?.takeIf { it.isNotBlank() } ?: "upload"
                keyPassword = System.getenv("TALKORY_KEY_PASSWORD") ?: ""
            }
        }
    }
'''

for name in ('android/app/build.gradle.kts', 'android/app/build.gradle'):  # Firebase/Agora need a newer minimum than Flutter's default
    g = os.path.join(d, name)
    if os.path.exists(g):
        s = open(g).read()
        s = re.sub(r'minSdk(Version)?\s*=?\s*(flutter\.minSdkVersion|\d+)', 'minSdk = 23' if name.endswith('.kts') else 'minSdkVersion 23', s)
        if name.endswith('.kts') and 'TALKORY_KEYSTORE' not in s:
            s = s.replace('android {', 'android {' + SIGNING_KTS, 1)
            s = re.sub(r'signingConfig\s*=\s*signingConfigs\.getByName\("debug"\)',
                       'signingConfig = if (talkoryStore != null) signingConfigs.getByName("talkory") else signingConfigs.getByName("debug")', s)
        open(g, 'w').write(s)

pl = os.path.join(d, 'ios/Runner/Info.plist')
if os.path.exists(pl):
    with open(pl, 'rb') as f: data = plistlib.load(f)
    data.setdefault('NSMicrophoneUsageDescription', 'The microphone is used so you can talk during calls.')
    data.setdefault('NSCameraUsageDescription', 'The camera is used for profile and verification photos and for video calls from the Talkory team.')
    data.setdefault('NSLocationWhenInUseUsageDescription', 'Your approximate location helps us improve Talkory for your area.')
    data.setdefault('NSPhotoLibraryUsageDescription', 'Choose a photo for your profile or verification.')
    data['CFBundleDisplayName'] = label
    if modes: data['UIBackgroundModes'] = sorted(set(data.get('UIBackgroundModes', [])) | set(modes))
    with open(pl, 'wb') as f: plistlib.dump(data, f)
PY
}

# Some plugins (e.g. Agora) are compiled against an old Android SDK (31) while their androidx dependencies need 33/34+,
# which fails the build at "checkReleaseAarMetadata". This Gradle init script raises compileSdk to 36 for every plugin module.
write_gradle_init() {
  local d="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"
  mkdir -p "$d"
  cat > "$d/talkory-compilesdk.gradle" <<'GRADLE_END'
allprojects {
    afterEvaluate { p ->
        def android = p.extensions.findByName('android')
        if (android != null && p.name != 'app') {
            try {
                android.compileSdkVersion(36)
            } catch (Throwable ignored) {
                try { android.compileSdk = 36 } catch (Throwable ignored2) { }
            }
        }
    }
    // Android's lint check crashes on some plugin code when the build machine runs Java 17 (NoSuchMethodError: List.removeLast).
    // Lint is only a style check and does not change the app, so it is switched off for release builds.
    tasks.configureEach { t ->
        if (t.name.startsWith('lintVital') || t.name.startsWith('lintAnalyze') || t.name.startsWith('lintReport')) t.enabled = false
    }
}
GRADLE_END
}
[[ -n "$SKIP_FLUTTER" ]] || write_gradle_init

build_app() { # project_name label "PERMISSIONS" "ios modes" needs_firebase(yes|no)
  local name="$1" label="$2" perms="$3" modes="$4" fb="$5" dir="apps/$1"
  echo; echo "=== $label ==="
  if [[ -z "$SKIP_FLUTTER" && ! -d "$dir/android" ]]; then
    (cd "$dir" && flutter create . --org "$ORG" --project-name "$name" --platforms=android,ios && rm -f test/widget_test.dart)
  fi
  patch_platforms "$dir" "$label" "$perms" "$modes"
  # Royal app icon: copy the prepared launcher icons over the Flutter defaults.
  if [[ -d "$dir/icon" && -d "$dir/android/app/src/main/res" ]]; then
    cp -r "$dir"/icon/mipmap-* "$dir/android/app/src/main/res/"
    rm -rf "$dir/android/app/src/main/res/mipmap-anydpi-v26" "$dir/android/app/src/main/res/mipmap-anydpi-v33"
  fi
  if [[ "$fb" == yes && -z "$SKIP_FLUTTER" && -z "${FIREBASE_API_KEY:-}" && ! -f "$dir/android/app/google-services.json" ]]; then
    echo "NOTE: Firebase is not configured, so $label will work but will not ring for incoming calls (see BUILD.md > Firebase)."
  fi
  if [[ -n "${TALKORY_KEYSTORE:-}" && -f "${TALKORY_KEYSTORE:-}" ]]; then
    echo "Signing with your upload key: this version installs over the last one."
  else
    echo "NOTE: no signing key (TALKORY_KEYSTORE), so this build is debug-signed: testers must uninstall the old app first, and Google Play will not take it. See BUILD.md > Signing key."
  fi
  [[ -n "$SKIP_FLUTTER" ]] && return 0
  local app_id="${FIREBASE_APP_ID:-}"
  [[ "$name" == talkory_user && -n "$FIREBASE_USER_APP_ID" ]] && app_id="$FIREBASE_USER_APP_ID"
  local defs=(--dart-define=API_URL="$API_URL" --dart-define=SENTRY_DSN="$SENTRY_DSN"
    --dart-define=FIREBASE_API_KEY="${FIREBASE_API_KEY:-}" --dart-define=FIREBASE_APP_ID="${app_id}"
    --dart-define=FIREBASE_SENDER_ID="${FIREBASE_SENDER_ID:-}" --dart-define=FIREBASE_PROJECT_ID="${FIREBASE_PROJECT_ID:-}")
  # Google Play needs a higher version number on every upload; the workflow passes the run number.
  if [[ -n "${BUILD_NUMBER:-}" ]]; then defs+=(--build-number="$BUILD_NUMBER"); fi
  (cd "$dir" && flutter pub get && flutter build apk --release --split-per-abi "${defs[@]}" && { [[ -n "${APK_ONLY:-}" ]] || flutter build appbundle --release "${defs[@]}"; })
  mkdir -p dist
  # One APK per phone type instead of one big file for all phones (about a quarter of the size).
  # "$label.apk" is for almost every phone made since about 2017 (64-bit); "$label 32-bit.apk" is for older phones.
  # Each split APK has a higher version code than the old all-in-one APK, so it installs over it.
  cp "$dir/build/app/outputs/flutter-apk/app-arm64-v8a-release.apk" "dist/$label.apk"
  cp "$dir/build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk" "dist/$label 32-bit.apk"
  [[ -f "$dir/build/app/outputs/bundle/release/app-release.aab" ]] && cp "$dir/build/app/outputs/bundle/release/app-release.aab" "dist/$label.aab" || true
}

COMMON="INTERNET ACCESS_NETWORK_STATE RECORD_AUDIO MODIFY_AUDIO_SETTINGS BLUETOOTH_CONNECT ACCESS_COARSE_LOCATION ACCESS_FINE_LOCATION"
build_app talkory_user    "Talkory"         "$COMMON POST_NOTIFICATIONS CAMERA VIBRATE"                                                                 "audio"                          no
build_app talkory_partner "Talkory Partner" "$COMMON POST_NOTIFICATIONS USE_FULL_SCREEN_INTENT FOREGROUND_SERVICE FOREGROUND_SERVICE_MICROPHONE WAKE_LOCK VIBRATE CAMERA REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" "audio remote-notification voip" yes
mkdir -p dist
{ build_app talkory_admin   "Talkory Admin"   "INTERNET ACCESS_NETWORK_STATE RECORD_AUDIO MODIFY_AUDIO_SETTINGS BLUETOOTH_CONNECT CAMERA" "" no; } 2>&1 | tee dist/admin-build-log.txt || true
if [[ ! -f "dist/Talkory Admin.apk" ]]; then
  echo "WARNING: the Talkory Admin app failed to build. The other apps are fine. Error summary:"
  grep -n -B3 -A25 "What went wrong\|Error:\|error:\|e: " dist/admin-build-log.txt | head -120 > dist/admin-error-summary.txt || true
  cat dist/admin-error-summary.txt || true
fi

echo; echo "Done. dist/*.apk installs on a phone for testing; dist/*.aab is what you upload to Google Play."
echo "iPhone builds need a Mac: see BUILD.md and IOS_VOIP.md."
