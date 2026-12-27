plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

android {
    namespace = "com.example.carwithin"
    compileSdk {
        version = release(37)
    }

    sourceSets.getByName("main").assets.directories.add("../../LICENSES/NavigationJPEG")
    ndkVersion = "28.2.13676358"
    externalNativeBuild {
        cmake {
            path = file("../../ThirdParty/NavigationJPEG/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    defaultConfig {
        applicationId = "com.luojuly.carwithin"
        minSdk = 26
        targetSdk = 36
        versionCode = 15
        versionName = "1.3.1"
        val commit = (providers.environmentVariable("GITHUB_SHA").orNull ?: runCatching {
            providers.exec {
                workingDir(rootProject.projectDir)
                commandLine("git", "rev-parse", "HEAD")
                isIgnoreExitValue = true
            }.standardOutput.asText.get().trim()
        }.getOrNull())?.takeIf { it.matches(Regex("[0-9a-fA-F]{7,64}")) }?.take(7) ?: "local"
        buildConfigField("String", "GIT_COMMIT", "\"$commit\"")

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
        }
    }
    packaging {
        // DL telemetry uses Bouncy Castle secp256k1 ECDH, not the Picnic signature implementation.
        resources.excludes += "org/bouncycastle/pqc/crypto/picnic/*.bin.properties"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
}

tasks.withType<Test>().configureEach {
    systemProperty("user.language", "zh")
    systemProperty("user.country", "CN")
}

dependencies {
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.compose.material3)
    implementation("androidx.compose.animation:animation")
    implementation("androidx.compose.material:material-icons-core:1.7.8")
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation("org.bouncycastle:bcprov-jdk18on:1.79")
    implementation("com.google.zxing:core:3.5.3")
    testImplementation(libs.junit)
    testImplementation("org.json:json:20240303") // Use real JSON parsing in JVM protocol tests.
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation(libs.androidx.compose.ui.test.junit4)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(libs.androidx.junit)
    debugImplementation(libs.androidx.compose.ui.test.manifest)
    debugImplementation(libs.androidx.compose.ui.tooling)
}
