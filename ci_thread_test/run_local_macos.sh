#!/bin/bash
# Test-only: runs the desktop CPU thread default comparison on a local Mac.
#
# Builds the five MediaPipe Tasks C libraries from this checkout three times
# (unpatched, thread_default.patch, thread_default_affinity.patch), runs the
# direct comparison (thread counts, latency, bit-exact output hashes), and
# collects a small, shareable results folder.
#
# Usage: bash ci_thread_test/run_local_macos.sh [workdir]
#   workdir defaults to ~/mp-thread-test. Re-running reuses finished steps.
#
# Nothing is installed and nothing is pushed. Needs: Xcode command line tools,
# cmake, git, curl, and bazelisk (or bazel 7.7.0) on PATH.
set -uo pipefail
ci="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$ci/.." && pwd)"
work="${1:-$HOME/mp-thread-test}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
results="$work/results"
mkdir -p "$results"

if [ "$(uname -s)" != Darwin ]; then
  echo "This script is for macOS."; exit 1
fi

# ---- 1. Tools -------------------------------------------------------------
missing=""
for tool in git curl cmake c++; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if command -v bazelisk >/dev/null 2>&1 && ! command -v bazel >/dev/null 2>&1; then
  # The build scripts call "bazel"; expose bazelisk under that name for this run only.
  mkdir -p "$work/bin"
  ln -sf "$(command -v bazelisk)" "$work/bin/bazel"
  export PATH="$work/bin:$PATH"
fi
command -v bazel >/dev/null 2>&1 || missing="$missing bazelisk"
xcode-select -p >/dev/null 2>&1 || missing="$missing xcode-command-line-tools"
if [ -n "$missing" ]; then
  echo "Missing tools:$missing"
  echo "Install with:  xcode-select --install ; brew install bazelisk cmake"
  exit 1
fi

free_gb="$(df -g "$work" | awk 'NR==2{print $4}')"
echo "Free disk space at $work: ${free_gb} GB (the build needs roughly 25 GB)"
if [ "${free_gb:-0}" -lt 25 ]; then
  echo "Not enough free space; free some up or pass a workdir on a larger volume."
  exit 1
fi

# ---- 2. Host description (no hostname, user name or serial number) ---------
{
  echo "date_utc: $(date -u +%Y-%m-%dT%H:%MZ)"
  echo "macos: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  echo "arch: $(uname -m)"
  echo "model: $(sysctl -n hw.model 2>/dev/null)"
  echo "cpu: $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
  echo "logical_cpus: $(sysctl -n hw.ncpu)"
  echo "physical_cpus: $(sysctl -n hw.physicalcpu)"
  echo "performance_cores: $(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo n/a)"
  echo "efficiency_cores: $(sysctl -n hw.perflevel1.physicalcpu 2>/dev/null || echo n/a)"
  echo "memory_gb: $(( $(sysctl -n hw.memsize) / 1073741824 ))"
  echo "power: $(pmset -g batt 2>/dev/null | head -1 | sed "s/Now drawing from //; s/'//g")"
  echo "low_power_mode: $(pmset -g 2>/dev/null | awk '/lowpowermode/{print $2}')"
  echo "xcode_clt: $(pkgutil --pkg-info=com.apple.pkg.CLTools_Executables 2>/dev/null | awk '/version/{print $2}')"
  echo "compiler: $(c++ --version 2>/dev/null | head -1)"
  echo "bazel: $(cd "$repo" && bazel --version 2>/dev/null)"
  echo "cmake: $(cmake --version | head -1)"
  echo "mediapipe_commit: $(git -C "$repo" rev-parse HEAD)"
} > "$results/host.txt"
cat "$results/host.txt"
echo
echo "For clean timings: plug in the charger, turn Low Power Mode off, and"
echo "close other heavy apps while step 4 runs (about 5 minutes)."
echo

# ---- 3. Build ---------------------------------------------------------------
if ls "$work/opencv"/lib*/libopencv_core.a >/dev/null 2>&1; then
  echo "[1/3] OpenCV already built, skipping"
