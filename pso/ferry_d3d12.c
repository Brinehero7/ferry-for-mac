/*
 * Ferry pipeline pre-cache for DirectX 12 games (any D3D12 layer: D3DMetal, vkd3d).
 *
 * A pass-through d3d12.dll placed beside the game's exe. It loads the real d3d12.dll from system32 and forwards
 * every export. When the game creates a device it:
 *   1. re-creates, on that device, every root signature and pipeline the game created in earlier sessions
 *      (ferry-pso.bin beside this DLL), so the layer compiles them now instead of mid-game;
 *   2. hooks CreateRootSignature / CreateGraphicsPipelineState / CreateComputePipelineState / CreatePipelineState
 *      and appends anything new to ferry-pso.bin.
 * Nothing in the game is changed; the layer still does all the work. Pipelines it can't describe safely
 * (an unknown subobject type, a root signature it never saw) are left out, never guessed.
 *
 * Settings: ferry-pso.cfg beside the DLL, lines "wait=<seconds>" (how long device creation may wait for the
 * replay, default 120; the rest finishes in the background) and "record=0" (replay only).
 */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <io.h>

/* Subobject types newer than this header (d3d12.h 1.610+). Their layout isn't known here: such pipelines are skipped. */
enum { REC_ROOTSIG = 1, REC_GRAPHICS = 2, REC_COMPUTE = 3, REC_STREAM = 4 };
#define DB_MAGIC 0x4F535046u /* "FPSO" */
#define DB_VERSION 1u

/* ---------- small utilities ---------- */

static uint64_t fnv(const void *p, size_t n) {
    const uint8_t *b = p; uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 0x100000001b3ull; }
    return h ? h : 1;
}

typedef struct { uint8_t *p; size_t n, cap; int bad; } Buf;
static void put(Buf *b, const void *d, size_t n) {
    if (b->bad) return;
    if (b->n + n > b->cap) {
        size_t c = b->cap ? b->cap * 2 : 1024; while (c < b->n + n) c *= 2;
        uint8_t *q = realloc(b->p, c); if (!q) { b->bad = 1; return; }
        b->p = q; b->cap = c;
    }
    if (n) memcpy(b->p + b->n, d, n);
    b->n += n;
}
static void put32(Buf *b, uint32_t v) { put(b, &v, 4); }
static void put64(Buf *b, uint64_t v) { put(b, &v, 8); }
static void putblob(Buf *b, const void *d, size_t n) { put32(b, (uint32_t)n); put(b, d, n); }
static void putstr(Buf *b, const char *s) { putblob(b, s, s ? strlen(s) : 0); }

/* Reader with an arena: everything a replayed description points to lives until arena_free. */
typedef struct { const uint8_t *p; size_t n, at; int bad; void **arena; size_t an, acap; } Rd;
static void *ralloc(Rd *r, size_t n) {
    void *m = calloc(1, n ? n : 1);
    if (!m) { r->bad = 1; return NULL; }
    if (r->an == r->acap) {
        size_t c = r->acap ? r->acap * 2 : 32; void **q = realloc(r->arena, c * sizeof *q);
        if (!q) { free(m); r->bad = 1; return NULL; }
        r->arena = q; r->acap = c;
    }
    r->arena[r->an++] = m; return m;
}
static void arena_free(Rd *r) { for (size_t i = 0; i < r->an; i++) free(r->arena[i]); free(r->arena); r->arena = NULL; r->an = r->acap = 0; }
static int get(Rd *r, void *d, size_t n) {
    if (r->bad || r->at + n > r->n) { r->bad = 1; if (d) memset(d, 0, n); return 0; }
    if (d) memcpy(d, r->p + r->at, n);
    r->at += n; return 1;
}
static uint32_t get32(Rd *r) { uint32_t v = 0; get(r, &v, 4); return v; }
static uint64_t get64(Rd *r) { uint64_t v = 0; get(r, &v, 8); return v; }
static const void *getblob(Rd *r, uint32_t *len) {
    uint32_t n = get32(r); if (r->bad || r->at + n > r->n) { r->bad = 1; *len = 0; return NULL; }
    void *m = ralloc(r, n); if (!m) { *len = 0; return NULL; }
    memcpy(m, r->p + r->at, n); r->at += n; *len = n; return m;
}
static const char *getstr(Rd *r) {
    uint32_t n = get32(r); if (r->bad || r->at + n > r->n) { r->bad = 1; return NULL; }
    char *s = ralloc(r, (size_t)n + 1); if (!s) return NULL;
    memcpy(s, r->p + r->at, n); s[n] = 0; r->at += n; return s;
}

/* ---------- state ---------- */

static HMODULE self, real;
static CRITICAL_SECTION lock;
static WCHAR dir[MAX_PATH];
static FILE *logf, *db;
static int record_on = 1, replay_on = 1, wait_s = 120;
/* Ferry recognises its own d3d12.dll by this string and never replaces a d3d12.dll without it. */
__attribute__((used)) static const char ferry_marker[] = "FerryPSOCache v1";
/* Exported as FerryPsoCacheVersion: ferrywarm.exe checks it to know Wine loaded this DLL and not its own d3d12. */
UINT WINAPI ferry_version(void) { return 1; }
static CRITICAL_SECTION prep;   /* one device set up at a time */
static volatile LONG pinned;

static void logmsg(const char *fmt, ...) {
    if (!logf) return;
    SYSTEMTIME t; GetLocalTime(&t);
    va_list a; va_start(a, fmt);
    EnterCriticalSection(&lock);
    fprintf(logf, "%02d:%02d:%02d ", t.wHour, t.wMinute, t.wSecond);
    vfprintf(logf, fmt, a); fputc('\n', logf); fflush(logf);
    LeaveCriticalSection(&lock);
    va_end(a);
}

