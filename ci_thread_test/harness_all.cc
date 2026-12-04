// Cross-platform direct A/B harness for MediaPipe Tasks C API libraries.
// Measures thread counts, latency, and bit-exact FNV-1a output hashes across
// vision, text, and audio tasks without Flutter.
//
// Usage:
//   harness_all pose          <vision_lib> <model.task>   <img.rgb> <w> <h> [iters]
//   harness_all hand          <vision_lib> <model.task>   <img.rgb> <w> <h> [iters]
//   harness_all classify      <vision_lib> <model.tflite> <img.rgb> <w> <h> [iters]
//   harness_all detect        <vision_lib> <model.tflite> <img.rgb> <w> <h> [iters]
//   harness_all segment       <vision_lib> <model.tflite> <img.rgb> <w> <h> [iters]
//   harness_all text_classify <text_lib>   <model.tflite> [iters]
//   harness_all audio_classify <audio_lib> <model.tflite> [iters]

#if defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#include <tlhelp32.h>
#elif defined(__APPLE__)
#include <dlfcn.h>
#include <mach/mach.h>
#else
#include <dirent.h>
#include <dlfcn.h>
#endif

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include "mediapipe/tasks/c/audio/audio_classifier/audio_classifier.h"
#include "mediapipe/tasks/c/text/text_classifier/text_classifier.h"
#include "mediapipe/tasks/c/vision/hand_landmarker/hand_landmarker.h"
#include "mediapipe/tasks/c/vision/image_classifier/image_classifier.h"
#include "mediapipe/tasks/c/vision/image_segmenter/image_segmenter.h"
#include "mediapipe/tasks/c/vision/object_detector/object_detector.h"
#include "mediapipe/tasks/c/vision/pose_landmarker/pose_landmarker.h"

#if defined(_WIN32)
using LibHandle = HMODULE;
static LibHandle OpenLib(const char* path) {
  LibHandle h = LoadLibraryA(path);
  if (!h) {
    fprintf(stderr, "LoadLibraryA(%s) failed: %lu\n", path, GetLastError());
    exit(2);
  }
  return h;
}
template <typename T>
static T Sym(LibHandle handle, const char* name) {
  FARPROC p = GetProcAddress(handle, name);
  if (!p) {
    fprintf(stderr, "missing symbol %s\n", name);
    exit(2);
  }
  return reinterpret_cast<T>(p);
}
static int ThreadCount() {
  DWORD pid = GetCurrentProcessId();
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
  if (snap == INVALID_HANDLE_VALUE) return -1;
  THREADENTRY32 te;
  te.dwSize = sizeof(te);
  int n = 0;
  if (Thread32First(snap, &te)) {
    do {
      if (te.th32OwnerProcessID == pid) ++n;
    } while (Thread32Next(snap, &te));
  }
  CloseHandle(snap);
  return n;
}
#else
using LibHandle = void*;
static LibHandle OpenLib(const char* path) {
  LibHandle h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    fprintf(stderr, "dlopen(%s): %s\n", path, dlerror());
    exit(2);
  }
  return h;
}
template <typename T>
static T Sym(LibHandle handle, const char* name) {
  void* p = dlsym(handle, name);
  if (!p) {
    fprintf(stderr, "missing symbol %s\n", name);
    exit(2);
  }
  return reinterpret_cast<T>(p);
}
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
#endif

static void Check(MpStatus s, char* err, const char* what) {
  if (s != kMpOk) {
    fprintf(stderr, "%s failed (%d): %s\n", what, s, err ? err : "");
    exit(3);
  }
}

struct Hasher {
  uint64_t h = 1469598103934665603ull;
  uint64_t values = 0;
  std::vector<float> all_f;
  void AddByte(uint8_t b) {
    h ^= b;
    h *= 1099511628211ull;
  }
  void AddU32(uint32_t w) {
    for (int b = 0; b < 4; ++b) AddByte(static_cast<uint8_t>((w >> (8 * b)) & 0xff));
    ++values;
  }
  void AddFloat(float f) {
    all_f.push_back(f);
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    AddU32(bits);
  }
  template <typename L>
  void AddLandmarks(const L* lists, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
      for (uint32_t k = 0; k < lists[i].landmarks_count; ++k) {
        const auto& p = lists[i].landmarks[k];
        AddFloat(p.x);
        AddFloat(p.y);
        AddFloat(p.z);
        AddFloat(p.has_visibility ? p.visibility : 0.0f);
        AddFloat(p.has_presence ? p.presence : 0.0f);
      }
    }
  }
  void AddClassifications(const MpClassificationResult& res) {
    for (uint32_t i = 0; i < res.classifications_count; ++i) {
      const MpClassifications& c = res.classifications[i];
      AddU32(static_cast<uint32_t>(c.head_index));
      for (uint32_t k = 0; k < c.categories_count; ++k) {
        AddU32(static_cast<uint32_t>(c.categories[k].index));
        AddFloat(c.categories[k].score);
      }
    }
  }
};

