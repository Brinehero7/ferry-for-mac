/*
 * Ferry Vulkan pipeline cache: a pass-through libvulkan.1.dylib for the Vulkan layers (vkd3d, DXVK, WineD3D-Vulkan).
 *
 * Measured (vkd3d, 600-step pixel shader, first draw): 1,945 ms cold; 99 ms on a later run with only macOS's Metal cache;
 * 4.5 ms with this cache, which also skips MoltenVK's SPIR-V -> MSL translation.
 *
 * Ferry's engine has no Vulkan loader: Wine's win32u opens MoltenVK directly as libvulkan.1.dylib, and CodeWeavers'
 * win32u lets CX_LIBVULKAN name another file. Ferry points CX_LIBVULKAN here for Vulkan layers; this library opens the
 * real MoltenVK (FERRY_VK_REAL) and hands every call to it, except these:
 *   vkCreateDevice            also makes a pipeline cache seeded from disk (FERRY_VK_CACHE_DIR/<exe>.ferryvk)
 *   vkCreatePipelineCache     an empty cache the game or layer makes is seeded from the same data
 *   vkCreate*Pipelines        a pipeline made without a cache uses Ferry's
 *   vkDestroyPipelineCache    a seeded cache is merged into Ferry's before it goes
 *   vkDestroyDevice           saves, then destroys
 * and saves in the background after new pipelines (at most every 15 s), because games are often killed, not closed.
 * MoltenVK's cache data holds its SPIR-V -> Metal shader translations; the header MoltenVK checks (vendor, device,
 * cache UUID) makes it ignore data from another GPU or MoltenVK build. Ferry's own header + checksum keeps a torn or
 * damaged file from ever reaching MoltenVK. Any failure here falls back to plain pass-through.
 */
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <crt_externs.h>

/* ---- the few Vulkan types used (vulkan_core.h layout, 64-bit) ---- */
typedef int32_t VkResult;
typedef uint32_t VkFlags;
typedef struct VkInstance_T *VkInstance;
typedef struct VkPhysicalDevice_T *VkPhysicalDevice;
typedef struct VkDevice_T *VkDevice;
typedef struct VkPipelineCache_T *VkPipelineCache;
typedef struct VkPipeline_T *VkPipeline;
typedef void (*PFN_vkVoidFunction)(void);
typedef struct { int sType; const void *pNext; VkFlags flags; size_t initialDataSize; const void *pInitialData; } VkPipelineCacheCreateInfo;
#define VK_SUCCESS 0
#define VK_INCOMPLETE 5
#define VK_ERROR_INITIALIZATION_FAILED (-3)
#define VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO 17
#define VK_PIPELINE_CACHE_CREATE_EXTERNALLY_SYNCHRONIZED_BIT 0x1

typedef PFN_vkVoidFunction (*PFN_GIPA)(VkInstance, const char *);
typedef PFN_vkVoidFunction (*PFN_GDPA)(VkDevice, const char *);
typedef VkResult (*PFN_CreateDevice)(VkPhysicalDevice, const void *, const void *, VkDevice *);
typedef void (*PFN_DestroyDevice)(VkDevice, const void *);
typedef VkResult (*PFN_CreateCache)(VkDevice, const VkPipelineCacheCreateInfo *, const void *, VkPipelineCache *);
typedef void (*PFN_DestroyCache)(VkDevice, VkPipelineCache, const void *);
typedef VkResult (*PFN_GetCacheData)(VkDevice, VkPipelineCache, size_t *, void *);
typedef VkResult (*PFN_MergeCaches)(VkDevice, VkPipelineCache, uint32_t, const VkPipelineCache *);
typedef VkResult (*PFN_CreatePipes)(VkDevice, VkPipelineCache, uint32_t, const void *, const void *, VkPipeline *);

static void *real;
static PFN_GIPA r_gipa;
static PFN_GDPA r_gdpa;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static char path[1024];          /* the cache file; empty = caching off */
static FILE *logf;
static int trace;                /* FERRY_VK_TRACE: log each pipeline call's time */
static uint8_t *disk; static size_t disk_n;   /* MoltenVK's data from the file, loaded once */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

#define MAGIC 0x4B565946u   /* "FYVK" */
#define VERSION 1u
#define MAX_FILE ((size_t)1 << 30)

