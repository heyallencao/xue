// xue Android skeleton (stage B). Single Gradle module; see docs/architecture/android-skeleton.md
// for the module dependency and platform capability mapping.
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "xue"
include(":app")
