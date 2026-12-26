#!/usr/bin/env bash
# Stop on failed commands, unset variables, or errors in a pipeline.
set -euo pipefail

# Print the error to standard error and exit.
die() {
    printf '%s\n' "$*" >&2
    exit 1
}

# Show usage and exit before checking build dependencies.
if (( $# == 0 )) || [[ $1 == help || $1 == --help || $1 == -h ]]; then
    printf '%s\n' 'Usage' \
        '  ./compile.sh                                  # Show this help.' \
        '  ./compile.sh build [-jobs JOBS] [-dir TOOLS_DIR]' \
        '  ./compile.sh rebuild [-jobs JOBS] [-dir TOOLS_DIR]' \
        'Default: 1 build job, tools directory ~/3dgs-tools' \
        'Rebuild removes OpenSplat and LibTorch from the tools directory before building.' \
        '' \
        'Examples' \
        '  ./compile.sh build                            # Build with the defaults.' \
        '  ./compile.sh -jobs 2                          # Build with two parallel jobs.' \
        '  ./compile.sh -dir ~/opensplat-tools           # Use a different tools directory.' \
        '  ./compile.sh -jobs 2 -dir ~/opensplat-tools   # Use two jobs and a custom tools directory.' \
        '  ./compile.sh rebuild -jobs 2                  # Reinstall both tools and build with two jobs.'
    exit 0
fi

# Read the build command before parsing its options.
build_mode=build
if [[ $1 == build || $1 == rebuild ]]; then
    build_mode="$1"
    shift
fi

# Read the build options in either order.
build_jobs=
tools_dir=
while (( $# > 0 )); do
    case "$1" in
        -jobs)
            [[ -z "$build_jobs" ]] || die 'Specify -jobs only once.'
            [[ ${2:-} =~ ^[1-9][0-9]*$ ]] || die '-jobs requires a positive integer.'
            build_jobs="$2"
            shift 2
            ;;
        -dir)
            [[ -z "$tools_dir" ]] || die 'Specify the tools directory only once.'
            [[ -n ${2:-} && $2 != -* ]] || die '-dir requires a tools directory.'
            tools_dir="$2"
            shift 2
            ;;
        -*)
            die "Unknown option: $1. See ./compile.sh --help."
            ;;
        *)
            die "Unexpected argument: $1. Use -dir TOOLS_DIR to set the tools directory."
            ;;
    esac
done
build_jobs="${build_jobs:-1}"

# Check that the required tools are installed before starting.
for tool in git cmake c++ wget unzip sha256sum flock; do
    command -v "$tool" >/dev/null || die "Missing required tool: $tool"
done

# Resolve the tools directory and set the OpenSplat and LibTorch versions.
tools_dir="${tools_dir:-$HOME/3dgs-tools}"
mkdir -p -- "$tools_dir"
tools_dir="$(cd -- "$tools_dir" && pwd -P)"
source_dir="$tools_dir/OpenSplat-1.2.2"
torch_dir="$tools_dir/libtorch-2.5.1-cpu"
revision=688944f01291a1939f688b49feef6936620b47b8

# Allow only one build at a time in this tools directory.
exec 9>"$tools_dir/.compile.lock"
flock 9

# Prepare downloads in a temporary directory and remove it on exit.
stage="$(mktemp -d "$tools_dir/.compile.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

# Remove the existing OpenSplat checkout and LibTorch install for a clean rebuild.
if [[ $build_mode == rebuild ]]; then
    printf 'Removing OpenSplat and LibTorch from %s\n' "$tools_dir"
    rm -rf -- "$source_dir" "$torch_dir"
fi

# Clone OpenSplat at the required commit if the checkout is missing.
if [[ ! -e "$source_dir" && ! -L "$source_dir" ]]; then
    git clone --no-checkout https://github.com/WebODM/OpenSplat.git "$stage/OpenSplat"
    git -C "$stage/OpenSplat" checkout --detach "$revision"
    mv -T -- "$stage/OpenSplat" "$source_dir"
fi

# Verify that the checkout is at the commit this build expects.
[[ -e "$source_dir/.git" ]] || die "Expected an OpenSplat checkout at $source_dir"
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$revision" ]] ||
    die "Expected OpenSplat commit $revision at $source_dir"

# Download LibTorch if needed and verify the archive before extracting it.
if [[ ! -e "$torch_dir" && ! -L "$torch_dir" ]]; then
    archive="$stage/libtorch.zip"
    wget --tries=3 --timeout=30 -O "$archive" \
        'https://download.pytorch.org/libtorch/cpu/libtorch-cxx11-abi-shared-with-deps-2.5.1%2Bcpu.zip'
    printf '%s  %s\n' 618ca54eef82a1dca46ff1993d5807d9c0deb0bae147da4974166a147cb562fa "$archive" |
        sha256sum --check --status || die 'LibTorch archive checksum mismatch.'
    unzip -q "$archive" -d "$stage"
    mv -T -- "$stage/libtorch" "$torch_dir"
fi

# Check the installed LibTorch version and its CMake configuration file.
[[ -f "$torch_dir/share/cmake/Torch/TorchConfig.cmake" &&
   -f "$torch_dir/build-version" &&
   "$(<"$torch_dir/build-version")" == '2.5.1+cpu' ]] ||
    die "Expected LibTorch 2.5.1 CPU at $torch_dir"

# Find the patches for the CPU raster buffer and the SPZ gzip header.
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# Skip patches that Git confirms are already applied.
for patch_file in "$script_dir/patches/cpu-raster-buffer.patch" "$script_dir/patches/spz-gzip-header.patch"; do
    if ! git -C "$source_dir" apply --reverse --check "$patch_file" 2>/dev/null; then
        git -C "$source_dir" apply "$patch_file"
    fi
done

# Configure and build the CPU release with the selected LibTorch install.
cmake -S "$source_dir" -B "$source_dir/build" \
    -DCMAKE_PREFIX_PATH="$torch_dir" \
    -DGPU_RUNTIME=CPU \
    -DCMAKE_BUILD_TYPE=Release
cmake --build "$source_dir/build" --parallel "$build_jobs"

# Run the new executable to check its version and print its path.
"$source_dir/build/opensplat" --version
printf 'OpenSplat executable: %s\n' "$source_dir/build/opensplat"
