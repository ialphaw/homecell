import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// Optional release key from local.properties (git-ignored); without one, release builds use the debug key.
val localProps = Properties().apply {
    rootProject.file("local.properties").takeIf { it.exists() }?.inputStream()?.use { load(it) }
}

// One version for every app: the VERSION file at the repository root (tools/release.sh writes it). versionCode grows
// with every release: major*1000000 + minor*10000 + patch*100 + 99, a pre-release (1.2.0-rc.3) takes its number
// (03) in place of 99 so it sorts before the release.
val tetherVersion = rootProject.file("../VERSION").readText().trim()
val tetherVersionCode = Regex("""(\d+)\.(\d+)\.(\d+)(?:-[A-Za-z]+\.?(\d+)?)?""").matchEntire(tetherVersion)
    ?.destructured?.let { (ma, mi, pa, pre) ->
        ma.toInt() * 1_000_000 + mi.toInt() * 10_000 + pa.toInt() * 100 +
            (if (tetherVersion.contains('-')) (pre.toIntOrNull() ?: 0).coerceAtMost(98) else 99)
    } ?: error("VERSION must look like 1.2.3 or 1.2.3-rc.1, not '$tetherVersion'")

android {
    namespace = "app.tether"
    compileSdk = 36

    defaultConfig {
        applicationId = "app.tether.android"
        minSdk = 26
        targetSdk = 36
        versionCode = tetherVersionCode
        versionName = tetherVersion
        // Your own self-hosted relay for the "Iran relay (test)" switch, kept out of the repository:
        // homecell.testRelayUrl=https://<ip>#sha256=<pin> in local.properties (docs/SELFHOST.md). Unset: no switch.
        val testRelayUrl = localProps.getProperty("homecell.testRelayUrl", "").trim()
        buildConfigField("String", "TEST_RELAY_URL", "\"" + testRelayUrl.replace("\\", "\\\\").replace("\"", "\\\"") + "\"")
    }
    buildFeatures { buildConfig = true }

    signingConfigs {
        localProps.getProperty("tether.signing.storeFile")?.let { store ->
            create("own") {
                storeFile = file(store)
                storePassword = localProps.getProperty("tether.signing.storePassword")
                keyAlias = localProps.getProperty("tether.signing.keyAlias")
                keyPassword = localProps.getProperty("tether.signing.keyPassword")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.findByName("own") ?: signingConfigs.getByName("debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging {
        resources.excludes += setOf("META-INF/versions/9/OSGI-INF/MANIFEST.MF", "META-INF/DEPENDENCIES")
    }
    testOptions {
        unitTests.isReturnDefaultValues = true
        unitTests.isIncludeAndroidResources = true   // the screen tests (Robolectric) read the app's resources
    }
    lint {
        abortOnError = false
        error += "NewApi"
    }
    sourceSets["test"].resources.srcDir("../../protocol")
}

kotlin { jvmToolchain(17) }

apply(from = rootProject.file("gradle/robolectric.gradle.kts"))   // screen tests on the JVM

dependencies {
    implementation(project(":helper"))
    implementation(project(":core")) { exclude(group = "org.json") } // protocol and codecs, shared with the Android client
    implementation("com.google.zxing:core:3.5.4")
    implementation("com.github.MuntashirAkon:libadb-android:3.1.1")
    implementation("org.conscrypt:conscrypt-android:2.10.0")
    implementation("org.bouncycastle:bcpkix-jdk15to18:1.87")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("io.getstream:stream-webrtc-android:1.3.8")
    testImplementation("junit:junit:4.13.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("org.json:json:20260814")
}
