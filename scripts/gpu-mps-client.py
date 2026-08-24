"""One MPS client: a deliberately SMALL kernel, run flat out for N seconds.

Small is the point. The kernel launches few blocks, so a single process cannot
fill the GPU's SMs. That headroom is what MPS exploits and what time-slicing
cannot: without MPS each process gets its own context and the driver interleaves
them, so N processes share the throughput of one. With MPS they funnel through a
single server context and their kernels run genuinely concurrently.

Prints one line: launches completed. The harness sums them across clients.
"""
import ctypes
import sys
import time

BLOCKS = int(sys.argv[1]) if len(sys.argv) > 1 else 2
SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 8.0
ITERS = int(sys.argv[3]) if len(sys.argv) > 3 else 400000

cuda = ctypes.CDLL("libcuda.so.1")


def ck(rc, what):
    if rc != 0:
        p = ctypes.c_char_p()
        cuda.cuGetErrorString(rc, ctypes.byref(p))
        sys.exit(f"{what} failed: {rc} {p.value}")


ck(cuda.cuInit(0), "cuInit")
dev = ctypes.c_int(); ck(cuda.cuDeviceGet(ctypes.byref(dev), 0), "cuDeviceGet")
ctx = ctypes.c_void_p(); ck(cuda.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev), "cuCtxCreate")

maj = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(maj), 75, dev)
mnr = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(mnr), 76, dev)

PTX = ("""
.version 7.0
.target sm_%d%d
.address_size 64
.visible .entry spin(.param .u64 p0, .param .u32 p1)
{
    .reg .pred %%p1;
    .reg .f32 %%f1,%%f2;
    .reg .b32 %%r1,%%r2,%%r3;
    .reg .b64 %%rd1,%%rd2,%%rd3;
    ld.param.u64 %%rd1, [p0];
    ld.param.u32 %%r1, [p1];
    cvta.to.global.u64 %%rd2, %%rd1;
    mov.f32 %%f1, 0f3F800001;
    mov.f32 %%f2, 0f3F800000;
    mov.u32 %%r2, 0;
LOOP:
    fma.rn.f32 %%f2, %%f2, %%f1, %%f1;
    add.s32 %%r2, %%r2, 1;
    setp.lt.s32 %%p1, %%r2, %%r1;
    @%%p1 bra LOOP;
    mov.u32 %%r3, %%tid.x;
    mul.wide.s32 %%rd3, %%r3, 4;
    add.s64 %%rd3, %%rd2, %%rd3;
    st.global.f32 [%%rd3], %%f2;
    ret;
}
""" % (maj.value, mnr.value)).encode()

mod = ctypes.c_void_p(); ck(cuda.cuModuleLoadData(ctypes.byref(mod), PTX), "cuModuleLoadData")
fn = ctypes.c_void_p(); ck(cuda.cuModuleGetFunction(ctypes.byref(fn), mod, b"spin"), "cuModuleGetFunction")
dptr = ctypes.c_void_p(); ck(cuda.cuMemAlloc_v2(ctypes.byref(dptr), 4096), "cuMemAlloc")

iters = ctypes.c_uint(ITERS)
args = (ctypes.c_void_p * 2)(
    ctypes.cast(ctypes.byref(dptr), ctypes.c_void_p),
    ctypes.cast(ctypes.byref(iters), ctypes.c_void_p),
)

t0 = time.time()
launches = 0
while time.time() - t0 < SECONDS:
    ck(cuda.cuLaunchKernel(fn, BLOCKS, 1, 1, 128, 1, 1, 0, None, args, None), "cuLaunchKernel")
    ck(cuda.cuCtxSynchronize(), "cuCtxSynchronize")
    launches += 1
print(launches, flush=True)
