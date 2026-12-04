#!/bin/bash
# Test-only: builds the five MediaPipe Tasks C libraries three times from this
# checkout (unpatched, with thread_default.patch, with
# thread_default_affinity.patch) and copies them to <out>/<variant>/.
#
# Usage: build_variants.sh <opencv_prefix> <out>
set -uo pipefail
ci="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$ci/.." && pwd)"
opencv="$1"
out="$2"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

case "$(uname -s)" in
  Linux)
    # MediaPipe links these libraries with --icf=all, which GNU ld.bfd rejects.
    platform_flags="--override_repository=linux_opencv=$opencv --linkopt=-fuse-ld=lld" ;;
  Darwin)
    platform_flags="--override_repository=macos_opencv=$opencv" ;;
  *)
    echo "unsupported host"; exit 1 ;;
esac

families="vision text audio decision retrieval"
targets=""
for f in $families; do
  # The documented ":<name>_lib" alias fails with public Bazel: its copy genrule
  # and the cc_binary both claim the same output. Build the cc_binary itself.
  targets="$targets //mediapipe/tasks/c:mediapipe_tasks_$f"
done

cd "$repo"
status=0
build() {
  local variant="$1"
  echo "::group::build $variant"
  # shellcheck disable=SC2086
  bazel build -c opt -k --define MEDIAPIPE_DISABLE_GPU=1 \
    --jobs="$(getconf _NPROCESSORS_ONLN)" $platform_flags $targets \
    > "$out/build-$variant.log" 2>&1
  local code=$?
  tail -25 "$out/build-$variant.log"
  echo "bazel exit code for $variant: $code"
  mkdir -p "$out/$variant"
  for f in $families; do
    for ext in so dylib; do
      src="bazel-bin/mediapipe/tasks/c/libmediapipe_tasks_$f.$ext"
      if [ -f "$src" ]; then cp -f "$src" "$out/$variant/"; fi
    done
  done
  ls -l "$out/$variant" || true
  (cd "$out/$variant" && shasum -a 256 ./* 2>/dev/null) || true
  # The vision library is the one the direct test needs.
  if ! ls "$out/$variant"/libmediapipe_tasks_vision.* > /dev/null 2>&1; then status=1; fi
  echo "::endgroup::"
}

build baseline
git apply "$ci/thread_default.patch" && build patched
git apply -R "$ci/thread_default.patch"
git apply "$ci/thread_default_affinity.patch" && build patched_affinity
git apply -R "$ci/thread_default_affinity.patch"
exit $status
