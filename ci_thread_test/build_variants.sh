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

os="$(uname -s)"
startup_flags=()
platform_flags=()
case "$os" in
  Linux)
    cpus="$(getconf _NPROCESSORS_ONLN)"
    platform_flags+=(
      "--override_repository=linux_opencv=$opencv"
      "--linkopt=-fuse-ld=lld"
    )
    ;;
  Darwin)
    cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
    platform_flags+=(
      "--override_repository=macos_opencv=$opencv"
      "--apple_generate_dsym=false"
    )
    ;;
  MINGW*|MSYS*|CYGWIN*)
    cpus="${NUMBER_OF_PROCESSORS:-4}"
    export BAZEL_SH="$(cygpath -m "$(which bash)")"
    vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    vs_dir="$("$vswhere" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | tr -d '\r')"
    if [ -n "$vs_dir" ]; then
      export BAZEL_VC="$(cygpath -m "$vs_dir")/VC"
    fi
    win_opencv="$(cygpath -m "$opencv")"
    # Short output_user_root prevents Windows MAX_PATH failures during compilation.
    broot="C:/b"
    if [ -d /d ]; then
      avail_c="$(df -k /c | awk 'NR==2{print $4}')"
      avail_d="$(df -k /d | awk 'NR==2{print $4}')"
      if [ "${avail_d:-0}" -gt "${avail_c:-0}" ]; then broot="D:/b"; fi
    fi
    echo "Windows BAZEL_SH=$BAZEL_SH BAZEL_VC=${BAZEL_VC:-unset} output_user_root=$broot opencv=$win_opencv"
    stub_swift="$out/swift_stub"
    mkdir -p "$stub_swift"
    echo "# Empty stub so rules_swift does not fail on Windows without swiftc.exe" > "$stub_swift/BUILD"
    echo 'workspace(name = "build_bazel_rules_swift_local_config")' > "$stub_swift/WORKSPACE"
    win_stub_swift="$(cygpath -m "$stub_swift")"
    startup_flags+=("--output_user_root=$broot")
    platform_flags+=(
      "--override_repository=windows_opencv=$win_opencv"
      "--override_repository=rules_swift~~non_module_deps~build_bazel_rules_swift_local_config=$win_stub_swift"
      # MSVC options are written with a leading '-' so that Git Bash does not
      # rewrite them as paths ("/bigobj" became "C:/Program Files/Git/bigobj").
      "--copt=-bigobj"
      # protobuf refuses MSVC under Bazel without this.
      "--define=protobuf_allow_msvc=true"
      # pthreadpool's C sources need C11 atomics and C11 <threads.h>.
      '--per_file_copt=.*pthreadpool.*\.c$@-std:c11,-experimental:c11atomics'
      # resource_util_windows.cc calls absl::StrCat without including its header.
      '--per_file_copt=.*resource_util_windows\.cc$@-FIabsl/strings/str_cat.h'
      # audio_decoder.cc reads GCC/Clang byte-order macros that MSVC lacks.
      '--per_file_copt=.*semantic_retriever/audio_decoder\.cc$@-D__BYTE_ORDER__=1234,-D__ORDER_LITTLE_ENDIAN__=1234'
    )
    ;;
  *)
    echo "unsupported host: $os"; exit 1 ;;
esac

families="vision text audio decision retrieval"
targets=()
for f in $families; do
  # The documented ":<name>_lib" alias fails with public Bazel 7.7.0: its copy
  # genrule and the cc_binary both claim the same output. Build the cc_binary itself.
  targets+=("//mediapipe/tasks/c:mediapipe_tasks_$f")
done

cd "$repo"
status=0
build() {
  local variant="$1"
  echo "::group::build $variant"
  bazel ${startup_flags[@]+"${startup_flags[@]}"} build -c opt -k --define MEDIAPIPE_DISABLE_GPU=1 \
    --jobs="$cpus" "${platform_flags[@]}" "${targets[@]}" \
    > "$out/build-$variant.log" 2>&1
  local code=$?
  tail -35 "$out/build-$variant.log"
  echo "bazel exit code for $variant: $code"
  mkdir -p "$out/$variant"
  for f in $families; do
    copied=0
    for cand in \
      "bazel-bin/mediapipe/tasks/c/libmediapipe_tasks_${f}.so" \
      "bazel-bin/mediapipe/tasks/c/libmediapipe_tasks_${f}.dylib" \
      "bazel-bin/mediapipe/tasks/c/mediapipe_tasks_${f}.dll" \
      "bazel-bin/mediapipe/tasks/c/libmediapipe_tasks_${f}.dll"; do
      if [ -f "$cand" ]; then
        cp -f "$cand" "$out/$variant/"
        copied=1
      fi
    done
    # On Windows, Bazel sometimes emits cc_binary(linkshared=True) without .dll suffix.
    if [ "$copied" = 0 ] && [ -f "bazel-bin/mediapipe/tasks/c/mediapipe_tasks_${f}" ]; then
      case "$os" in
        MINGW*|MSYS*|CYGWIN*)
          cp -f "bazel-bin/mediapipe/tasks/c/mediapipe_tasks_${f}" "$out/$variant/mediapipe_tasks_${f}.dll"
          ;;
      esac
    fi
  done
  ls -l "$out/$variant" || true
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$out/$variant" && sha256sum ./* 2>/dev/null) || true
  else
    (cd "$out/$variant" && shasum -a 256 ./* 2>/dev/null) || true
  fi
  if ! ls "$out/$variant"/*mediapipe_tasks_vision.* > /dev/null 2>&1; then status=1; fi
  echo "::endgroup::"
}

build baseline
if [ "$status" != 0 ]; then
  echo "baseline build produced no vision library; skipping the patched builds"
  grep -a -E "error C[0-9]+|fatal error|error LNK[0-9]+" "$out/build-baseline.log" | cut -c1-300 | sort | uniq -c | sort -rn | head -40
  exit 1
fi
git apply "$ci/thread_default.patch" && build patched
git apply -R "$ci/thread_default.patch"
git apply "$ci/thread_default_affinity.patch" && build patched_affinity
git apply -R "$ci/thread_default_affinity.patch"
exit $status
