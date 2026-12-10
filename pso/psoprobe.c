/* Headless check for Ferry's d3d12 pre-cache: makes one root signature and three pipelines (graphics desc, compute
 * desc, pipeline state stream) the way a game would. No window, no swap chain. Prints what worked. */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <stdio.h>

/* "heavy" on the command line: a long pixel shader, so creating its pipeline takes measurable time. */
static int heavy; static const char *seed = "0";   /* "heavy <n>": a different shader per n */
static const char *src =
    "float4 vs(float3 p : POSITION) : SV_Position { return float4(p, 1); }\n"
    "#ifdef HEAVY\n"
    "float4 ps(float4 q : SV_Position) : SV_Target { float4 c = q * 0.001; [unroll] for (int i = 0; i < 600; i++) "
    "{ c = sin(c * 1.7 + float4(i, i * 0.5, i * 0.25, 1)) + cos(c.yzwx * 0.9); c.xy = mul(float2x2(c.z, c.w, -c.w, c.z), c.xy); } c.x += SEED * 1e-7; return c; }\n"
    "#else\n"
    "float4 ps() : SV_Target { return float4(1, 0.5, 0, 1); }\n"
    "#endif\n"
    "RWBuffer<uint> o : register(u0);\n"
    "[numthreads(8,1,1)] void cs(uint3 i : SV_DispatchThreadID) { o[i.x] = i.x; }\n";

static ID3DBlob *compile(const char *entry, const char *target) {
    ID3DBlob *b = NULL, *err = NULL;
    D3D_SHADER_MACRO m[] = { { "HEAVY", "1" }, { "SEED", seed }, { NULL, NULL } };
    HRESULT hr = D3DCompile(src, strlen(src), NULL, heavy ? m : NULL, NULL, entry, target, 0, 0, &b, &err);
    if (FAILED(hr)) { printf("compile %s: 0x%08lx %s\n", entry, hr, err ? (char *)ID3D10Blob_GetBufferPointer(err) : ""); return NULL; }
    return b;
}

static double now_ms(void) { LARGE_INTEGER f, c; QueryPerformanceFrequency(&f); QueryPerformanceCounter(&c); return c.QuadPart * 1000.0 / f.QuadPart; }

/* Records one draw with the pipeline and waits for the GPU. Some layers (vkd3d) build the real GPU pipeline only here,
 * so "first draw" is where their compile cost shows. */
