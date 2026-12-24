#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf '%s\n' 'Usage: ./compile.sh [--jobs JOBS] [tools-directory]' \
        'Default: 1 build job, tools directory ~/3dgs-tools'
    exit 0
fi

build_jobs=1
if [[ ${1:-} == --jobs ]]; then
    [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die '--jobs requires a positive integer.'
    build_jobs="$2"
    shift 2
fi
(( $# <= 1 )) || die 'Usage: ./compile.sh [--jobs JOBS] [tools-directory]'
[[ ${1:-} != -* ]] || die "Unknown option: $1. See ./compile.sh --help."
for tool in git cmake c++ wget unzip sha256sum flock; do
    command -v "$tool" >/dev/null || die "Missing required tool: $tool"
done

tools_dir=~/3dgs-tools
tools_dir="${1:-$tools_dir}"
mkdir -p -- "$tools_dir"
tools_dir="$(cd -- "$tools_dir" && pwd -P)"
source_dir="$tools_dir/OpenSplat-1.2.2"
torch_dir="$tools_dir/libtorch-2.5.1-cpu"
revision=688944f01291a1939f688b49feef6936620b47b8

exec 9>"$tools_dir/.compile.lock"
flock 9
stage="$(mktemp -d "$tools_dir/.compile.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

if [[ ! -e "$source_dir" && ! -L "$source_dir" ]]; then
    git clone --no-checkout https://github.com/WebODM/OpenSplat.git "$stage/OpenSplat"
    git -C "$stage/OpenSplat" checkout --detach "$revision"
    mv -T -- "$stage/OpenSplat" "$source_dir"
fi
[[ -e "$source_dir/.git" ]] || die "Expected an OpenSplat checkout at $source_dir"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$revision" ]] ||
    die "Expected OpenSplat commit $revision at $source_dir"

if [[ ! -e "$torch_dir" && ! -L "$torch_dir" ]]; then
    archive="$stage/libtorch.zip"
    wget --tries=3 --timeout=30 -O "$archive" \
        'https://download.pytorch.org/libtorch/cpu/libtorch-cxx11-abi-shared-with-deps-2.5.1%2Bcpu.zip'
    printf '%s  %s\n' 618ca54eef82a1dca46ff1993d5807d9c0deb0bae147da4974166a147cb562fa "$archive" |
        sha256sum --check --status || die 'LibTorch archive checksum mismatch.'
    unzip -q "$archive" -d "$stage"
    mv -T -- "$stage/libtorch" "$torch_dir"
fi
[[ -f "$torch_dir/share/cmake/Torch/TorchConfig.cmake" &&
   -f "$torch_dir/build-version" &&
   "$(<"$torch_dir/build-version")" == '2.5.1+cpu' ]] ||
    die "Expected LibTorch 2.5.1 CPU at $torch_dir"

# Release the CPU raster buffer even when a render does not run backward.
patch_file="$stage/cpu-raster-buffer.patch"
cat > "$patch_file" <<'PATCH'
diff --git a/rasterize_gaussians.cpp b/rasterize_gaussians.cpp
--- a/rasterize_gaussians.cpp
+++ b/rasterize_gaussians.cpp
@@ -201,18 +201,23 @@ variable_list RasterizeGaussiansCPU::forward(AutogradContext *ctx,
     torch::Tensor outImg = std::get<0>(t);

     torch::Tensor finalTs = std::get<1>(t);
-    std::vector<int32_t> *px2gid = std::get<2>(t);
+    // Keep the raster scratch buffer alive until autograd releases the saved tensors.
+    // Preview and scoring forwards may never run backward.
+    const int64_t scratchBytes = static_cast<int64_t>(imgWidth) * imgHeight * sizeof(std::vector<int32_t>);
+    torch::Tensor rasterScratch = torch::from_blob(
+        std::get<2>(t), {scratchBytes},
+        [](void *data) { delete[] static_cast<std::vector<int32_t> *>(data); },
+        torch::TensorOptions().dtype(torch::kUInt8).device(torch::kCPU));

     torch::Tensor outAlpha = 1.0f - finalTs;

-    ctx->saved_data["px2gid"] = reinterpret_cast<int64_t>(px2gid);
     ctx->saved_data["imgWidth"] = imgWidth;
     ctx->saved_data["imgHeight"] = imgHeight;
     ctx->saved_data["errorMap"] = errorMap;
     ctx->saved_data["edgeMap"] = edgeMap;
     ctx->saved_data["densificationInfo"] = densificationInfo;
     ctx->saved_data["xyAbsGrad"] = xyAbsGrad;
-    ctx->save_for_backward({ xys, conics, colors, opacity, background, cov2d, camDepths, finalTs });
+    ctx->save_for_backward({ xys, conics, colors, opacity, background, cov2d, camDepths, finalTs, rasterScratch });

     return { outImg, outAlpha };
 }
@@ -226,7 +231,6 @@ tensor_list RasterizeGaussiansCPU::backward(AutogradContext *ctx, tensor_list gr
     torch::Tensor edgeMap = ctx->saved_data["edgeMap"].toTensor();
     torch::Tensor densificationInfo = ctx->saved_data["densificationInfo"].toTensor();
     torch::Tensor xyAbsGrad = ctx->saved_data["xyAbsGrad"].toTensor();
-    const std::vector<int32_t> *px2gid = reinterpret_cast<const std::vector<int32_t> *>(ctx->saved_data["px2gid"].toInt());

     variable_list saved = ctx->get_saved_variables();
     torch::Tensor xys = saved[0];
@@ -237,6 +241,7 @@ tensor_list RasterizeGaussiansCPU::backward(AutogradContext *ctx, tensor_list gr
     torch::Tensor cov2d = saved[5];
     torch::Tensor camDepths = saved[6];
     torch::Tensor finalTs = saved[7];
+    const auto *px2gid = static_cast<const std::vector<int32_t> *>(saved[8].data_ptr());

     if (!v_outAlpha.defined()) v_outAlpha = torch::zeros_like(finalTs);
     v_outAlpha = v_outAlpha.contiguous();
@@ -262,9 +267,6 @@ tensor_list RasterizeGaussiansCPU::backward(AutogradContext *ctx, tensor_list gr
                             densificationInfo,
                             xyAbsGrad);

-    delete[] px2gid;
-
-
     torch::Tensor v_xy = std::get<0>(t);
     torch::Tensor v_conic = std::get<1>(t);
     torch::Tensor v_colors = std::get<2>(t);
PATCH

if ! git -C "$source_dir" apply --reverse --check "$patch_file" 2>/dev/null; then
    git -C "$source_dir" apply "$patch_file"
fi

cmake -S "$source_dir" -B "$source_dir/build" \
    -DCMAKE_PREFIX_PATH="$torch_dir" \
    -DGPU_RUNTIME=CPU \
    -DCMAKE_BUILD_TYPE=Release
cmake --build "$source_dir/build" --parallel "$build_jobs"
"$source_dir/build/opensplat" --version
printf 'OpenSplat executable: %s\n' "$source_dir/build/opensplat"