static void logmsg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logmsg(const char *fmt, ...) {
    if (!logf) return;
    va_list a; va_start(a, fmt);
    time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
    pthread_mutex_lock(&mu);
    fprintf(logf, "%02d:%02d:%02d [%d] ", tm.tm_hour, tm.tm_min, tm.tm_sec, (int)getpid());
    vfprintf(logf, fmt, a); fputc('\n', logf); fflush(logf);
    pthread_mutex_unlock(&mu);
    va_end(a);
}

static uint64_t fnv(const uint8_t *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x100000001b3ull; }
    return h;
}

/* The game's exe name, as Wine shows it (argv[0] is the Windows path, e.g. C:\Games\Foo\foo.exe). */
static void exe_name(char *out, size_t n) {
    char **argv = *_NSGetArgv(); const char *a = argv && argv[0] ? argv[0] : "";
    const char *s = a, *p;
    for (p = a; *p; p++) if (*p == '\\' || *p == '/') s = p + 1;
    size_t k = 0;
    for (p = s; *p && k + 1 < n; p++) {
        char c = *p;
        out[k++] = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' || c == ' ' ? c : '_';
    }
    out[k] = 0;
    if (!k) snprintf(out, n, "unknown");
}

static void load_disk(void) {
    FILE *f = fopen(path, "rb");
    if (!f) { logmsg("no saved cache yet (%s)", path); return; }
    uint32_t hdr[2]; uint64_t len, sum;
    if (fread(hdr, 4, 2, f) == 2 && hdr[0] == MAGIC && hdr[1] == VERSION && fread(&len, 8, 1, f) == 1 && fread(&sum, 8, 1, f) == 1
        && len > 0 && len <= MAX_FILE) {
        uint8_t *d = malloc(len);
        if (d && fread(d, 1, len, f) == len && fnv(d, len) == sum) { disk = d; disk_n = len; }
        else free(d);
    }
    fclose(f);
    if (disk) logmsg("loaded %zu bytes of saved pipeline data", disk_n);
    else logmsg("saved cache unreadable or damaged: starting over");
}

/* At exit: games often end without destroying their device. Registered after MoltenVK is loaded, so it runs before
 * MoltenVK's own exit-time destructors (atexit and __cxa_atexit run in reverse order of registration). */
static void at_exit(void);

