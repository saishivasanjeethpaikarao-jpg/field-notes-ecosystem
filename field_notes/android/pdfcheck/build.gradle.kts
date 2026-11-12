plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}
android {
    useLibrary("android.test.runner")
    useLibrary("android.test.base")
    useLibrary("android.test.mock")
    namespace = "ai.arena.fieldnotes.pdfcheck"
    compileSdk = 36
    defaultConfig {
        applicationId = "ai.arena.fieldnotes.pdfcheck"
        minSdk = 24
        targetSdk = 35
        testInstrumentationRunner = "android.test.InstrumentationTestRunner"
    }
    sourceSets.getByName("main") {
        java.srcDir("../app/src/main/kotlin/ai/arena/fieldnotes/pdf")
        assets.srcDir("../../assets")
        res.srcDir("../app/src/main/res")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }
