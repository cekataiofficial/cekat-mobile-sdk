pluginManagement {
    plugins {
        id("com.android.library") version providers.gradleProperty("cekatAndroidGradlePluginVersion").orElse("8.8.2").get()
        id("org.jetbrains.kotlin.android") version providers.gradleProperty("cekatKotlinVersion").orElse("2.1.10").get()
        // 0.34.0 is the newest release that supports Gradle 8.10 and AGP 8.8; 0.35+ need Gradle 8.13/9.
        id("com.vanniktech.maven.publish") version "0.34.0"
    }
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "cekat-mobile-sdk-android"
include(":cekat-mobile")
