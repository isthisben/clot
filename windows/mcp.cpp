#include "clot.h"
#include "clot_version.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <future>
#include <queue>
#include <thread>

namespace {
using namespace winrt::Windows::Data::Json;
using namespace std::chrono_literals;
using winrt::hstring;
using Clock = std::chrono::steady_clock;
namespace fs = std::filesystem;

auto str(const hstring &value) {
    return JsonValue::CreateStringValue(value);
}
auto num(double value) {
    return JsonValue::CreateNumberValue(value);
}

Json problem(const hstring &message) {
    Json obj;
    obj.SetNamedValue(L"error", str(message));
    return obj;
}

Json reply(const IJsonValue &id, const Json &result, bool error = false) {
    Json obj;
    obj.SetNamedValue(L"jsonrpc", str(L"2.0"));
    obj.SetNamedValue(L"id", id);
    obj.SetNamedValue(error ? L"error" : L"result", result);
    return obj;
}

Json reject(const IJsonValue &id, int code, const hstring &message) {
    Json error;
    error.SetNamedValue(L"code", num(code));
    error.SetNamedValue(L"message", str(message));
    return reply(id, error, true);
}

Json toolReply(const IJsonValue &id, const Json &answer) {
    Json text, result;
    text.SetNamedValue(L"type", str(L"text"));
    text.SetNamedValue(L"text", str(answer.Stringify()));
    JsonArray content;
    content.Append(text);
    result.SetNamedValue(L"content", content);
    result.SetNamedValue(L"isError", JsonValue::CreateBooleanValue(answer.HasKey(L"error")));
    result.SetNamedValue(L"structuredContent", answer);
    return reply(id, result);
}

// Windows counterpart of the six schemas in src/protocol.blood. Use the same
// property maps for tools/list and for rejecting unknown arguments.
JsonArray catalog() {
    JsonArray tools;
    auto add = [&](const wchar_t *name, const wchar_t *description, Json properties, Json schema = Json{}) {
        schema.SetNamedValue(L"type", str(L"object"));
        schema.SetNamedValue(L"properties", properties);
        schema.SetNamedValue(L"additionalProperties", JsonValue::CreateBooleanValue(false));
        Json tool;
        tool.SetNamedValue(L"name", str(name));
        tool.SetNamedValue(L"description", str(description));
        tool.SetNamedValue(L"inputSchema", schema);
        tools.Append(tool);
    };
    auto fields = Json::Parse(LR"({
        "window_id":{"type":"integer","minimum":1,"maximum":4294967295},
        "duration":{"type":"number","minimum":0.1,"maximum":600},
        "fps":{"type":"integer","minimum":1,"maximum":60},
        "res":{"type":"string","enum":["1080p","4k"]},
        "theme":{"type":"string","enum":["blood","minimal","macos"]},
        "codec":{"type":"string","enum":["h264","hevc"]},
        "audio":{"type":"string","enum":["none","system","mic","both"],"default":"none"},
        "out":{"type":"string","description":"An unused .mp4 filename in the configured output directory."},
        "blur":{"type":"array","maxItems":8,"description":"Normalized top-left rectangles inside the window.",
                "items":{"type":"object","additionalProperties":false,"required":["x","y","w","h"],
                         "properties":{"x":{"type":"number","minimum":0,"exclusiveMaximum":1},
                                       "y":{"type":"number","minimum":0,"exclusiveMaximum":1},
                                       "w":{"type":"number","exclusiveMinimum":0,"maximum":1},
                                       "h":{"type":"number","exclusiveMinimum":0,"maximum":1}}}}
    })");
    auto point = Json::Parse(LR"({"x":{"type":"number","minimum":0,"maximum":1},
                                 "y":{"type":"number","minimum":0,"maximum":1}})");
    add(L"list_windows", L"List approved windows. pick=true asks the local user to allow one recording.",
        Json::Parse(LR"({"pick":{"type":"boolean"}})"));
    add(L"record_demo", L"Record the built-in demo or an approved window for a fixed duration (default 10s).",
        fields);
    auto start = Json::Parse(fields.Stringify());
    start.SetNamedValue(L"demo", Json::Parse(LR"({"type":"boolean","const":true})"));
    add(L"start_recording",
        L"Record an approved window or demo until stop_recording or timeout (default 120s).", start,
        Json::Parse(LR"({"oneOf":[{"required":["window_id"]},{"required":["demo"]}]})"));
    add(L"move_cursor",
        L"Move the pointer in the recording only. Use normalized window coordinates from top left.", point,
        Json::Parse(LR"({"required":["x","y"]})"));
    add(L"click_cue", L"Add a click ring and zoom in the recording only. Sends no system input.", point,
        Json::Parse(LR"({"required":["x","y"]})"));
    add(L"stop_recording", L"Finalize the MP4. A retry returns the last result.", Json{});
    return tools;
}

