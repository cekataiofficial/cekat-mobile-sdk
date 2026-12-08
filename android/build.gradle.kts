import com.vanniktech.maven.publish.MavenPublishBaseExtension

// Standalone build of the Android core. Publishing lives here, not in cekat-mobile/build.gradle.kts,
// so framework hosts that include cekat-mobile from source do not need the publishing plugin.
plugins {
    id("com.android.library") apply false
    id("com.vanniktech.maven.publish") apply false
}

// Coordinates are ai.cekat:cekat-mobile:<version>, from the module's group, name and version.
// POM and Maven Central settings come from gradle.properties.
project(":cekat-mobile") {
    apply(plugin = "com.vanniktech.maven.publish")
    // Maven Central requires signatures. Sign whenever the release key is present, so that
    // publishToMavenLocal still works in CI and on machines without the key.
    if (providers.gradleProperty("signingInMemoryKey").isPresent) {
        extensions.configure<MavenPublishBaseExtension> { signAllPublications() }
    }
}
