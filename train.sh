#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

show_help() {
    cat <<'HELP'
用法 / Usage
  ./train.sh         # 顯示說明 / Show this help
  ./train.sh [-jobs COUNT] [--downscale FACTOR] [--resume CHECKPOINT.ply] [--opensplat PATH] [dataset-directory] [iterations] [output.ply]
  ./train.sh help    # --help、-h 也可 / --help and -h also work

繁體中文

  dataset-directory  資料集目錄，預設為 dataset/test_scene。
  iterations         最後一步的步數，預設為 3000。
  output.ply         輸出檔，預設為 outputs/<資料集名稱>_<步數>.ply。
                     續跑時預設為 outputs/<資料集名稱>_from_<存檔步數>_<最後步數>.ply。

  -jobs COUNT                  設定 LibTorch 的 CPU 運算執行緒數。
  -d, --downscale FACTOR       影像縮小倍率。預設 2，寬高各縮半。1 為原始解析度。
  --resume CHECKPOINT.ply      從本腳本存下的 PLY 續跑。第 250 步存檔會從第 251 步開始。
                              請沿用原本的資料集和縮小倍率。指定的最後步數須大於存檔步數。
  --opensplat PATH             執行檔路徑，預設 ~/3dgs-tools/OpenSplat-1.2.2/build/opensplat。

  先執行 ./compile.sh build，或用 --opensplat 指定已編譯的執行檔。
  專案附帶的 dataset/test_scene 已有照片和 COLMAP 結果，可直接訓練。
  若要用自己的照片，先完成 COLMAP 重建。資料集須含 images/ 和
  COLMAP 的 cameras.bin、images.bin、points3D.bin。
  三個 .bin 檔可放在 sparse/0/ 或資料集根目錄。
  預設路徑以腳本所在目錄為準，自行傳入的相對路徑以目前工作目錄為準。

  使用 CPU 訓練，輸出模型會置中。每 250 步存一份中途 PLY。
  若輸出檔或同名的中途 PLY 已存在，請指定新的輸出路徑。

English

  dataset-directory  Dataset directory. Defaults to dataset/test_scene.
  iterations         Final iteration number. Defaults to 3000.
  output.ply         Output file. Defaults to outputs/<dataset>_<iterations>.ply.
                     When resuming, defaults to outputs/<dataset>_from_<saved-step>_<final-step>.ply.

  -jobs COUNT                  Set the number of CPU threads for LibTorch operations.
  -d, --downscale FACTOR       Input image downscale factor. The default of 2 halves each dimension.
                              Set it to 1 to keep the original resolution.
  --resume CHECKPOINT.ply      Resume from a PLY saved by this script. A step-250 checkpoint starts at 251.
                              Reuse the original dataset and downscale factor, and set a later final step.
  --opensplat PATH             Executable path. Defaults to ~/3dgs-tools/OpenSplat-1.2.2/build/opensplat.

  Run ./compile.sh build first, or use --opensplat to select an existing executable.
  The included dataset/test_scene is ready to train with images and a COLMAP model.
  For your own photos, run COLMAP reconstruction first. The dataset needs
  images/ and COLMAP's cameras.bin, images.bin, and points3D.bin.
  Put the three .bin files in sparse/0/ or the dataset root.
  Default paths are relative to the script. Relative paths you pass are resolved
  from your current working directory.

  Training runs on the CPU and centers the exported model. A PLY checkpoint
  is saved every 250 iterations. Choose a new output path if the output file
  or its checkpoints already exist.

範例 / Examples

  # 用附帶資料試跑 100 步 / Run 100 steps on the included dataset
  ./train.sh dataset/test_scene 100 outputs/test_scene_quick.ply

  # 用附帶資料訓練 3000 步 / Train the included dataset for 3000 steps
  ./train.sh dataset/test_scene

  # 用 2 個 CPU 運算執行緒訓練 / Train with 2 CPU compute threads
  ./train.sh -jobs 2

  # 以原始解析度訓練 / Train at original resolution
  ./train.sh --downscale 1 dataset/test_scene 3000 outputs/test_scene_full_3000.ply

  # 第 250 步存檔存在後，續跑至第 3000 步 / Resume to step 3000 once the step-250 PLY exists
  ./train.sh --downscale 2 --resume outputs/test_scene_3000_250.ply
HELP
}

if (( $# == 0 )) || [[ $1 == help || $1 == --help || $1 == -h ]]; then
    show_help
    exit 0
fi

downscale=2
jobs=''
resume=''
opensplat=~/3dgs-tools/OpenSplat-1.2.2/build/opensplat
positionals=()
while (( $# > 0 )); do
    case "$1" in
        -jobs|-d|--downscale|--resume|--opensplat)
            [[ -n ${2:-} && $2 != -* ]] || die "Missing value for $1. See ./train.sh help."
            case "$1" in
                -jobs) jobs="$2" ;;
                -d|--downscale) downscale="$2" ;;
                --resume) resume="$2" ;;
                --opensplat) opensplat="$2" ;;
            esac
            shift 2
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        --)
            shift
            positionals+=("$@")
            break
            ;;
        -*)
            die "Unknown option: $1. See ./train.sh help."
            ;;
        *)
            positionals+=("$1")
            shift
            ;;
    esac
