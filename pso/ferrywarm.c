/* Ferry's pre-play warm-up: loads the game's copy of Ferry's d3d12.dll and makes one D3D12 device with it. The DLL
 * then rebuilds every pipeline it recorded during earlier play (FERRY_PSO_WARM=1: waits for all, records nothing), and
 * macOS keeps the compiled results, so the game itself finds them ready. No window, no game code.
 * Usage: ferrywarm.exe <folder holding d3d12.dll and ferry-pso.bin> */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
#include <stdio.h>

int wmain(int argc, wchar_t **argv) {
    if (argc < 2) { fprintf(stderr, "usage: ferrywarm <folder>\n"); return 2; }
    SetEnvironmentVariableW(L"FERRY_PSO_WARM", L"1");
    wchar_t path[MAX_PATH]; swprintf(path, MAX_PATH, L"%ls\\d3d12.dll", argv[1]);
    HMODULE m = LoadLibraryW(path);
    if (!m) { fprintf(stderr, "can't load %ls (error %lu)\n", path, GetLastError()); return 3; }
    /* Wine hands back its own d3d12 (under the requested path) when the load order says built-in. */
    if (!GetProcAddress(m, "FerryPsoCacheVersion")) { fprintf(stderr, "Wine loaded its own d3d12, not Ferry's: d3d12 must be native,builtin for ferrywarm.exe\n"); return 5; }
    typedef HRESULT (WINAPI *Create)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);
    Create create = (Create)(void *)GetProcAddress(m, "D3D12CreateDevice");
    if (!create) { fprintf(stderr, "no D3D12CreateDevice in %ls\n", path); return 3; }
    ID3D12Device *dev = NULL;
    HRESULT hr = create(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&dev);
    printf("warm: device 0x%08lx\n", hr);
    /* Release, so the device is destroyed before the process ends: D3DMetal only keeps what it compiled on disk when
     * the device goes away (measured: without this the next process compiled everything again). The replay's own
     * reference is already gone once the wait above returned with everything built. */
    if (dev) ID3D12Device_Release(dev);
    return SUCCEEDED(hr) ? 0 : 4;
}
