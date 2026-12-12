# Sonora Mobile

Native mobile clients for the Sonora project. Android uses Kotlin, Jetpack Compose and Media3; iOS uses SwiftUI and AVFoundation. The shared Rust library exposes Sonora's storage crate via UniFFI. See the root COPYING file for the GPL-3.0-or-later license.

Run the **Mobile builds** workflow in GitHub Actions to generate the ARM64 Android APK and unsigned ARM64 device IPA. Android's debug signature is generated automatically. The iOS IPA requires separate signing to install on a standard iPhone. No release credentials are needed to create these artifacts.

The server browser supports username/password authentication, song search, and native streaming for HTTPS Subsonic/OpenSubsonic servers (including Navidrome). It requests MP3 streams for compatibility and can retrieve server-supplied album artwork and synchronized or plain lyrics. By default, account credentials are kept in memory; optionally remember one account using Android Keystore-backed encryption or the iOS Keychain. Reconnection is explicit, and saved credentials can be removed without disconnecting the current session. A valid publicly trusted TLS certificate is required; plain HTTP and certificate-verification bypasses are not supported.

Local playback queues can be edited from the now-playing screen. Local track identities, shuffle order, repeat mode and the last playback position are restored in a paused state on launch. Server queues and signed stream URLs are deliberately not persisted.
