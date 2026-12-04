#!/bin/bash
# Test-only: runs harness_landmarks against each library variant in <out> and
# prints one row per run (thread count, latency, output hash). On Linux it
# repeats the runs pinned to 1 and 2 cores with taskset.
#
# Usage: run_harness.sh <out>
set -uo pipefail
ci="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$ci/.." && pwd)"
out="$(cd "$1" && pwd)"
work="$out/harness"
mkdir -p "$work"

fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }
models=https://storage.googleapis.com/mediapipe-models
fixtures=https://raw.githubusercontent.com/google/flutter-mediapipe/main/packages/mediapipe-task-vision/test/fixtures/landmark_tasks
fetch "$models/pose_landmarker/pose_landmarker_lite/float16/latest/pose_landmarker_lite.task" "$work/pose.task" || exit 1
fetch "$models/hand_landmarker/hand_landmarker/float16/latest/hand_landmarker.task" "$work/hand.task" || exit 1
fetch "$fixtures/pose.rgb" "$work/pose.rgb" || exit 1
fetch "$fixtures/right_hands.rgb" "$work/hand.rgb" || exit 1
(cd "$work" && shasum -a 256 pose.task hand.task pose.rgb hand.rgb)

"${CXX:-c++}" -std=c++17 -O2 -w -I "$repo" "$ci/harness_landmarks.cc" -ldl -o "$work/harness_landmarks" || exit 1

cores="$(getconf _NPROCESSORS_ONLN)"
summary="${GITHUB_STEP_SUMMARY:-$work/summary.md}"
{
  echo "### $(uname -s) $(uname -m), $cores cores reported"
  echo
  echo "| CPUs allowed | Task | Variant | Run | Threads | Median ms | p90 ms | Output hash |"
  echo "|---|---|---|---|---|---|---|---|"
} >> "$summary"

status=0
run_set() {
  local cpus="$1" reps="$2"
  local prefix=""
  [ "$cpus" != all ] && prefix="taskset -c $cpus"
  for rep in $(seq 1 "$reps"); do
    for task in pose hand; do
      if [ "$task" = pose ]; then size="1000 667"; else size="720 382"; fi
      for variant in baseline patched patched_affinity; do
        lib="$(ls "$out/$variant"/libmediapipe_tasks_vision.* 2>/dev/null | head -1)"
        [ -n "$lib" ] || continue
        # shellcheck disable=SC2086
        result="$($prefix "$work/harness_landmarks" "$task" "$lib" "$work/$task.task" "$work/$task.rgb" $size 100 2> "$work/stderr.txt")"
        if [ $? -ne 0 ]; then
          echo "FAILED: $task $variant cpus=$cpus"; tail -5 "$work/stderr.txt"; status=1; continue
        fi
        med="$(echo "$result" | sed -n 's/.*median=\([0-9.]*\).*/\1/p')"
        p90="$(echo "$result" | sed -n 's/.*p90=\([0-9.]*\).*/\1/p')"
        thr="$(echo "$result" | sed -n 's/.*peak=\([0-9]*\).*/\1/p')"
        hash="$(echo "$result" | sed -n 's/.*hash=\([0-9a-f]*\).*/\1/p')"
        echo "cpus=$cpus $task $variant rep$rep threads=$thr median=$med p90=$p90 hash=$hash"
        echo "| $cpus | $task | $variant | $rep | $thr | $med | $p90 | \`$hash\` |" >> "$summary"
      done
    done
  done
}

run_set all 3
if [ "$(uname -s)" = Linux ]; then
  run_set 0 2
  run_set 0,1 2
fi
exit $status
