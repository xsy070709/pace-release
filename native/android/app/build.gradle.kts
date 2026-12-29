import java.security.MessageDigest
import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Flutter forwards --dart-define as a comma-separated list of Base64 values.
// Resolve the same profile as main.dart before Android starts any receivers.
val buildDefines = providers.gradleProperty("dart-defines").orNull.orEmpty()
    .split(',').filter { it.isNotEmpty() }
    .map { String(Base64.getDecoder().decode(it), Charsets.UTF_8) }
fun paceDefine(name: String): String? {
    val matches = buildDefines.filter { it.startsWith("$name=") }
    require(matches.size <= 1) { "Duplicate $name" }
    return matches.singleOrNull()?.substringAfter('=')
}
val loopbackProfile = if (!paceDefine("PACE_LOCAL_CLOUD_CERT").isNullOrEmpty()) {
    (paceDefine("PACE_CLOUD_TEST_PROFILE") ?: "demo").also {
        require(it.matches(Regex("[a-zA-Z0-9_-]+"))) { "Invalid PACE_CLOUD_TEST_PROFILE" }
    }
} else null

val releaseSigningEnv = listOf("PACE_RELEASE_KEYSTORE", "PACE_RELEASE_STORE_PASSWORD",
    "PACE_RELEASE_KEY_ALIAS", "PACE_RELEASE_KEY_PASSWORD").associateWith { System.getenv(it) }
val releaseSigningConfigured = releaseSigningEnv.values.all { !it.isNullOrEmpty() }
require(releaseSigningConfigured || releaseSigningEnv.values.all { it.isNullOrEmpty() }) {
    "Configure all four PACE release signing variables together."
}
if (System.getenv("PACE_RELEASE_REQUIRED") == "1") {
    require(releaseSigningConfigured && loopbackProfile == null) {
        "Distribution requires explicit signing and excludes loopback test profiles."
    }
}

android {
    signingConfigs {
        if (releaseSigningConfigured) {
            create("distribution") {
                storeFile = file(releaseSigningEnv.getValue("PACE_RELEASE_KEYSTORE")!!)
                storePassword = releaseSigningEnv.getValue("PACE_RELEASE_STORE_PASSWORD")!!
                keyAlias = releaseSigningEnv.getValue("PACE_RELEASE_KEY_ALIAS")!!
                keyPassword = releaseSigningEnv.getValue("PACE_RELEASE_KEY_PASSWORD")!!
            }
        }
    }
    namespace = "com.pace.pace"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.pace.pace"
        manifestPlaceholders["paceStore"] = loopbackProfile?.let { "cloud-test-$it" } ?: "primary"
        manifestPlaceholders["paceLabel"] = if (loopbackProfile == null) "步调 PACE" else "步调 PACE 联调"
        loopbackProfile?.let { profile ->
            // A test APK must not replace the normal app or share its native
            // assistant preferences, notification handles or Keystore entries.
            val id = MessageDigest.getInstance("SHA-256").digest(profile.toByteArray())
                .take(10).joinToString("") { "%02x".format(it) }
            applicationIdSuffix = ".loopback.p$id"
        }
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // Explicit release signing is mandatory for distribution builds.
            signingConfig = signingConfigs.getByName(if (releaseSigningConfigured) "distribution" else "debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}

flutter {
    source = "../.."
}