static MpImagePtr LoadRgbImage(LibHandle lib, const char* path, int width, int height) {
  std::ifstream in(path, std::ios::binary);
  std::vector<uint8_t> pixels((std::istreambuf_iterator<char>(in)),
                              std::istreambuf_iterator<char>());
  if (pixels.size() != static_cast<size_t>(width) * height * 3) {
    fprintf(stderr, "image %s is %zu bytes, expected %d\n", path, pixels.size(),
            width * height * 3);
    exit(2);
  }
  auto image_create = Sym<decltype(&MpImageCreateFromUint8Data)>(lib, "MpImageCreateFromUint8Data");
  char* err = nullptr;
  MpImagePtr image = nullptr;
  Check(image_create(kMpImageFormatSrgb, width, height, pixels.data(),
                     static_cast<int>(pixels.size()), &image, &err),
        err, "MpImageCreateFromUint8Data");
  return image;
}

int main(int argc, char** argv) {
  if (argc < 4) {
    fprintf(stderr, "usage: %s <task> <lib> <model> [...]\n", argv[0]);
    return 1;
  }
  const std::string task = argv[1];
  LibHandle lib = OpenLib(argv[2]);
  const char* model = argv[3];

  const int threads_start = ThreadCount();
  int threads_created = 0, threads_peak = 0;
  std::vector<double> ms;
  Hasher hasher;
  uint32_t found = 0;
  char* err = nullptr;
  const int warmup = 5;

  if (task == "pose" || task == "hand" || task == "classify" ||
      task == "detect" || task == "segment") {
    if (argc < 7) {
      fprintf(stderr, "vision task requires <rgb> <w> <h> [iters]\n");
      return 1;
    }
    const int width = atoi(argv[5]), height = atoi(argv[6]);
    const int iterations = argc > 7 ? atoi(argv[7]) : 60;
    MpImagePtr image = LoadRgbImage(lib, argv[4], width, height);
    auto image_free = Sym<decltype(&MpImageFree)>(lib, "MpImageFree");

    if (task == "pose") {
      auto create = Sym<decltype(&MpPoseLandmarkerCreate)>(lib, "MpPoseLandmarkerCreate");
      auto detect = Sym<decltype(&MpPoseLandmarkerDetectImage)>(lib, "MpPoseLandmarkerDetectImage");
      auto close_res = Sym<decltype(&MpPoseLandmarkerCloseResult)>(lib, "MpPoseLandmarkerCloseResult");
      auto close = Sym<decltype(&MpPoseLandmarkerClose)>(lib, "MpPoseLandmarkerClose");
      MpPoseLandmarkerOptions opt{};
      opt.base_options.model_asset_path = model;
      opt.base_options.delegate = MP_DELEGATE_CPU;
      opt.running_mode = MP_RUNNING_MODE_IMAGE;
      opt.num_poses = 1;
      opt.min_pose_detection_confidence = 0.5f;
      opt.min_pose_presence_confidence = 0.5f;
      opt.min_tracking_confidence = 0.5f;
      MpPoseLandmarkerPtr handle = nullptr;
      Check(create(&opt, &handle, &err), err, "MpPoseLandmarkerCreate");
      threads_created = threads_peak = ThreadCount();
      for (int i = 0; i < iterations + warmup; ++i) {
        MpPoseLandmarkerResult res{};
        const auto t0 = std::chrono::steady_clock::now();
        Check(detect(handle, image, nullptr, &res, &err), err, "PoseDetect");
        const auto t1 = std::chrono::steady_clock::now();
        if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        threads_peak = std::max(threads_peak, ThreadCount());
        if (i == iterations + warmup - 1) {
          found = res.pose_landmarks_count;
          hasher.AddLandmarks(res.pose_landmarks, res.pose_landmarks_count);
          hasher.AddLandmarks(res.pose_world_landmarks, res.pose_world_landmarks_count);
        }
        close_res(&res);
      }
      Check(close(handle, &err), err, "MpPoseLandmarkerClose");
    } else if (task == "hand") {
      auto create = Sym<decltype(&MpHandLandmarkerCreate)>(lib, "MpHandLandmarkerCreate");
      auto detect = Sym<decltype(&MpHandLandmarkerDetectImage)>(lib, "MpHandLandmarkerDetectImage");
      auto close_res = Sym<decltype(&MpHandLandmarkerCloseResult)>(lib, "MpHandLandmarkerCloseResult");
      auto close = Sym<decltype(&MpHandLandmarkerClose)>(lib, "MpHandLandmarkerClose");
      MpHandLandmarkerOptions opt{};
      opt.base_options.model_asset_path = model;
      opt.base_options.delegate = MP_DELEGATE_CPU;
      opt.running_mode = MP_RUNNING_MODE_IMAGE;
      opt.num_hands = 2;
      opt.min_hand_detection_confidence = 0.5f;
      opt.min_hand_presence_confidence = 0.5f;
      opt.min_tracking_confidence = 0.5f;
      MpHandLandmarkerPtr handle = nullptr;
      Check(create(&opt, &handle, &err), err, "MpHandLandmarkerCreate");
      threads_created = threads_peak = ThreadCount();
      for (int i = 0; i < iterations + warmup; ++i) {
        MpHandLandmarkerResult res{};
        const auto t0 = std::chrono::steady_clock::now();
        Check(detect(handle, image, nullptr, &res, &err), err, "HandDetect");
        const auto t1 = std::chrono::steady_clock::now();
        if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        threads_peak = std::max(threads_peak, ThreadCount());
        if (i == iterations + warmup - 1) {
          found = res.hand_landmarks_count;
          hasher.AddLandmarks(res.hand_landmarks, res.hand_landmarks_count);
          hasher.AddLandmarks(res.hand_world_landmarks, res.hand_world_landmarks_count);
        }
        close_res(&res);
      }
      Check(close(handle, &err), err, "MpHandLandmarkerClose");
    } else if (task == "classify") {
      auto create = Sym<decltype(&MpImageClassifierCreate)>(lib, "MpImageClassifierCreate");
      auto classify = Sym<decltype(&MpImageClassifierClassifyImage)>(lib, "MpImageClassifierClassifyImage");
      auto close_res = Sym<decltype(&MpImageClassifierCloseResult)>(lib, "MpImageClassifierCloseResult");
      auto close = Sym<decltype(&MpImageClassifierClose)>(lib, "MpImageClassifierClose");
      MpImageClassifierOptions opt{};
      opt.base_options.model_asset_path = model;
      opt.base_options.delegate = MP_DELEGATE_CPU;
      opt.running_mode = MP_RUNNING_MODE_IMAGE;
      opt.classifier_options.display_names_locale = "en";
      opt.classifier_options.max_results = -1;
      MpImageClassifierPtr handle = nullptr;
      Check(create(&opt, &handle, &err), err, "MpImageClassifierCreate");
      threads_created = threads_peak = ThreadCount();
      for (int i = 0; i < iterations + warmup; ++i) {
        MpImageClassifierResult res{};
        const auto t0 = std::chrono::steady_clock::now();
        Check(classify(handle, image, nullptr, &res, &err), err, "ClassifyImage");
        const auto t1 = std::chrono::steady_clock::now();
        if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        threads_peak = std::max(threads_peak, ThreadCount());
        if (i == iterations + warmup - 1) {
          found = res.classifications_count > 0 ? res.classifications[0].categories_count : 0;
          hasher.AddClassifications(res);
        }
        close_res(&res);
      }
      Check(close(handle, &err), err, "MpImageClassifierClose");
    } else if (task == "detect") {
      auto create = Sym<decltype(&MpObjectDetectorCreate)>(lib, "MpObjectDetectorCreate");
      auto detect = Sym<decltype(&MpObjectDetectorDetectImage)>(lib, "MpObjectDetectorDetectImage");
      auto close_res = Sym<decltype(&MpObjectDetectorCloseResult)>(lib, "MpObjectDetectorCloseResult");
      auto close = Sym<decltype(&MpObjectDetectorClose)>(lib, "MpObjectDetectorClose");
      MpObjectDetectorOptions opt{};
      opt.base_options.model_asset_path = model;
      opt.base_options.delegate = MP_DELEGATE_CPU;
      opt.running_mode = MP_RUNNING_MODE_IMAGE;
      opt.display_names_locale = "en";
      opt.max_results = 10;
      opt.score_threshold = 0.25f;
      MpObjectDetectorPtr handle = nullptr;
      Check(create(&opt, &handle, &err), err, "MpObjectDetectorCreate");
      threads_created = threads_peak = ThreadCount();
      for (int i = 0; i < iterations + warmup; ++i) {
        MpObjectDetectorResult res{};
        const auto t0 = std::chrono::steady_clock::now();
        Check(detect(handle, image, nullptr, &res, &err), err, "DetectObjects");
        const auto t1 = std::chrono::steady_clock::now();
        if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        threads_peak = std::max(threads_peak, ThreadCount());
        if (i == iterations + warmup - 1) {
          found = res.detections_count;
          for (uint32_t d = 0; d < res.detections_count; ++d) {
            const auto& det = res.detections[d];
            hasher.AddU32(static_cast<uint32_t>(det.bounding_box.left));
            hasher.AddU32(static_cast<uint32_t>(det.bounding_box.top));
            hasher.AddU32(static_cast<uint32_t>(det.bounding_box.right));
            hasher.AddU32(static_cast<uint32_t>(det.bounding_box.bottom));
            for (uint32_t k = 0; k < det.categories_count; ++k) {
              hasher.AddU32(static_cast<uint32_t>(det.categories[k].index));
              hasher.AddFloat(det.categories[k].score);
            }
          }
        }
        close_res(&res);
      }
      Check(close(handle, &err), err, "MpObjectDetectorClose");
    } else if (task == "segment") {
      auto create = Sym<decltype(&MpImageSegmenterCreate)>(lib, "MpImageSegmenterCreate");
      auto segment = Sym<decltype(&MpImageSegmenterSegmentImage)>(lib, "MpImageSegmenterSegmentImage");
      auto close_res = Sym<decltype(&MpImageSegmenterCloseResult)>(lib, "MpImageSegmenterCloseResult");
      auto close = Sym<decltype(&MpImageSegmenterClose)>(lib, "MpImageSegmenterClose");
      auto img_w = Sym<decltype(&MpImageGetWidth)>(lib, "MpImageGetWidth");
      auto img_h = Sym<decltype(&MpImageGetHeight)>(lib, "MpImageGetHeight");
      auto img_u8 = Sym<decltype(&MpImageDataUint8)>(lib, "MpImageDataUint8");
      MpImageSegmenterOptions opt{};
      opt.base_options.model_asset_path = model;
      opt.base_options.delegate = MP_DELEGATE_CPU;
      opt.running_mode = MP_RUNNING_MODE_IMAGE;
      opt.display_names_locale = "en";
      opt.output_category_mask = true;
      opt.output_confidence_masks = false;
      MpImageSegmenterPtr handle = nullptr;
      Check(create(&opt, &handle, &err), err, "MpImageSegmenterCreate");
      threads_created = threads_peak = ThreadCount();
      for (int i = 0; i < iterations + warmup; ++i) {
        MpImageSegmenterResult res{};
        const auto t0 = std::chrono::steady_clock::now();
        Check(segment(handle, image, nullptr, &res, &err), err, "SegmentImage");
        const auto t1 = std::chrono::steady_clock::now();
        if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        threads_peak = std::max(threads_peak, ThreadCount());
        if (i == iterations + warmup - 1 && res.has_category_mask) {
          int mw = img_w(res.category_mask);
          int mh = img_h(res.category_mask);
          const uint8_t* ptr = nullptr;
          Check(img_u8(res.category_mask, &ptr, &err), err, "MpImageDataUint8");
          found = static_cast<uint32_t>(mw * mh);
          hasher.AddU32(static_cast<uint32_t>(mw));
          hasher.AddU32(static_cast<uint32_t>(mh));
          for (int p = 0; p < mw * mh; ++p) {
            hasher.AddByte(ptr[p]);
            ++hasher.values;
          }
        }
        close_res(&res);
      }
      Check(close(handle, &err), err, "MpImageSegmenterClose");
    }
    image_free(image);
  } else if (task == "text_classify") {
    const int iterations = argc > 4 ? atoi(argv[4]) : 60;
    auto create = Sym<decltype(&MpTextClassifierCreate)>(lib, "MpTextClassifierCreate");
    auto classify = Sym<decltype(&MpTextClassifierClassify)>(lib, "MpTextClassifierClassify");
    auto close_res = Sym<decltype(&MpTextClassifierCloseResult)>(lib, "MpTextClassifierCloseResult");
    auto close = Sym<decltype(&MpTextClassifierClose)>(lib, "MpTextClassifierClose");
    MpTextClassifierOptions opt{};
    opt.base_options.model_asset_path = model;
    opt.base_options.delegate = MP_DELEGATE_CPU;
    opt.classifier_options.display_names_locale = "en";
    opt.classifier_options.max_results = -1;
    MpTextClassifierPtr handle = nullptr;
    Check(create(&opt, &handle, &err), err, "MpTextClassifierCreate");
    threads_created = threads_peak = ThreadCount();
    const char* text =
        "This movie was surprisingly thoughtful, well-acted, and visually "
        "compelling from start to finish, with an unforgettable soundtrack.";
    for (int i = 0; i < iterations + warmup; ++i) {
      MpTextClassifierResult res{};
      const auto t0 = std::chrono::steady_clock::now();
      Check(classify(handle, text, &res, &err), err, "TextClassify");
      const auto t1 = std::chrono::steady_clock::now();
      if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      threads_peak = std::max(threads_peak, ThreadCount());
      if (i == iterations + warmup - 1) {
        found = res.classifications_count > 0 ? res.classifications[0].categories_count : 0;
        hasher.AddClassifications(res);
      }
      close_res(&res);
    }
    Check(close(handle, &err), err, "MpTextClassifierClose");
  } else if (task == "audio_classify") {
    const int iterations = argc > 4 ? atoi(argv[4]) : 60;
    auto create = Sym<decltype(&MpAudioClassifierCreate)>(lib, "MpAudioClassifierCreate");
    auto classify = Sym<decltype(&MpAudioClassifierClassify)>(lib, "MpAudioClassifierClassify");
    auto close_res = Sym<decltype(&MpAudioClassifierCloseResult)>(lib, "MpAudioClassifierCloseResult");
    auto close = Sym<decltype(&MpAudioClassifierClose)>(lib, "MpAudioClassifierClose");
    MpAudioClassifierOptions opt{};
    opt.base_options.model_asset_path = model;
    opt.base_options.delegate = MP_DELEGATE_CPU;
    opt.running_mode = kMpAudioRunningModeAudioClips;
    opt.classifier_options.display_names_locale = "en";
    opt.classifier_options.max_results = 10;
    MpAudioClassifierPtr handle = nullptr;
    Check(create(&opt, &handle, &err), err, "MpAudioClassifierCreate");
    threads_created = threads_peak = ThreadCount();
    // Deterministic 2-second 16kHz synthesized chord (440 + 554 + 659 Hz).
    std::vector<float> samples(32000);
    for (size_t s = 0; s < samples.size(); ++s) {
      double t = static_cast<double>(s) / 16000.0;
      samples[s] = static_cast<float>(
          0.3 * std::sin(2.0 * 3.141592653589793 * 440.0 * t) +
          0.2 * std::sin(2.0 * 3.141592653589793 * 554.37 * t) +
          0.2 * std::sin(2.0 * 3.141592653589793 * 659.25 * t));
    }
    MpAudioData audio{};
    audio.num_channels = 1;
    audio.sample_rate = 16000.0;
    audio.audio_data = samples.data();
    audio.audio_data_size = samples.size();
    for (int i = 0; i < iterations + warmup; ++i) {
      MpAudioClassifierResult res{};
      const auto t0 = std::chrono::steady_clock::now();
      Check(classify(handle, &audio, &res, &err), err, "AudioClassify");
      const auto t1 = std::chrono::steady_clock::now();
      if (i >= warmup) ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      threads_peak = std::max(threads_peak, ThreadCount());
      if (i == iterations + warmup - 1) {
        found = static_cast<uint32_t>(res.results_count);
        for (int r = 0; r < res.results_count; ++r) {
          hasher.AddClassifications(res.results[r]);
        }
      }
      close_res(&res);
    }
    Check(close(handle, &err), err, "MpAudioClassifierClose");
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
  if (const char* dump = getenv("DUMP")) {
    if (FILE* f = fopen(dump, "w")) {
      for (float v : hasher.all_f) fprintf(f, "%.9g\n", v);
      fclose(f);
    }
  }
  return 0;
}
