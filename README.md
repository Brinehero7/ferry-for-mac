# Ferry for Mac

A Mac app for running Windows games, built only from open-source parts: CodeWeavers' published Wine source (the engine inside CrossOver 26.3, Wine 11.0), [Mullion](https://github.com/dttdrv/mullion) for DirectX 12 on Metal, and the other open translation layers. Ferry for Mac is the public build of Ferry: it ships no Apple or CodeWeavers binaries (no D3DMetal, nothing taken from CrossOver.app) and keeps its own bottles, logs and caches (`~/Library/Application Support/Ferry for Mac`). Not affiliated with CodeWeavers, Apple or the Mullion project.

## What's inside `engine/`
| Part | Version | Job |
|---|---|---|
| Wine (CodeWeavers 26.3 tree) | 11.0, WoW64 | Runs Windows programs, 64- and 32-bit |
| DXMT | 0.80 | DirectX 10/11 → Metal |
| DXVK-macOS | 1.10.3 | DirectX 10/11 → Vulkan (with Wine's dxgi, as in CrossOver) |
| vkd3d | (in Wine) | DirectX 12 → Vulkan |
| MoltenVK | 1.4.2 | Vulkan → Metal |
| WineD3D | (in Wine) | DirectX 1–9 (10/11 up to feature level 10_1) → OpenGL, or → Vulkan as a second route (feature level 9_3) |
| Wine Mono / Gecko | 10.4.1 / 2.47.4 | .NET / web views |
| GStreamer + FFmpeg | 1.28.8 | Video and cutscenes |
| gnutls, freetype, SDL2 | built here | TLS for launchers, fonts, controllers |
| Mullion | 0.5 | DirectX 10/11/12 → Metal ([dttdrv/mullion](https://github.com/dttdrv/mullion), a DXMT fork; pre-release). The main route for DirectX 12 games; engine/variants/mullion |

## How a launch works
1. Ferry reads the game's executable to see which DirectX it uses, and its engine (Unreal, Unity, Source).
2. It plans a **route** of layers, e.g. Unreal DX12 game: `Mullion → DXMT -dx11 → DXVK -dx11 → vkd3d → WineD3D -dx11`; DX11 game: `DXMT → Mullion → DXVK → WineD3D`; DX9 game: `WineD3D → WineD3D Vulkan`.
3. If the game closes within 30 s, it reads the log and moves to the next stop by itself. A missing runtime (e.g. `MSVCP140.dll`) stops the route and offers a one-click winetricks fix instead.
4. The stop that keeps the game up is remembered per game.
5. Kernel anti-cheat (Vanguard, BattlEye/EAC kernel drivers, Ricochet…) is detected before launch and explained; it can't run on a Mac.
6. Games see an AMD Radeon RX 6800 XT instead of an Apple GPU (WineD3D registry, which Wine's dxgi reports to DXVK and vkd3d, plus a dxmt.conf for DXMT's own dxgi). That stops most "unsupported GPU/driver" refusals.

## Using the whole machine
Ferry asks Metal what the GPU offers at launch (`GPUCaps` in `Layers.swift`) and switches on what a layer can actually use.

| Hardware | What happens |
|---|---|
| CPU cores | All visible to Windows programs; macOS schedules them. Game Mode and MSync are on |
| AVX, AVX2, FMA, BMI2 | Rosetta hides them unless asked, so every launch sets `ROSETTA_ADVERTISE_AVX=1` |
| GPU cores | Metal schedules all of them; there is nothing to turn on |
| Ray-tracing units | Mullion reports DirectX 12 ray tracing (tier 1.1) on its own; `MULLION_D3D12_RAYTRACING=0` turns it off for a game that breaks with it. vkd3d hard-codes `RaytracingTier` to not supported (`device.c`), and MoltenVK has no ray-tracing extension |
| MetalFX | Mullion can map DLSS to MetalFX (`MULLION_ENABLE_NVEXT=1`), but that needs a game to see an NVIDIA card, which Ferry for Mac's AMD identity rules out, so it stays off |
| Video decode | Hardware decoder already ranks above software (`vtdec_hw` 257, `avdec_h264` 256) |
| GPU memory | New bottles report Metal's recommended working set, capped at 32 GB |
| Shader caches | Already persistent: DXVK's in the bottle, DXMT's in the macOS user cache |

The Neural Engine has no route from DirectX, so no game can reach it.

## Why each layer has its own engine copy
Wine looks in its own `lib/wine` before `WINEDLLPATH` (`set_dll_path` in `dlls/ntdll/unix/loader.c`), so a layer's DLLs can't be slotted in by path. `build-wine.sh` makes `engine/variants/dxmt`, `engine/variants/dxvk` and `engine/variants/mullion`: APFS clones of `bin/` and `lib/wine/` with the layer's DLLs written over Wine's, and `lib64`/`share` linked back. Clones share disk blocks.

A layer DLL Wine doesn't have (DXMT's `winemetal.dll`) also needs a placeholder copy in the bottle's `system32`/`syswow64`: Wine loads a built-in DLL only when one sits there (`find_builtin_without_file` in `dlls/ntdll/loader.c`). The launcher writes those before each run, only for DLLs the layer overrides to built-in, and never replaces a file.

## Engine traps (each one hung or crashed every game)
| Trap | Effect | Fix |
|---|---|---|
| Wine dlopens `libvulkan.1.dylib`; MoltenVK ships as `libMoltenVK.dylib` | the long dlerror overflows Wine's debug buffer, `abort()` → "Exception frame is not in stack limits": bottle setup spins forever in `rundll32 setupapi PreInstall`, every game dies on every layer | `lib64/libvulkan.1.dylib → libMoltenVK.dylib` (MoltenVK exports the full Vulkan API); `build-wine.sh` fails without it |
| A setup step can outlive whatever was timing it (parent stopped, or a program started with no deadline) | `rundll32 setupapi PreInstall` spun for 25 hours at up to a full core each, with the wineserver still up, after the run that started it was gone | `killBottle` follows `wineserver -k` with SIGKILL for that bottle's leftovers, and the app ends any setup step past 900 CPU-seconds in a Ferry bottle, checking every 60 s. Bottles are told apart by the exact `WINEPREFIX` the kernel holds for each process (`WineProcesses.swift`) |
| Shell tests pass anyway | macOS SIP strips `DYLD_*` through `sh`/`nohup`, Ferry's `Process` keeps them | test through Ferry's own code (the bench), not a shell |
| CodeWeavers' wined3d picks Vulkan on macOS (`directx.c`, CW HACK 18311) | D3D11 feature level 9_3 on Khronos MoltenVK; DX10/11 games refuse | the WineD3D layer sets `WINE_D3D_CONFIG=renderer=gl` (10_1) |
| `system.reg` reaches disk only when the wineserver flushes | "wineboot failed" on a good bottle | check after `wineserver -w` |
| GStreamer builds its plugin registry inside the first process that touches media, loading every plugin once (243 s cold under Rosetta for all 257, plus a Python start that logs `No module named 'gi'`) | Steam's web helpers blocked on it, so its window froze and was killed and restarted three times before first paint (+311 s). It looked like a GPU fault and wasn't | `scripts/trim-gstreamer.sh` drops the 84 plugins Wine can't use (342 → 74 MB; every demuxer, parser and decoder stays), and `Engine.prepareMedia` builds one registry per engine copy (`~/Library/Caches/Ferry`) at app start and before each launch: 0.6 s once built, and Wine never rewrites it. Decoding measured unchanged: H.264/AAC, VP9/Opus, WMV, MPEG-4/MP3 through Media Foundation |
| Chromium's GPU process draws into a window its browser process owns, and on macOS nothing reaches another process's window: `update_visible_region` in `win32u/dce.c` gives it no surface, and DXMT refuses with `CreateSwapChain: cross-process swapchain not supported yet` | Steam's window stayed black on the GPU path and on the software path (`-cef-disable-gpu`). Any launcher built on CEF or Electron has the same shape | `patches/chromium-in-process-gpu.patch`: `CreateProcessInternalW` adds `--in-process-gpu` to a Chromium browser process (its exe sits beside `libcef.dll` or `v8_context_snapshot.bin`, and it has no `--type=`). The window is then local, and Steam's UI draws on the GPU through DXMT |
| Retina mode and DPI set apart (an imported CrossOver bottle kept its 192 DPI while Ferry reset `RetinaMode` to `n`) | Wine halves the desktop for programs that aren't DPI-aware: on a 1728×1117-point screen Teardown saw 864×559 | the bottle defaults write `RetinaMode` and `LogPixels` together (y + 192, n + 96; `Control Panel\Desktop` is what `win32u/sysparams.c` reads), import keeps CrossOver's Retina choice, and a launch re-applies the defaults whenever the bottle's last applied set differs. Retina, DPI and the GPU identity are in the session key, so changing them restarts a running bottle at the next Play |
| Retina on, but the game isn't DPI-aware | Wine hands it a scaled desktop (1728×1117 on a 3456×2234 screen), so "High" changed nothing for Teardown | with Retina on, the launch marks only the game's own exe `HIGHDPIAWARE` (`AppCompatFlags\Layers`, read per process by `win32u/sysparams.c`); Steam and launchers stay as they are. Each Ferry .reg import is cached in `ferry/<name>.reg` and repeated only when it changes |
| An old Ferry window kept running after a rebuild | fixes looked like they "did nothing" | the app notices its binary was replaced (inode or time) and shows a Relaunch bar |
| macOS offers OpenGL 3.2+ only as forward-compatible core contexts (`winemac.drv/opengl.c`) | a game asking for core 3.3 without that bit gets nothing: Teardown "Failed to create OpenGL context with version 3.3" on every layer | `patches/gl-forward-compatible-default.patch` makes CodeWeavers' CW Hack 24834 add the bit unless `CX_FWD_COMPAT_GL_CTX=0`, so it holds whatever starts the program (Ferry also sets it to 1). It only changes requests that would have failed; compatibility profiles still can't work. Proved with a 4 KB probe making Teardown's exact request (`{0x2091,3,0x2092,3,0}`): old driver error 0x2095, new driver "4.1 Metal" on DXMT, DXVK and WineD3D. winemac.so is a macOS-side library, so it rebuilds with Apple clang alone (no mingw) |
| DirectX 12 loaded at run time | an exe that imports d3d11 but `LoadLibrary("d3d12")`s (Teardown) was planned as DX11 only, so vkd3d never got a turn | the scan also counts a `D3D12CreateDevice` string, a `d3d12.dll` string, or an Agility SDK `D3D12\D3D12Core.dll` beside the exe |
| Reading a child's output to EOF | hangs while any Wine child (wineserver, Steam) holds the pipe | output goes to a temp file; timeouts end in `wineserver -k`, then SIGKILL |

New and imported bottles are built in a hidden `.creating-…`/`.importing-…` folder and renamed into place only when finished, so a failure can only ever remove that staging copy. Game Mode: the loader every game runs in (`lib/wine/x86_64-unix/wine`, not `bin/wine`) carries `LSSupportsGameMode` and `GCSupportsGameMode` in its embedded Info.plist.

Not used: vkd3d-proton 3.1 (downloaded). It ships only d3d12/d3d12core and needs a DXVK 2 dxgi; Wine's dxgi hands its swap chain to Wine's own vkd3d (`dlls/dxgi/swapchain.c`), so pairing them would crash. DXVK-macOS has no d3d9.

## Build
```
scripts/fetch.sh        # downloads (official sources only), ~1.4 GB
scripts/build-deps.sh   # Intel gmp/nettle/gnutls/freetype/SDL2
scripts/build-wine.sh   # Wine + assembles engine/
swift test              # core tests
scripts/bundle-app.sh   # build/Ferry for Mac.app (engine cloned in, no extra disk)
```
The `ferry` command-line tool ships at `Ferry for Mac.app/Contents/SharedSupport/bin/ferry`. Scripts build through the space-free link `/tmp/claude/ferrymac-root`.
Built for Apple Silicon the way CrossOver is: the app is native arm64, and the Wine engine is Intel (x86_64) code run by Rosetta 2. Windows games are Intel code, so something must translate them, and on a Mac that is Rosetta (CrossOver 26.3's own wineloader, wineserver and ntdll.so are x86_64-only). Apple says macOS 28 keeps only a limited Rosetta for older games that rely on Intel frameworks; how that treats Wine-based apps (CrossOver included) isn't published yet.

## Licences
Every bundled component's licence text and source link: `licenses/` (shipped in the app as `Contents/Resources/Licenses`, summary in `licenses/NOTICES.md`). Wine, vkd3d, Mullion, DXMT, GnuTLS, GStreamer, FFmpeg: LGPL. GMP, Nettle: LGPL-3. DXVK, SDL2: zlib. MoltenVK: Apache-2.0. FreeType: FTL. Sources for everything are fetched by `scripts/fetch.sh` (SHA-256s in `downloads/SHA256SUMS`); publish them alongside any binary build, as the LGPL asks.

`scripts/bundle-app.sh` makes the build publishable: it removes GStreamer's GPL plugins (x264, x265, a52dec, dtsdec: games don't encode video, and FFmpeg's LGPL decoders cover AC-3 and DTS), drops Wine's `.a` import libraries, strips debug info that holds build paths, and stops if any `/Users/<name>/` path other than upstream CI machines is left in the app.

## Source code for each release

Every release on this repository's Releases page carries, next to the DMG:

- the exact Wine source it was built from (`crossover-sources-26.3.0.tar.gz`, CodeWeavers' published source; Ferry's changes to it are the files in `patches/`, applied by `scripts/build-wine.sh`),
- the source of the libraries built here: GMP, Nettle, GnuTLS, FreeType and SDL2,
- `SHA256SUMS` for all of them.

Components bundled as upstream binaries are built from these sources:

| Component | Source |
|---|---|
| Mullion 0.5 | https://github.com/dttdrv/mullion/tree/v0.5 |
| DXMT 0.80 | https://github.com/3Shain/dxmt/tree/v0.80 |
| DXVK-macOS 1.10.3 | https://github.com/Gcenx/DXVK-macOS/tree/v1.10.3-20230507-repack |
| MoltenVK 1.4.2 | https://github.com/KhronosGroup/MoltenVK/tree/v1.4.2 |
| GStreamer 1.28.8 (with gst-libav/FFmpeg) | https://gstreamer.freedesktop.org/src/ |
| Wine Gecko 2.47.4, Wine Mono 10.4.1 | https://dl.winehq.org/wine/wine-gecko/2.47.4/ and https://dl.winehq.org/wine/wine-mono/10.4.1/ |

To rebuild the app: `scripts/fetch.sh`, then the `build-*.sh` scripts and `scripts/bundle-app.sh` (see "Build" above).
