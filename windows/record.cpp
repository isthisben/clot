#include "movie.h"
#include "demo.h"
#include "../src/motion.h"
#include <timeapi.h>
#include <chrono>
#include <algorithm>

using winrt::Windows::Data::Json::JsonValue;
using Clock = std::chrono::steady_clock;

static double since(Clock::time_point origin) {
    return std::chrono::duration<double>(Clock::now() - origin).count();
}

static INT_PTR CALLBACK stopButton(HWND dlg, UINT msg, WPARAM key, LPARAM data) {
    if (msg == WM_INITDIALOG) SetWindowLongPtrW(dlg, DWLP_USER, data);
    if (msg == WM_CLOSE || (msg == WM_COMMAND && LOWORD(key) == IDOK)) {
        reinterpret_cast<Control *>(GetWindowLongPtrW(dlg, DWLP_USER))->stop.request();
        return TRUE;
    }
    return FALSE;
}

struct Indicator {
    HWND button;
    bool mic, ru;
    Indicator(Control &control, const Settings &s)
        : mic(s.audio == L"mic" || s.audio == L"both"),
          ru(PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_RUSSIAN) {
        button = CreateDialogParamW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(104), nullptr, stopButton,
                                    reinterpret_cast<LPARAM>(&control));
        if (!button) throw std::runtime_error("Unable to show the recording controls.");
        RECT desktop{}, box{};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &desktop, 0);
        GetWindowRect(button, &box);
        SetWindowDisplayAffinity(button, WDA_EXCLUDEFROMCAPTURE);
        update(0, s.fps);
        SetWindowPos(button, HWND_TOPMOST, desktop.right - (box.right - box.left) - 12, desktop.top + 12, 0,
                     0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_SHOWWINDOW);
        timeBeginPeriod(1);
    }
    ~Indicator() {
        timeEndPeriod(1);
        DestroyWindow(button);
    }
    void update(int frame, int fps) {
        wchar_t label[80];
        swprintf_s(label, L"■  %s%s    %02d:%02d:%02d", ru ? L"Стоп" : L"Stop clot",
                   mic ? (ru ? L" + микр." : L" + mic") : L"", frame / fps / 60, frame / fps % 60,
                   frame % fps);
        SetDlgItemTextW(button, IDOK, label);
    }
    void pump() {
        MSG msg;
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
};

static bool validWindow(HWND h, DWORD pid) {
    DWORD owner = 0;
    return GetWindowThreadProcessId(h, &owner) && owner == pid && IsWindowVisible(h) && !IsIconic(h);
}

// The spring functions are shared with the macOS recorder. Keep targets
// in source coordinates so a resize doesn't move cues or redaction regions.
struct Camera {
    Spring zoom{1, 0}, panX{}, panY{}, mouseX{}, mouseY{};
    double aimX = -1, aimY = -1, focusX = 0, focusY = 0, clicked = -100;
    int clicks = 0, visible = 0;
    bool left = false, right = false;

    void cue(double time, double x, double y, bool click) {
        if (aimX < 0 || click) {
            mouseX = {x, 0};
            mouseY = {y, 0};
        }
        aimX = x;
        aimY = y;
        if (click) {
            ++clicks;
            clicked = time;
            focusX = x;
            focusY = y;
        }
    }

    void sample(HWND window, double time) {
        POINT p{};
        auto bounds = windowBounds(window);
        bool inside = GetCursorPos(&p) && PtInRect(&bounds, p) &&
                      (!window || GetAncestor(WindowFromPoint(p), GA_ROOT) == window);
        bool l = (GetAsyncKeyState(VK_LBUTTON) & 0x8000) != 0;
        bool r = (GetAsyncKeyState(VK_RBUTTON) & 0x8000) != 0;
        if (inside)
            cue(time, double(p.x - bounds.left) / (bounds.right - bounds.left),
                double(p.y - bounds.top) / (bounds.bottom - bounds.top), (l && !left) || (r && !right));
        else
            aimX = -1;
        left = l;
        right = r;
    }