// Block path separators, drive prefixes, alternate data streams and DOS devices.
bool validName(const std::wstring &s) {
    if (s.size() <= 4 || s.size() > 255 ||
        !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, s.data(), static_cast<int>(s.size()), nullptr, 0,
                             nullptr, nullptr) ||
        s[0] == L'~' || s.find_first_of(L"<>:\"/\\|?*") != s.npos ||
        std::any_of(s.begin(), s.end(), [](wchar_t c) { return c < 32; }) ||
        _wcsicmp(s.c_str() + s.size() - 4, L".mp4") != 0)
        return false;
    auto base = s.substr(0, s.find(L'.'));
    while (!base.empty() && base.back() == L' ')
        base.pop_back();
    for (auto name : {L"CON", L"CONIN$", L"CONOUT$", L"NUL", L"AUX", L"PRN"})
        if (!_wcsicmp(base.c_str(), name)) return false;
    return base.size() != 4 || (_wcsnicmp(base.c_str(), L"COM", 3) && _wcsnicmp(base.c_str(), L"LPT", 3)) ||
           !wcschr(L"0123456789\u00b9\u00b2\u00b3", base[3]);
}

struct Scope {
    fs::path dir;
    std::wstring app;
    uint32_t id = 0;
    DWORD pid = 0;
    Clock::time_point expires{};

    bool fixed() const { return !app.empty() || (id && expires == Clock::time_point{}); }
    bool allowed(const Window &w) const {
        if (!app.empty()) return matchApp(w, app);
        return id && w.id == id && w.pid == pid && (fixed() || Clock::now() < expires);
    }

    void configure(const std::vector<std::wstring> &args) {
        for (size_t i = 0; i < args.size(); i += 2) {
            const auto &flag = args[i];
            if (i + 1 == args.size() || args[i + 1].empty() || args[i + 1].rfind(L"--", 0) == 0)
                throw std::invalid_argument("expected a value for each mcp option");
            const auto &value = args[i + 1];
            if (flag == L"--output-dir" && dir.empty())
                dir = value;
            else if (flag == L"--allow-app" && !fixed())
                app = value;
            else if (flag == L"--allow-window" && !fixed()) {
                const auto valueId = value.find_first_not_of(L"0123456789") == value.npos
                                         ? _wcstoui64(value.c_str(), nullptr, 10)
                                         : 0;
                if (!valueId || valueId > UINT32_MAX)
                    throw std::invalid_argument("expected a positive 32-bit --allow-window ID");
                id = static_cast<uint32_t>(valueId);
            } else
                throw std::invalid_argument("unexpected, conflicting or duplicate mcp option");
        }
        if (dir.empty()) dir = fs::current_path();
        if (!fs::is_directory(dir)) throw std::invalid_argument("output directory does not exist");
        dir = fs::canonical(dir);
        if (id) {
            for (const auto &w : listWindows())
                if (w.id == id) pid = w.pid;
            if (!pid) throw std::runtime_error("allowed window unavailable");
        }
    }

    Json list(bool pick) {
        if (pick) {
            if (fixed()) return problem(L"This server has a fixed scope.");
            id = 0;
            auto w = pickWindow(true);
            id = w.id;
            pid = w.pid;
            expires = Clock::now() + 5min;
        }
        Json result;
        JsonArray rows;
        if (fixed() || (id && Clock::now() < expires)) {
            for (const auto &w : listWindows())
                if (allowed(w)) rows.Append(w.describe());
        } else {
            result.SetNamedValue(L"hint", str(L"Use pick=true, --allow-window or --allow-app."));
        }
        result.SetNamedValue(L"windows", rows);
        return result;
    }
};

