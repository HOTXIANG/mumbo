import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
}

val mumboVersionName: String =
    providers
        .gradleProperty("mumboVersionName")
        .orNull
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
        ?: "0.1.0"

val mumboVersionCode: Int =
    providers
        .gradleProperty("mumboVersionCode")
        .orNull
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
        ?.let { raw ->
            val parsed =
                raw.toIntOrNull()
                    ?: throw GradleException(
                        "Invalid -PmumboVersionCode '$raw': must be a positive integer.",
                    )
            if (parsed <= 0) {
                throw GradleException(
                    "Invalid -PmumboVersionCode '$raw': must be greater than 0.",
                )
            }
            parsed
        }
        ?: 1

val releaseKeystorePath = System.getenv("ANDROID_KEYSTORE_PATH")?.trim().orEmpty()
val releaseKeystorePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD").orEmpty()
val releaseKeyAlias = System.getenv("ANDROID_KEY_ALIAS")?.trim().orEmpty()
val releaseKeyPassword = System.getenv("ANDROID_KEY_PASSWORD").orEmpty()
val releaseKeystoreFile = if (releaseKeystorePath.isNotEmpty()) file(releaseKeystorePath) else null
val hasReleaseSigning =
    releaseKeystoreFile != null &&
        releaseKeystoreFile.isFile &&
        releaseKeystorePassword.isNotEmpty() &&
        releaseKeyAlias.isNotEmpty() &&
        releaseKeyPassword.isNotEmpty()

android {
    namespace = "com.mumbo.android"
    compileSdk = 36

    defaultConfig {
        applicationId = "io.github.mumboorg.mumbo.android"
        minSdk = 24
        targetSdk = 35
        versionCode = mumboVersionCode
        versionName = mumboVersionName
    }

    val releaseSigningConfig =
        if (hasReleaseSigning) {
            signingConfigs.create("release") {
                storeFile = releaseKeystoreFile
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        } else {
            null
        }

    buildTypes {
        release {
            if (releaseSigningConfig != null) {
                signingConfig = releaseSigningConfig
            }
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(project(":core-network"))
    implementation(project(":core-voice"))
    implementation(project(":feature-channels"))

    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)

    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.mochi.compose)
    debugImplementation(libs.androidx.compose.ui.tooling)

    testImplementation(libs.junit)
}
