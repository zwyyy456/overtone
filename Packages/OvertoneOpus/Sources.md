# Xiph sources

This package builds the portable floating-point sources from libopus 1.6.1, the framing sources from libogg 1.3.6, and the file decoder from opusfile 0.12. The upstream source lists are `opus_sources.mk`, `celt_sources.mk`, `silk_sources.mk`, and `Makefile.am` in the respective release archives. The Ogg type header uses fixed-width integer types on Apple platforms. Overtone networking uses the app's byte source callbacks.

The application bundles the upstream license notices from `overtone/Acknowledgements`.

- [libopus and opusfile releases](https://opus-codec.org/downloads/)
- [libogg releases](https://xiph.org/downloads/)
