// Direct A/B check of Pose Landmarker and Hand Landmarker in a MediaPipe Tasks
// vision library, without Flutter. Prints thread counts, latency and a hash of
// every landmark value so two libraries can be compared bit for bit.
//
// Usage: harness_landmarks <pose|hand> <library.so> <model.task> <image.rgb>
//                          <width> <height> [iterations]
#include <dlfcn.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#else
#include <dirent.h>
#endif

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "mediapipe/tasks/c/vision/hand_landmarker/hand_landmarker.h"
#include "mediapipe/tasks/c/vision/pose_landmarker/pose_landmarker.h"

#if defined(__APPLE__)
static int ThreadCount() {
  thread_act_array_t threads;
  mach_msg_type_number_t count = 0;
  if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) return -1;
  vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads),
                count * sizeof(thread_act_t));
  return static_cast<int>(count);
}
#else
static int ThreadCount() {
  int n = 0;
  if (DIR* d = opendir("/proc/self/task")) {
    while (dirent* e = readdir(d)) {
      if (e->d_name[0] != '.') ++n;
    }
    closedir(d);
  }
  return n;
}
#endif

template <typename T>
static T Sym(void* handle, const char* name) {
  void* p = dlsym(handle, name);
  if (!p) {
    fprintf(stderr, "missing symbol %s\n", name);
    exit(2);
  }
  return reinterpret_cast<T>(p);
}

static void Check(MpStatus s, char* err, const char* what) {
  if (s != kMpOk) {
    fprintf(stderr, "%s failed (%d): %s\n", what, s, err ? err : "");
    exit(3);
  }
}

struct Hasher {
  uint64_t h = 1469598103934665603ull;
  uint64_t values = 0;
  std::vector<float> all;
  void Add(float f) {
    all.push_back(f);
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    for (int b = 0; b < 4; ++b) {
      h ^= (bits >> (8 * b)) & 0xff;
      h *= 1099511628211ull;
    }
    ++values;
  }
  template <typename L>
  void AddList(const L* lists, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
      for (uint32_t k = 0; k < lists[i].landmarks_count; ++k) {
        const auto& p = lists[i].landmarks[k];
        Add(p.x);
        Add(p.y);
        Add(p.z);
        // Unset optional fields hold uninitialized memory; hash only set ones.
        Add(p.has_visibility ? p.visibility : 0.0f);
        Add(p.has_presence ? p.presence : 0.0f);
      }
    }
  }
};