/* Hash sets keyed by u64 (records already in the file) and a map ID3D12RootSignature* -> record hash. */
typedef struct { uint64_t *k; uint64_t *v; size_t cap, n; } Map;
static int map_find(Map *m, uint64_t k, uint64_t *v) {
    if (!m->cap) return 0;
    for (size_t i = (size_t)(k * 0x9E3779B97F4A7C15ull) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
        if (!m->k[i]) return 0;
        if (m->k[i] == k) { if (v) *v = m->v[i]; return 1; }
    }
}
static void map_put(Map *m, uint64_t k, uint64_t v) {
    if (!k) return;
    if ((m->n + 1) * 2 > m->cap) {
        size_t c = m->cap ? m->cap * 2 : 1024; Map o = *m;
        uint64_t *nk = calloc(c, 8), *nv = calloc(c, 8); if (!nk || !nv) { free(nk); free(nv); return; }
        m->k = nk; m->v = nv; m->cap = c; m->n = 0;
        for (size_t i = 0; i < o.cap; i++) if (o.k[i]) map_put(m, o.k[i], o.v[i]);
        free(o.k); free(o.v);
    }
    for (size_t i = (size_t)(k * 0x9E3779B97F4A7C15ull) & (m->cap - 1);; i = (i + 1) & (m->cap - 1)) {
        if (m->k[i] == k) { m->v[i] = v; return; }
        if (!m->k[i]) { m->k[i] = k; m->v[i] = v; m->n++; return; }
    }
}
static Map seen, rootsigs;   /* both under `lock` */

/* ---------- originals per vtable ---------- */

typedef HRESULT (STDMETHODCALLTYPE *PFN_RS)(ID3D12Device *, UINT, const void *, SIZE_T, REFIID, void **);
typedef HRESULT (STDMETHODCALLTYPE *PFN_GFX)(ID3D12Device *, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *, REFIID, void **);
typedef HRESULT (STDMETHODCALLTYPE *PFN_CMP)(ID3D12Device *, const D3D12_COMPUTE_PIPELINE_STATE_DESC *, REFIID, void **);
typedef HRESULT (STDMETHODCALLTYPE *PFN_STR)(ID3D12Device2 *, const D3D12_PIPELINE_STATE_STREAM_DESC *, REFIID, void **);
/* `vt` is the vtable hooked objects point at: the original patched in place, or Ferry's patched copy of `src` when
 * the original sits in memory Wine can't unprotect (D3DMetal's lives in its macOS library). */
typedef struct { void *vt, *src; PFN_RS rs; PFN_GFX gfx; PFN_CMP cmp; PFN_STR str; } Orig;
static Orig origs[8]; static int norigs;
static Orig *orig_for(void *obj) {
    void *vt = *(void **)obj;
    for (int i = 0; i < norigs; i++) if (origs[i].vt == vt) return &origs[i];
    return norigs ? &origs[0] : NULL;
}

/* ---------- database ---------- */

static void db_append(uint32_t type, uint64_t h, const void *payload, size_t n) {
    if (!record_on || !db) return;
    EnterCriticalSection(&lock);
    if (!map_find(&seen, h, NULL)) {
        map_put(&seen, h, type);
        uint32_t hdr[2] = { type, (uint32_t)n };
        fwrite(hdr, 4, 2, db); fwrite(&h, 8, 1, db); fwrite(payload, 1, n, db); fflush(db);
    }
    LeaveCriticalSection(&lock);
}

static uint64_t rootsig_hash(ID3D12RootSignature *rs) {
    uint64_t h = 0;
    if (!rs) return 0;
    EnterCriticalSection(&lock); map_find(&rootsigs, (uint64_t)(uintptr_t)rs, &h); LeaveCriticalSection(&lock);
    return h;
}

/* ---------- serialising descriptions ---------- */

static void put_code(Buf *b, D3D12_SHADER_BYTECODE c) { putblob(b, c.pShaderBytecode, c.pShaderBytecode ? c.BytecodeLength : 0); }
static D3D12_SHADER_BYTECODE get_code(Rd *r) { uint32_t n; D3D12_SHADER_BYTECODE c; c.pShaderBytecode = getblob(r, &n); c.BytecodeLength = n; if (!n) c.pShaderBytecode = NULL; return c; }

static void put_so(Buf *b, const D3D12_STREAM_OUTPUT_DESC *s) {
    put32(b, s->pSODeclaration ? s->NumEntries : 0);
    for (UINT i = 0; s->pSODeclaration && i < s->NumEntries; i++) {
        const D3D12_SO_DECLARATION_ENTRY *e = &s->pSODeclaration[i];
        put32(b, e->Stream); putstr(b, e->SemanticName); put32(b, e->SemanticIndex);
        put32(b, e->StartComponent); put32(b, e->ComponentCount); put32(b, e->OutputSlot);
    }
    put32(b, s->pBufferStrides ? s->NumStrides : 0);
    for (UINT i = 0; s->pBufferStrides && i < s->NumStrides; i++) put32(b, s->pBufferStrides[i]);
    put32(b, s->RasterizedStream);
}
static void get_so(Rd *r, D3D12_STREAM_OUTPUT_DESC *s) {
    memset(s, 0, sizeof *s);
    s->NumEntries = get32(r);
    if (s->NumEntries) {
        D3D12_SO_DECLARATION_ENTRY *e = ralloc(r, sizeof *e * s->NumEntries); if (!e) return;
        for (UINT i = 0; i < s->NumEntries; i++) {
            e[i].Stream = get32(r); e[i].SemanticName = getstr(r); e[i].SemanticIndex = get32(r);
            e[i].StartComponent = (BYTE)get32(r); e[i].ComponentCount = (BYTE)get32(r); e[i].OutputSlot = (BYTE)get32(r);
        }
        s->pSODeclaration = e;
    }
    s->NumStrides = get32(r);
    if (s->NumStrides) {
        UINT *st = ralloc(r, 4 * s->NumStrides); if (!st) return;
        for (UINT i = 0; i < s->NumStrides; i++) st[i] = get32(r);
        s->pBufferStrides = st;
    }
    s->RasterizedStream = get32(r);
}

