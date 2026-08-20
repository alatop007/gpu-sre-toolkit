import ctypes, glob, os
rt = ctypes.CDLL(glob.glob("/usr/local/cuda/lib64/libcudart.so.1*")[0])
def gi(fn):
    v = ctypes.c_int(); getattr(rt, fn)(ctypes.byref(v)); return v.value
print("  cudaRuntimeGetVersion :", gi("cudaRuntimeGetVersion"))
print("  cudaDriverGetVersion  :", gi("cudaDriverGetVersion"))
n = ctypes.c_int()
err = rt.cudaGetDeviceCount(ctypes.byref(n))
print(f"  cudaGetDeviceCount    : err={err} count={n.value}  ({'OK' if err==0 else 'FAIL, 35=cudaErrorInsufficientDriver'})")
compat = glob.glob("/usr/local/cuda*/compat/libcuda.so.*")
print("  compat libcuda in img :", os.path.basename(compat[0]) if compat else "none")