static void first_draw(ID3D12Device *dev, ID3D12RootSignature *rs, ID3D12PipelineState *p) {
    D3D12_COMMAND_QUEUE_DESC qd = { D3D12_COMMAND_LIST_TYPE_DIRECT, 0, 0, 0 };
    ID3D12CommandQueue *q = NULL; ID3D12CommandAllocator *al = NULL; ID3D12GraphicsCommandList *l = NULL;
    ID3D12DescriptorHeap *heap = NULL; ID3D12Resource *rt = NULL; ID3D12Fence *f = NULL;
    D3D12_DESCRIPTOR_HEAP_DESC hd = { D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1, 0, 0 };
    D3D12_HEAP_PROPERTIES hp = { D3D12_HEAP_TYPE_DEFAULT, 0, 0, 1, 1 };
    D3D12_RESOURCE_DESC rd = { D3D12_RESOURCE_DIMENSION_TEXTURE2D, 0, 64, 64, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, { 1, 0 }, D3D12_TEXTURE_LAYOUT_UNKNOWN, D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET };
    if (FAILED(ID3D12Device_CreateCommandQueue(dev, &qd, &IID_ID3D12CommandQueue, (void **)&q))
        || FAILED(ID3D12Device_CreateCommandAllocator(dev, D3D12_COMMAND_LIST_TYPE_DIRECT, &IID_ID3D12CommandAllocator, (void **)&al))
        || FAILED(ID3D12Device_CreateCommandList(dev, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, al, NULL, &IID_ID3D12GraphicsCommandList, (void **)&l))
        || FAILED(ID3D12Device_CreateDescriptorHeap(dev, &hd, &IID_ID3D12DescriptorHeap, (void **)&heap))
        || FAILED(ID3D12Device_CreateCommittedResource(dev, &hp, 0, &rd, D3D12_RESOURCE_STATE_RENDER_TARGET, NULL, &IID_ID3D12Resource, (void **)&rt))
        || FAILED(ID3D12Device_CreateFence(dev, 0, 0, &IID_ID3D12Fence, (void **)&f))) { printf("first draw: setup failed\n"); return; }
    D3D12_CPU_DESCRIPTOR_HANDLE h; heap->lpVtbl->GetCPUDescriptorHandleForHeapStart(heap, &h);   /* aggregate return: the C ABI form */
    ID3D12Device_CreateRenderTargetView(dev, rt, NULL, h);
    D3D12_VIEWPORT vp = { 0, 0, 64, 64, 0, 1 }; D3D12_RECT sc = { 0, 0, 64, 64 };
    double t = now_ms();
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(l, rs);
    ID3D12GraphicsCommandList_SetPipelineState(l, p);
    ID3D12GraphicsCommandList_OMSetRenderTargets(l, 1, &h, FALSE, NULL);
    ID3D12GraphicsCommandList_RSSetViewports(l, 1, &vp); ID3D12GraphicsCommandList_RSSetScissorRects(l, 1, &sc);
    ID3D12GraphicsCommandList_IASetPrimitiveTopology(l, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D12GraphicsCommandList_DrawInstanced(l, 3, 1, 0, 0);
    ID3D12GraphicsCommandList_Close(l);
    ID3D12CommandQueue_ExecuteCommandLists(q, 1, (ID3D12CommandList **)&l);
    ID3D12CommandQueue_Signal(q, f, 1);
    HANDLE ev = CreateEventA(NULL, FALSE, FALSE, NULL); ID3D12Fence_SetEventOnCompletion(f, 1, ev);
    DWORD w = WaitForSingleObject(ev, 20000);
    printf("first draw: %s (%.1f ms)\n", w == WAIT_OBJECT_0 ? "done" : "timed out", now_ms() - t);
}

int main(int argc, char **argv) {
    heavy = argc > 1 && !strcmp(argv[1], "heavy");
    if (heavy && argc > 2) seed = argv[2];
    ID3D12Device *dev = NULL;
    HRESULT hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&dev);
    printf("device: 0x%08lx\n", hr);
    if (FAILED(hr)) return 1;
    ID3DBlob *vs = compile("vs", "vs_5_0"), *ps = compile("ps", "ps_5_0"), *cs = compile("cs", "cs_5_0");
    if (!vs || !ps || !cs) return 2;

    D3D12_DESCRIPTOR_RANGE range = { D3D12_DESCRIPTOR_RANGE_TYPE_UAV, 1, 0, 0, 0 };
    D3D12_ROOT_PARAMETER param; memset(&param, 0, sizeof param);
    param.ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    param.DescriptorTable.NumDescriptorRanges = 1; param.DescriptorTable.pDescriptorRanges = &range;
    D3D12_ROOT_SIGNATURE_DESC rsd = { 1, &param, 0, NULL, D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT };
    ID3DBlob *rsb = NULL, *err = NULL;
    hr = D3D12SerializeRootSignature(&rsd, D3D_ROOT_SIGNATURE_VERSION_1, &rsb, &err);
    ID3D12RootSignature *rs = NULL;
    if (SUCCEEDED(hr)) hr = ID3D12Device_CreateRootSignature(dev, 0, ID3D10Blob_GetBufferPointer(rsb), ID3D10Blob_GetBufferSize(rsb), &IID_ID3D12RootSignature, (void **)&rs);
    printf("root signature: 0x%08lx\n", hr);
    if (FAILED(hr)) return 3;

    D3D12_INPUT_ELEMENT_DESC il = { "POSITION", 0, DXGI_FORMAT_R32G32B32_FLOAT, 0, 0, D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0 };
    D3D12_GRAPHICS_PIPELINE_STATE_DESC g; memset(&g, 0, sizeof g);
    g.pRootSignature = rs;
    g.VS.pShaderBytecode = ID3D10Blob_GetBufferPointer(vs); g.VS.BytecodeLength = ID3D10Blob_GetBufferSize(vs);
    g.PS.pShaderBytecode = ID3D10Blob_GetBufferPointer(ps); g.PS.BytecodeLength = ID3D10Blob_GetBufferSize(ps);
    g.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    g.SampleMask = 0xffffffff;
    g.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID; g.RasterizerState.CullMode = D3D12_CULL_MODE_BACK; g.RasterizerState.DepthClipEnable = TRUE;
    g.InputLayout.pInputElementDescs = &il; g.InputLayout.NumElements = 1;
    g.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    g.NumRenderTargets = 1; g.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM; g.SampleDesc.Count = 1;
    ID3D12PipelineState *p = NULL;
    double t = now_ms();
    hr = ID3D12Device_CreateGraphicsPipelineState(dev, &g, &IID_ID3D12PipelineState, (void **)&p);
    printf("graphics pipeline: 0x%08lx (%.1f ms)\n", hr, now_ms() - t);
    if (p) { first_draw(dev, rs, p); ID3D12PipelineState_Release(p); }

    D3D12_COMPUTE_PIPELINE_STATE_DESC c; memset(&c, 0, sizeof c);
    c.pRootSignature = rs; c.CS.pShaderBytecode = ID3D10Blob_GetBufferPointer(cs); c.CS.BytecodeLength = ID3D10Blob_GetBufferSize(cs);
    p = NULL; hr = ID3D12Device_CreateComputePipelineState(dev, &c, &IID_ID3D12PipelineState, (void **)&p);
    printf("compute pipeline: 0x%08lx\n", hr); if (p) ID3D12PipelineState_Release(p);

    ID3D12Device2 *d2 = NULL;
    if (SUCCEEDED(ID3D12Device_QueryInterface(dev, &IID_ID3D12Device2, (void **)&d2))) {
        /* The same graphics pipeline as a stream, but with a second render target format, so it's a new pipeline. */
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; ID3D12RootSignature *v; } s_rs = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE, rs };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; D3D12_SHADER_BYTECODE v; } s_vs = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS, g.VS }, s_ps = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, g.PS };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; D3D12_INPUT_LAYOUT_DESC v; } s_il = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT, g.InputLayout };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; D3D12_PRIMITIVE_TOPOLOGY_TYPE v; } s_pt = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY, D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; struct D3D12_RT_FORMAT_ARRAY v; } s_rt = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS, { { DXGI_FORMAT_R16G16B16A16_FLOAT }, 1 } };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; D3D12_RASTERIZER_DESC v; } s_rz = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER, g.RasterizerState };
        struct __attribute__((aligned(8))) { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE t; D3D12_BLEND_DESC v; } s_bl = { D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, g.BlendState };
        unsigned char stream[sizeof s_rs + sizeof s_vs + sizeof s_ps + sizeof s_il + sizeof s_pt + sizeof s_rt + sizeof s_rz + sizeof s_bl];
        size_t at = 0;
#define ADD(x) memcpy(stream + at, &x, sizeof x); at += sizeof x;
        ADD(s_rs) ADD(s_vs) ADD(s_ps) ADD(s_il) ADD(s_pt) ADD(s_rt) ADD(s_rz) ADD(s_bl)
        D3D12_PIPELINE_STATE_STREAM_DESC sd = { at, stream };
        p = NULL; t = now_ms(); hr = ID3D12Device2_CreatePipelineState(d2, &sd, &IID_ID3D12PipelineState, (void **)&p);
        printf("stream pipeline: 0x%08lx (%.1f ms)\n", hr, now_ms() - t); if (p) ID3D12PipelineState_Release(p);
        ID3D12Device2_Release(d2);
    } else printf("stream pipeline: no ID3D12Device2\n");
    ID3D12Device_Release(dev);
    return 0;
}
