import ctypes, sys, time
cuda = ctypes.CDLL("libcuda.so.1")
def ck(r, what):
    if r != 0:
        p = ctypes.c_char_p()
        cuda.cuGetErrorString(r, ctypes.byref(p))
        sys.exit(f"{what} failed: {r} {p.value}")
ck(cuda.cuInit(0), "cuInit")
dev = ctypes.c_int(); ck(cuda.cuDeviceGet(ctypes.byref(dev), 0), "cuDeviceGet")
name = ctypes.create_string_buffer(128)
cuda.cuDeviceGetName(name, 128, dev)
ctx = ctypes.c_void_p(); ck(cuda.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev), "cuCtxCreate")
PTX_TEMPLATE = """.version 7.0
.target sm_TARGET
.address_size 64
.visible .entry burn(.param .u64 p0, .param .u32 p1)
{
    .reg .pred %p1;
    .reg .f32 %f1,%f2;
    .reg .b32 %r1,%r2,%r3;
    .reg .b64 %rd1,%rd2,%rd3;
    ld.param.u64 %rd1, [p0];
    ld.param.u32 %r1, [p1];
    cvta.to.global.u64 %rd2, %rd1;
    mov.f32 %f1, 0f3F800001;
    mov.f32 %f2, 0f3F800000;
    mov.u32 %r2, 0;
LOOP:
    fma.rn.f32 %f2, %f2, %f1, %f1;
    fma.rn.f32 %f2, %f2, %f1, %f1;
    fma.rn.f32 %f2, %f2, %f1, %f1;
    fma.rn.f32 %f2, %f2, %f1, %f1;
    add.s32 %r2, %r2, 1;
    setp.lt.s32 %p1, %r2, %r1;
    @%p1 bra LOOP;
    mov.u32 %r3, %tid.x;
    mul.wide.s32 %rd3, %r3, 4;
    add.s64 %rd3, %rd2, %rd3;
    st.global.f32 [%rd3], %f2;
    ret;
}
"""
# PTX .target must not exceed the device, so ask rather than hardcode: sm_75 fails
# to JIT on a P100 (sm_60) with CUDA_ERROR_INVALID_PTX (218).
maj = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(maj), 75, dev)
mnr = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(mnr), 76, dev)
PTX = PTX_TEMPLATE.replace("sm_TARGET", f"sm_{maj.value}{mnr.value}").encode()
mod = ctypes.c_void_p(); ck(cuda.cuModuleLoadData(ctypes.byref(mod), PTX), "cuModuleLoadData(PTX JIT)")
fn = ctypes.c_void_p(); ck(cuda.cuModuleGetFunction(ctypes.byref(fn), mod, b"burn"), "cuModuleGetFunction")
dptr = ctypes.c_void_p(); ck(cuda.cuMemAlloc_v2(ctypes.byref(dptr), 4096), "cuMemAlloc")
print(f"device: {name.value.decode()}   cc {maj.value}.{mnr.value}, JIT target sm_{maj.value}{mnr.value}", flush=True)
secs = int(sys.argv[1]) if len(sys.argv) > 1 else 60
iters = ctypes.c_uint(2000000)
args = (ctypes.c_void_p * 2)(ctypes.cast(ctypes.byref(dptr), ctypes.c_void_p),
                             ctypes.cast(ctypes.byref(iters), ctypes.c_void_p))
t0 = time.time(); launches = 0
while time.time() - t0 < secs:
    ck(cuda.cuLaunchKernel(fn, 256,1,1, 256,1,1, 0, None, args, None), "cuLaunchKernel")
    ck(cuda.cuCtxSynchronize(), "cuCtxSynchronize")
    launches += 1
print(f"ran {secs}s, {launches} kernel launches of 256x256 threads", flush=True)
