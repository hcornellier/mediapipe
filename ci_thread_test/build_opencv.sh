#!/bin/bash
# Test-only: builds a small static OpenCV 4.10 (core + imgproc) into <prefix>
# and makes <prefix> usable as a Bazel repository overriding @linux_opencv,
# @macos_opencv, or @windows_opencv.
#
# Usage: build_opencv.sh <prefix>
set -euo pipefail
prefix="$1"
ci="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
git clone -q --depth 1 --branch 4.10.0 https://github.com/opencv/opencv.git "$work/opencv"
mkdir -p "$work/build" "$prefix"
cd "$work/build"

os="$(uname -s)"
case "$os" in
  Linux|Darwin)
    cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
    extra=""
    if [ "$os" = Darwin ]; then
      extra="-DWITH_LAPACK=OFF -DWITH_OPENCL=OFF -DWITH_APPLE_FRAMEWORK=OFF"
      if [ "${TARGET_ARCH:-}" = arm64 ]; then
        extra="$extra -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 -DCMAKE_SYSTEM_NAME=Darwin -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCPU_BASELINE=NEON -DCPU_DISPATCH="
      fi
    fi
    # shellcheck disable=SC2086
    cmake "$work/opencv" \
      -DCMAKE_BUILD_TYPE=RELEASE -DCMAKE_INSTALL_PREFIX="$prefix" \
      -DBUILD_SHARED_LIBS=OFF -DBUILD_LIST=imgproc,core \
      -DWITH_ITT=OFF -DWITH_IPP=OFF -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF \
      -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_opencv_ts=OFF \
      -DCV_ENABLE_INTRINSICS=ON -DWITH_EIGEN=ON -DWITH_PTHREADS=ON -DWITH_PTHREADS_PF=ON \
      $extra > "$work/configure.log" 2>&1 || { tail -40 "$work/configure.log"; exit 1; }
    cmake --build . -j "$cpus" > "$work/build.log" 2>&1 || { tail -40 "$work/build.log"; exit 1; }
    cmake --install . > "$work/install.log" 2>&1
    cp "$ci/opencv_repo.BUILD" "$prefix/BUILD.bazel"
    echo 'workspace(name = "opencv_override")' > "$prefix/WORKSPACE"
    ls -l "$prefix"/lib*/libopencv_*.a
    if [ "$os" = Darwin ]; then
      lipo -info "$prefix"/lib*/libopencv_*.a || true
    fi
    ;;
  MINGW*|MSYS*|CYGWIN*)
    win_src="$(cygpath -w "$work/opencv")"
    win_build="$(cygpath -w "$work/build")"
    win_prefix="$(cygpath -w "$prefix")"
    cpus="${NUMBER_OF_PROCESSORS:-4}"
    vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    vs_dir="$("$vswhere" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | tr -d '\r')"
    echo "Detected Visual Studio at: $vs_dir"
    if command -v ninja >/dev/null 2>&1; then
      echo "Building static OpenCV with Ninja + MSVC"
      cat > "$work/build_opencv.bat" <<EOF
@echo off
call "$vs_dir\VC\Auxiliary\Build\vcvars64.bat" || exit /b 1
cmake "$win_src" -B "$win_build" -G Ninja ^
  -DCMAKE_BUILD_TYPE=Release ^
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 ^
  -DCMAKE_INSTALL_PREFIX="$win_prefix" ^
  -DBUILD_SHARED_LIBS=OFF -DBUILD_WITH_STATIC_CRT=OFF ^
  -DBUILD_LIST=imgproc,core -DBUILD_opencv_world=OFF ^
  -DOPENCV_LIB_INSTALL_PATH=lib -DOPENCV_3P_LIB_INSTALL_PATH=lib ^
  -DOPENCV_INCLUDE_INSTALL_PATH=include ^
  -DBUILD_ZLIB=ON -DWITH_ITT=OFF -DWITH_IPP=OFF -DWITH_OPENCL=OFF -DWITH_EIGEN=OFF ^
  -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF ^
  -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_opencv_ts=OFF ^
  -DBUILD_JAVA=OFF -DBUILD_opencv_python2=OFF -DBUILD_opencv_python3=OFF || exit /b 1
cmake --build "$win_build" --target install -j $cpus || exit /b 1
EOF
    else
      echo "Building static OpenCV with default Visual Studio generator"
      cat > "$work/build_opencv.bat" <<EOF
@echo off
cmake "$win_src" -B "$win_build" -A x64 ^
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 ^
  -DCMAKE_INSTALL_PREFIX="$win_prefix" ^
  -DBUILD_SHARED_LIBS=OFF -DBUILD_WITH_STATIC_CRT=OFF ^
  -DBUILD_LIST=imgproc,core -DBUILD_opencv_world=OFF ^
  -DOPENCV_LIB_INSTALL_PATH=lib -DOPENCV_3P_LIB_INSTALL_PATH=lib ^
  -DOPENCV_INCLUDE_INSTALL_PATH=include ^
  -DBUILD_ZLIB=ON -DWITH_ITT=OFF -DWITH_IPP=OFF -DWITH_OPENCL=OFF -DWITH_EIGEN=OFF ^
  -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF ^
  -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_opencv_ts=OFF ^
  -DBUILD_JAVA=OFF -DBUILD_opencv_python2=OFF -DBUILD_opencv_python3=OFF || exit /b 1
cmake --build "$win_build" --config Release --target INSTALL --parallel $cpus || exit /b 1
EOF
    fi
    cmd.exe //c "$(cygpath -w "$work/build_opencv.bat")" > "$work/build.log" 2>&1 || { tail -60 "$work/build.log"; exit 1; }
    cp "$ci/opencv_windows_repo.BUILD" "$prefix/BUILD.bazel"
    echo 'workspace(name = "opencv_override")' > "$prefix/WORKSPACE"
    echo "Installed OpenCV files:"
    ls -la "$prefix" "$prefix/lib" "$prefix/include" 2>&1 || true
    ;;
  *)
    echo "unsupported host: $os"; exit 1 ;;
esac
