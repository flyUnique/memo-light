// The Kotlin Android target needs AGP in its classloader. JVM-only builds need neither AGP nor an SDK.
buildscript {
    if (findProject(":app") != null) {
        repositories {
            google()
            mavenCentral()
        }
        dependencies { classpath("com.android.tools.build:gradle:8.7.2") }
    }
}

plugins {
    kotlin("jvm") apply false
}

subprojects {
    dependencyLocking {
        lockAllConfigurations()
    }
}
