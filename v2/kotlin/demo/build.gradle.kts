plugins {
    id("com.android.application") version "9.6.0"
}

android {
    namespace = "io.github.christopherkarani.wax.demo"
    compileSdk = 36

    defaultConfig {
        applicationId = "io.github.christopherkarani.wax.demo"
        minSdk = 26
        targetSdk = 36
        versionCode = 1
        versionName = "2.0.0-alpha.1"
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            // Good enough to try it, and not for a store.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

dependencies {
    // From `../android.sh`.
    implementation(files("../build/wax.aar"))
}
