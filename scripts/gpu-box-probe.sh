#!/usr/bin/env bash
# Week 1 T4 box payload. Runs once, on the meter, and prints a structured report.
# Everything here was rehearsed on the MX450 (local) and the P100 (Kaggle) first.
# Local baseline: cc 7.5, 2048 MiB, driver 580.173.02, ceiling 13.0, 1515 MHz max SM,
#   60s burn 122 launches, clock 1170-1515 wobbling, SW Power Capping 0 us,
#   CDI read +37 ms, CDI generate +165 ms, 55 nvidia files injected.
set -uo pipefail
S() { printf '\n%s\n== %s\n%s\n' "$(printf '=%.0s' {1..72})" "$1" "$(printf '=%.0s' {1..72})"; }
export DEBIAN_FRONTEND=noninteractive

S "0. the box"
echo "instance: $(curl -s --max-time 3 http://169.254.169.254/latest/meta-data/instance-type 2>/dev/null)"
echo "az:       $(curl -s --max-time 3 http://169.254.169.254/latest/meta-data/placement/availability-zone 2>/dev/null)"
echo "life:     $(curl -s --max-time 3 http://169.254.169.254/latest/meta-data/instance-life-cycle 2>/dev/null)"
echo "kernel:   $(uname -r)"
echo "DEAD-MAN SWITCH: $(cat /run/systemd/shutdown/scheduled 2>/dev/null || echo 'NOT ARMED')"
lspci | grep -i nvidia

S "1. driver install, timed"
t0=$SECONDS
sudo apt-get update -qq >/dev/null 2>&1
# measured 2026-08-20: `ubuntu-drivers install --gpgpu` took 1862s, chose the 595
# branch rather than anything you asked for, pulled a whole new kernel, and installed
# modules for THAT kernel rather than the running one, so modprobe failed until a
# reboot. it also installs nvidia-headless-no-dkms, which ships no nvidia-smi.
# name the packages instead: faster, and you get the branch and the tools you expect.
sudo apt-get install -y -qq linux-modules-nvidia-"${DRV:=580}"-server-open-"$(uname -r)" \
  nvidia-utils-"$DRV"-server >/dev/null 2>&1 \
  || { echo "  no $DRV modules for $(uname -r), falling back to ubuntu-drivers (slow)"; \
       sudo apt-get install -y -qq ubuntu-drivers-common >/dev/null 2>&1; \
       # shellcheck disable=SC2024  # redirect runs as ubuntu, /tmp is writable by it
       sudo ubuntu-drivers install --gpgpu >/tmp/drv.log 2>&1; }
echo "driver install took $((SECONDS-t0))s"
echo "NOTE: if the modules were built for a kernel you are not running, this box needs a"
echo "      reboot before nvidia-smi works. the dead-man switch re-arms itself on boot."
tail -3 /tmp/drv.log
sudo modprobe nvidia 2>&1 | head -2
echo "loaded module: $(cat /proc/driver/nvidia/version 2>/dev/null | head -1 || echo 'NOT LOADED, may need reboot')"

S "2. the card, and every field the MX450 could not report"
nvidia-smi || echo "nvidia-smi failed"
nvidia-smi --query-gpu=name,compute_cap,memory.total,driver_version,power.draw,power.limit,power.max_limit,temperature.gpu,temperature.memory,clocks.max.sm,fan.speed,ecc.mode.current,mig.mode.current,persistence_mode --format=csv
echo "-- thresholds --"
nvidia-smi -q -d TEMPERATURE | grep -E "Current Temp|Shutdown|Slowdown|Max Operating"

S "3. docker + container toolkit"
t0=$SECONDS
sudo apt-get install -y -qq docker.io >/dev/null 2>&1
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg 2>/dev/null
curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
  | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
  | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
sudo apt-get update -qq >/dev/null 2>&1
sudo apt-get install -y -qq nvidia-container-toolkit >/dev/null 2>&1
echo "toolkit install took $((SECONDS-t0))s, version: $(nvidia-ctk --version 2>&1 | head -1)"
echo "docker: $(sudo docker --version)"
sudo nvidia-ctk runtime configure --runtime=docker >/dev/null 2>&1
sudo systemctl restart docker; sleep 3
echo "-- mode (local was auto) --"; grep -E '^mode' /etc/nvidia-container-runtime/config.toml
echo "-- native CDI in this docker? --"; sudo docker info 2>/dev/null | grep -iA3 'cdi' | head -6

S "4. CDI spec"
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml 2>&1 | tail -2
sudo nvidia-ctk cdi list 2>&1 | tail -4
echo "spec pins: $(sudo grep -oE '\.so\.[0-9]{3}\.[0-9.]+' /etc/cdi/nvidia.yaml | sort -u | tr '\n' ' ')"
echo "cdi-hook refs: $(sudo grep -c nvidia-cdi-hook /etc/cdi/nvidia.yaml)"
echo "persistenced refs: $(sudo grep -c persistenced /etc/cdi/nvidia.yaml)"
echo "-- is nvidia-cdi-refresh present here? (local: yes, enabled, path-triggered) --"
systemctl is-enabled nvidia-cdi-refresh.service 2>&1 | head -1

S "5. the three container paths"
sudo docker pull -q ubuntu:22.04 >/dev/null 2>&1
for label in "device:--device nvidia.com/gpu=all" "gpus:--gpus all" "gen:--runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all"; do
  n="${label%%:*}"; a="${label#*:}"
  out=$(eval sudo docker run --rm $a ubuntu:22.04 nvidia-smi -L 2>&1 | tail -1)
  printf '  %-8s %s\n' "$n" "$out"
