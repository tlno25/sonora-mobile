# Sonora Mobile

Native mobile clients for the Sonora project. Android uses Kotlin, Jetpack Compose and Media3; iOS uses SwiftUI and AVFoundation. The shared Rust library exposes Sonora's storage crate via UniFFI. See the root COPYING file for the GPL-3.0-or-later license.

Run the **Mobile builds** workflow in GitHub Actions to generate the ARM64 Android APK and unsigned ARM64 device IPA. Android's debug signature is generated automatically. The iOS IPA requires separate signing to install on a standard iPhone. No release credentials are needed to create these artifacts.
