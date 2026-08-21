#!/usr/bin/env bash
set -euo pipefail
kind delete cluster --name "${GPU_KIND_CLUSTER:-gpu-real}"
echo "docker's default runtime is still nvidia. harmless, but to revert:"
echo "  sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
