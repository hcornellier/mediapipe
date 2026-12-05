#!/bin/bash
# Test-only: runs harness_all against baseline, patched, and patched_affinity
# across vision, text, and audio tasks, verifying bit-exact output hashes and
# reporting thread counts and latencies to GITHUB_STEP_SUMMARY.
#
# Usage: run_harness.sh <out>
set -uo pipefail
ci="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$ci/.." && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd)"
work="$out/harness"
mkdir -p "$work"

os="$(uname -s)"
is_win=0
case "$os" in
  MINGW*|MSYS*|CYGWIN*) is_win=1 ;;
esac

winpath() {
  if [ "$is_win" = 1 ]; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

fetch() {
  echo "Downloading $(basename "$2")..."
  curl -fsSL --retry 3 -o "$2" "$1"
}

hf="https://huggingface.co/litert-community"
fixtures="https://raw.githubusercontent.com/google/flutter-mediapipe/main/packages/mediapipe-task-vision/test/fixtures/landmark_tasks"

fetch "$hf/MediaPipe-PoseLandmarker-Lite/resolve/105f65fd3484e46a25fe517a3722932d4392083c/pose_landmarker_lite.task" "$work/pose.task" || exit 1
fetch "$hf/MediaPipe-HandLandmarker-Full/resolve/74806d5014cdd5bd6ce94a80a0e4e93ae4cf2f9b/hand_landmarker.task" "$work/hand.task" || exit 1
fetch "$hf/MediaPipe-ImageClassifier-EfficientNet-Lite0/resolve/a41ac2f251fb8f9e1f0d8cc12eea427d1c379cbc/efficientnet_lite0_float32.tflite" "$work/classify.tflite" || exit 1
fetch "$hf/MediaPipe-ObjectDetector-EfficientDet-Lite0/resolve/2c3b3e2fc45b9fddf8ef8ad03a63ca874458add6/efficientdet_lite0_float32.tflite" "$work/detect.tflite" || exit 1
fetch "$hf/MediaPipe-ImageSegmenter-DeepLab-V3/resolve/739202fd92e4a822ba439afe91bdf69254227d94/deeplab_v3.tflite" "$work/segment.tflite" || exit 1
fetch "$hf/MediaPipe-TextClassifier-MobileBERT/resolve/ed51b3985b8cfe3b16e0c70d0c706a0f04bc15d4/bert_classifier.tflite" "$work/text_classify.tflite" || exit 1
fetch "$hf/MediaPipe-AudioClassifier-YAMNet/resolve/fcd63e19bd0a7a0d3d8c9c070af1898f7dd29675/yamnet.tflite" "$work/audio_classify.tflite" || exit 1
fetch "$fixtures/pose.rgb" "$work/pose.rgb" || exit 1
fetch "$fixtures/right_hands.rgb" "$work/hand.rgb" || exit 1

if [ "$is_win" = 1 ]; then
  harness="$work/harness_all.exe"
  vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
  vs_dir="$("$vswhere" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | tr -d '\r')"
  cat > "$work/build_harness.bat" <<EOF
@echo off
call "$vs_dir\VC\Auxiliary\Build\vcvars64.bat" > nul
cl /nologo /std:c++17 /EHsc /O2 /W0 /I"$(cygpath -w "$repo")" "$(cygpath -w "$ci/harness_all.cc")" /Fe:"$(cygpath -w "$harness")"
EOF
  cmd.exe //c "$(cygpath -w "$work/build_harness.bat")" || exit 1
  cores="${NUMBER_OF_PROCESSORS:-unknown}"
  host_desc="Windows $(uname -m)"
else
  harness="$work/harness_all"
  "${CXX:-c++}" -std=c++17 -O2 -w -I "$repo" "$ci/harness_all.cc" -ldl -o "$harness" || exit 1
  cores="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
  host_desc="$(uname -s) $(uname -m)"
fi

summary_file="$work/summary.md"
{
  echo "### $host_desc, $cores cores reported"
  echo
  echo "| CPUs allowed | Task | Variant | Run | Threads | Median ms | p90 ms | Output hash |"
  echo "|---|---|---|---|---|---|---|---|"
} > "$summary_file"

find_lib() {
  local variant="$1" family="$2"
  ls "$out/$variant"/*mediapipe_tasks_"$family".* 2>/dev/null | head -1
}

status=0
# Associative check of output hashes per (cpus, task) using a flat log.
hash_log="$work/hashes.txt"
: > "$hash_log"

run_set() {
  local cpus="$1" reps="$2" iters="$3"
  local prefix_cmd=()
  [ "$cpus" != all ] && prefix_cmd=(taskset -c "$cpus")
  local tasks=(pose hand classify detect segment text_classify audio_classify)
  for rep in $(seq 1 "$reps"); do
    for task in "${tasks[@]}"; do
      local family=vision
      local extra=()
      case "$task" in
        pose)
          extra=("$(winpath "$work/pose.task")" "$(winpath "$work/pose.rgb")" 1000 667 "$iters") ;;
        hand)
          extra=("$(winpath "$work/hand.task")" "$(winpath "$work/hand.rgb")" 720 382 "$iters") ;;
        classify)
          extra=("$(winpath "$work/classify.tflite")" "$(winpath "$work/pose.rgb")" 1000 667 "$iters") ;;
        detect)
          extra=("$(winpath "$work/detect.tflite")" "$(winpath "$work/pose.rgb")" 1000 667 "$iters") ;;
        segment)
          extra=("$(winpath "$work/segment.tflite")" "$(winpath "$work/pose.rgb")" 1000 667 "$iters") ;;
        text_classify)
          family=text
          extra=("$(winpath "$work/text_classify.tflite")" "$iters") ;;
        audio_classify)
          family=audio
          extra=("$(winpath "$work/audio_classify.tflite")" "$iters") ;;
      esac
      for variant in baseline patched patched_affinity; do
        local lib
        lib="$(find_lib "$variant" "$family")"
        [ -n "$lib" ] || continue
        result="$(${prefix_cmd[@]+"${prefix_cmd[@]}"} "$harness" "$task" "$(winpath "$lib")" "${extra[@]}" 2> "$work/stderr.txt")"
        if [ $? -ne 0 ]; then
          echo "FAILED: cpus=$cpus $task $variant"; tail -10 "$work/stderr.txt"; status=1; continue
        fi
        med="$(echo "$result" | sed -n 's/.*median=\([0-9.]*\).*/\1/p')"
        p90="$(echo "$result" | sed -n 's/.*p90=\([0-9.]*\).*/\1/p')"
        thr="$(echo "$result" | sed -n 's/.*peak=\([0-9]*\).*/\1/p')"
        hash="$(echo "$result" | sed -n 's/.*hash=\([0-9a-f]*\).*/\1/p')"
        echo "cpus=$cpus $task $variant rep$rep threads=$thr median=$med p90=$p90 hash=$hash"
        echo "| $cpus | $task | $variant | $rep | $thr | $med | $p90 | \`$hash\` |" >> "$summary_file"
        echo "$task $hash" >> "$hash_log"
      done
    done
  done
}

run_set all "${THREAD_TEST_REPS:-3}" "${THREAD_TEST_ITERS:-40}"
if [ "$os" = Linux ]; then
  run_set 0 2 30
  run_set 0,1 2 30
fi

# Verify bit-exact output identity per task across every variant and CPU cap.
echo "" >> "$summary_file"
echo "#### Output hash identity check" >> "$summary_file"
for task in pose hand classify detect segment text_classify audio_classify; do
  uniq_hashes="$(awk -v t="$task" '$1==t {print $2}' "$hash_log" | sort -u)"
  count="$(echo "$uniq_hashes" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [ "$count" -eq 1 ]; then
    echo "- \`$task\`: **PASS** (bit-exact across all variants/runs: \`$uniq_hashes\`)" >> "$summary_file"
  elif [ "$count" -gt 1 ]; then
    echo "- \`$task\`: **DIFF DETECTED** ($(echo "$uniq_hashes" | tr '\n' ' '))" >> "$summary_file"
    status=1
  fi
done

cat "$summary_file"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$summary_file" >> "$GITHUB_STEP_SUMMARY"
fi
exit $status
