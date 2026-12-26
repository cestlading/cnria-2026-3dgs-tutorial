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
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
patch_file="$script_dir/patches/cpu-raster-buffer.patch"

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