    Scene advance(const Settings &s, const Render &source, int w, int h, double time) {
        double dt = 1.0 / s.fps;
        double scale = std::min(.89 * w / source.width(), .855 * h / source.height());
        float bw = float(std::max(1., std::round(scale * source.width())));
        float bh = float(std::max(1., std::round(scale * source.height())));
        double age = time - clicked, amount = age < 1.38 ? .46 : 0;
        Scene c{};
        c.box = {roundf((w - bw) / 2), roundf((h - bh) / 2), bw, bh};
        c.camera = {float(Step(&zoom, 1 + amount, 10.6, dt)),
                    float(Step(&panX, amount * Framing(focusX), 10.6, dt)),
                    float(Step(&panY, amount * VerticalFraming(focusY), 10.6, dt)),
                    s.theme == L"minimal" ? 1.f
                    : s.theme == L"macos" ? 2.f
                                          : 0.f};
        c.pointer = {-1, -1, float(age), w / 1920.f};
        if (aimX >= 0) {
            c.pointer.x = float(Step(&mouseX, aimX, 49, dt));
            c.pointer.y = float(Step(&mouseY, aimY, 49, dt));
            ++visible;
        }
        c.click = {float(focusX), float(focusY), float(s.blur.size()), 0};
        for (size_t i = 0; i < s.blur.size(); ++i) {
            auto b = s.blur[i];
            c.rects[i] = {float(b.x), float(b.y), float(b.x + b.w), float(b.y + b.h)};
        }
        return c;
    }
};

