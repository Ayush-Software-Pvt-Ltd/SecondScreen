plugins {
    id("com.android.application")
}

val appVersion = rootProject.file("../VERSION").readText().trim()
// 1.2.3 -> 10203, so every release installs over the previous one.
val appVersionCode = appVersion.split(".").map { it.toInt() }.let { (major, minor, patch) -> major * 10_000 + minor * 100 + patch }

android {
    namespace = "app.secondscreen.android"
    compileSdk = 37

    defaultConfig {
        applicationId = "app.secondscreen.android"
        minSdk = 29
        targetSdk = 37
        versionCode = appVersionCode
        versionName = appVersion
    }

    signingConfigs {
        // A locally generated release key (see scripts/build-android.sh). Kept outside the repository.
        val keystore = file(System.getenv("SECONDSCREEN_KEYSTORE") ?: "${System.getProperty("user.home")}/.secondscreen-signing/android-release.jks")
        if (keystore.exists()) {
            create("release") {
                storeFile = keystore
                storePassword = System.getenv("SECONDSCREEN_KEYSTORE_PASSWORD")
                    ?: file("${System.getProperty("user.home")}/.secondscreen-signing/android-keystore-password").takeIf { it.exists() }?.readText()?.trim()
                keyAlias = "secondscreen"
                keyPassword = storePassword
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    lint {
        abortOnError = true
        warningsAsErrors = false
        checkReleaseBuilds = true
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
    // Android's org.json is a stub in local unit tests; use the real implementation there.
    testImplementation("org.json:json:20260814")
}