Settings options(const Json &args, bool once, const Scope &scope) {
    Settings s;
    s.agent = true;
    s.duration = args.HasKey(L"duration") ? args.GetNamedNumber(L"duration") : once ? 10 : 120;
    if (!(s.duration >= .1 && s.duration <= 600))
        throw std::runtime_error("Duration must be 0.1-600 seconds.");
    if (args.HasKey(L"fps")) {
        auto fps = args.GetNamedNumber(L"fps");
        if (!(fps >= 1 && fps <= 60 && fps == std::floor(fps)))
            throw std::runtime_error("FPS must be an integer from 1 to 60.");
        s.fps = static_cast<int>(fps);
    }
    if (args.HasKey(L"audio")) {
        auto value = args.GetNamedValue(L"audio");
        if (value.ValueType() == JsonValueType::String)
            s.audio = value.GetString();
        else
            s.audio.clear();
        if (s.audio != L"none" && s.audio != L"system" && s.audio != L"mic" && s.audio != L"both")
            throw std::runtime_error("Audio must be none, system, mic or both.");
    }
    if (args.HasKey(L"res")) s.res = args.GetNamedString(L"res");
    if (args.HasKey(L"codec")) s.codec = args.GetNamedString(L"codec");
    if (args.HasKey(L"theme")) s.theme = args.GetNamedString(L"theme");
    if (args.HasKey(L"blur")) {
        try {
            auto rects = args.GetNamedArray(L"blur");
            if (rects.Size() > 8) throw std::runtime_error("At most 8 blur regions are allowed.");
            for (auto item : rects) {
                auto r = item.GetObject();
                Blur b{r.GetNamedNumber(L"x"), r.GetNamedNumber(L"y"), r.GetNamedNumber(L"w"),
                       r.GetNamedNumber(L"h")};
                if (r.Size() != 4 || !b.valid()) throw std::runtime_error("Invalid blur rectangle.");
                s.blur.push_back(b);
            }
        } catch (const winrt::hresult_error &) {
            throw std::runtime_error("Expected blur rectangles with numeric x, y, w, h.");
        }
    }
    std::wstring name;
    if (args.HasKey(L"out")) {
        name = args.GetNamedString(L"out");
        if (!validName(name)) throw std::runtime_error("Use a single .mp4 filename without a path.");
    }
    s.out = scope.dir / name;
    const bool external = args.HasKey(L"window_id");
    s.demo = once ? !external : args.HasKey(L"demo") && args.GetNamedBoolean(L"demo");
    if (s.demo == external || (args.HasKey(L"demo") && !s.demo))
        throw std::runtime_error("Choose one approved window_id or demo=true.");
    if (external) {
        double id = args.GetNamedNumber(L"window_id");
        if (!(id >= 1 && id <= UINT32_MAX && id == std::floor(id)))
            throw std::runtime_error("Invalid window_id.");
        if (!scope.fixed() && (id != scope.id || Clock::now() >= scope.expires))
            throw std::runtime_error("Window unavailable or outside local scope.");
        for (const auto &w : listWindows()) {
            if (w.id == id && scope.allowed(w)) {
                s.window = w;
                break;
            }
        }
        if (!s.window.id) throw std::runtime_error("Window unavailable or outside local scope.");
    }
    validate(s);
    return s;
}

// Only the worker touches the capture pipeline. Crossing the apartment boundary
// with serialized results also keeps all request objects on the server thread.
hstring take(Settings settings, Control &control) {
    winrt::init_apartment();
    struct Apartment {
        ~Apartment() { winrt::uninit_apartment(); }
    } apartment;
    try {
        return record(std::move(settings), control).Stringify();
    } catch (const winrt::hresult_error &e) {
        return problem(e.message()).Stringify();
    } catch (const std::exception &e) {
        return problem(winrt::to_hstring(e.what())).Stringify();
    }
}

struct Server {
    Scope scope;
    JsonArray tools = catalog();
    std::unique_ptr<Control> control;
    std::future<hstring> worker;
    Json completed{nullptr};
    IJsonValue pending{nullptr};
    // Keep JSON-RPC IDs on the server thread. The recorder only reports how
    // many cues made it into a submitted frame, in the same order.
    struct CueReply {
        IJsonValue id;
        bool click;
    };
    std::queue<CueReply> cueReplies;
    hstring recordingId;
    bool demo = false;
    unsigned clicks = 0;

    ~Server() {
        if (worker.valid()) {
            control->stop.request();
            worker.wait();
        }
    }

    Json finish() {
        if (worker.valid()) {
            control->stop.request();
            auto result = Json::Parse(worker.get());
            if (control->started) {
                result.SetNamedValue(L"recording_id", str(recordingId));
                completed = result;
            }
            return result;
        }
        return completed ? completed : problem(L"No recording in this session.");
    }

    Json poll() {
        if (worker.valid() && worker.wait_for(0ms) == std::future_status::ready) finish();
        if (!cueReplies.empty()) {
            bool ready = control->readyCues != 0;
            if (!ready && worker.valid()) return nullptr;
            auto [id, click] = cueReplies.front();
            cueReplies.pop();
            if (!ready) return toolReply(id, problem(L"Recording ended before the cue reached a frame."));
            --control->readyCues;
            Json result;
            result.SetNamedValue(L"clicks", num(click ? ++clicks : clicks));
            return toolReply(id, result);
        }
        if (!worker.valid() && pending) {
            auto id = std::exchange(pending, nullptr);
            return toolReply(id, completed);
        }
        return nullptr;
    }