else
  echo "[1/3] Building static OpenCV 4.10 (a few minutes)"
  bash "$ci/build_opencv.sh" "$work/opencv" || { echo "OpenCV build failed"; exit 1; }
fi

have_all=1
for v in baseline patched patched_affinity; do
  ls "$work/out/$v"/libmediapipe_tasks_vision.dylib >/dev/null 2>&1 || have_all=0
done
if [ "$have_all" = 1 ] && [ "${THREAD_TEST_REBUILD:-0}" != 1 ]; then
  echo "[2/3] Libraries already built, skipping (set THREAD_TEST_REBUILD=1 to rebuild)"
  build_code=0
else
  echo "[2/3] Building MediaPipe three times (the first build is the long one)"
  start="$(date +%s)"
  bash "$ci/build_variants.sh" "$work/opencv" "$work/out"
  build_code=$?
  echo "build_seconds: $(( $(date +%s) - start ))" >> "$results/host.txt"
fi

# ---- 4. Compare -------------------------------------------------------------
harness_code=1
if [ "$build_code" = 0 ]; then
  echo "[3/3] Running the comparison"
  THREAD_TEST_REPS="${THREAD_TEST_REPS:-5}" THREAD_TEST_ITERS="${THREAD_TEST_ITERS:-60}" \
    bash "$ci/run_harness.sh" "$work/out" | tee "$results/harness_output.txt"
  harness_code=${PIPESTATUS[0]}
  cp -f "$work/out/harness/summary.md" "$results/summary.md" 2>/dev/null || true
else
  echo "[3/3] Skipped: the build failed"
fi

# ---- 5. Collect a shareable results folder ----------------------------------
# Paths under the home directory and the user name are removed, because the
# results are meant to be pushed to a public repository.
scrub() { sed -e "s|$HOME|~|g" -e "s|_bazel_$USER|_bazel_USER|g" -e "s|/Users/$USER|/Users/USER|g"; }
for v in baseline patched patched_affinity; do
  log="$work/out/build-$v.log"
  [ -f "$log" ] || continue
  tail -40 "$log" | scrub > "$results/build-$v.tail.txt"
  grep -a -E "^ERROR|error:|fatal error|Undefined symbols|ld: " "$log" | cut -c1-400 | scrub | head -200 > "$results/build-$v.errors.txt"
  [ -s "$results/build-$v.errors.txt" ] || rm -f "$results/build-$v.errors.txt"
done
if [ -f "$results/harness_output.txt" ]; then
  scrub < "$results/harness_output.txt" > "$results/harness_output.txt.tmp" && mv "$results/harness_output.txt.tmp" "$results/harness_output.txt"
fi
(cd "$work/out" 2>/dev/null && shasum -a 256 baseline/*.dylib patched/*.dylib patched_affinity/*.dylib 2>/dev/null) > "$results/library_sha256.txt" || true
{
  echo "build_exit: $build_code"
  echo "harness_exit: $harness_code"
} >> "$results/host.txt"

branch="thread-results/macos-$(uname -m)-$(date -u +%Y%m%d-%H%M)"
(
  cd "$results" || exit 1
  rm -rf .git
  git init -q
  git checkout -q -b "$branch"
  git add -A
  git -c user.name="${GIT_AUTHOR_NAME:-$(git -C "$repo" config user.name || echo thread-test)}" \
      -c user.email="${GIT_AUTHOR_EMAIL:-$(git -C "$repo" config user.email || echo thread-test@example.invalid)}" \
      commit -q -m "Test-only: desktop thread default results, macOS $(uname -m)"
)

echo
echo "=================================================================="
echo "Done. build_exit=$build_code harness_exit=$harness_code"
echo "Results folder: $results"
ls -1 "$results"
echo
echo "Have a look at the files first (they go to a public repository), then"
echo "share them with:"
echo
echo "  git -C \"$results\" push https://github.com/hcornellier/mediapipe.git \"$branch\""
echo
echo "The libraries themselves stay on this Mac, in $work/out."
echo "=================================================================="
[ "$build_code" = 0 ] && [ "$harness_code" = 0 ]