int main(int argc, char** argv) {
  if (argc < 7) {
    fprintf(stderr,
            "usage: %s <pose|hand> <library.so> <model.task> <image.rgb> <width> <height> [iterations]\n",
            argv[0]);
    return 1;
  }
  const std::string task = argv[1];
  const int width = atoi(argv[5]), height = atoi(argv[6]);
  const int iterations = argc > 7 ? atoi(argv[7]) : 100;
  void* lib = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
  if (!lib) {
    fprintf(stderr, "dlopen: %s\n", dlerror());
    return 2;
  }
  std::ifstream in(argv[4], std::ios::binary);
  std::vector<uint8_t> pixels((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  if (pixels.size() != static_cast<size_t>(width) * height * 3) {
    fprintf(stderr, "image is %zu bytes, expected %d\n", pixels.size(), width * height * 3);
    return 2;
  }
  auto image_create = Sym<decltype(&MpImageCreateFromUint8Data)>(lib, "MpImageCreateFromUint8Data");
  auto image_free = Sym<decltype(&MpImageFree)>(lib, "MpImageFree");
  char* err = nullptr;
  MpImagePtr image = nullptr;
  Check(image_create(kMpImageFormatSrgb, width, height, pixels.data(),
                     static_cast<int>(pixels.size()), &image, &err),
        err, "MpImageCreateFromUint8Data");

  const int threads_start = ThreadCount();
  int threads_created = 0, threads_peak = 0;
  std::vector<double> ms;
  Hasher hasher;
  uint32_t found = 0;

  if (task == "pose") {
    auto create = Sym<decltype(&MpPoseLandmarkerCreate)>(lib, "MpPoseLandmarkerCreate");
    auto detect = Sym<decltype(&MpPoseLandmarkerDetectImage)>(lib, "MpPoseLandmarkerDetectImage");
    auto close_result = Sym<decltype(&MpPoseLandmarkerCloseResult)>(lib, "MpPoseLandmarkerCloseResult");
    auto close = Sym<decltype(&MpPoseLandmarkerClose)>(lib, "MpPoseLandmarkerClose");
    MpPoseLandmarkerOptions options;
    memset(&options, 0, sizeof(options));
    options.base_options.model_asset_path = argv[3];
    options.base_options.delegate = MP_DELEGATE_CPU;
    options.running_mode = MP_RUNNING_MODE_IMAGE;
    options.num_poses = 1;
    options.min_pose_detection_confidence = 0.5f;
    options.min_pose_presence_confidence = 0.5f;
    options.min_tracking_confidence = 0.5f;
    MpPoseLandmarkerPtr landmarker = nullptr;
    Check(create(&options, &landmarker, &err), err, "MpPoseLandmarkerCreate");
    threads_created = threads_peak = ThreadCount();
    for (int i = 0; i < iterations + 5; ++i) {
      MpPoseLandmarkerResult result;
      memset(&result, 0, sizeof(result));
      const auto t0 = std::chrono::steady_clock::now();
      Check(detect(landmarker, image, nullptr, &result, &err), err, "DetectImage");
      const auto t1 = std::chrono::steady_clock::now();
      if (i >= 5) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      threads_peak = std::max(threads_peak, ThreadCount());
      if (i == iterations + 4) {
        found = result.pose_landmarks_count;
        hasher.AddList(result.pose_landmarks, result.pose_landmarks_count);
        hasher.AddList(result.pose_world_landmarks, result.pose_world_landmarks_count);
      }
      close_result(&result);
    }
    Check(close(landmarker, &err), err, "MpPoseLandmarkerClose");
  } else if (task == "hand") {
    auto create = Sym<decltype(&MpHandLandmarkerCreate)>(lib, "MpHandLandmarkerCreate");
    auto detect = Sym<decltype(&MpHandLandmarkerDetectImage)>(lib, "MpHandLandmarkerDetectImage");
    auto close_result = Sym<decltype(&MpHandLandmarkerCloseResult)>(lib, "MpHandLandmarkerCloseResult");
    auto close = Sym<decltype(&MpHandLandmarkerClose)>(lib, "MpHandLandmarkerClose");
    MpHandLandmarkerOptions options;
    memset(&options, 0, sizeof(options));
    options.base_options.model_asset_path = argv[3];
    options.base_options.delegate = MP_DELEGATE_CPU;
    options.running_mode = MP_RUNNING_MODE_IMAGE;
    options.num_hands = 2;
    options.min_hand_detection_confidence = 0.5f;
    options.min_hand_presence_confidence = 0.5f;
    options.min_tracking_confidence = 0.5f;
    MpHandLandmarkerPtr landmarker = nullptr;
    Check(create(&options, &landmarker, &err), err, "MpHandLandmarkerCreate");
    threads_created = threads_peak = ThreadCount();
    for (int i = 0; i < iterations + 5; ++i) {
      MpHandLandmarkerResult result;
      memset(&result, 0, sizeof(result));
      const auto t0 = std::chrono::steady_clock::now();
      Check(detect(landmarker, image, nullptr, &result, &err), err, "DetectImage");
      const auto t1 = std::chrono::steady_clock::now();
      if (i >= 5) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      threads_peak = std::max(threads_peak, ThreadCount());
      if (i == iterations + 4) {
        found = result.hand_landmarks_count;
        hasher.AddList(result.hand_landmarks, result.hand_landmarks_count);
        hasher.AddList(result.hand_world_landmarks, result.hand_world_landmarks_count);
      }
      close_result(&result);
    }
    Check(close(landmarker, &err), err, "MpHandLandmarkerClose");
  } else {
    fprintf(stderr, "unknown task %s\n", task.c_str());
    return 1;
  }

  std::sort(ms.begin(), ms.end());
  printf("threads: before_create=%d after_create=%d peak=%d\n", threads_start,
         threads_created, threads_peak);
  printf("latency_ms: min=%.3f median=%.3f p90=%.3f max=%.3f (n=%zu)\n", ms.front(),
         ms[ms.size() / 2], ms[ms.size() * 9 / 10], ms.back(), ms.size());
  printf("output: detected=%u values=%llu hash=%016llx\n", found,
         static_cast<unsigned long long>(hasher.values),
         static_cast<unsigned long long>(hasher.h));
  // DUMP=<file> writes every hashed value, one per line, for numeric diffs.
  if (const char* dump = getenv("DUMP")) {
    if (FILE* f = fopen(dump, "w")) {
      for (float v : hasher.all) fprintf(f, "%.9g\n", v);
      fclose(f);
    }
  }
  image_free(image);
  return 0;
}
