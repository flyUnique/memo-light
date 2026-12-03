pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
    plugins {
        id("com.android.application") version "8.7.2"
        kotlin("android") version "2.1.21"
        kotlin("jvm") version "2.1.21"
        id("org.jetbrains.kotlin.plugin.compose") version "2.1.21"
        id("org.jetbrains.compose") version "1.8.2"
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "Memolight"
include(":protocol")
if (providers.gradleProperty("desktopOnly").isPresent) {
    include(":desktop")
    project(":desktop").projectDir = file("../desktop")
} else if (providers.gradleProperty("windowsOnly").isPresent) {
    include(":windows")
    project(":windows").projectDir = file("../desktop")
} else if (!providers.gradleProperty("protocolOnly").isPresent) {
    include(":app")
}
