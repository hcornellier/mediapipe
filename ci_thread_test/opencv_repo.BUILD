# Test-only: stands in for MediaPipe's @linux_opencv / @macos_opencv repository.
# The same cc_library that Dockerfile.manylinux_2_28_x86_64 writes, pointing at
# the static OpenCV that build_opencv.sh installs next to this file.
cc_library(
    name = "opencv",
    srcs = glob(["lib*/libopencv_imgproc.a"]) + glob(["lib*/libopencv_core.a"]),
    hdrs = glob(["include/opencv4/opencv2/**/*.h*"]),
    includes = ["include/opencv4/"],
    linkopts = select({
        # Static OpenCV uses the system zlib on macOS.
        "@bazel_tools//src/conditions:darwin": ["-lz"],
        "//conditions:default": [],
    }),
    linkstatic = 1,
    visibility = ["//visibility:public"],
)
