# Test-only: stands in for MediaPipe's @windows_opencv repository using static
# OpenCV 4.10 (core + imgproc) built with /MD (BUILD_WITH_STATIC_CRT=OFF).
cc_library(
    name = "opencv",
    srcs = glob(["lib/**/opencv_imgproc*.lib", "x64/**/opencv_imgproc*.lib"], allow_empty = True) +
           glob(["lib/**/opencv_core*.lib", "x64/**/opencv_core*.lib"], allow_empty = True) +
           glob(
               ["lib/**/*.lib", "x64/**/*.lib"],
               exclude = ["**/opencv_imgproc*.lib", "**/opencv_core*.lib"],
               allow_empty = True,
           ),
    hdrs = glob(["include/**/*.h*"]),
    includes = ["include/"],
    linkstatic = 1,
    visibility = ["//visibility:public"],
)