static void put_il(Buf *b, const D3D12_INPUT_LAYOUT_DESC *l) {
    put32(b, l->pInputElementDescs ? l->NumElements : 0);
    for (UINT i = 0; l->pInputElementDescs && i < l->NumElements; i++) {
        const D3D12_INPUT_ELEMENT_DESC *e = &l->pInputElementDescs[i];
        putstr(b, e->SemanticName); put32(b, e->SemanticIndex); put32(b, e->Format); put32(b, e->InputSlot);
        put32(b, e->AlignedByteOffset); put32(b, e->InputSlotClass); put32(b, e->InstanceDataStepRate);
    }
}
static void get_il(Rd *r, D3D12_INPUT_LAYOUT_DESC *l) {
    l->NumElements = get32(r); l->pInputElementDescs = NULL;
    if (!l->NumElements) return;
    D3D12_INPUT_ELEMENT_DESC *e = ralloc(r, sizeof *e * l->NumElements); if (!e) return;
    for (UINT i = 0; i < l->NumElements; i++) {
        e[i].SemanticName = getstr(r); e[i].SemanticIndex = get32(r); e[i].Format = get32(r); e[i].InputSlot = get32(r);
        e[i].AlignedByteOffset = get32(r); e[i].InputSlotClass = get32(r); e[i].InstanceDataStepRate = get32(r);
    }
    l->pInputElementDescs = e;
}

/* Returns 0 when the pipeline can't be described (its root signature was never seen). */
static int ser_graphics(Buf *b, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *d) {
    uint64_t rs = rootsig_hash(d->pRootSignature);
    if (d->pRootSignature && !rs) return 0;
    put64(b, rs);
    put_code(b, d->VS); put_code(b, d->PS); put_code(b, d->DS); put_code(b, d->HS); put_code(b, d->GS);
    put_so(b, &d->StreamOutput);
    put(b, &d->BlendState, sizeof d->BlendState); put32(b, d->SampleMask);
    put(b, &d->RasterizerState, sizeof d->RasterizerState); put(b, &d->DepthStencilState, sizeof d->DepthStencilState);
    put_il(b, &d->InputLayout);
    put32(b, d->IBStripCutValue); put32(b, d->PrimitiveTopologyType); put32(b, d->NumRenderTargets);
    for (int i = 0; i < 8; i++) put32(b, d->RTVFormats[i]);
    put32(b, d->DSVFormat); put32(b, d->SampleDesc.Count); put32(b, d->SampleDesc.Quality);
    put32(b, d->NodeMask); put32(b, d->Flags);
    return !b->bad;
}
static int ser_compute(Buf *b, const D3D12_COMPUTE_PIPELINE_STATE_DESC *d) {
    uint64_t rs = rootsig_hash(d->pRootSignature);
    if (d->pRootSignature && !rs) return 0;
    put64(b, rs); put_code(b, d->CS); put32(b, d->NodeMask); put32(b, d->Flags);
    return !b->bad;
}

/* Pipeline state streams: each subobject starts pointer-aligned with its 4-byte type; the payload follows at its own
 * alignment (d3dx12.h CD3DX12_PIPELINE_STATE_STREAM_SUBOBJECT, alignas(void*)). Known payloads only. */
typedef struct { uint32_t type; size_t size, align; } Sub;
static int sub_info(uint32_t t, Sub *s) {
    s->type = t;
    switch (t) {
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE: s->size = sizeof(void *); s->align = 8; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS:
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS:
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS:
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS:
        s->size = sizeof(D3D12_SHADER_BYTECODE); s->align = 8; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT: s->size = sizeof(D3D12_STREAM_OUTPUT_DESC); s->align = 8; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND: s->size = sizeof(D3D12_BLEND_DESC); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK: s->size = 4; s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER: s->size = sizeof(D3D12_RASTERIZER_DESC); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL: s->size = sizeof(D3D12_DEPTH_STENCIL_DESC); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT: s->size = sizeof(D3D12_INPUT_LAYOUT_DESC); s->align = 8; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY:
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_FLAGS:
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_NODE_MASK:
        s->size = 4; s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS: s->size = sizeof(struct D3D12_RT_FORMAT_ARRAY); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC: s->size = sizeof(DXGI_SAMPLE_DESC); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO: s->size = sizeof(D3D12_CACHED_PIPELINE_STATE); s->align = 8; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL1: s->size = sizeof(D3D12_DEPTH_STENCIL_DESC1); s->align = 4; return 1;
    case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING: s->size = sizeof(D3D12_VIEW_INSTANCING_DESC); s->align = 8; return 1;
    default: return 0;
    }
}
static size_t alignup(size_t v, size_t a) { return (v + a - 1) & ~(a - 1); }