static void init(void) {
    const char *rp = getenv("FERRY_VK_REAL");
    real = dlopen(rp && *rp ? rp : "libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!real) return;
    r_gipa = (PFN_GIPA)dlsym(real, "vkGetInstanceProcAddr");
    r_gdpa = (PFN_GDPA)dlsym(real, "vkGetDeviceProcAddr");
    trace = getenv("FERRY_VK_TRACE") != NULL;
    const char *dir = getenv("FERRY_VK_CACHE_DIR");
    if (!dir || !*dir || !r_gdpa) return;
    char exe[256]; exe_name(exe, sizeof exe);
    snprintf(path, sizeof path, "%s/%s.ferryvk", dir, exe);
    char lp[1100]; snprintf(lp, sizeof lp, "%s/ferry-vkcache.log", dir);
    logf = fopen(lp, "a");
    load_disk();
    atexit(at_exit);
}

/* ---- per-device state ---- */
typedef struct Dev {
    struct Dev *next;
    VkDevice dev;
    VkPipelineCache ours;
    VkPipelineCache tracked[64]; int ntracked;   /* seeded caches made by the game or layer */
    PFN_DestroyDevice destroy;
    PFN_CreateCache create_cache; PFN_DestroyCache destroy_cache;
    PFN_GetCacheData get_data; PFN_MergeCaches merge;
    PFN_CreatePipes gfx, cmp;
    atomic_int saving; atomic_int fresh;   /* pipelines made since the last save */
    time_t last_save;
    size_t last_size;
} Dev;
static Dev *devs;

static Dev *find(VkDevice d) {
    pthread_mutex_lock(&mu);
    Dev *x = devs; while (x && x->dev != d) x = x->next;
    pthread_mutex_unlock(&mu);
    return x;
}

/* Writes Ferry's cache and every seeded one to disk. They are merged into a temporary cache only this function touches:
 * merging into Ferry's own would need it exclusive (vkMergePipelineCaches' dstCache is externally synchronized), and the
 * game may be making pipelines with it on another thread. Temp file + rename: a kill mid-write loses nothing. */
static void save(Dev *x, const char *why) {
    if (!*path || !x->ours || !x->merge) return;
    pthread_mutex_lock(&mu);
    int n = x->ntracked; VkPipelineCache src[65]; memcpy(src, x->tracked, sizeof(VkPipelineCache) * n);
    pthread_mutex_unlock(&mu);
    src[n++] = x->ours;
    VkPipelineCacheCreateInfo ci = { VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, NULL, 0, 0, NULL };
    VkPipelineCache all = NULL;
    if (x->create_cache(x->dev, &ci, NULL, &all) != VK_SUCCESS || !all) return;
    size_t len = 0; uint8_t *d = NULL;
    if (x->merge(x->dev, all, (uint32_t)n, src) == VK_SUCCESS && x->get_data(x->dev, all, &len, NULL) == VK_SUCCESS
        && len && len <= MAX_FILE && len != x->last_size && (d = malloc(len))) {
        VkResult r = x->get_data(x->dev, all, &len, d);
        if (r == VK_SUCCESS || r == VK_INCOMPLETE) {
            char tmp[1100]; snprintf(tmp, sizeof tmp, "%s.%d.tmp", path, (int)getpid());
            FILE *f = fopen(tmp, "wb");
            if (f) {
                uint32_t hdr[2] = { MAGIC, VERSION }; uint64_t l = len, s = fnv(d, len);
                int ok = fwrite(hdr, 4, 2, f) == 2 && fwrite(&l, 8, 1, f) == 1 && fwrite(&s, 8, 1, f) == 1 && fwrite(d, 1, len, f) == len;
                ok = (fclose(f) == 0) && ok;
                if (ok && rename(tmp, path) == 0) { x->last_size = len; logmsg("saved %zu bytes (%s)", len, why); }
                else unlink(tmp);
            }
        }
    }
    free(d);
    x->destroy_cache(x->dev, all, NULL);
}

static void at_exit(void) {
    pthread_mutex_lock(&mu);
    Dev *list[16]; int n = 0;
    for (Dev *x = devs; x && n < 16; x = x->next) list[n++] = x;
    pthread_mutex_unlock(&mu);
    for (int i = 0; i < n; i++) {
        while (atomic_load(&list[i]->saving)) usleep(1000);
        save(list[i], "process exit");   /* writes nothing when the data didn't change */
    }
}

static void *saver(void *arg) {
    Dev *x = arg;
    save(x, "background");
    atomic_store(&x->saving, 0);
    return NULL;
}

static void maybe_save(Dev *x, uint32_t made) {
    if (!*path) return;
    atomic_fetch_add(&x->fresh, (int)made);
    time_t now = time(NULL);
    if (now - x->last_save < 15 || atomic_load(&x->fresh) == 0) return;
    int expect = 0;
    if (!atomic_compare_exchange_strong(&x->saving, &expect, 1)) return;
    x->last_save = now; atomic_store(&x->fresh, 0);
    pthread_t th;
    if (pthread_create(&th, NULL, saver, x) == 0) pthread_detach(th); else atomic_store(&x->saving, 0);
}

/* ---- hooks ---- */
static VkResult h_create_device(VkPhysicalDevice pd, const void *info, const void *alloc, VkDevice *out);

static VkResult create_seeded(Dev *x, VkPipelineCache *out) {
    VkPipelineCacheCreateInfo ci = { VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO, NULL, 0, disk_n, disk };
    VkResult r = x->create_cache(x->dev, &ci, NULL, out);
    if (r != VK_SUCCESS && disk) {   /* MoltenVK refused the data: start empty */
        ci.initialDataSize = 0; ci.pInitialData = NULL;
        r = x->create_cache(x->dev, &ci, NULL, out);
    }
    return r;
}

static VkResult h_create_cache(VkDevice d, const VkPipelineCacheCreateInfo *ci, const void *alloc, VkPipelineCache *out) {
    Dev *x = find(d);
    if (!x || !x->create_cache) return ((PFN_CreateCache)r_gdpa(d, "vkCreatePipelineCache"))(d, ci, alloc, out);
    if (!ci || ci->initialDataSize || !x->ours) return x->create_cache(d, ci, alloc, out);
    /* An empty cache is seeded when there is saved data, and tracked either way: on a game's first run there is none,
     * and what the layer builds into its own cache must still reach the disk. */
    VkResult r = VK_ERROR_INITIALIZATION_FAILED;
    if (disk) { VkPipelineCacheCreateInfo c = *ci; c.initialDataSize = disk_n; c.pInitialData = disk; r = x->create_cache(d, &c, alloc, out); }
    if (r != VK_SUCCESS) r = x->create_cache(d, ci, alloc, out);
    if (r != VK_SUCCESS) return r;
    /* Saving reads tracked caches from a background thread: not one the caller promised to use from one thread only. */
    if (!(ci->flags & VK_PIPELINE_CACHE_CREATE_EXTERNALLY_SYNCHRONIZED_BIT)) {
        pthread_mutex_lock(&mu);
        if (x->ntracked < 64) x->tracked[x->ntracked++] = *out;
        pthread_mutex_unlock(&mu);
    }
    return r;
}

static void h_destroy_cache(VkDevice d, VkPipelineCache c, const void *alloc) {
    Dev *x = find(d);
    if (!x || !x->destroy_cache) { ((PFN_DestroyCache)r_gdpa(d, "vkDestroyPipelineCache"))(d, c, alloc); return; }
    int was = 0;
    pthread_mutex_lock(&mu);
    for (int i = 0; i < x->ntracked; i++) if (x->tracked[i] == c) { x->tracked[i] = x->tracked[--x->ntracked]; was = 1; break; }
    pthread_mutex_unlock(&mu);
    while (atomic_load(&x->saving)) usleep(1000);   /* a background save may be reading it */
    if (was) {   /* its pipelines go to disk now, while it still exists */
        pthread_mutex_lock(&mu); if (x->ntracked < 64) x->tracked[x->ntracked++] = c; pthread_mutex_unlock(&mu);
        save(x, "cache closed");
        pthread_mutex_lock(&mu); x->ntracked--; pthread_mutex_unlock(&mu);
    }
    x->destroy_cache(d, c, alloc);
}

static VkResult h_gfx(VkDevice d, VkPipelineCache c, uint32_t n, const void *infos, const void *alloc, VkPipeline *out) {
    Dev *x = find(d);
    if (!x || !x->gfx) return ((PFN_CreatePipes)r_gdpa(d, "vkCreateGraphicsPipelines"))(d, c, n, infos, alloc, out);
    struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
    VkResult r = x->gfx(d, c ? c : x->ours, n, infos, alloc, out);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    if (trace) logmsg("gfx x%u: %.2f ms (cache %s)", n, (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6, c ? "theirs" : "ours");
    if (r == VK_SUCCESS && x->ours) maybe_save(x, n);
    return r;
}
static VkResult h_cmp(VkDevice d, VkPipelineCache c, uint32_t n, const void *infos, const void *alloc, VkPipeline *out) {
    Dev *x = find(d);
    if (!x || !x->cmp) return ((PFN_CreatePipes)r_gdpa(d, "vkCreateComputePipelines"))(d, c, n, infos, alloc, out);
    VkResult r = x->cmp(d, c ? c : x->ours, n, infos, alloc, out);
    if (r == VK_SUCCESS && x->ours) maybe_save(x, n);
    return r;
}

static void h_destroy_device(VkDevice d, const void *alloc) {
    Dev *x = find(d);
    if (!x || !x->destroy) { ((PFN_DestroyDevice)r_gdpa(d, "vkDestroyDevice"))(d, alloc); return; }
    while (atomic_load(&x->saving)) usleep(1000);
    save(x, "device closed");
    pthread_mutex_lock(&mu);
    Dev **pp = &devs; while (*pp && *pp != x) pp = &(*pp)->next; if (*pp) *pp = x->next;
    pthread_mutex_unlock(&mu);
    if (x->ours && x->destroy_cache) x->destroy_cache(d, x->ours, NULL);
    x->destroy(d, alloc);
    free(x);
}

static PFN_vkVoidFunction hook_for(const char *n) {
    if (!*path) return NULL;
    if (!strcmp(n, "vkCreateDevice")) return (PFN_vkVoidFunction)h_create_device;
    if (!strcmp(n, "vkDestroyDevice")) return (PFN_vkVoidFunction)h_destroy_device;
    if (!strcmp(n, "vkCreatePipelineCache")) return (PFN_vkVoidFunction)h_create_cache;
    if (!strcmp(n, "vkDestroyPipelineCache")) return (PFN_vkVoidFunction)h_destroy_cache;
    if (!strcmp(n, "vkCreateGraphicsPipelines")) return (PFN_vkVoidFunction)h_gfx;
    if (!strcmp(n, "vkCreateComputePipelines")) return (PFN_vkVoidFunction)h_cmp;
    return NULL;
}

static VkInstance last_instance;   /* vkCreateDevice comes with no instance: the real one is looked up from this */

static VkResult h_create_device(VkPhysicalDevice pd, const void *info, const void *alloc, VkDevice *out) {
    PFN_CreateDevice cd = (PFN_CreateDevice)r_gipa(last_instance, "vkCreateDevice");
    if (!cd) return VK_ERROR_INITIALIZATION_FAILED;
    VkResult r = cd(pd, info, alloc, out);
    if (r != VK_SUCCESS) return r;
    Dev *x = calloc(1, sizeof *x);
    if (!x) return r;
    VkDevice d = *out; x->dev = d;
    x->destroy = (PFN_DestroyDevice)r_gdpa(d, "vkDestroyDevice");
    x->create_cache = (PFN_CreateCache)r_gdpa(d, "vkCreatePipelineCache");
    x->destroy_cache = (PFN_DestroyCache)r_gdpa(d, "vkDestroyPipelineCache");
    x->get_data = (PFN_GetCacheData)r_gdpa(d, "vkGetPipelineCacheData");
    x->merge = (PFN_MergeCaches)r_gdpa(d, "vkMergePipelineCaches");
    x->gfx = (PFN_CreatePipes)r_gdpa(d, "vkCreateGraphicsPipelines");
    x->cmp = (PFN_CreatePipes)r_gdpa(d, "vkCreateComputePipelines");
    if (!x->destroy || !x->create_cache || !x->destroy_cache || !x->get_data || !x->gfx || !x->cmp) {
        /* Can't hook this device safely: it must still work. Its calls reach h_* only through a device lookup, which
         * fails closed, so keep a record that just forwards. */
        logmsg("device functions missing: no cache for this device");
    } else if (create_seeded(x, &x->ours) != VK_SUCCESS) {
        x->ours = NULL; logmsg("couldn't make a pipeline cache: no cache for this device");
    } else {
        logmsg("device %p: cache ready (%zu bytes from disk)", (void *)d, disk_n);
    }
    x->last_size = disk_n;
    x->last_save = time(NULL);
    pthread_mutex_lock(&mu); x->next = devs; devs = x; pthread_mutex_unlock(&mu);
    return r;
}

typedef VkResult (*PFN_CreateInstance)(const void *, const void *, VkInstance *);
static VkResult h_create_instance(const void *info, const void *alloc, VkInstance *out) {
    PFN_CreateInstance ci = (PFN_CreateInstance)r_gipa(NULL, "vkCreateInstance");
    if (!ci) return VK_ERROR_INITIALIZATION_FAILED;
    VkResult r = ci(info, alloc, out);
    if (r == VK_SUCCESS) last_instance = *out;
    return r;
}

/* ---- exports ---- */
__attribute__((visibility("default"))) PFN_vkVoidFunction vkGetDeviceProcAddr(VkDevice dev, const char *name);
__attribute__((visibility("default"))) PFN_vkVoidFunction vkGetInstanceProcAddr(VkInstance inst, const char *name) {
    pthread_once(&once, init);
    if (!r_gipa || !name) return NULL;
    PFN_vkVoidFunction real_fn = r_gipa(inst, name);
    if (!real_fn) return NULL;   /* never offer what MoltenVK doesn't */
    if (!strcmp(name, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)vkGetInstanceProcAddr;
    if (!strcmp(name, "vkCreateInstance")) return *path ? (PFN_vkVoidFunction)h_create_instance : real_fn;
    if (!strcmp(name, "vkGetDeviceProcAddr")) return *path ? (PFN_vkVoidFunction)vkGetDeviceProcAddr : real_fn;
    PFN_vkVoidFunction h = hook_for(name);
    return h ? h : real_fn;
}

__attribute__((visibility("default"))) PFN_vkVoidFunction vkGetDeviceProcAddr(VkDevice dev, const char *name) {
    pthread_once(&once, init);
    if (!r_gdpa || !name) return NULL;
    PFN_vkVoidFunction real_fn = r_gdpa(dev, name);
    if (!real_fn) return NULL;
    if (!strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)vkGetDeviceProcAddr;
    PFN_vkVoidFunction h = hook_for(name);
    if (h == (PFN_vkVoidFunction)h_create_device) return real_fn;
    Dev *x = h ? find(dev) : NULL;
    return (x && x->ours) ? h : real_fn;
}
