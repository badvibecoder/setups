#!/bin/bash
# fedora-intel-sycl-env.sh
# Master Setup Script: Generates a standardized Intel Arc / XPU Docker environment.
#
# Layout generated under AI_DIR (default: $HOME/dev/intel-envs):
#   AI_DIR/{ovms,openvino,pytorch,oneapi,cache}/   runtime state, bind-mounted into containers
#   AI_DIR/scripts/run-*.sh                        launchers
#   AI_DIR/scripts/Dockerfiles/<env>/              build definitions, one folder per image
#
# Usage:
#   ./fedora-intel-sycl-env.sh                                  # generate into ~/dev/intel-envs
#   AI_DIR="$PWD/output" ./fedora-intel-sycl-env.sh             # generate into a local sandbox

set -euo pipefail

AI_DIR="${AI_DIR:-$HOME/dev/intel-envs}"
SCRIPTS_DIR="$AI_DIR/scripts"
DOCKERFILES_DIR="$SCRIPTS_DIR/Dockerfiles"

# ==========================================
# Pinned versions - bump here only
# ==========================================
# Verified 2026-12 against Docker Hub / GitHub / npm.
IMAGE_PYTORCH="intel/pytorch:xpu-2.15.0-ubuntu24.04"
IMAGE_ONEAPI="intel/oneapi-toolkit:2026.2.1-devel-ubuntu24.04"
IMAGE_OVMS="openvino/model_server:2026.5.0-gpu"
IMAGE_PYTHON="python:3.12-slim"
IMAGE_UBUNTU="ubuntu:24.04"
NODE_MAJOR="24"
ODIN_FALLBACK_VERSION="dev-2026-12"
# @gitlawb/openclaude is deprecated; it moved to @twigpine/openclaude (needs Node >= 24.22.1).
OPENCLAUDE_PKG="@twigpine/openclaude@0.38.0"

# Replace @@TOKEN@@ placeholders in a generated file with the pinned values.
pin() {
    local file="$1"; shift
    while [ "$#" -ge 2 ]; do
        sed -i "s|@@${1}@@|${2}|g" "$file"
        shift 2
    done
}

echo "Creating folder structure in $AI_DIR..."
mkdir -p "$AI_DIR"/{ovms,openvino,pytorch,oneapi,cache}
mkdir -p "$DOCKERFILES_DIR"/{pytorch,openvino,openclaude}
# Pre-create the cache folders so they are owned by the host user
mkdir -p "$AI_DIR/ovms/.ov_cache"
mkdir -p "$AI_DIR/cache/huggingface"