static int ser_stream(Buf *b, const D3D12_PIPELINE_STATE_STREAM_DESC *d) {
    const uint8_t *p = d->pPipelineStateSubobjectStream; size_t n = d->SizeInBytes, at = 0;
    uint32_t count = 0; size_t count_at = b->n; put32(b, 0);
    while (at < n) {
        at = alignup(at, sizeof(void *));
        if (at + 4 > n) break;
        uint32_t t; memcpy(&t, p + at, 4);
        Sub s; if (!sub_info(t, &s)) { logmsg("stream subobject type %u unknown: pipeline not recorded", t); return 0; }
        size_t pay = alignup(at + 4, s.align);
        if (pay + s.size > n) return 0;
        const void *v = p + pay;
        put32(b, t);
        switch (t) {
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE: {
            ID3D12RootSignature *rs; memcpy(&rs, v, sizeof rs);
            uint64_t h = rootsig_hash(rs); if (rs && !h) return 0; put64(b, h); break; }
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS:
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS:
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS:
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS: {
            D3D12_SHADER_BYTECODE c; memcpy(&c, v, sizeof c); put_code(b, c); break; }
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT: put_so(b, v); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT: put_il(b, v); break;
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO: break;   /* a driver blob from another driver: dropped */
        case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING: {
            const D3D12_VIEW_INSTANCING_DESC *vi = v;
            put32(b, vi->pViewInstanceLocations ? vi->ViewInstanceCount : 0); put32(b, vi->Flags);
            for (UINT i = 0; vi->pViewInstanceLocations && i < vi->ViewInstanceCount; i++)
                put(b, &vi->pViewInstanceLocations[i], sizeof vi->pViewInstanceLocations[i]);
            break; }
        default: put(b, v, s.size); break;   /* plain values: blend, rasterizer, formats, masks… */
        }
        count++;
        at = pay + s.size;
    }
    memcpy(b->p + count_at, &count, 4);
    return !b->bad;
}

/* ---------- hooks ---------- */

/* Slow creates are the hitches: log any over 30 ms with the thread that made it (Unreal names its threads),
 * so a stutter can be told apart as the frame waiting on a pipeline or as something else. */
static LARGE_INTEGER t_begin(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t; }
static void t_end(LARGE_INTEGER t0, const char *kind) {
    static LARGE_INTEGER f; LARGE_INTEGER t1; QueryPerformanceCounter(&t1);
    if (!f.QuadPart) QueryPerformanceFrequency(&f);
    double ms = (double)(t1.QuadPart - t0.QuadPart) * 1000.0 / (double)f.QuadPart;
    if (ms < 30.0) return;
    char name[64] = "?"; PWSTR w = NULL;
    HRESULT (WINAPI *gtd)(HANDLE, PWSTR *) = (void *)GetProcAddress(GetModuleHandleA("kernelbase.dll"), "GetThreadDescription");
    if (gtd && SUCCEEDED(gtd(GetCurrentThread(), &w)) && w) {
        WideCharToMultiByte(CP_UTF8, 0, w, -1, name, sizeof name, NULL, NULL); LocalFree(w);
        if (!name[0]) strcpy(name, "?");
    }
    logmsg("slow %s create: %.0f ms on thread %lu '%s'", kind, ms, GetCurrentThreadId(), name);
}

static HRESULT STDMETHODCALLTYPE h_rs(ID3D12Device *This, UINT node, const void *blob, SIZE_T len, REFIID riid, void **out) {
    Orig *o = orig_for(This);
    HRESULT hr = o->rs(This, node, blob, len, riid, out);
    if (SUCCEEDED(hr) && out && *out && blob && len) {
        Buf b = {0}; put32(&b, node); putblob(&b, blob, len);
        if (!b.bad) {
            uint64_t h = fnv(b.p, b.n);
            EnterCriticalSection(&lock); map_put(&rootsigs, (uint64_t)(uintptr_t)*out, h); LeaveCriticalSection(&lock);
            db_append(REC_ROOTSIG, h, b.p, b.n);
        }
        free(b.p);
    }
    return hr;
}
static HRESULT STDMETHODCALLTYPE h_gfx(ID3D12Device *This, const D3D12_GRAPHICS_PIPELINE_STATE_DESC *d, REFIID riid, void **out) {
    Orig *o = orig_for(This);
    LARGE_INTEGER t0 = t_begin();
    HRESULT hr = o->gfx(This, d, riid, out);
    t_end(t0, "graphics");
    if (SUCCEEDED(hr) && d && record_on) { Buf b = {0}; if (ser_graphics(&b, d)) db_append(REC_GRAPHICS, fnv(b.p, b.n), b.p, b.n); free(b.p); }
    return hr;
}
static HRESULT STDMETHODCALLTYPE h_cmp(ID3D12Device *This, const D3D12_COMPUTE_PIPELINE_STATE_DESC *d, REFIID riid, void **out) {
    Orig *o = orig_for(This);
    LARGE_INTEGER t0 = t_begin();
    HRESULT hr = o->cmp(This, d, riid, out);
    t_end(t0, "compute");
    if (SUCCEEDED(hr) && d && record_on) { Buf b = {0}; if (ser_compute(&b, d)) db_append(REC_COMPUTE, fnv(b.p, b.n), b.p, b.n); free(b.p); }
    return hr;
}
static HRESULT STDMETHODCALLTYPE h_str(ID3D12Device2 *This, const D3D12_PIPELINE_STATE_STREAM_DESC *d, REFIID riid, void **out) {
    Orig *o = orig_for(This);
    LARGE_INTEGER t0 = t_begin();
    HRESULT hr = o->str(This, d, riid, out);
    t_end(t0, "stream");
    if (SUCCEEDED(hr) && d && d->pPipelineStateSubobjectStream && record_on) {
        Buf b = {0}; if (ser_stream(&b, d)) db_append(REC_STREAM, fnv(b.p, b.n), b.p, b.n); free(b.p);
    }
    return hr;
}