done
echo "-- injection count (local: 55) --"
echo "  without flag: $(sudo docker run --rm ubuntu:22.04 sh -c 'ls /usr/lib/x86_64-linux-gnu/ 2>/dev/null | grep -c nvidia')"
echo "  with CDI:     $(sudo docker run --rm --device nvidia.com/gpu=all ubuntu:22.04 sh -c 'ls /usr/lib/x86_64-linux-gnu/ | grep -c nvidia')"

S "6. cold start timings, 15 runs each (local: control 207, cdi 244, gen 372 ms)"
bench() {
  local name="$1"; shift; local -a t=(); local f=0
  for _ in $(seq 15); do
    local s; s=$(date +%s%N)
    sudo docker run --rm "$@" ubuntu:22.04 true >/dev/null 2>&1 || f=$((f+1))
    local e; e=$(date +%s%N); t+=( $(( (e-s)/1000000 )) )
  done
  printf '%s\n' "${t[@]}" | sort -n | awk -v n="$name" -v f="$f" '{a[NR]=$1;s+=$1}
    END{printf "  %-22s median %4d ms   mean %5.1f   failures=%s\n", n, a[int((NR+1)/2)], s/NR, f}'
}
bench "control (no gpu)"
bench "cdi --device" --device nvidia.com/gpu=all
bench "--gpus all" --gpus all
bench "gen runtime=nvidia" --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all

S "7. DCGM, with root this time (Kaggle: engine started, could not serve)"
distro=$(. /etc/os-release; echo $ID$VERSION_ID | tr -d .)
curl -fsSL "https://developer.download.nvidia.com/compute/cuda/repos/${distro}/x86_64/cuda-keyring_1.1-1_all.deb" -o /tmp/ck.deb 2>/dev/null \
  && sudo dpkg -i /tmp/ck.deb >/dev/null 2>&1 && sudo apt-get update -qq >/dev/null 2>&1
sudo apt-get install -y -qq datacenter-gpu-manager >/dev/null 2>&1 || echo "  dcgm install failed"
if command -v dcgmi >/dev/null; then
  sudo systemctl start nvidia-dcgm 2>/dev/null || sudo nv-hostengine 2>&1 | head -2
  sleep 5
  echo "-- discovery --"; sudo dcgmi discovery -l 2>&1 | head -12
  echo "-- field support sweep (Kaggle: all 9 failed on permissions) --"
  for fid in 203 252 155 150 140 100 1001 1004 202; do
    o=$(sudo dcgmi dmon -e $fid -c 1 2>&1 | tail -1)
    case "$o" in *Error*|*N/A*) st="NOT SUPPORTED";; *) st="supported";; esac
    printf '  %5s %-14s %s\n' "$fid" "$st" "$(echo "$o" | cut -c1-58)"
  done
else echo "  dcgmi not installed, skipping"; fi

S "8. CUDA ceiling and forward compat"
nvidia-smi | sed -n '3p'
sudo docker run --rm --gpus all nvidia/cuda:13.3.1-base-ubuntu24.04 sh -c \
  'apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3 >/dev/null 2>&1; python3 -c "
import ctypes,glob
rt=ctypes.CDLL(glob.glob(\"/usr/local/cuda/lib64/libcudart.so.1*\")[0])
v=ctypes.c_int(); rt.cudaRuntimeGetVersion(ctypes.byref(v))
d=ctypes.c_int(); rt.cudaDriverGetVersion(ctypes.byref(d))
n=ctypes.c_int(); e=rt.cudaGetDeviceCount(ctypes.byref(n))
print(f\"  runtime {v.value} driver {d.value} err={e} count={n.value}  (local MX450: 13030/13030/0)\")"' 2>&1 | tail -2

S "9. 60s PTX burn (local MX450 122 launches, Kaggle P100 373)"
sudo apt-get install -y -qq python3 >/dev/null 2>&1
nvidia-smi dmon -s puct -c 72 > /tmp/dmon.log 2>&1 &
python3 /tmp/burn.py 60
wait
python3 - <<'PYEOF'
rows=[]
for l in open("/tmp/dmon.log"):
    p=l.split()
    if len(p)>=12 and p[0]=='0':
        def n(x):
            try: return float(x)
            except: return None
        rows.append(dict(pwr=n(p[1]),gt=n(p[2]),mt=n(p[3]),sm=n(p[4]),mem=n(p[5]),mclk=n(p[10]),pclk=n(p[11])))
load=[r for r in rows if r['sm'] and r['sm']>50]
def rg(k):
    v=[r[k] for r in load if r[k] is not None]
    return f"{min(v):.0f} to {max(v):.0f} (mean {sum(v)/len(v):.0f})" if v else "N/A unsupported"
print(f"  {len(rows)} samples, {len(load)} under load")
for k,l in (("sm","SM util %"),("mem","mem util %"),("pclk","SM clock MHz"),("mclk","mem clock MHz"),("gt","GPU temp C"),("mt","mem temp C"),("pwr","power W")):
    print(f"    {l:<15} {rg(k)}")
PYEOF

S "10. throttle counters (MX450: 0 us. P100: 468799 us power capped, flat clock)"
nvidia-smi -q -d PERFORMANCE | sed -n '/Clocks Event Reasons/,/^$/p'
nvidia-smi -q -d TEMPERATURE | grep -E "Current Temp|Slowdown"

S "DONE. dead-man switch still: $(cat /run/systemd/shutdown/scheduled 2>/dev/null || echo GONE)"
