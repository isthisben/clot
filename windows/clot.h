#pragma once
#include <windows.h>
#include <objbase.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>
#include <atomic>
#include <chrono>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

using Json = winrt::Windows::Data::Json::JsonObject;
inline std::wstring newId() {
    GUID id{};
    winrt::check_hresult(CoCreateGuid(&id));
    wchar_t text[40]{};
    StringFromGUID2(id, text, 40);
    return std::wstring(text + 1, 36);
}
bool unlocked();
RECT windowBounds(HWND window);
struct Window {
    uint32_t id = 0;
    DWORD pid = 0;
    std::wstring app, title;
    int width = 0, height = 0;
    HWND hwnd() const { return reinterpret_cast<HWND>(static_cast<uintptr_t>(id)); }
    Json describe() const;
};
std::vector<Window> listWindows();
Window pickWindow(bool agent);
Window selectWindow(const std::wstring &query);
bool matchApp(const Window &window, const std::wstring &query);

struct Blur {
    double x, y, w, h;
    bool valid() const {
        // Both edges must stay distinct in the shader's float coordinates.
        return x >= 0 && y >= 0 && w > 0 && h > 0 && x + w <= 1 && y + h <= 1 &&
               float(x + w) > float(x) && float(y + h) > float(y);
    }
};
struct Settings {
    Window window;
    bool demo = false, display = false, agent = false, pointer = true;
    int fps = 60;
    double duration = 0;
    std::wstring theme = L"blood", res = L"1080p", codec = L"h264", audio = L"none";
    std::filesystem::path out;
    std::vector<Blur> blur;
};
// Keep the first request time even if the encoder is busy when Stop is pressed.
struct StopSignal {
    using Time = std::chrono::steady_clock::time_point;
    std::atomic<Time> at{Time::max()};
    void request() {
        auto unset = Time::max();
        at.compare_exchange_strong(unset, std::chrono::steady_clock::now());
    }
    explicit operator bool() const { return at.load() != Time::max(); }
};
struct Control {
    StopSignal stop;
    std::atomic<bool> started{false};
    uint32_t windowId = 0; // published by the first store to started
    std::mutex lock;
    bool acceptingCues = false;
    struct Cue {
        double x, y;
        bool click;
    };
    std::vector<Cue> cues;
    std::atomic<size_t> readyCues{0}; // submitted to the movie, waiting for an MCP reply
};
extern StopSignal interrupted;
void validate(Settings &settings); // resolves output path, throws on invalid options, including collisions
Json record(Settings settings, Control &control); // caller initializes MTA. Throws on failure.
int runMcp(const std::vector<std::wstring> &args);
