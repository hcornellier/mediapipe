# Test-only: stands in for MediaPipe's @linux_opencv / @macos_opencv repository.
cc_library(
    name = "opencv",
    srcs = glob(["lib*/libopencv_imgproc.a"]) + glob(["lib*/libopencv_core.a"]),
    hdrs = glob(["include/opencv4/opencv2/**/*.h*"]),
    includes = ["include/opencv4/"],
    linkopts = select({
        "@bazel_tools//src/conditions:darwin": ["-lz"],
        "//conditions:default": [],
    }),
    linkstatic = 1,
    visibility = ["//visibility:public"],
)
