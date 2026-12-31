#include "audio.h"

#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <mmdeviceapi.h>
#include <wrl.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <mutex>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#pragma comment(lib, "mmdevapi.lib")
#pragma comment(lib, "ole32.lib")

namespace {
using namespace Microsoft::WRL;
constexpr int rate = 48000;
constexpr int capacity = 3 * rate;

void check(HRESULT result, const char *message) {
    if (SUCCEEDED(result)) return;
    char code[20];
    std::snprintf(code, sizeof(code), " (0x%08lX)", static_cast<unsigned long>(result));
    throw std::runtime_error(std::string(message) + code);
}

ComPtr<IMMDevice> defaultDevice(EDataFlow direction) {
    ComPtr<IMMDeviceEnumerator> devices;
    ComPtr<IMMDevice> device;
    check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&devices)),
          "Cannot enumerate audio devices");
    check(devices->GetDefaultAudioEndpoint(direction, eConsole, &device),
          direction == eCapture ? "No default microphone" : "No default playback device");
    return device;
}

struct Activation final
    : RuntimeClass<RuntimeClassFlags<ClassicCom>, IActivateAudioInterfaceCompletionHandler, FtmBase> {
    HANDLE ready = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    ~Activation() {
        if (ready) CloseHandle(ready);
    }
    HRESULT STDMETHODCALLTYPE ActivateCompleted(IActivateAudioInterfaceAsyncOperation *) override {
        SetEvent(ready);
        return S_OK;
    }
};

ComPtr<IAudioClient> processLoopback(DWORD pid) {
    // Never fall back to an endpoint mix for a window-scoped take.
    constexpr auto unavailable = "Cannot capture this app's audio. Try --audio none or --audio mic";
    AUDIOCLIENT_ACTIVATION_PARAMS params{};
    params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    params.ProcessLoopbackParams = {pid, PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE};
    PROPVARIANT blob{};
    blob.vt = VT_BLOB;
    blob.blob = {sizeof(params), reinterpret_cast<BYTE *>(&params)};
    auto callback = Make<Activation>();
    if (!callback || !callback->ready) throw std::runtime_error("Cannot create audio activation event");
    ComPtr<IActivateAudioInterfaceAsyncOperation> operation;
    check(ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, __uuidof(IAudioClient), &blob,
                                      callback.Get(), &operation),
          unavailable);
    if (WaitForSingleObject(callback->ready, 5000) != WAIT_OBJECT_0)
        throw std::runtime_error("App audio activation timed out");
    HRESULT result = E_FAIL;
    ComPtr<IUnknown> object;
    check(operation->GetActivateResult(&result, &object), unavailable);
    check(result, unavailable);
    ComPtr<IAudioClient> client;
    check(object.As(&client), unavailable);
    return client;
}

struct Source {
    ComPtr<IAudioClient> client;
    ComPtr<IAudioCaptureClient> capture;
    HANDLE event = nullptr;
    int64_t through = 0;
    uint64_t received = 0;
    bool failed = false;

    ~Source() {
        if (client) client->Stop();
        capture.Reset();
        client.Reset();
        if (event) CloseHandle(event);
    }

    void open(bool mic, DWORD pid) {
        if (!mic && pid) {
            client = processLoopback(pid);
        } else {
            auto device = defaultDevice(mic ? eCapture : eRender);
            check(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &client),
                  "Cannot activate audio endpoint");
        }
        // WASAPI handles channel mapping and resampling for shared clients.
        WAVEFORMATEX format{WAVE_FORMAT_PCM, 2, rate, 4 * rate, 4, 16, 0};
        DWORD flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                      AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
        if (!mic) flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;
        check(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1000000, 0, &format, nullptr),
              mic ? "Cannot open microphone. Check Windows microphone privacy settings"
                  : "Cannot initialize system audio capture");
        event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!event) throw std::runtime_error("Cannot create audio capture event");
        check(client->SetEventHandle(event), "Cannot set audio capture event");
        check(client->GetService(IID_PPV_ARGS(&capture)), "Cannot obtain audio capture service");
    }
};

// WASAPI timestamps are QPC expressed in 100 ns units.
int64_t now() {
    LARGE_INTEGER ticks, frequency;
    QueryPerformanceCounter(&ticks);
    QueryPerformanceFrequency(&frequency);
    return std::llround(ticks.QuadPart * 1e7 / frequency.QuadPart);
}
} // namespace

bool hasMicrophone() {
    try {
        return defaultDevice(eCapture) != nullptr;
    } catch (const std::runtime_error &) {
        return false;
    }
}

struct Audio::Impl {
    struct Frame {
        int left = 0, right = 0;
        unsigned mask = 0;
    };
    std::vector<Frame> ring = std::vector<Frame>(capacity);
    Source sources[2];
    int64_t origin = 0, written = 0, cutoff = INT64_MAX;
    std::mutex mutex;
    std::thread worker;
    HANDLE stop = nullptr;
    bool lost = false;

    ~Impl() {
        if (worker.joinable()) {
            SetEvent(stop);
            worker.join();
        }
        if (stop) CloseHandle(stop);
    }

