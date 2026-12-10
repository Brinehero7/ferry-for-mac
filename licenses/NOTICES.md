# Ferry for Mac: third-party components

Ferry for Mac is not affiliated with CodeWeavers, Apple, Microsoft, Valve or the projects below.
Every component is used unmodified except Wine (patches in `patches/` of the Ferry for Mac source).
The complete corresponding source for this build is published with it; each original download is
listed here and in `scripts/fetch.sh`, with SHA-256 sums in `downloads/SHA256SUMS`.

| Component | Version | Licence | Text | Source |
|---|---|---|---|---|
| Wine (CodeWeavers' CrossOver source, with Ferry for Mac patches) | CrossOver 26.3 (Wine 11.0) | LGPL-2.1-or-later | wine/ | https://media.codeweavers.com/pub/crossover/source/crossover-sources-26.3.0.tar.gz |
| vkd3d (inside the Wine source) | as in CrossOver 26.3 | LGPL-2.1-or-later | vkd3d/ | as Wine |
| Mullion | 0.5 | LGPL-2.1-or-later; LLVM parts Apache-2.0 WITH LLVM-exception | mullion/ | https://github.com/dttdrv/mullion/releases/tag/v0.5 |
| DXMT | 0.80 | LGPL-2.1-or-later (earlier code MIT) | dxmt/ | https://github.com/3Shain/dxmt/releases/tag/v0.80 |
| DXVK-macOS | 1.10.3 (2023-05-07 repack) | zlib | dxvk/ | https://github.com/Gcenx/DXVK-macOS/releases/tag/v1.10.3-20230507-repack |
| MoltenVK | 1.4.2 | Apache-2.0 | moltenvk/ | https://github.com/KhronosGroup/MoltenVK/releases/tag/v1.4.2 |
| SDL2 | 2.32.10 | zlib | sdl2/ | https://github.com/libsdl-org/SDL/releases/tag/release-2.32.10 |
| FreeType | 2.14.3 | FreeType License (FTL), used under the FTL | freetype/ | https://download-mirror.savannah.gnu.org/releases/freetype/ |
| GMP | 6.3.0 | LGPL-3.0-or-later (or GPL-2.0-or-later) | gmp/ | https://ftp.gnu.org/gnu/gmp/ |
| Nettle | 3.10.2 | LGPL-3.0-or-later (or GPL-2.0-or-later) | nettle/ | https://ftp.gnu.org/gnu/nettle/ |
| GnuTLS | 3.8.13 | LGPL-2.1-or-later | gnutls/ | https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/ |
| GStreamer and plugins (official macOS build) | 1.28.8 | mostly LGPL-2.1-or-later; some plugins MIT or BSD (each plugin reports its own licence: `gst-inspect-1.0 <plugin>`) | wine/COPYING.LIB (LGPL-2.1) | https://gstreamer.freedesktop.org/data/pkg/osx/1.28.8/ |
| FFmpeg (inside GStreamer, as gst-libav) | as in GStreamer 1.28.8 | LGPL-2.1-or-later (built without GPL or non-free parts) | wine/COPYING.LIB | as GStreamer |
| Wine Gecko | 2.47.4 | see upstream | | https://dl.winehq.org/wine/wine-gecko/2.47.4/ |
| Wine Mono | 10.4.1 | see upstream | | https://dl.winehq.org/wine/wine-mono/10.4.1/ |

GStreamer's GPL plugins (x264, x265, a52dec, dtsdec) and the libraries only they use are removed from
this build; games decode AC-3 and DTS through FFmpeg's LGPL decoders instead.

Some GStreamer and FFmpeg codecs implement formats that are covered by patents in some countries
(GStreamer marks those plugins "restricted"). Whether you need a patent licence to use them depends on where
you live and what you do with them.