Json record(Settings s, Control &control) {
    auto requested = Clock::now();
    validate(s);
    if (!unlocked()) throw std::runtime_error("Unlock Windows before recording.");
    if (!captureSupported()) throw std::runtime_error("Windows Graphics Capture unavailable.");
    int w = s.res == L"4k" ? 3840 : 1920, h = w * 9 / 16;
    int limit = s.duration ? std::max(1, int(std::lround(s.duration * s.fps))) : 0;
    double dt = 1. / s.fps;
    Movie movie(s, w, h);
    std::unique_ptr<Demo> demo;
    if (s.demo) demo = std::make_unique<Demo>();
    HWND window = demo ? demo->window() : s.window.hwnd();
    control.windowId = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(window));
    DWORD pid = demo ? GetCurrentProcessId() : s.window.pid;
    if (!s.display && !validWindow(window, pid)) throw std::runtime_error("Window no longer available.");
    auto source = std::make_unique<Render>(window, w, h);
    auto closed = source->closeSignal();
    // The capture thread may be busy encoding when the HWND goes away.
    // Let the WASAPI worker mark the same cutoff if it notices first.
    auto sourceClosed = [window, pid, closed] {
        if (window && !validWindow(window, pid)) closed->request();
        return bool(*closed);
    };
    if (sourceClosed()) throw std::runtime_error("Window closed before capture.");
    auto waiting = Clock::now();
    while (!source->poll()) {
        if (interrupted || control.stop) throw std::runtime_error("Cancelled before start.");
        if (sourceClosed() || since(waiting) > 5)
            throw std::runtime_error("No complete window frame after 5 seconds.");
        Sleep(2);
    }
    auto indicator = std::make_unique<Indicator>(control, s);
    std::unique_ptr<Audio> audio;
    if (s.audio != L"none") audio = std::make_unique<Audio>(s.audio, pid);
    Camera cam;
    std::string warning;
    int frames = 0, fresh = 0, captured = 1, late = 0;
    double lastSource = 0, maxGap = 0, lastCheck = -1;
    double firstEncoded = 0, lastEncoded = 0;
    auto start = audio ? audio->start(sourceClosed) : Clock::now();

    auto stopping = [&] { return interrupted || control.stop || sourceClosed(); };
    for (;;) {
        indicator->pump();
        if (stopping()) break;
        double t = frames * dt, elapsed = since(start);
        if (elapsed - lastCheck >= .1) {
            lastCheck = elapsed;
            if (!unlocked()) {
                warning = "The screen was locked.";
                break;
            }
        }
        if (s.pointer && !s.agent && !demo) cam.sample(window, t);
        if (elapsed < t) {
            Sleep(DWORD(std::clamp((t - elapsed) * 1000. - 1, 1., 4.)));
            continue;
        }
        if (limit && frames >= limit) break;
        if (elapsed - t > dt) ++late;
        if (elapsed - t > 1.5) {
            warning = "Encoder fell behind. Try a lower frame rate or resolution.";
            break;
        }
        int received = 0;
        try {
            received = source->poll();
            // The compositor and the encoder have independent clocks. When
            // an active source is a few ms late, wait for its next image
            // without shifting any later output deadlines. Don't wait on
            // idle windows or when we are already behind schedule.
            const double deadline = t + std::min(.006, .36 * dt);
            while (!received && frames && elapsed - lastSource < .065 && elapsed < deadline && !stopping()) {
                Sleep(1);
                received = source->poll();
                elapsed = since(start);
            }
        } catch (const winrt::hresult_error &) {
            warning = "Windows stopped sharing this source.";
            break;
        }
        if (stopping()) break;
        if (received) {
            captured += received;
            maxGap = std::max(maxGap, elapsed - lastSource);
            lastSource = elapsed;
        }
        if (!frames || received) fresh++;
        size_t batch = 0;
        if (demo) {
            float x, y;
            bool click = false;
            demo->tick(t, x, y, click);
            if (s.pointer) cam.cue(t, x, y, click);
        } else if (s.agent) {
            std::lock_guard<std::mutex> guard(control.lock);
            // Close admission under the same lock that consumes the last
            // batch. The writer can stay open for a whole frame afterwards.
            control.acceptingCues = !limit || frames + 1 < limit;
            for (auto cue : control.cues)
                cam.cue(t, cue.x, cue.y, cue.click);
            batch = control.cues.size();
            control.cues.clear();
        }
        Scene scene = cam.advance(s, *source, w, h, t);
        movie.frame(frames, scene, *source);
        if (batch) control.readyCues += batch;
        lastEncoded = since(start);
        if (!frames) {
            firstEncoded = lastEncoded;
            control.started = true;
        }
        ++frames;
        indicator->update(frames, s.fps);
        // An image is submitted at the START of its interval. At low frame
        // rates the rest of that interval's audio may still be in the future.
        if (audio) movie.sound(*audio, std::llround(t * 48000) - 4800);
    }

    control.stop.request();
    // WASAPI can keep receiving sound from the process after its window closes.
    auto closedAt = closed->at.load();
    auto stopped = std::min({control.stop.at.load(), interrupted.at.load(), closedAt});
    if (stopped == closedAt && warning.empty()) warning = "Source closed or minimized.";
    if (!frames) throw std::runtime_error(warning.empty() ? "Cancelled before first frame." : warning);
    Json result;
    auto num = [&](auto key, double value) {
        result.SetNamedValue(key, JsonValue::CreateNumberValue(value));
    };
    auto str = [&](auto key, const std::wstring &value) {
        result.SetNamedValue(key, JsonValue::CreateStringValue(value));
    };
    if (audio) {
        using Samples = std::chrono::duration<int64_t, std::ratio<1, 48000>>;
        auto end = std::llround(frames * dt * 48000);
        auto cutoff = std::chrono::duration_cast<Samples>(stopped - start).count();
        if (cutoff >= end) Sleep(30); // allow the last WASAPI packet to arrive
        audio->stopAt(std::min(cutoff, end));
        movie.sound(*audio, end);
        Json counts;
        if (s.audio != L"mic")
            counts.SetNamedValue(L"system", JsonValue::CreateNumberValue(double(audio->systemFrames())));
        if (s.audio != L"system")
            counts.SetNamedValue(L"mic", JsonValue::CreateNumberValue(double(audio->micFrames())));
        if (warning.empty()) warning = audio->warning();
        audio.reset();
        result.SetNamedValue(L"audio_frames", counts);
        str(L"audio", s.audio);
    }
    source.reset();
    demo.reset();
    indicator.reset();
    auto path = movie.finish(frames);
    if (path != s.out) {
        str(L"requested_path", s.out.native());
        result.SetNamedValue(L"recovered", JsonValue::CreateBooleanValue(true));
    }
    if (!warning.empty()) str(L"warning", winrt::to_hstring(warning).c_str());
    str(L"path", path.native());
    str(L"recording_id", newId());
    str(L"backend", L"Windows.Graphics.Capture");
    str(L"codec", s.codec);
    str(L"input", s.demo ? L"demo" : s.agent ? L"cues" : s.pointer ? L"mouse_poll" : L"hidden");
    result.SetNamedValue(L"hardware", JsonValue::CreateBooleanValue(movie.hardware()));
    num(L"width", w);
    num(L"height", h);
    num(L"fps", s.fps);
    num(L"frames", frames);
    num(L"duration_s", frames * dt);
    num(L"bytes", double(std::filesystem::file_size(path)));
    num(L"window_id", control.windowId);
    num(L"clicks", cam.clicks);
    num(L"pointer_frames", cam.visible);
    num(L"capture_frames", captured);
    num(L"fresh_output_frames", fresh);
    num(L"reused_frames", frames - fresh);
    num(L"late_by_frame", late);
    num(L"capture_span_s", lastSource);
    num(L"largest_source_gap_ms", 1000 * maxGap);
    num(L"capture_fps", lastSource > 0 ? (captured - 1) / lastSource : 0);
    num(L"encode_span_s", lastEncoded - firstEncoded);
    num(L"encode_fps", frames > 1 ? (frames - 1) / (lastEncoded - firstEncoded) : 0);
    num(L"record_s", std::chrono::duration<double>(stopped - start).count());
    num(L"finalize_s", since(stopped));
    num(L"wall_s", since(requested));
    return result;
}
