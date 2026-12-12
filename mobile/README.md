# Sonora Mobile

Native mobile clients for the Sonora project. Android uses Kotlin, Jetpack Compose and Media3; iOS uses SwiftUI and AVFoundation. The shared Rust library exposes Sonora's storage crate via UniFFI. See the root COPYING file for the GPL-3.0-or-later license.

Run the **Mobile builds** workflow in GitHub Actions to generate the ARM64 Android APK and unsigned ARM64 device IPA. Android's debug signature is generated automatically. The iOS IPA requires separate signing to install on a standard iPhone. No release credentials are needed to create these artifacts.

The server browser supports username/password authentication, song search, and native streaming for HTTPS Subsonic/OpenSubsonic servers (including Navidrome). It requests MP3 streams for compatibility and can retrieve server-supplied album artwork and synchronized or plain lyrics. By default, account credentials are kept in memory; optionally remember one account using Android Keystore-backed encryption or the iOS Keychain. Reconnection is explicit, and saved credentials can be removed without disconnecting the current session. A valid publicly trusted TLS certificate is required; plain HTTP and certificate-verification bypasses are not supported.

Local playback queues can be edited from the now-playing screen. Local track identities, shuffle order, repeat mode and the last playback position are restored in a paused state on launch. Server queues and signed stream URLs are deliberately not persisted.

The local library supports multi-file import, album and artist browsing, favorites, and playlist editing. Album views use the album-artist, disc and track tags where available. The optional **Find lyrics online** action queries LRCLIB only after confirmation; it sends the displayed track title, artist, album and duration, not credentials, audio, or file paths.

The music server picker also supports Jellyfin (username/password; MP3 stream, artwork and server lyrics) and Plex (a user-provided access token; music library search, direct audio streams and artwork). All server connections require HTTPS with a publicly trusted certificate. The native player uses session-only authenticated media URLs; do not share or log them. Plex does not perform cloud/PIN sign-in or codec transcoding in this client, and not every server codec can be played natively.

The mobile clients do not implement the full desktop provider catalogue, desktop audio effects, or every server-side playlist and playback reporting feature. The unsigned IPA and debug APK are development artifacts, not store releases.

Imported copies can be deleted without touching the source document. Stop playback and clear or edit the queue before deleting a queued song. Playlists can be renamed and their songs reordered. The workflow exercises the Rust core and a native playback smoke test on each platform (Android x86_64 emulator test package and iOS simulator). The Android artifact remains ARM64; the emulator-only package is not distributed. The smoke tests use generated PCM audio and exercise paused queue restoration, playback, seek checkpoints and queue clearing.