static int unprotect(void **slot, DWORD *old) { return VirtualProtect(slot, sizeof *slot, PAGE_READWRITE, old); }
static void patch(void **slot, void *fn) {
    DWORD old;
    if (unprotect(slot, &old)) { *slot = fn; VirtualProtect(slot, sizeof *slot, old, &old); }
    if (*slot != fn) logmsg("vtable slot %p: hook didn't stick", (void *)slot);
}
/* Entries to copy from a vtable Ferry can't patch in place: every one that points near the first method (the same
 * library), and never fewer than ID3D12Device10 has. Stops at the first entry that isn't a method nearby. */
static size_t vtable_len(void **vt) {
    size_t min = sizeof(ID3D12Device10Vtbl) / sizeof(void *), n = 0;
    uintptr_t base = (uintptr_t)vt[0];
    while (n < 512) {
        uintptr_t f = (uintptr_t)vt[n];
        if (!f || (f > base ? f - base : base - f) > ((uintptr_t)256 << 20)) break;
        n++;
    }
    return n < min ? min : n;
}
static void hook_entry(Orig *o, int two) {
    ID3D12Device2Vtbl *v = o->vt;
    patch((void **)&v->CreateRootSignature, (void *)h_rs);   /* root signatures are needed to replay anything */
    patch((void **)&v->CreateGraphicsPipelineState, (void *)h_gfx);
    patch((void **)&v->CreateComputePipelineState, (void *)h_cmp);
    if (two) patch((void **)&v->CreatePipelineState, (void *)h_str);
}
/* Hooks the object `obj`: its vtable once if Wine lets Ferry write to it, otherwise by pointing the object at a patched
 * copy (shared by every object with that original). `two` = the object is an ID3D12Device2. */
static void hook_object(void *obj, int two) {
    void **vt = *(void ***)obj;
    EnterCriticalSection(&lock);
    for (int i = 0; i < norigs; i++) {
        if (origs[i].vt == vt) { LeaveCriticalSection(&lock); return; }   /* already hooked */
        if (origs[i].src == vt && origs[i].vt != vt) { *(void **)obj = origs[i].vt; LeaveCriticalSection(&lock); return; }
    }
    if (norigs == 8) { LeaveCriticalSection(&lock); logmsg("too many device types: not hooked"); return; }
    ID3D12Device2Vtbl *v = (ID3D12Device2Vtbl *)vt;
    Orig o = { vt, vt, (PFN_RS)v->CreateRootSignature, (PFN_GFX)v->CreateGraphicsPipelineState,
               (PFN_CMP)v->CreateComputePipelineState, two ? (PFN_STR)v->CreatePipelineState : NULL };
    DWORD old;
    if (record_on && !unprotect((void **)&v->CreateRootSignature, &old)) {
        /* Copy what sits in front of the methods as well. D3DMetal is C++ (Itanium ABI) with virtual bases, and
         * D3D12Device's vtable starts 7 words before its first method: a virtual-base offset, four virtual-call
         * offsets, offset-to-top and the type info (__ZTV11D3D12Device, read 2026-12-08). D3DMetal reads them: its
         * CreateSwapChainForHwnd, given a command queue (as FSR frame generation and Streamline do), asks the queue's
         * device for ID3D12Device and adjusts the result by vt[-6]. With only 2 words copied that slot was heap
         * garbage: ARK and Subnautica 2 wrote to address 0 there. 16 words covers subclasses with longer prefixes;
         * the extra words are the end of the previous vtable in the same read-only section, never used. */
        enum { PRE = 16 };
        size_t n = vtable_len(vt);
        void **copy = malloc((n + PRE) * sizeof *copy);   /* lives as long as the process: objects point at it */
        if (!copy) { LeaveCriticalSection(&lock); return; }
        memcpy(copy, vt - PRE, (n + PRE) * sizeof *copy);
        o.vt = copy + PRE;
        logmsg("vtable %p is read-only to Wine: device uses a patched copy (%zu entries)", (void *)vt, n);
    } else if (record_on) VirtualProtect((void **)&v->CreateRootSignature, sizeof(void *), old, &old);
    origs[norigs] = o;
    if (record_on) hook_entry(&origs[norigs], two);
    norigs++;
    if (o.vt != o.src) *(void **)obj = o.vt;
    LeaveCriticalSection(&lock);
}

/* ---------- replay ---------- */

typedef struct { uint32_t type, len; uint64_t hash; const uint8_t *p; } Rec;
/* One replay per device. `rs`: record hash -> ID3D12RootSignature* made on this device (filled before the workers start). */
typedef struct { ID3D12Device *dev; ID3D12Device2 *dev2; Orig o; Rec *recs; size_t n; Map rs; volatile LONG next, ok, failed, live; } Job;

static ID3D12RootSignature *replay_rootsig(Job *j, uint64_t h) {
    uint64_t v = 0; if (h) map_find(&j->rs, h, &v);   /* read-only once workers run */
    return (ID3D12RootSignature *)(uintptr_t)v;
}

