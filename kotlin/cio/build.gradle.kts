import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// com.basecamp:fizzy-sdk-cio: fizzy-sdk plus Ktor's CIO engine, for a JVM
// application with no engine of its own. It carries no code. Ktor finds CIO by
// its service entry, so `FizzyClient { accessToken(...) }` works as it did
// when the SDK bundled the engine. An app that brings its own engine (Android's
// OkHttp) depends on fizzy-sdk alone.
plugins {
    alias(libs.plugins.kotlin.multiplatform)
    `maven-publish`
}

// One version for both artifacts, read from the SDK's build file, which is the
// file make bump writes and the release workflow checks against the tag.
evaluationDependsOn(":fizzy-sdk")
group = "com.basecamp"
version = project(":fizzy-sdk").version

kotlin {
    jvm {
        // The same bytecode target as fizzy-sdk (see sdk/build.gradle.kts).
        compilerOptions {
            jvmTarget.set(JvmTarget.JVM_17)
        }
    }

    sourceSets {
        commonMain.dependencies {
            api(project(":fizzy-sdk"))
        }
        jvmMain.dependencies {
            // api: a caller tuning the engine writes `engine = CIO.create { ... }`.
            api(libs.ktor.client.cio)
        }
        jvmTest.dependencies {
            implementation(kotlin("test"))
            implementation(libs.junit.jupiter)
            implementation(libs.kotlinx.coroutines.core)
        }
    }
}

tasks.withType<Test> {
    useJUnitPlatform()
}

tasks.withType<JavaCompile>().configureEach {
    options.release.set(17)
}

publishing {
    repositories {
        maven {
            name = "GitHubPackages"
            url = uri("https://maven.pkg.github.com/basecamp/fizzy-sdk")
            credentials {
                username = System.getenv("GITHUB_USER") ?: "x-access-token"
                password = System.getenv("GITHUB_ACCESS_TOKEN") ?: ""
            }
        }
    }
}
