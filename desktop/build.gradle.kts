import org.jetbrains.compose.desktop.application.dsl.TargetFormat
import org.jetbrains.compose.desktop.application.tasks.AbstractJPackageTask
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.compose")
}

kotlin.compilerOptions {
    jvmTarget.set(JvmTarget.JVM_17)
    freeCompilerArgs.add("-Xadd-modules=java.smartcardio")
}
java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

val os = System.getProperty("os.name")
val useWindowsDependencies = os.startsWith("Windows", ignoreCase = true) ||
    providers.gradleProperty("windowsRuntime").isPresent
val useLinuxDependencies = !useWindowsDependencies &&
    (os == "Linux" || providers.gradleProperty("ubuntuRuntime").isPresent)
val lockName = when {
    useWindowsDependencies -> "gradle-windows.lockfile"
    useLinuxDependencies -> "gradle-ubuntu.lockfile"
    else -> "gradle.lockfile"
}
dependencyLocking {
    lockFile.set(layout.projectDirectory.file(lockName))
}

dependencies {
    implementation(project(":protocol"))
    implementation(when {
        useWindowsDependencies -> compose.desktop.windows_x64
        useLinuxDependencies -> compose.desktop.linux_x64
        else -> compose.desktop.currentOs
    })
    implementation(compose.material3)
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.8.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-swing:1.10.2")
    implementation("org.jmdns:jmdns:3.6.3")
    implementation("org.bouncycastle:bcpkix-jdk18on:1.87")
    implementation("org.xerial:sqlite-jdbc:3.54.1.0")
    implementation("net.java.dev.jna:jna-platform:5.17.0")
    implementation("com.google.zxing:core:3.5.3")
    testImplementation(kotlin("test-junit"))
}

val prepareAssets by tasks.registering(Sync::class) {
    into(layout.buildDirectory.dir("generated/assets"))
    into("UserGuide") {
        from(rootProject.file("../docs")) { include("user-guide.html", "user-guide.css", "guide-images/**", "previews/**") }
    }
    into("Brand") {
        from(rootProject.file("../harmonyos/AppScope/resources/base/media/app_icon.png"))
    }
    into("Web") {
        from(rootProject.file("../Sources/BackupLAN/Web/index.html"))
    }
}

sourceSets.main {
    resources.srcDir(prepareAssets)
}

compose.desktop {
    application {
        mainClass = "com.memolight.desktop.MainKt"
        nativeDistributions {
            packageName = "Memolight"
            packageVersion = if (useWindowsDependencies) "1.0.2" else "1.0.0"
            // JDK 21 writes this value into two WiX fields using code page 1252.
            description = if (useWindowsDependencies) "Memolight Photo Backup" else "光影拾记照片备份"
            appResourcesRootDir.set(layout.buildDirectory.dir("nativeResources"))
            vendor = "Memolight"
            targetFormats(TargetFormat.Msi, TargetFormat.Deb)
            modules("java.smartcardio", "java.sql", "jdk.crypto.ec", "jdk.zipfs", "jdk.unsupported")
            linux {
                packageName = "memolight"
                debMaintainer = "Memolight"
                menuGroup = "Graphics"
                appCategory = "Graphics"
                shortcut = true
                iconFile.set(rootProject.file("../harmonyos/AppScope/resources/base/media/app_icon.png"))
            }
            windows {
                shortcut = true
                menu = true
                perUserInstall = true
                // Keep binaries out of LocalAppData/Memolight (user data). JDK 21's
                // per-user MSI omits removal entries for nested install roots (ICE64).
                installationPath = "MemolightApp"
                upgradeUuid = "93197bd2-b6d5-4cf8-a4ef-5401e4029531"
            }
        }
    }
}

tasks.withType<AbstractJPackageTask>().configureEach {
    if (targetFormat == TargetFormat.Deb) {
        freeArgs.addAll("--linux-package-deps", "heif-thumbnailer,libheif-plugin-libde265")
    }
}

// Builds the Windows classpath on any development host for clean-machine validation.
tasks.register<Sync>("stagePortableWindows") {
    doFirst { check(useWindowsDependencies) { "Run with -PwindowsRuntime to select Windows x64 artifacts." } }
    from(tasks.jar)
    from(configurations.runtimeClasspath)
    into(layout.buildDirectory.dir("portable/windows-x64/app"))
}