static HRESULT replay_one(Job *j, Rec *rc) {
    Rd r = { rc->p, rc->len, 0, 0, NULL, 0, 0 };
    HRESULT hr = E_FAIL; ID3D12PipelineState *ps = NULL;
    if (rc->type == REC_GRAPHICS) {
        D3D12_GRAPHICS_PIPELINE_STATE_DESC d; memset(&d, 0, sizeof d);
        uint64_t rs = get64(&r); d.pRootSignature = replay_rootsig(j, rs);
        if (rs && !d.pRootSignature) goto out;
        d.VS = get_code(&r); d.PS = get_code(&r); d.DS = get_code(&r); d.HS = get_code(&r); d.GS = get_code(&r);
        get_so(&r, &d.StreamOutput);
        get(&r, &d.BlendState, sizeof d.BlendState); d.SampleMask = get32(&r);
        get(&r, &d.RasterizerState, sizeof d.RasterizerState); get(&r, &d.DepthStencilState, sizeof d.DepthStencilState);
        get_il(&r, &d.InputLayout);
        d.IBStripCutValue = get32(&r); d.PrimitiveTopologyType = get32(&r); d.NumRenderTargets = get32(&r);
        for (int i = 0; i < 8; i++) d.RTVFormats[i] = get32(&r);
        d.DSVFormat = get32(&r); d.SampleDesc.Count = get32(&r); d.SampleDesc.Quality = get32(&r);
        d.NodeMask = get32(&r); d.Flags = get32(&r);
        if (r.bad) goto out;
        hr = j->o.gfx(j->dev, &d, &IID_ID3D12PipelineState, (void **)&ps);
    } else if (rc->type == REC_COMPUTE) {
        D3D12_COMPUTE_PIPELINE_STATE_DESC d; memset(&d, 0, sizeof d);
        uint64_t rs = get64(&r); d.pRootSignature = replay_rootsig(j, rs);
        if (rs && !d.pRootSignature) goto out;
        d.CS = get_code(&r); d.NodeMask = get32(&r); d.Flags = get32(&r);
        if (r.bad) goto out;
        hr = j->o.cmp(j->dev, &d, &IID_ID3D12PipelineState, (void **)&ps);
    } else if (rc->type == REC_STREAM && j->dev2 && j->o.str) {
        Buf s = {0}; uint32_t count = get32(&r);
        for (uint32_t k = 0; k < count && !r.bad; k++) {
            uint32_t t = get32(&r); Sub si; if (!sub_info(t, &si)) { r.bad = 1; break; }
            uint8_t zero[8] = {0};
            size_t at = alignup(s.n, sizeof(void *)); put(&s, zero, at - s.n);
            put32(&s, t);
            size_t pay = alignup(s.n, si.align); put(&s, zero, pay - s.n);
            uint8_t val[sizeof(D3D12_DEPTH_STENCIL_DESC1) + sizeof(D3D12_BLEND_DESC)]; memset(val, 0, sizeof val);
            switch (t) {
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE: {
                uint64_t h = get64(&r); ID3D12RootSignature *rs = replay_rootsig(j, h);
                if (h && !rs) r.bad = 1;
                memcpy(val, &rs, sizeof rs); break; }
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS:
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS:
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS:
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS: case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS: {
                D3D12_SHADER_BYTECODE c = get_code(&r); memcpy(val, &c, sizeof c); break; }
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT: { D3D12_STREAM_OUTPUT_DESC so; get_so(&r, &so); memcpy(val, &so, sizeof so); break; }
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT: { D3D12_INPUT_LAYOUT_DESC il; get_il(&r, &il); memcpy(val, &il, sizeof il); break; }
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO: break;
            case D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING: {
                D3D12_VIEW_INSTANCING_DESC vi; memset(&vi, 0, sizeof vi);
                vi.ViewInstanceCount = get32(&r); vi.Flags = get32(&r);
                if (vi.ViewInstanceCount) {
                    D3D12_VIEW_INSTANCE_LOCATION *l = ralloc(&r, sizeof *l * vi.ViewInstanceCount);
                    for (UINT i = 0; l && i < vi.ViewInstanceCount; i++) get(&r, &l[i], sizeof l[i]);
                    vi.pViewInstanceLocations = l;
                }
                memcpy(val, &vi, sizeof vi); break; }
            default: get(&r, val, si.size); break;
            }
            put(&s, val, si.size);
        }
        if (!r.bad && !s.bad) {
            size_t end = alignup(s.n, sizeof(void *)); uint8_t zero[8] = {0}; put(&s, zero, end - s.n);
            D3D12_PIPELINE_STATE_STREAM_DESC sd = { s.n, s.p };
            hr = j->o.str(j->dev2, &sd, &IID_ID3D12PipelineState, (void **)&ps);
        }
        free(s.p);
    }
out:
    if (ps) ID3D12PipelineState_Release(ps);
    arena_free(&r);
    return hr;
}

/* Frees a job and lets go of its device and root signatures. */
static void job_free(Job *j) {
    for (size_t i = 0; i < j->rs.cap; i++) if (j->rs.k[i] && j->rs.v[i]) ID3D12RootSignature_Release((ID3D12RootSignature *)(uintptr_t)j->rs.v[i]);
    free(j->rs.k); free(j->rs.v); free(j->recs);
    if (j->dev2) ID3D12Device2_Release(j->dev2);
    if (j->dev) ID3D12Device_Release(j->dev);
    free(j);
}
static void job_leave(Job *j, LONG n) { if (InterlockedExchangeAdd(&j->live, -n) == n) job_free(j); }

static DWORD WINAPI replay_worker(void *arg) {
    Job *j = arg;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    for (;;) {
        LONG i = InterlockedIncrement(&j->next) - 1;
        if ((size_t)i >= j->n) break;
        if (SUCCEEDED(replay_one(j, &j->recs[i]))) InterlockedIncrement(&j->ok); else InterlockedIncrement(&j->failed);
    }
    job_leave(j, 1);   /* the last worker out frees the job */
    return 0;
}

static uint8_t *db_data; static size_t db_size;

