# WebDAV validation

Tested the production WebDAV provider, SQLite library, Native player and original-file download over loopback on macOS 27.2.1. Apache 2.4.67 used its DAV filesystem module and strong ETags based on modification time and size. The isolated server held only generated audio and required no account credentials.

| Check | Observed result |
|---|---|
| Paths-only scan | Root check used one Depth 0 PROPFIND. Scanning the root and its one album directory used two Depth 1 PROPFINDs and no media GETs. |
| File names | Both tracks indexed and resolved with Chinese characters, spaces, plus signs and literal percent signs in their paths. The library root was configured without a trailing slash. |
| Budgeted tags | The NAS preset read a tagged FLAC with one 4,096-byte Range request. Searching for the embedded title found the updated track in SQLite. |
| Range Seek | The Native player opened a 16-second WAV at 11 seconds and rendered audible PCM in offline render mode. Apache returned HTTP 206 for the header block and the ranges around the target. |
| Original download | A 1,411,278-byte WAV arrived in three HTTP 206 responses. The finalized offline file matched the original byte for byte. |
| Failed rescan | With the WAV temporarily absent and a different child folder returning HTTP 403, the scan ended as failed. The original committed generation and the WAV's availability were preserved. |

The deterministic suite also rejects successful-looking multistatus responses containing a different origin, a descendant outside the requested depth, or an encoded path separator. The first two cases completed the scan before the fix.

## Basic authentication and local credentials

On the same Apache version, Basic authentication over loopback rejected a wrong password with HTTP 401 and accepted the correct password for Depth 0 PROPFIND (HTTP 207). The first WAV Range returned HTTP 206 with the correct password and HTTP 401 without credentials. The app did not create a source for the failed login.

The macOS data protection Keychain requires a provisioning profile that authorizes the app's Keychain access group. A signed build without the access group returned `errSecMissingEntitlement`. Xcode included the application identifier and the app-specific access group after the entitlement was added. The signed test host then returned `errSecInteractionNotAllowed`, so reopening the app with an existing Keychain credential could not be verified in that session.

On iOS, remote-source credentials are marked accessible after the first unlock and stay on the device so playback can fetch the next track in the background. On macOS, the credential is accessible while unlocked and stays on the device. Authenticated playback through iOS lock and unlock, real NAS and cloud-mounted WebDAV behavior, and iOS network permissions still require device validation.
