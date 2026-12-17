plugins {
    id("com.android.application")
    kotlin("android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.memolight.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "io.github.flyunique.memolight"
        minSdk = 29
        targetSdk = 35
        versionCode = 5
        versionName = "1.0.3"
    }

    sourceSets["test"].resources.apply {
        srcDir(rootProject.file("../Tests/Fixtures"))
        include("device-actions.csv")
    }
    buildFeatures.compose = true

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

// Keep the published 1.0.0 debug app and its private backup library separate.
androidComponents {
    onVariants(selector().withBuildType("debug")) {
        it.applicationId.set("com.memolight.android")
    }
}

kotlin {
    compilerOptions.jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
}

dependencies {
    implementation(project(":protocol"))
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.core:core:1.13.1")
    implementation("androidx.camera:camera-camera2:1.4.2")
    implementation("androidx.camera:camera-lifecycle:1.4.2")
    implementation("androidx.camera:camera-view:1.4.2")
    implementation("com.google.zxing:core:3.5.3")
    implementation("androidx.compose.material3:material3:1.3.2")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    testImplementation(kotlin("test-junit"))
}

val bundledAssets = layout.buildDirectory.dir("generated/memolightAssets")
val prepareBundledAssets by tasks.registering(Sync::class) {
    val docs = rootProject.file("../docs")
    into(bundledAssets)
    into("UserGuide") {
        from(docs) {
            include("user-guide.html", "user-guide.css", "guide-images/**")
            include("previews/macos-workspace.png", "previews/macos-library.jpg", "previews/macos-settings.png")
        }
    }
    into("Brand") {
        from(rootProject.file("../Apps/Assets.xcassets/MemolightLandscape.imageset/hero.jpg"))
    }
}
android.sourceSets["main"].assets.srcDir(bundledAssets)
tasks.named("preBuild") { dependsOn(prepareBundledAssets) }