static void load_db(Rec **out, size_t *count) {
    *out = NULL; *count = 0;
    WCHAR path[MAX_PATH]; swprintf(path, MAX_PATH, L"%ls\\ferry-pso.bin", dir);
    FILE *f = _wfopen(path, L"rb");
    if (f) {
        fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
        if (n > 8 && (db_data = malloc(n))) {
            if (fread(db_data, 1, n, f) == (size_t)n) db_size = n; else { free(db_data); db_data = NULL; }
        }
        fclose(f);
    }
    uint32_t hdr[2] = { DB_MAGIC, DB_VERSION };
    int valid = db_data && db_size >= 8 && !memcmp(db_data, hdr, 8);
    if (db_data && !valid) logmsg("ferry-pso.bin is from another version or damaged: starting over");
    size_t cap = 0, at = 8;
    while (valid && at + 16 <= db_size) {
        Rec r; memcpy(&r.type, db_data + at, 4); memcpy(&r.len, db_data + at + 4, 4); memcpy(&r.hash, db_data + at + 8, 8);
        if (at + 16 + r.len > db_size) { logmsg("ferry-pso.bin ends mid-record (%zu bytes kept)", at); break; }
        r.p = db_data + at + 16;
        if (*count == cap) { cap = cap ? cap * 2 : 256; Rec *q = realloc(*out, cap * sizeof *q); if (!q) break; *out = q; }
        (*out)[(*count)++] = r;
        map_put(&seen, r.hash, r.type);
        at += 16 + r.len;
    }
    if (record_on) {
        /* Rewrite the valid part (drops a torn tail), then append from there. */
        db = _wfopen(path, valid ? L"r+b" : L"wb");
        if (db) {
            if (!valid) fwrite(hdr, 4, 2, db);
            else { fflush(db); _chsize(_fileno(db), (long)at); fseek(db, 0, SEEK_END); }
        }
    }
}

static Rec *all; static size_t nall; static int loaded, replays;

static void prepare(ID3D12Device *dev) {
    /* Keep this DLL loaded for good: hooked vtables point into it. */
    if (!InterlockedExchange(&pinned, 1)) { HMODULE m; GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN, (LPCWSTR)(void *)prepare, &m); }
    EnterCriticalSection(&prep);
    if (!loaded) { load_db(&all, &nall); loaded = 1; }
    ID3D12Device2 *dev2 = NULL;
    if (FAILED(ID3D12Device_QueryInterface(dev, &IID_ID3D12Device2, (void **)&dev2))) dev2 = NULL;
    /* vkd3d gives ID3D12Device and ID3D12Device2 one vtable: hook it once, as a Device2, or CreatePipelineState is
     * never hooked (the vtable is already known when the Device2 call comes). */
    if (dev2 && *(void **)dev2 == *(void **)dev) hook_object(dev, 1);
    else { hook_object(dev, 0); if (dev2) hook_object(dev2, 1); }
    Orig *od = orig_for(dev), o;
    if (!od) { if (dev2) ID3D12Device2_Release(dev2); LeaveCriticalSection(&prep); return; }
    o = *od;
    if (dev2) { Orig *o2 = orig_for(dev2); if (o2) o.str = o2->str; }
    Rec *recs = all; size_t n = nall;
    /* Games often make a throwaway device first; the cache is rebuilt on each of the first four. */
    if (++replays > 4 || !replay_on) n = 0;
    logmsg("device %p (Device2 %s), %zu records on disk, recording %s", (void *)dev, dev2 ? "yes" : "no", nall, record_on ? "on" : "off");
    Job *j = calloc(1, sizeof *j);
    if (!j) { if (dev2) ID3D12Device2_Release(dev2); LeaveCriticalSection(&prep); return; }
    /* The job owns a reference to each device (dev2's is the QueryInterface one) and the root signatures it makes. */
    ID3D12Device_AddRef(dev); j->dev = dev; j->dev2 = dev2;

    /* Root signatures first, in order: pipelines refer to them. */
    size_t rsn = 0;
    for (size_t i = 0; i < n; i++) if (recs[i].type == REC_ROOTSIG) {
        Rd r = { recs[i].p, recs[i].len, 0, 0, NULL, 0, 0 };
        UINT node = get32(&r); uint32_t len; const void *blob = getblob(&r, &len);
        ID3D12RootSignature *rs = NULL;
        if (!r.bad && SUCCEEDED(o.rs(dev, node, blob, len, &IID_ID3D12RootSignature, (void **)&rs)) && rs) {
            map_put(&j->rs, recs[i].hash, (uint64_t)(uintptr_t)rs);
            rsn++;
        }
        arena_free(&r);
    }
    size_t pn = 0; for (size_t i = 0; i < n; i++) if (recs[i].type != REC_ROOTSIG) pn++;
    if (!pn) { if (n) logmsg("replay: %zu root signatures, no pipelines yet", rsn); else if (!nall) logmsg("replay: nothing recorded yet"); job_free(j); LeaveCriticalSection(&prep); return; }
    j->recs = malloc(sizeof(Rec) * pn);
    if (!j->recs) { job_free(j); LeaveCriticalSection(&prep); return; }
    for (size_t i = 0, k = 0; i < n; i++) if (recs[i].type != REC_ROOTSIG) j->recs[k++] = recs[i];
    j->n = pn; j->o = o;

    SYSTEM_INFO si; GetSystemInfo(&si);
    int threads = si.dwNumberOfProcessors > 2 ? (int)si.dwNumberOfProcessors - 2 : 1;
    if (threads > 12) threads = 12;
    HANDLE th[12]; int started_n = 0;
    DWORD t0 = GetTickCount();
    j->live = threads + 1;   /* + this thread, until it has logged */
    for (int i = 0; i < threads; i++) { th[started_n] = CreateThread(NULL, 0, replay_worker, j, 0, NULL); if (th[started_n]) started_n++; }
    if (started_n < threads) job_leave(j, threads - started_n);
    if (!started_n) { logmsg("replay: no threads"); job_leave(j, 1); LeaveCriticalSection(&prep); return; }
    DWORD w = WaitForMultipleObjects(started_n, th, TRUE, wait_s > 0 ? (DWORD)wait_s * 1000 : 0);
    logmsg("replay: %zu root signatures, %ld/%zu pipelines built (%ld failed) in %lu ms on %d threads%s",
           rsn, j->ok, pn, j->failed, GetTickCount() - t0, started_n,
           w == WAIT_TIMEOUT ? "; the rest continue in the background" : "");
    for (int i = 0; i < started_n; i++) CloseHandle(th[i]);
    job_leave(j, 1);
    LeaveCriticalSection(&prep);
}

