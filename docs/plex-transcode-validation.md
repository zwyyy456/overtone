# Plex HTTP MP3 server validation

Tested Plex Media Server 1.43.3.10896-cb3ebc72d from the official Linux ARM64 Docker image on macOS 27.2.1. The server used a disposable, unclaimed library with no published network ports. It needed outbound access to Plex to obtain its MP3 encoder on first use. Requests used the server's default API version.

The test track was a 24-second, 44.1 kHz mono FLAC generated with FFmpeg 8.0.1. It concatenated three 8-second sine waves at 440, 880, and 1320 Hz. A second 1,200-second synthetic tone was used to test cancellation.

## Request sequence

1. Call `GET /music/:/transcode/universal/decision` for `path=/library/metadata/<ratingKey>` and the requested `offset` in seconds. Send `protocol=http`, `directPlay=0`, `directStream=0`, `directStreamAudio=0`, and `musicBitrate=128`.
2. Send the Generic client profile and the `X-Plex-Client-Profile-Extra` header with `add-transcode-target(type=musicProfile&context=streaming&protocol=http&container=mp3&audioCodec=mp3&replace=true)`.
3. Call `GET /music/:/transcode/universal/start.mp3` with the same arguments and profile. Set both the `session` query parameter and `X-Plex-Session-Identifier` header to the same UUID across decision and start. Generate a fresh UUID for each new offset. Starting a nonzero offset without the matching decision returned HTTP 400.
4. To stop a started stream, cancel its HTTP request and call `GET /music/:/transcode/universal/stop?session=<uuid>` with the matching session header. The server returned 200 and removed the incomplete session after a cancelled transfer. A stop request for a decision without a started stream returned 404.

## Observations

| Request | Response | Decoded first second |
|---|---|---:|
| Original Range `0–4095` | HTTP 206, `audio/flac`, strong ETag, a 4,096-byte body and a 316,017-byte total | — |
| MP3 offset 0 s | HTTP 200, chunked `audio/mpeg`, mono MP3 at 44.1 kHz | 440 Hz |
| MP3 offset 9 s | HTTP 200, chunked `audio/mpeg`, mono MP3 at 44.1 kHz | 880 Hz |
| MP3 offset 22 s | HTTP 200, chunked `audio/mpeg`, mono MP3 at 44.1 kHz | 1320 Hz |

The measured average bitrate was roughly 32 kbps for these simple signals despite the 128 kbps request. Tone checks confirm the correct region of the source for each offset. Sample-level seek accuracy, other PMS versions, and authenticated remote playback still require verification.

## Application integration

**Prefer MP3 Transcoding** in a Plex source's options selects the verified path on servers that report version 1.43.3.10896 or later and accept the MP3 decision. The default is Direct Play. Playback falls back to the original when PMS cannot provide an MP3 stream. Offline downloads still request the original file.

An integration run used the production Plex session code and Native player against the disposable PMS over the Mac's loopback interface. Manual rendering on macOS recovered the expected tone within 10 Hz at each offset. PMS logged successful stop requests for the replaced sessions. A rejected decision fell back to the original FLAC via HTTP Range and rendered the 880 Hz region at offset 9. This run used an unclaimed test library. It did not exercise account authorization or an iOS device.