    Json begin(const Json &args, bool once, const IJsonValue &id) {
        if (worker.valid() || pending || !cueReplies.empty())
            return problem(L"A recording is already active.");
        auto s = options(args, once, scope);
        recordingId = hstring(newId());
        control = std::make_unique<Control>();
        worker = std::async(std::launch::async, take, s, std::ref(*control));
        while (!control->started && worker.wait_for(5ms) != std::future_status::ready) {
            if (interrupted) control->stop.request();
        }
        if (!control->started) return finish();
        completed = nullptr;
        demo = s.demo;
        clicks = 0;
        if (!demo && !scope.fixed()) scope.id = 0; // A local pick allows one successful start.
        if (once) {
            pending = id;
            return nullptr;
        }
        Json result;
        result.SetNamedValue(L"recording_id", str(recordingId));
        result.SetNamedValue(L"window_id", num(control->windowId));
        result.SetNamedValue(L"path", str(hstring(s.out.native())));
        result.SetNamedValue(L"fps", num(s.fps));
        result.SetNamedValue(L"width", num(s.res == L"4k" ? 3840 : 1920));
        result.SetNamedValue(L"height", num(s.res == L"4k" ? 2160 : 1080));
        if (s.audio != L"none") result.SetNamedValue(L"audio", str(hstring(s.audio)));
        result.SetNamedValue(L"codec", str(hstring(s.codec)));
        result.SetNamedValue(L"input", str(demo ? L"demo" : L"cues"));
        return result;
    }

    Json call(const hstring &name, const Json &args, const IJsonValue &id) {
        if (name == L"list_windows") {
            if (worker.valid()) return problem(L"Finish the recording before selecting a window.");
            return scope.list(args.HasKey(L"pick") && args.GetNamedBoolean(L"pick"));
        }
        if (name == L"stop_recording") return finish();
        if (name == L"move_cursor" || name == L"click_cue") {
            if (!worker.valid() || demo) return problem(L"Cues require an active external window.");
            auto x = args.GetNamedNumber(L"x"), y = args.GetNamedNumber(L"y");
            if (!(x >= 0 && x <= 1 && y >= 0 && y <= 1)) return problem(L"Expected normalized x and y.");
            bool click = name == L"click_cue";
            std::lock_guard guard(control->lock);
            if (!control->acceptingCues || control->stop || interrupted)
                return problem(L"No more frames can accept cues.");
            if (cueReplies.size() >= 1024) return problem(L"Too many pending cues.");
            control->cues.push_back({x, y, click});
            cueReplies.push({id, click});
            return nullptr;
        }
        return begin(args, name == L"record_demo", id);
    }

    Json dispatch(const IJsonValue &id, const hstring &method, const Json &request) {
        if (method == L"ping") return reply(id, Json{});
        if (method == L"initialize") {
            auto params = request.GetNamedObject(L"params", Json{});
            auto version = params.GetNamedString(L"protocolVersion", L"");
            if (version != L"2024-11-05" && version != L"2025-03-26" && version != L"2025-06-18")
                version = L"2025-11-25";
            auto info = Json::Parse(LR"({"capabilities":{"tools":{}},"serverInfo":{"name":"clot"}})");
            info.GetNamedObject(L"serverInfo").SetNamedValue(L"version", str(CLOT_VERSION_W));
            info.SetNamedValue(L"protocolVersion", str(version));
            return reply(id, info);
        }
        if (method == L"tools/list") {
            Json body;
            body.SetNamedValue(L"tools", tools);
            return reply(id, body);
        }
        if (method != L"tools/call") return reject(id, -32601, L"Unknown method");
        auto params = request.GetNamedObject(L"params");
        auto name = params.GetNamedString(L"name");
        for (auto item : tools) {
            auto tool = item.GetObject();
            if (name != tool.GetNamedString(L"name")) continue;
            try {
                auto args = params.HasKey(L"arguments") ? params.GetNamedObject(L"arguments") : Json{};
                auto properties = tool.GetNamedObject(L"inputSchema").GetNamedObject(L"properties");
                for (auto property : args) {
                    if (!properties.HasKey(property.Key()))
                        return toolReply(id, problem(L"Unexpected argument."));
                }
                auto result = call(name, args, id);
                if (!result) return nullptr;
                return toolReply(id, result);
            } catch (const winrt::hresult_error &) {
                return toolReply(id, problem(L"Missing or invalid argument."));
            } catch (const std::exception &e) {
                return toolReply(id, problem(winrt::to_hstring(e.what())));
            }
        }
        return reject(id, -32602, L"Unknown tool");
    }

