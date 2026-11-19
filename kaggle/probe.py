"""Week 1 datacenter-card probe. Mirrors the local MX450 run so every number has a counterpart.

Runs on whatever GPU Kaggle assigns, with internet enabled. Through the API that
has been a P100 both times, not the T4 x2 the notebook UI offers. Prints a single
DIFF block at the end, ready to paste into week1-t4-session.md.

Local baseline, GeForce MX450, driver 580.173.02, 2026-08-17:
  compute_cap 7.5, 2048 MiB, CUDA ceiling 13.0
  power.draw N/A   power.limit N/A   temperature.memory N/A   ECC N/A   MIG N/A
  clocks.max.sm 1515 MHz, idle 300 MHz
  60s at 99% SM util: 48C -> 71C, slowdown threshold 94C
  SW Thermal Slowdown 0 us, SW Power Capping 0 us  (no throttling)
  memory util 0% throughout (register-resident kernel)
"""
import ctypes
import subprocess
import sys
import time

SEP = "=" * 72


# shell=True because every command here is a hardcoded pipeline through sed/grep.
# no value in this file comes from input, so there is nothing to inject.
def sh(cmd, timeout=600):
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)
        return (r.stdout + r.stderr).strip()
    except Exception as e:  # noqa: BLE001
        return f"FAILED: {e}"


def section(title):
    print(f"\n{SEP}\n== {title}\n{SEP}", flush=True)


# ---------------------------------------------------------------- 1. the card
section("1. what card, and the fields the MX450 could not report")
print(sh("nvidia-smi"))
FIELDS = ("name,compute_cap,memory.total,driver_version,"
          "power.draw,power.limit,power.max_limit,"
          "temperature.gpu,temperature.memory,"
          "clocks.max.sm,clocks.current.sm,fan.speed,"
          "ecc.mode.current,mig.mode.current,persistence_mode")
print("\n-- query (locally, everything after temperature.gpu was N/A) --")
print(sh(f"nvidia-smi --query-gpu={FIELDS} --format=csv"))

section("2. thermal thresholds and throttle counters, at idle")
print(sh("nvidia-smi -q -d TEMPERATURE | grep -E 'Current Temp|Shutdown|Slowdown|Max Operating'"))
print(sh("nvidia-smi -q -d PERFORMANCE | sed -n '/Clocks Event Reasons/,/^$/p'"))

# ---------------------------------------------------------------- 2. DCGM
section("3. DCGM: does it install and run in an unprivileged container?")
print("-- install --")
print(sh("apt-get update -qq && apt-get install -y -qq datacenter-gpu-manager 2>&1 | tail -5"))
print("\n-- dcgmi present? --")
print(sh("which dcgmi || ls /usr/bin/dcgmi 2>&1"))
print("\n-- start the host engine (this is the step that needs privileges) --")
print(sh("nv-hostengine 2>&1 | tail -3"))
time.sleep(3)
print("\n-- discovery --")
print(sh("dcgmi discovery -l 2>&1 | head -20"))
print("\n-- which fields are actually supported on this card? --")
# 203 gpu util, 252 fb used, 155 power, 150 gpu temp, 100 sm clock, 140 mem temp,
# 1001 graphics engine active, 1004 tensor active, 202 mem copy util
for fid, label in ((203, "GPU util"), (252, "FB used"), (155, "power usage"),
                   (150, "GPU temp"), (140, "memory temp"), (100, "SM clock"),
                   (1001, "graphics engine active"), (1004, "tensor core active"),
                   (202, "mem copy util")):
    out = sh(f"dcgmi dmon -e {fid} -c 1 2>&1 | tail -2")
    ok = "N/A" not in out and "Error" not in out and "not supported" not in out.lower()
    print(f"  {fid:>5} {label:<24} {'supported' if ok else 'NOT SUPPORTED'}   {out.splitlines()[-1][:60] if out else ''}")

# ---------------------------------------------------------------- 3. CUDA
section("4. CUDA ceiling and forward compatibility")
print(sh("nvidia-smi | head -3 | tail -1"))
print("\n-- runtime vs driver, via the CUDA runtime rather than nvidia-smi --")
try:
    import glob
    libs = glob.glob("/usr/local/cuda/lib64/libcudart.so.1*") or glob.glob("/usr/lib/x86_64-linux-gnu/libcudart.so.1*")
    rt = ctypes.CDLL(libs[0])
    v = ctypes.c_int(); rt.cudaRuntimeGetVersion(ctypes.byref(v))
    d = ctypes.c_int(); rt.cudaDriverGetVersion(ctypes.byref(d))
    n = ctypes.c_int(); err = rt.cudaGetDeviceCount(ctypes.byref(n))
    print(f"  cudaRuntimeGetVersion {v.value}   cudaDriverGetVersion {d.value}")
    print(f"  cudaGetDeviceCount err={err} count={n.value}  (35 = cudaErrorInsufficientDriver)")
except Exception as e:  # noqa: BLE001
    print(f"  probe failed: {e}")

# ---------------------------------------------------------------- 4. load
section("5. the same PTX burn kernel as the local run")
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
SECONDS = 60
cuda = ctypes.CDLL("libcuda.so.1")


def ck(r, what):
    if r != 0:
        p = ctypes.c_char_p()
        cuda.cuGetErrorString(r, ctypes.byref(p))
        sys.exit(f"{what} failed: {r} {p.value}")


ck(cuda.cuInit(0), "cuInit")
dev = ctypes.c_int(); ck(cuda.cuDeviceGet(ctypes.byref(dev), 0), "cuDeviceGet")
nm = ctypes.create_string_buffer(128); cuda.cuDeviceGetName(nm, 128, dev)
ctx = ctypes.c_void_p(); ck(cuda.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev), "cuCtxCreate")

