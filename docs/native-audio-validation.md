# Native decode samples

All reference fixtures contain generated PCM. The sample integer at frame `i` uses the phase `(i / 128) % 127 - 63` with integer division. The first channel multiplies the phase by 42, and the second channel multiplies it by −31. For 24-bit samples, multiply the level by 256 and add the phase before storing it as signed little-endian PCM.

| Fixture | Encoder and input | Expected frames in the decoded timeline |
|---|---|---:|
| `reference-44100-1-16.flac` | FFmpeg FLAC, 44.1 kHz mono, 16-bit, 1,409 source frames | 1,409 |
| `reference-192000-2-24.m4a` | FFmpeg ALAC, 192 kHz stereo, 24-bit, 96,017 source frames | 96,017 |
| `reference-96000-2-24.wav` | FFmpeg pcm_s24le, 96 kHz stereo, 913 source frames | 913 |
| `reference-44100-1-16.aiff` | FFmpeg pcm_s16be, 44.1 kHz mono, 257 source frames | 257 |
| `reference-48000-1-16.m4a` | FFmpeg AAC at 96 kbps, movie timescale 48,000, 26,483 source frames | 26,483 |
| `reference-48000-1-16.aac` | FFmpeg ADTS AAC at 96 kbps, 26,483 source frames | 27 × 1,024 |
| `reference-48000-1-16.mp3` | FFmpeg libmp3lame at VBR quality 4, 26,483 source frames | 24 × 1,152 on the tested macOS AudioToolbox |
| `reference-lame.mp3` | Standalone LAME with `-r --bitwidth 16 -s 48 -m m -V 4`, 26,483 source frames | 26,483 |
| `sequential-tone.mp3` | FFmpeg libmp3lame at CBR 32 kbps, 440 Hz mono sine at 48 kHz for 1.25 seconds, Xing and ID3v2 disabled | 54 × 1,152 |

The tested AudioToolbox exposed packet timing for M4A AAC and the standalone LAME file. It exposed the full packet timeline for ADTS and for the FFmpeg Xing sample with a Lavc encoder string. The app displays **Gapless timing unavailable** when it cannot establish the trim from the decoder. FFmpeg and LAME only generate the fixtures.

The macOS non-UI target exercises exact lossless PCM, both sample-rate conversion directions across 44.1 and 48 kHz, rejection of a truncated container, manual rendering of a track seam, and generation replacement. Real output routes and their interruption behavior require device validation.
