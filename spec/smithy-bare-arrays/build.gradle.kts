plugins {
    java
    `maven-publish`
}

group = "com.basecamp"
version = "1.0.0"

java {
    // 17, as basecamp-sdk moved to: CI pins temurin-17, and JUnit 6 (already
    // the test dependency here) is JVM-17-only, so at 11 the tests could not
    // resolve and never ran.
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

// javac takes its source encoding from the platform default charset, which is
// US-ASCII where the locale is not UTF-8 (a non-interactive ssh shell, a bare
// container). The sources carry em-dashes; pin the encoding so a non-ASCII
// literal can't ship mangled.
tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
}

repositories {
    mavenCentral()
}

dependencies {
    implementation("software.amazon.smithy:smithy-openapi:1.68.0")
    testImplementation("org.junit.jupiter:junit-jupiter:6.0.3")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.test {
    useJUnitPlatform()
}

publishing {
    publications {
        create<MavenPublication>("maven") {
            from(components["java"])
        }
    }
}
