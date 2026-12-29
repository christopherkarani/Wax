import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.dsl.KotlinVersion

plugins {
    kotlin("jvm") version "2.5.0"
}

group = "io.github.christopherkarani"
version = "2.0.0-alpha.1"

repositories {
    mavenCentral()
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}

java {
    sourceCompatibility = JavaVersion.VERSION_11
    targetCompatibility = JavaVersion.VERSION_11
    withSourcesJar()
}

kotlin {
    // Nothing newer than the compiler that somebody may use this with.
    coreLibrariesVersion = "2.3.0"
    compilerOptions {
        jvmTarget = JvmTarget.JVM_11
        // Whoever uses the library needs a compiler of the version before this one, or a newer one.
        languageVersion = KotlinVersion.KOTLIN_2_3
        apiVersion = KotlinVersion.KOTLIN_2_3
        allWarningsAsErrors = true
        freeCompilerArgs.add("-Xjdk-release=11")
    }
}

tasks.test {
    // Otherwise Java cannot name every file on some computers.
    environment("LC_ALL", "C.UTF-8")
    // The library for this computer, from `cargo build --release --package wax-jni`.
    systemProperty("java.library.path", file("../target/release"))
    inputs.files(fileTree("../target/release") { include("*wax_jni.*") })
    testLogging.exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
}

/** What an Android app needs. `android.sh` makes the libraries for it. */
val aar by tasks.registering(Zip::class) {
    archiveFileName = "wax.aar"
    destinationDirectory = layout.buildDirectory
    from("src/android")
    from(tasks.jar) { rename { "classes.jar" } }
    from(layout.buildDirectory.dir("jni")) { into("jni") }
    from("../../LICENSE", layout.buildDirectory.file("LICENSE-THIRD-PARTY.txt"))
}

/** Everything that the tests are made of, to run them on a phone. */
val testJars by tasks.registering(Sync::class) {
    from(tasks.jar, tasks.named<Jar>("testJar"), configurations.testRuntimeClasspath)
    into(layout.buildDirectory.dir("test-jars"))
}

tasks.register<Jar>("testJar") {
    from(sourceSets.test.get().output)
    archiveClassifier = "tests"
}