/* ---------- exports ---------- */

static FARPROC realproc(const char *name) {
    if (!real) {
        WCHAR p[MAX_PATH]; GetSystemDirectoryW(p, MAX_PATH); wcscat(p, L"\\d3d12.dll");
        real = LoadLibraryW(p);
        if (real == self) { FreeLibrary(real); real = NULL; }
        if (!real) logmsg("couldn't load the real d3d12.dll from %ls (error %lu)", p, GetLastError());
    }
    return real ? GetProcAddress(real, name) : NULL;
}
#define FWD(name, ...) FARPROC f = realproc(#name); if (!f) return E_NOTIMPL;

HRESULT WINAPI ferry_D3D12CreateDevice(IUnknown *adapter, D3D_FEATURE_LEVEL fl, REFIID iid, void **out) {
    FWD(D3D12CreateDevice)
    HRESULT hr = ((HRESULT (WINAPI *)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **))f)(adapter, fl, iid, out);
    if (SUCCEEDED(hr) && out && *out) {
        ID3D12Device *dev = NULL;
        if (SUCCEEDED(IUnknown_QueryInterface((IUnknown *)*out, &IID_ID3D12Device, (void **)&dev)) && dev) {
            prepare(dev);
            ID3D12Device_Release(dev);
        }
    }
    return hr;
}
HRESULT WINAPI ferry_D3D12GetDebugInterface(REFIID iid, void **out) { FWD(D3D12GetDebugInterface) return ((HRESULT (WINAPI *)(REFIID, void **))f)(iid, out); }
HRESULT WINAPI ferry_D3D12SerializeRootSignature(const D3D12_ROOT_SIGNATURE_DESC *d, D3D_ROOT_SIGNATURE_VERSION v, ID3DBlob **b, ID3DBlob **e) {
    FWD(D3D12SerializeRootSignature) return ((HRESULT (WINAPI *)(const D3D12_ROOT_SIGNATURE_DESC *, D3D_ROOT_SIGNATURE_VERSION, ID3DBlob **, ID3DBlob **))f)(d, v, b, e); }
HRESULT WINAPI ferry_D3D12SerializeVersionedRootSignature(const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *d, ID3DBlob **b, ID3DBlob **e) {
    FWD(D3D12SerializeVersionedRootSignature) return ((HRESULT (WINAPI *)(const D3D12_VERSIONED_ROOT_SIGNATURE_DESC *, ID3DBlob **, ID3DBlob **))f)(d, b, e); }
HRESULT WINAPI ferry_D3D12CreateRootSignatureDeserializer(const void *d, SIZE_T n, REFIID iid, void **out) {
    FWD(D3D12CreateRootSignatureDeserializer) return ((HRESULT (WINAPI *)(const void *, SIZE_T, REFIID, void **))f)(d, n, iid, out); }
HRESULT WINAPI ferry_D3D12CreateVersionedRootSignatureDeserializer(const void *d, SIZE_T n, REFIID iid, void **out) {
    FWD(D3D12CreateVersionedRootSignatureDeserializer) return ((HRESULT (WINAPI *)(const void *, SIZE_T, REFIID, void **))f)(d, n, iid, out); }
HRESULT WINAPI ferry_D3D12EnableExperimentalFeatures(UINT n, const IID *iids, void *c, UINT *sz) {
    FWD(D3D12EnableExperimentalFeatures) return ((HRESULT (WINAPI *)(UINT, const IID *, void *, UINT *))f)(n, iids, c, sz); }
HRESULT WINAPI ferry_D3D12GetInterface(REFCLSID clsid, REFIID iid, void **out) {
    FWD(D3D12GetInterface) return ((HRESULT (WINAPI *)(REFCLSID, REFIID, void **))f)(clsid, iid, out); }

static void read_cfg(void) {
    WCHAR path[MAX_PATH]; swprintf(path, MAX_PATH, L"%ls\\ferry-pso.cfg", dir);
    FILE *f = _wfopen(path, L"r"); if (!f) return;
    char line[128];
    while (fgets(line, sizeof line, f)) {
        int v;
        if (sscanf(line, "wait=%d", &v) == 1) wait_s = v < 0 ? 0 : v > 1800 ? 1800 : v;
        if (sscanf(line, "record=%d", &v) == 1) record_on = v != 0;
        if (sscanf(line, "replay=%d", &v) == 1) replay_on = v != 0;
    }
    fclose(f);
}

BOOL WINAPI DllMain(HINSTANCE inst, DWORD reason, void *reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        self = inst;
        DisableThreadLibraryCalls(inst);
        InitializeCriticalSection(&lock); InitializeCriticalSection(&prep);
        GetModuleFileNameW(inst, dir, MAX_PATH);
        WCHAR *slash = wcsrchr(dir, L'\\'); if (slash) *slash = 0;
        read_cfg();
        /* ferrywarm.exe: rebuild everything, however long it takes, and write nothing. */
        WCHAR w[4];
        if (GetEnvironmentVariableW(L"FERRY_PSO_WARM", w, 4) && w[0] == L'1') { wait_s = 1800; record_on = 0; replay_on = 1; }
        WCHAR lp[MAX_PATH]; swprintf(lp, MAX_PATH, L"%ls\\ferry-pso.log", dir);
        logf = _wfopen(lp, L"a");
    }
    return TRUE;
}