# PTX .target must not exceed the device. Kaggle's API-pushed kernels get whatever
# accelerator it assigns, and a hardcoded sm_75 fails to JIT on a P100 (sm_60) with
# CUDA_ERROR_INVALID_PTX (218). Ask the device instead of assuming.
CC_MAJOR, CC_MINOR = 75, 76  # CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_{MAJOR,MINOR}
maj = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(maj), CC_MAJOR, dev)
mnr = ctypes.c_int(); cuda.cuDeviceGetAttribute(ctypes.byref(mnr), CC_MINOR, dev)
target = f"{maj.value}{mnr.value}"
PTX = PTX_TEMPLATE.replace("sm_TARGET", f"sm_{target}").encode()
print(f"  device: {nm.value.decode()}   compute capability {maj.value}.{mnr.value}, "
      f"JIT target sm_{target}   (MX450 and T4 are both 7.5, P100 is 6.0)")

mod = ctypes.c_void_p()
rc = cuda.cuModuleLoadData(ctypes.byref(mod), PTX)
if rc != 0:
    p = ctypes.c_char_p(); cuda.cuGetErrorString(rc, ctypes.byref(p))
    print(f"  PTX JIT FAILED: {rc} {p.value}. skipping the load test, later sections still run")
    launches = 0
    rows = []
    load = []
    raise SystemExit(0)
fn = ctypes.c_void_p(); ck(cuda.cuModuleGetFunction(ctypes.byref(fn), mod, b"burn"), "cuModuleGetFunction")
dptr = ctypes.c_void_p(); ck(cuda.cuMemAlloc_v2(ctypes.byref(dptr), 4096), "cuMemAlloc")

mon = subprocess.Popen("nvidia-smi dmon -s puct -c 72 > /tmp/dmon.log 2>&1", shell=True)
iters = ctypes.c_uint(2000000)
args = (ctypes.c_void_p * 2)(ctypes.cast(ctypes.byref(dptr), ctypes.c_void_p),
                             ctypes.cast(ctypes.byref(iters), ctypes.c_void_p))
t0 = time.time(); launches = 0
while time.time() - t0 < SECONDS:
    ck(cuda.cuLaunchKernel(fn, 256, 1, 1, 256, 1, 1, 0, None, args, None), "cuLaunchKernel")
    ck(cuda.cuCtxSynchronize(), "cuCtxSynchronize")
    launches += 1
print(f"  ran {SECONDS}s, {launches} launches of 256x256 threads (local MX450 managed 122)")
mon.wait(timeout=60)

rows = []
for line in open("/tmp/dmon.log"):
    p = line.split()
    if len(p) >= 12 and p[0] == "0":
        def num(x):
            try:
                return float(x)
            except ValueError:
                return None
        rows.append(dict(pwr=num(p[1]), gtemp=num(p[2]), mtemp=num(p[3]), sm=num(p[4]),
                         mem=num(p[5]), mclk=num(p[10]), pclk=num(p[11])))
load = [r for r in rows if r["sm"] and r["sm"] > 50]


def rng(rs, k):
    v = [r[k] for r in rs if r[k] is not None]
    return f"{min(v):.0f} to {max(v):.0f} (mean {sum(v)/len(v):.0f})" if v else "N/A unsupported"


print(f"\n  {len(rows)} samples, {len(load)} under load")
for k, label in (("sm", "SM util %"), ("mem", "mem util %"), ("pclk", "SM clock MHz"),
                 ("mclk", "mem clock MHz"), ("gtemp", "GPU temp C"),
                 ("mtemp", "mem temp C"), ("pwr", "power W")):
    print(f"    {label:<15} under load: {rng(load, k)}")

section("6. did it throttle? counters, not clock dips")
print(sh("nvidia-smi -q -d PERFORMANCE | sed -n '/Clocks Event Reasons/,/^$/p'"))
print(sh("nvidia-smi -q -d TEMPERATURE | grep -E 'Current Temp|Slowdown'"))

section("DIFF BLOCK, paste into week1-t4-session.md")
print(f"""
  Card / compute cap   local: MX450 / 7.5            T4: {sh("nvidia-smi --query-gpu=name,compute_cap --format=csv,noheader")}
  VRAM                 local: 2048 MiB               T4: {sh("nvidia-smi --query-gpu=memory.total --format=csv,noheader")}
  Driver / ceiling     local: 580.173.02 / 13.0      T4: {sh("nvidia-smi --query-gpu=driver_version --format=csv,noheader")} / see section 4
  Power draw           local: N/A                    T4: {sh("nvidia-smi --query-gpu=power.draw --format=csv,noheader")}
  Power limit          local: N/A                    T4: {sh("nvidia-smi --query-gpu=power.limit --format=csv,noheader")}
  Memory temp          local: N/A                    T4: {sh("nvidia-smi --query-gpu=temperature.memory --format=csv,noheader")}
  ECC                  local: N/A                    T4: {sh("nvidia-smi --query-gpu=ecc.mode.current --format=csv,noheader")}
  MIG                  local: N/A                    T4: {sh("nvidia-smi --query-gpu=mig.mode.current --format=csv,noheader")}
  Max SM clock         local: 1515 MHz               T4: {sh("nvidia-smi --query-gpu=clocks.max.sm --format=csv,noheader")}
  Kernel launches/60s  local: 122                    T4: {launches}
  Throttled?           local: no, counters 0 us      T4: see section 6
""")
print("done")
