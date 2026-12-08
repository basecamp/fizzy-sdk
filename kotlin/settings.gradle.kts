rootProject.name = "fizzy-sdk-kotlin"

dependencyResolutionManagement {
    repositories {
        mavenCentral()
    }
}

include(":fizzy-sdk")
project(":fizzy-sdk").projectDir = file("sdk")
// The CIO engine, published apart from the SDK so an app that brings its own
// engine (Android's OkHttp) does not get a second one.
include(":fizzy-sdk-cio")
project(":fizzy-sdk-cio").projectDir = file("cio")
include(":generator")
include(":conformance")