done
(( ${#positionals[@]} <= 3 )) || die 'Too many positional arguments. See ./train.sh help.'

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
dataset="${positionals[0]:-$repo_dir/dataset/test_scene}"
iterations="${positionals[1]:-3000}"

[[ "$iterations" =~ ^[1-9][0-9]{0,8}$ ]] || die 'Iterations must be a positive integer with up to nine digits.'
[[ -z "$jobs" || "$jobs" =~ ^[1-9][0-9]{0,8}$ ]] ||
    die 'Jobs must be a positive integer with up to nine digits.'
[[ "$downscale" =~ ^[1-9][0-9]*(\.[0-9]+)?$ ]] ||
    die 'The downscale factor must be a number greater than or equal to 1.'
[[ -x "$opensplat" && -f "$opensplat" ]] ||
    die "OpenSplat executable not found at $opensplat. Run $repo_dir/compile.sh build or specify --opensplat PATH."
[[ -d "$dataset/images" ]] || die "Missing images directory: $dataset/images"
dataset="$(cd -- "$dataset" && pwd -P)"

model_dir="$dataset/sparse/0"
if [[ -f "$dataset/cameras.bin" ]]; then
    model_dir="$dataset"
fi
for model_file in cameras.bin images.bin points3D.bin; do
    [[ -s "$model_dir/$model_file" ]] ||
        die "Missing or empty COLMAP file: $model_dir/$model_file. Reconstruct this dataset first."
done

default_stem="${dataset##*/}_$iterations"
resume_args=()
if [[ -n "$resume" ]]; then
    [[ "$resume" == *.ply && -f "$resume" && -s "$resume" ]] ||
        die "Expected an existing PLY checkpoint: $resume"
    if ! { IFS= read -r ply_magic && IFS= read -r ply_format && IFS= read -r ply_comment; } < "$resume"; then
        die "Could not read the PLY checkpoint header: $resume"
    fi
    checkpoint_pattern='^comment Generated by opensplat at iteration ([1-9][0-9]{0,8})$'
    [[ "$ply_magic" == ply && "$ply_format" == 'format binary_little_endian 1.0' &&
       "$ply_comment" =~ $checkpoint_pattern ]] ||
        die "Expected an OpenSplat PLY checkpoint with a saved iteration: $resume"
    saved_step="${BASH_REMATCH[1]}"
    (( iterations > saved_step )) ||
        die "Final iteration ($iterations) must be greater than the checkpoint iteration ($saved_step)."
    default_stem="${dataset##*/}_from_${saved_step}_$iterations"
    resume_args=(--resume "$resume")
fi

output="${positionals[2]:-$repo_dir/outputs/$default_stem.ply}"
[[ "$output" == *.ply ]] || die 'The output path must end in .ply.'
output_dir="$(dirname -- "$output")"
mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
output="$output_dir/$(basename -- "$output")"

# Hold the output directory lock until OpenSplat has finished writing checkpoints.
exec 9<"$output_dir"
flock -n 9 || die "Another training process is using $output_dir."
[[ ! -e "$output" && ! -L "$output" ]] || die "Output already exists: $output"
shopt -s nullglob
checkpoints=("${output%.ply}"_[0-9]*.ply)
(( ${#checkpoints[@]} == 0 )) || die "Checkpoints already exist for $output. Choose a new output path."

# Shorter runs use OpenSplat's default densification cutoff.
densify_until=-1
if (( iterations >= 3000 )); then
    densify_until=2000
fi

if [[ -n "$resume" ]]; then
    printf 'Resuming on CPU from step %s through %s\nCheckpoint: %s\n' "$((saved_step + 1))" "$iterations" "$resume"
else
    printf 'Training on CPU for %s steps\n' "$iterations"
fi
printf 'Dataset: %s\nDownscale factor: %s\nOutput: %s\n' "$dataset" "$downscale" "$output"

# Pass the requested CPU thread count to LibTorch.
if [[ -n "$jobs" ]]; then
    export OMP_NUM_THREADS="$jobs" MKL_NUM_THREADS="$jobs"
fi

"$opensplat" "$dataset" --cpu --center -d "$downscale" -n "$iterations" \
    --refine-every 250 --densify-until "$densify_until" --save-every 250 \
    "${resume_args[@]}" -o "$output"
[[ -s "$output" ]] || die "OpenSplat exited without writing a nonempty PLY: $output"
printf 'Training output: %s\n' "$output"