    void mix(int index, const int16_t *pcm, UINT32 count, DWORD flags, int64_t timestamp) {
        std::lock_guard<std::mutex> lock(mutex);
        Source &source = sources[index];
        int64_t first = std::llround((timestamp - origin) * (rate / 1e7));
        if (timestamp == 0 || (flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR))
            first = std::llround((now() - origin) * (rate / 1e7)) - count;

        // Ignore small timestamp jitter within contiguous packets. Genuine
        // gaps stay silent and never move the other source out of sync.
        if (source.through && std::abs(first - source.through) < rate / 500) first = source.through;
        const int64_t begin = std::max({first, written, source.through});
        const int64_t end = std::min(first + count, written + capacity);
        if (first + count > written + capacity || (written > first && written > source.through)) lost = true;
        for (int64_t n = begin; n < end; ++n) {
            auto &frame = ring[n % capacity];
            frame.mask |= 1u << index;
            if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT)) {
                frame.left += pcm[2 * (n - first)];
                frame.right += pcm[2 * (n - first) + 1];
            }
        }
        source.through = std::max(source.through, end);
    }

    HRESULT drain(int index) {
        auto &source = sources[index];
        for (;;) {
            BYTE *pcm = nullptr;
            UINT32 count = 0;
            DWORD flags = 0;
            UINT64 timestamp = 0;
            HRESULT hr = source.capture->GetBuffer(&pcm, &count, &flags, nullptr, &timestamp);
            if (FAILED(hr) || hr == AUDCLNT_S_BUFFER_EMPTY) return hr;
            mix(index, reinterpret_cast<const int16_t *>(pcm), count, flags, timestamp);
            hr = source.capture->ReleaseBuffer(count);
            if (FAILED(hr)) return hr;
        }
    }

    void run(std::function<bool()> sourceClosed) {
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        if (FAILED(hr)) {
            std::lock_guard<std::mutex> lock(mutex);
            lost = true;
            return;
        }
        HANDLE events[3] = {stop};
        int indices[3]{};
        DWORD count = 1;
        for (int i = 0; i < 2; ++i) {
            if (!sources[i].event) continue;
            indices[count] = i;
            events[count++] = sources[i].event;
        }
        while (count > 1) {
            DWORD n = WaitForMultipleObjects(count, events, FALSE, INFINITE) - WAIT_OBJECT_0;
            if (n == 0 || n >= count || sourceClosed()) break;
            if (FAILED(drain(indices[n]))) {
                std::lock_guard<std::mutex> lock(mutex);
                sources[indices[n]].failed = true;
                events[n] = events[--count];
                indices[n] = indices[count];
            }
        }
        CoUninitialize();
    }
};

Audio::Audio(const std::wstring &mode, DWORD processId) : impl(std::make_unique<Impl>()) {
    if (mode == L"system" || mode == L"both") impl->sources[0].open(false, processId);
    if (mode == L"mic" || mode == L"both") impl->sources[1].open(true, 0);
    impl->stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!impl->stop) throw std::runtime_error("Cannot create audio stop event");
}

Audio::~Audio() = default;

std::chrono::steady_clock::time_point Audio::start(std::function<bool()> sourceClosed) {
    impl->origin = now();
    const auto start = std::chrono::steady_clock::now();
    for (auto &source : impl->sources)
        if (source.client) check(source.client->Start(), "Cannot start audio capture");
    impl->worker = std::thread(&Impl::run, impl.get(), std::move(sourceClosed));
    return start;
}

void Audio::stopAt(int64_t frame) {
    impl->cutoff = frame;
    SetEvent(impl->stop);
}

void Audio::read(int frames, int16_t *stereo) {
    std::lock_guard<std::mutex> lock(impl->mutex);
    auto &sources = impl->sources;
    const int divisor = sources[0].client && sources[1].client ? 20 : 10;
    int real = int(std::clamp<int64_t>(impl->cutoff - impl->written, 0, frames));
    std::fill(stereo + 2 * real, stereo + 2 * frames, 0);
    for (int i = 0; i < real; ++i) {
        auto &frame = impl->ring[impl->written++ % capacity];
        stereo[2 * i] = static_cast<int16_t>(frame.left * 9 / divisor);
        stereo[2 * i + 1] = static_cast<int16_t>(frame.right * 9 / divisor);
        sources[0].received += frame.mask & 1;
        sources[1].received += frame.mask >> 1;
        frame = {};
    }
}

uint64_t Audio::systemFrames() const {
    return impl->sources[0].received;
}
uint64_t Audio::micFrames() const {
    return impl->sources[1].received;
}

std::string Audio::warning() const {
    std::lock_guard<std::mutex> lock(impl->mutex);
    for (int i = 0; i < 2; ++i) {
        const auto &source = impl->sources[i];
        if (!source.client) continue;
        if (source.failed) return i ? "Microphone disconnected." : "System audio disconnected.";
        if (!source.received)
            return i ? "No microphone samples received." : "No system audio samples received.";
    }
    return impl->lost ? "Some audio samples arrived late or were dropped." : "";
}