    Json rpc(const std::string &line) {
        auto nil = JsonValue::CreateNullValue();
        JsonValue value{nullptr};
        if (line.size() > 65536 || line.find('\0') != line.npos ||
            !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(), static_cast<int>(line.size()),
                                 nullptr, 0))
            return reject(nil, -32700, L"Parse error");
        try {
            value = JsonValue::Parse(winrt::to_hstring(line));
        } catch (const winrt::hresult_error &) {
            return reject(nil, -32700, L"Parse error");
        }
        if (value.ValueType() != JsonValueType::Object) return reject(nil, -32600, L"Invalid request");
        auto request = value.GetObject();
        if (!request.HasKey(L"method") ||
            request.GetNamedValue(L"method").ValueType() != JsonValueType::String ||
            !request.HasKey(L"jsonrpc") ||
            request.GetNamedValue(L"jsonrpc").ValueType() != JsonValueType::String)
            return reject(nil, -32600, L"Invalid request");
        auto method = request.GetNamedString(L"method");
        if (method.empty() || request.GetNamedString(L"jsonrpc") != L"2.0")
            return reject(nil, -32600, L"Invalid request");
        if (!request.HasKey(L"id")) {
            if (method == L"notifications/cancelled" && pending && request.HasKey(L"params") &&
                request.GetNamedValue(L"params").ValueType() == JsonValueType::Object) {
                auto params = request.GetNamedObject(L"params");
                if (params.HasKey(L"requestId") &&
                    params.GetNamedValue(L"requestId").Stringify() == pending.Stringify()) {
                    pending = nullptr;
                    finish();
                }
            }
            return nullptr;
        }
        auto id = request.GetNamedValue(L"id");
        if (id.ValueType() != JsonValueType::String && id.ValueType() != JsonValueType::Number)
            return reject(nil, -32600, L"Invalid id");
        try {
            return dispatch(id, method, request);
        } catch (const winrt::hresult_error &) {
            return reject(id, -32602, L"Invalid parameters");
        }
    }
};

// A client that never reads must not pin the recorder indefinitely. WriteFile
// on an inherited synchronous pipe is cancellable from a second thread.
bool send(const Json &message) {
    if (!message) return true;
    auto bytes = winrt::to_string(message.Stringify()) + "\n";
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    bool ok = false;
    std::thread writer([&] {
        DWORD n;
        ok = WriteFile(out, bytes.data(), static_cast<DWORD>(bytes.size()), &n, nullptr) && n == bytes.size();
    });
    if (WaitForSingleObject(writer.native_handle(), 2000) != WAIT_OBJECT_0) {
        do {
            CancelSynchronousIo(writer.native_handle());
        } while (WaitForSingleObject(writer.native_handle(), 20) == WAIT_TIMEOUT);
    }
    writer.join();
    return ok;
}

int serve(Server &server) {
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    bool pipe = GetFileType(in) == FILE_TYPE_PIPE;
    std::string line;
    auto flush = [&] {
        while (auto response = server.poll())
            if (!send(response)) return false;
        return true;
    };
    while (!interrupted) {
        if (!flush()) return 1;
        char buffer[4096];
        DWORD count = sizeof(buffer);
        // Keep deferred replies moving even if a client stalls mid-line.
        if (pipe) {
            DWORD available;
            if (!PeekNamedPipe(in, nullptr, 0, nullptr, &available, nullptr)) break;
            if (!available) {
                Sleep(server.worker.valid() ? 1 : 15);
                continue;
            }
            count = std::min(count, available);
        }
        if (!ReadFile(in, buffer, count, &count, nullptr) || !count) break;
        for (DWORD i = 0; i < count; ++i) {
            if (buffer[i] != '\n') {
                if (line.size() <= 65536) line.push_back(buffer[i]);
                continue;
            }
            if (!line.empty() && line != "\r" && !send(server.rpc(line))) return 1;
            line.clear();
            if (!flush()) return 1;
        }
    }
    return 0;
}
} // namespace

int runMcp(const std::vector<std::wstring> &args) {
    Server server;
    try {
        server.scope.configure(args);
    } catch (const std::invalid_argument &e) {
        std::fprintf(stderr, "clot: %s\n", e.what());
        return 2;
    }
    return serve(server);
}
