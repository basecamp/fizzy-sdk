// Turns on dependency locking for every project of the build it is passed to,
// so `--write-locks` writes each project's resolved graph to gradle.lockfile.
// The Kotlin dependency audit (.github/workflows/security.yml) runs
//   ./gradlew --init-script ../scripts/gradle-lock-all.init.gradle.kts \
//     :fizzy-sdk:dependencies :fizzy-sdk-cio:dependencies --write-locks
// and scans the lockfiles it writes. The build itself keeps no lockfile.
allprojects {
    dependencyLocking { lockAllConfigurations() }
}
