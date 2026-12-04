#!/bin/bash
# Test-only: builds a small static OpenCV 4.10 (core + imgproc) into <prefix>,
# with the cmake options of MediaPipe's Dockerfile.manylinux_2_28_x86_64, and
# makes <prefix> usable as a Bazel repository that stands in for
# @linux_opencv / @macos_opencv (see opencv_repo.BUILD).
#
# Usage: build_opencv.sh <prefix>
set -euo pipefail
prefix="$1"
ci="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
git clone -q --depth 1 --branch 4.10.0 https://github.com/opencv/opencv.git "$work/opencv"
mkdir "$work/build"
cd "$work/build"
extra=""
if [ "$(uname -s)" = Darwin ]; then
  extra="-DWITH_LAPACK=OFF -DWITH_OPENCL=OFF"
fi
# shellcheck disable=SC2086
cmake "$work/opencv" \
  -DCMAKE_BUILD_TYPE=RELEASE -DCMAKE_INSTALL_PREFIX="$prefix" \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_LIST=imgproc,core \
  -DWITH_ITT=OFF -DWITH_IPP=OFF -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF \
  -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_opencv_ts=OFF \
  -DCV_ENABLE_INTRINSICS=ON -DWITH_EIGEN=ON -DWITH_PTHREADS=ON -DWITH_PTHREADS_PF=ON \
  $extra > "$work/configure.log" 2>&1 || { tail -40 "$work/configure.log"; exit 1; }
cmake --build . -j "$(getconf _NPROCESSORS_ONLN)" > "$work/build.log" 2>&1 || { tail -40 "$work/build.log"; exit 1; }
cmake --install . > "$work/install.log" 2>&1
cp "$ci/opencv_repo.BUILD" "$prefix/BUILD.bazel"
echo 'workspace(name = "opencv_override")' > "$prefix/WORKSPACE"
ls -l "$prefix"/lib*/libopencv_*.a
