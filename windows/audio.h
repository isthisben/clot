#pragma once

#include <windows.h>
#include <chrono>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>

// Call from an initialized MTA. processId=0 is reserved for display capture.
class Audio {
  public:
    Audio(const std::wstring &mode, DWORD processId);
    ~Audio();
    std::chrono::steady_clock::time_point start(std::function<bool()> sourceClosed);
    // Silence from this sample frame onwards, including already queued PCM.
    void stopAt(int64_t frame);
    // Read consecutive frames of interleaved stereo PCM at 48 kHz. Allow
    // 100 ms of look-ahead before reading, then drain to the video duration.
    void read(int frames, int16_t *stereo);
    uint64_t systemFrames() const;
    uint64_t micFrames() const;
    std::string warning() const;

  private:
    struct Impl;
    std::unique_ptr<Impl> impl;
};

// Device availability only. Do not open the microphone for a doctor check.
bool hasMicrophone();