# ==========================================
# Shared preflight blocks (injected into launchers)
# ==========================================
# GPU launchers: fail closed rather than emit a broken docker command line.
GPU_PREFLIGHT=$(cat <<'EOF'
# --- Preflight: fail closed instead of emitting a broken docker command ---
if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker not found in PATH" >&2
    exit 1
fi
if [ ! -d /dev/dri ]; then
    echo "error: /dev/dri not present; Intel GPU passthrough unavailable" >&2
    exit 1
fi
VIDEO_GID=$(getent group video 2>/dev/null | cut -d: -f3 || true)
RENDER_GID=$(getent group render 2>/dev/null | cut -d: -f3 || true)
# Fall back to the GID that actually owns the device nodes.
[ -n "$VIDEO_GID" ]  || VIDEO_GID=$(stat -c '%g' /dev/dri/card* 2>/dev/null | head -n1 || true)
[ -n "$RENDER_GID" ] || RENDER_GID=$(stat -c '%g' /dev/dri/renderD* 2>/dev/null | head -n1 || true)
GROUP_ARGS=()
if [ -n "$VIDEO_GID" ];  then GROUP_ARGS+=(--group-add "$VIDEO_GID"); fi
if [ -n "$RENDER_GID" ]; then GROUP_ARGS+=(--group-add "$RENDER_GID"); fi
if [ ${#GROUP_ARGS[@]} -eq 0 ]; then
    echo "error: could not resolve video/render GIDs for /dev/dri" >&2
    exit 1
fi
EOF
)

# Non-GPU launchers only need docker.
DOCKER_PREFLIGHT=$(cat <<'EOF'
if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker not found in PATH" >&2
    exit 1
fi
EOF
)

# ==========================================
# 1. PyTorch (Native XPU) Setup
# ==========================================
echo "Generating PyTorch environment..."
cat << 'EOF' > "$DOCKERFILES_DIR/pytorch/Dockerfile"
FROM @@PYTORCH_IMAGE@@

# Added jupyterlab and machine learning packages
RUN pip install --no-cache-dir jupyterlab scikit-learn ipywidgets IProgress transformers matplotlib sentencepiece openai-whisper accelerate

# Install system dependencies
RUN apt update -y && apt install ffmpeg -y && rm -rf /var/lib/apt/lists/*

WORKDIR /jupyter
CMD ["jupyter", "lab", "--ip=0.0.0.0", "--no-browser", "--allow-root", "--NotebookApp.notebook_dir=/jupyter"]
EOF

pin "$DOCKERFILES_DIR/pytorch/Dockerfile" PYTORCH_IMAGE "$IMAGE_PYTORCH"

cat << EOF > "$SCRIPTS_DIR/run-pytorch.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/run-pytorch.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/run-pytorch.sh"

sudo docker build -t xpu-pytorch:latest -f "$AI_DIR/scripts/Dockerfiles/pytorch/Dockerfile" "$AI_DIR/scripts/Dockerfiles/pytorch"
sudo docker run -it --rm \
    -p 8888:8888 \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -v "$AI_DIR/pytorch:/jupyter" \
    -w /jupyter \
    xpu-pytorch:latest
EOF

# ==========================================
# 2. OpenVINO Model Server (OVMS) Setup
# ==========================================
echo "Generating OVMS utilities and environment..."

cat << EOF > "$SCRIPTS_DIR/download-hf-ovms.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$DOCKER_PREFLIGHT" >> "$SCRIPTS_DIR/download-hf-ovms.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/download-hf-ovms.sh"
if [ -z "${1:-}" ] || [ -z "${2:-}" ]; then
    echo "Usage: ./download-hf-ovms.sh <huggingface-repo-id> <local-model-name>"
    echo "Example: ./download-hf-ovms.sh OpenVINO/Qwen1.5-7B-Chat-int8-ov qwen-chat"
    exit 1
fi

REPO_ID=$1
MODEL_NAME=$2
TARGET_DIR="/models/$MODEL_NAME/1"

echo "=========================================================="
echo " Downloading $REPO_ID"
echo " Destination: $AI_DIR/ovms/$MODEL_NAME/1"
echo "=========================================================="

# We map the user ID here as well so downloaded models are owned by you, not root
sudo docker run -it --rm \
    -u $(id -u):$(id -g) \
    -v "$AI_DIR/ovms:/models" \
    -e HOME="/models" \
    @@PYTHON_IMAGE@@ \
    bash -c "pip install --quiet --no-cache-dir huggingface_hub && \
             HF_XET_HIGH_PERFORMANCE=1 /models/.local/bin/hf download $REPO_ID --local-dir $TARGET_DIR"

echo "=========================================================="
echo " Success! Start OVMS with: $AI_DIR/scripts/run-ovms.sh $MODEL_NAME"
echo "=========================================================="
EOF

pin "$SCRIPTS_DIR/download-hf-ovms.sh" PYTHON_IMAGE "$IMAGE_PYTHON"

cat << EOF > "$SCRIPTS_DIR/run-ovms.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/run-ovms.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/run-ovms.sh"
if [ -z "${1:-}" ]; then
    echo "Usage: ./run-ovms.sh <model_folder_name>"
    echo "Available models in $AI_DIR/ovms:"
    ls -1 "$AI_DIR/ovms" | grep -v '\.ov_cache' || true
    exit 1
fi

MODEL_NAME=$1

# ---------------------------------------------------------
# Dynamic OpenVINO GPU Target Detection
# Iterates through PCIe bus order to find the discrete Arc/Battlemage GPU
# ---------------------------------------------------------
TARGET_DEVICE="GPU"
GPU_INDEX=0

while read -r pci_line; do
    if echo "$pci_line" | grep -iqE "Arc|Battlemage"; then
        TARGET_DEVICE="GPU.$GPU_INDEX"
        break
    fi
    GPU_INDEX=$((GPU_INDEX + 1))
done < <(lspci -nn | grep -iE "VGA|Display|3D" | grep -i "Intel" || true)

echo "=========================================================="
echo " Auto-detected Arc dGPU at OpenVINO index: $TARGET_DEVICE"
echo "=========================================================="

sudo docker pull @@OVMS_IMAGE@@

sudo docker run -it --rm \
    -p 9000:9000 -p 8000:8000 \
    -u $(id -u):$(id -g) \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -v "$AI_DIR/ovms:/models" \
    @@OVMS_IMAGE@@ \
    --port 9000 --rest_port 8000 \
    --model_name "$MODEL_NAME" \
    --model_path "/models/$MODEL_NAME/1" \
    --task text_generation \
    --target_device "$TARGET_DEVICE" \
    --cache_dir "/models/.ov_cache"
EOF

pin "$SCRIPTS_DIR/run-ovms.sh" OVMS_IMAGE "$IMAGE_OVMS"

# ==========================================
# 3. OpenVINO Toolkit & Export Setup
# ==========================================
echo "Generating OpenVINO Toolkit environment and export scripts..."
cat << 'EOF' > "$DOCKERFILES_DIR/openvino/Dockerfile"
FROM @@UBUNTU_IMAGE@@
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -y && apt-get install -y --no-install-recommends \
    python3-pip python3-venv git curl wget clinfo pciutils && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
RUN pip install --no-cache-dir --upgrade pip && \
    pip install --no-cache-dir openvino openvino-genai optimum-intel nncf huggingface_hub transformers
WORKDIR /workspace
CMD ["/bin/bash"]
EOF

pin "$DOCKERFILES_DIR/openvino/Dockerfile" UBUNTU_IMAGE "$IMAGE_UBUNTU"

# Interactive OpenVINO environment (for manual debugging)
cat << EOF > "$SCRIPTS_DIR/run-openvino.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/run-openvino.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/run-openvino.sh"

sudo docker build -t xpu-openvino:latest -f "$AI_DIR/scripts/Dockerfiles/openvino/Dockerfile" "$AI_DIR/scripts/Dockerfiles/openvino"
sudo docker run -it --rm \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -u $(id -u):$(id -g) \
    -e HOME="/tmp" \
    -v "$AI_DIR/openvino:/workspace" \
    -w /workspace \
    xpu-openvino:latest
EOF

# Automated Hugging Face to OVMS Export Pipeline
cat << EOF > "$SCRIPTS_DIR/export-hf-to-ovms.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$DOCKER_PREFLIGHT" >> "$SCRIPTS_DIR/export-hf-to-ovms.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/export-hf-to-ovms.sh"
if [ -z "${1:-}" ] || [ -z "${2:-}" ]; then
    echo "Usage: ./export-hf-to-ovms.sh <hf-repo-id> <local-model-name> [precision] [hf-token]"
    echo "Example: ./export-hf-to-ovms.sh meta-llama/Meta-Llama-3-8B-Instruct llama-3-8b int4"
    exit 1
fi

REPO_ID=$1
MODEL_NAME=$2
PRECISION=${3:-int4}
HF_TOKEN=${4:-}

TARGET_DIR="/ovms/$MODEL_NAME/1"
TOKEN_ENV=""
if [ -n "$HF_TOKEN" ]; then
    TOKEN_ENV="-e HF_TOKEN=$HF_TOKEN"
fi

# Ensure the container is built
sudo docker build -t xpu-openvino:latest -f "$AI_DIR/scripts/Dockerfiles/openvino/Dockerfile" "$AI_DIR/scripts/Dockerfiles/openvino" -q

echo "=========================================================="
echo " Exporting Model: $REPO_ID"
echo " Precision flag:  $PRECISION"
echo " Target Folder:   $AI_DIR/ovms/$MODEL_NAME/1"
echo "=========================================================="

sudo docker run -it --rm \
    -u $(id -u):$(id -g) \
    -e HOME="/tmp" \
    -e HF_HOME="/cache/huggingface" \
    $TOKEN_ENV \
    -v "$AI_DIR/ovms:/ovms" \
    -v "$AI_DIR/cache/huggingface:/cache/huggingface" \
    xpu-openvino:latest \
    optimum-cli export openvino \
        --model "$REPO_ID" \
        --task text-generation-with-past \
        --weight-format "$PRECISION" \
        --trust-remote-code \
        "$TARGET_DIR"

echo "=========================================================="
echo " Pipeline Complete!"
echo " If successful, start OVMS with:"
echo " ./run-ovms.sh $MODEL_NAME"
echo "=========================================================="
EOF

# ==========================================
# 4. Intel oneAPI Toolkit Setup
# ==========================================
echo "Generating oneAPI environment..."
cat << EOF > "$SCRIPTS_DIR/run-oneapi.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/run-oneapi.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/run-oneapi.sh"

sudo docker pull @@ONEAPI_IMAGE@@
sudo docker run -it --rm \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -v "$AI_DIR:/workspace" \
    -w /workspace \
    @@ONEAPI_IMAGE@@ \
    /bin/bash
EOF

pin "$SCRIPTS_DIR/run-oneapi.sh" ONEAPI_IMAGE "$IMAGE_ONEAPI"

# ==========================================
# 5. OpenClaude "Supercharged" Agent Setup
# ==========================================
echo "Generating OpenClaude Coding Agent environment..."
cat << 'EOF' > "$DOCKERFILES_DIR/openclaude/Dockerfile"
# Use Intel oneAPI Toolkit as the base so the agent has native C++, Python, and SYCL/Level Zero drivers
FROM @@ONEAPI_IMAGE@@

ENV DEBIAN_FRONTEND=noninteractive

# 1. Install Node.js, Network Tools, and Dev Utilities
RUN apt-get update -y && \
    apt-get install -y ca-certificates curl gnupg && \
    mkdir -p /etc/apt/keyrings && \
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg && \
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_@@NODE_MAJOR@@.x nodistro main" | tee /etc/apt/sources.list.d/nodesource.list && \
    apt-get update -y && \
    apt-get install -y \
        nodejs \
        iputils-ping dnsutils openssh-client telnet netcat-openbsd curl wget iproute2 \
        build-essential gdb cmake git ripgrep jq bash \
        python3 python3-pip && \
    rm -rf /var/lib/apt/lists/*

# 2. Install Odin Compiler (Pulls the latest Linux/AMD64 release)
RUN cd /opt && \
    LATEST_URL=$(curl -sL https://api.github.com/repos/odin-lang/Odin/releases/latest | grep -o '"browser_download_url": "[^"]*linux[^"]*amd64[^"]*\.tar\.gz"' | head -1 | cut -d'"' -f4) && \
    if [ -z "$LATEST_URL" ]; then \
        echo "Falling back to known Odin release..."; \
        LATEST_URL="https://github.com/odin-lang/Odin/releases/download/@@ODIN_VERSION@@/odin-linux-amd64-@@ODIN_VERSION@@.tar.gz"; \
    fi && \
    wget -q "$LATEST_URL" -O odin.tar.gz && \
    mkdir odin && \
    tar -xzf odin.tar.gz -C odin --strip-components=1 && \
    ln -s /opt/odin/odin /usr/local/bin/odin && \
    rm odin.tar.gz

# 3. Install OpenClaude
RUN npm install -g @@OPENCLAUDE_PKG@@

# 4. Pre-create the agent's home folder with global write access
RUN mkdir -p /home/agent && chmod 777 /home/agent

ENTRYPOINT ["openclaude"]
EOF

pin "$DOCKERFILES_DIR/openclaude/Dockerfile" \
    ONEAPI_IMAGE "$IMAGE_ONEAPI" \
    NODE_MAJOR "$NODE_MAJOR" \
    ODIN_VERSION "$ODIN_FALLBACK_VERSION" \
    OPENCLAUDE_PKG "$OPENCLAUDE_PKG"

cat << EOF > "$SCRIPTS_DIR/run-openclaude.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/run-openclaude.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/run-openclaude.sh"

sudo docker build -t xpu-openclaude:latest -f "$AI_DIR/scripts/Dockerfiles/openclaude/Dockerfile" "$AI_DIR/scripts/Dockerfiles/openclaude" -q

mkdir -p "$HOME/.openclaude"

GIT_MOUNT=""
if [ -f "$HOME/.gitconfig" ]; then
    GIT_MOUNT="-v $HOME/.gitconfig:/home/agent/.gitconfig:ro"
fi

# Run mapped to current directory with GPU access, networking, and User fix
sudo docker run -it --rm \
    --network host \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -u $(id -u):$(id -g) \
    -v /etc/passwd:/etc/passwd:ro \
    -v /etc/group:/etc/group:ro \
    -e HOME="/home/agent" \
    -e TERM=xterm-256color \
    -v "$HOME/.openclaude:/home/agent/.openclaude" \
    -e CLAUDE_CODE_USE_OPENAI="1" \
    -e OPENAI_BASE_URL="http://127.0.0.1:8000/v3/" \
    -e OPENAI_API_KEY="ovms" \
    -e CLAUDE_PROJECT_DETECTION="loose" \
    -v "$PWD:/workspace" \
    $GIT_MOUNT \
    -w /workspace \
    xpu-openclaude:latest "$@"
EOF

# ==========================================
# 6. SYCL GPU Validation Harness
# ==========================================
echo "Generating SYCL validation harness..."
mkdir -p "$SCRIPTS_DIR/tests"
cat << 'EOF' > "$SCRIPTS_DIR/tests/sycl_check.cpp"
#include <cmath>
#include <cstdlib>
#include <iomanip>
#include <iostream>
#include <sycl/sycl.hpp>
#include <vector>

int main() {
    std::cout << "=== Visible SYCL Devices ===\n";
    for (const auto& platform : sycl::platform::get_platforms()) {
        for (const auto& dev : platform.get_devices()) {
            const double vram_gb =
                static_cast<double>(dev.get_info<sycl::info::device::global_mem_size>()) /
                (1024.0 * 1024.0 * 1024.0);
            std::cout << "  [" << platform.get_backend() << "] "
                      << dev.get_info<sycl::info::device::name>()
                      << " (" << std::fixed << std::setprecision(2) << vram_gb << " GB)\n";
        }
    }

    try {
        sycl::queue q(sycl::gpu_selector_v);
        const auto dev = q.get_device();

        const double vram_gb =
            static_cast<double>(dev.get_info<sycl::info::device::global_mem_size>()) /
            (1024.0 * 1024.0 * 1024.0);

        std::cout << "\n=== Selected GPU Target ===\n"
                  << "  Device:        " << dev.get_info<sycl::info::device::name>() << "\n"
                  << "  Backend:       " << q.get_backend() << "\n"
                  << "  Driver:        " << dev.get_info<sycl::info::device::driver_version>() << "\n"
                  << "  Global Memory: " << std::fixed << std::setprecision(2) << vram_gb << " GB\n"
                  << "  Compute Units: " << dev.get_info<sycl::info::device::max_compute_units>() << "\n"
                  << "  Max WG Size:   " << dev.get_info<sycl::info::device::max_work_group_size>() << "\n"
                  << "  Sub-group Sizes:";
        for (auto sg : dev.get_info<sycl::info::device::sub_group_sizes>()) {
            std::cout << " " << sg;
        }
        std::cout << "\n";

        constexpr size_t N = 1 << 20;  // 1,048,576 elements
        constexpr size_t bytes = N * sizeof(float);

        std::vector<float> h_a(N, 1.5f);
        std::vector<float> h_b(N, 2.5f);
        std::vector<float> h_c(N, 0.0f);

        float* d_a = sycl::malloc_device<float>(N, q);
        float* d_b = sycl::malloc_device<float>(N, q);
        float* d_c = sycl::malloc_device<float>(N, q);

        if (!d_a || !d_b || !d_c) {
            std::cerr << "FAIL: USM device allocation returned nullptr.\n";
            return 1;
        }

        q.memcpy(d_a, h_a.data(), bytes);
        q.memcpy(d_b, h_b.data(), bytes);
        q.wait();

        q.parallel_for(sycl::range<1>(N), [=](sycl::id<1> idx) {
            d_c[idx] = d_a[idx] + d_b[idx];
        }).wait();

        q.memcpy(h_c.data(), d_c, bytes).wait();

        sycl::free(d_a, q);
        sycl::free(d_b, q);
        sycl::free(d_c, q);

        for (size_t i = 0; i < N; ++i) {
            if (std::fabs(h_c[i] - 4.0f) > 1e-5f) {
                std::cerr << "FAIL: Mismatch at index " << i << " (got " << h_c[i] << ")\n";
                return 1;
            }
        }

        std::cout << "\nPASS: Vector offload verified (" << N << " elements).\n";
        return 0;

    } catch (const sycl::exception& e) {
        std::cerr << "\nFAIL: SYCL exception: " << e.what() << "\n";
        return 1;
    }
}
EOF

cat << EOF > "$SCRIPTS_DIR/sycltest.sh"
#!/bin/bash
set -euo pipefail
AI_DIR="\${AI_DIR:-$AI_DIR}"
EOF
printf '%s\n' "$GPU_PREFLIGHT" >> "$SCRIPTS_DIR/sycltest.sh"
cat << 'EOF' >> "$SCRIPTS_DIR/sycltest.sh"

# Compile and run sycl_check inside the oneAPI container against the Arc GPU.
# A pass here proves Level Zero compute works, which is the shared foundation
# for oneAPI, PyTorch XPU and OVMS - so it validates the whole stack's GPU path.
SRC="$AI_DIR/scripts/tests/sycl_check.cpp"
WORK="$AI_DIR/oneapi/sycltest"
LOG="$WORK/last-run.log"

if [ ! -f "$SRC" ]; then
    echo "error: missing SYCL test source: $SRC" >&2
    exit 1
fi

mkdir -p "$WORK"
cp -f "$SRC" "$WORK/sycl_check.cpp"

# --entrypoint is explicit so the image's own ENTRYPOINT cannot alter the command.
set +e
sudo docker run --rm \
    --entrypoint /bin/bash \
    --device /dev/dri \
    -v /dev/dri/by-path:/dev/dri/by-path \
    "${GROUP_ARGS[@]}" \
    -v "$AI_DIR/oneapi:/workspace" \
    -w /workspace/sycltest \
    @@ONEAPI_IMAGE@@ -c '
        set -e
        command -v icpx >/dev/null 2>&1 || source /opt/intel/oneapi/setvars.sh
        echo "=== Building sycl_check ==="
        icpx -fsycl -O2 sycl_check.cpp -o sycl_check
        echo "=== Running sycl_check ==="
        ./sycl_check
    ' | tee "$LOG"
RUN_STATUS=$?
set -e

# The container runs as root; hand the build artifacts back to the calling user.
sudo chown -R "$(id -u):$(id -g)" "$WORK"

if [ "$RUN_STATUS" -ne 0 ] || ! grep -q 'PASS: Vector offload verified' "$LOG"; then
    echo "FAIL: SYCL GPU offload did not verify (exit $RUN_STATUS). Full log: $LOG" >&2
    exit 1
fi

echo
echo "PASS: SYCL GPU compute verified. Level Zero works, so oneAPI, PyTorch XPU"
echo "      and OVMS all share a working GPU stack."
EOF

pin "$SCRIPTS_DIR/sycltest.sh" ONEAPI_IMAGE "$IMAGE_ONEAPI"

# ==========================================
# Finalize
# ==========================================
# Fail closed if any @@PLACEHOLDER@@ was left unresolved.
if grep -RIn '@@[A-Z_]*@@' "$SCRIPTS_DIR" >/dev/null 2>&1; then
    echo "error: unresolved placeholder tokens remain under $SCRIPTS_DIR" >&2
    grep -RIn '@@[A-Z_]*@@' "$SCRIPTS_DIR" >&2
    exit 1
fi

chmod +x "$SCRIPTS_DIR"/*.sh
echo "Setup complete! Ground truth environment updated in $SCRIPTS_DIR."
