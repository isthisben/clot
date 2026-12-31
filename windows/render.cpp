#include "render.h"
#include <d3d11_4.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include "reduce4.h"
#include "gaussian.h"
#include "composite.h"
#include "nv12.h"

using winrt::check_hresult;
using winrt::com_ptr;
using namespace winrt::Windows::Graphics::Capture;
using namespace winrt::Windows::Graphics::DirectX;
using Device = winrt::Windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
using Surface = Windows::Graphics::DirectX::Direct3D11::IDirect3DDxgiInterfaceAccess;
using Shader = com_ptr<ID3D11ComputeShader>;
static constexpr auto format = DirectXPixelFormat::B8G8R8A8UIntNormalized;

bool captureSupported() {
    try {
        return GraphicsCaptureSession::IsSupported();
    } catch (...) {
        return false;
    }
}

struct Texture {
    com_ptr<ID3D11Texture2D> image;
    com_ptr<ID3D11ShaderResourceView> view;
    com_ptr<ID3D11UnorderedAccessView> target;
    int w = 0, h = 0;

    void init(ID3D11Device *dev, int width, int height, bool writable = true) {
        *this = {};
        w = width;
        h = height;
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width = w;
        desc.Height = h;
        desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
        desc.Format = writable ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | (writable ? D3D11_BIND_UNORDERED_ACCESS : 0);
        check_hresult(dev->CreateTexture2D(&desc, nullptr, image.put()));
        check_hresult(dev->CreateShaderResourceView(image.get(), nullptr, view.put()));
        if (writable) check_hresult(dev->CreateUnorderedAccessView(image.get(), nullptr, target.put()));
    }
};

struct Render::Impl {
    com_ptr<ID3D11Device> dev;
    com_ptr<ID3D11DeviceContext> ctx;
    com_ptr<ID3D11SamplerState> sampler;
    com_ptr<ID3D11Buffer> constants, packed, readback;
    com_ptr<ID3D11UnorderedAccessView> planes;
    Shader reduce, gaussian, composite, nv12;
    Texture src, blurX, blurY, output;
    Device device{nullptr};
    GraphicsCaptureItem item{nullptr};
    Direct3D11CaptureFramePool pool{nullptr};
    GraphicsCaptureSession session{nullptr};
    std::shared_ptr<StopSignal> ended = std::make_shared<StopSignal>();
    winrt::Windows::Graphics::SizeInt32 size{};

    Impl(HWND window, int w, int h) {
        const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
        check_hresult(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                        D3D11_CREATE_DEVICE_BGRA_SUPPORT, &level, 1, D3D11_SDK_VERSION,
                                        dev.put(), nullptr, ctx.put()));
        ctx.as<ID3D11Multithread>()->SetMultithreadProtected(TRUE);
        com_ptr<IInspectable> inspect;
        check_hresult(CreateDirect3D11DeviceFromDXGIDevice(dev.as<IDXGIDevice>().get(), inspect.put()));
        device = inspect.as<Device>();
        auto factory = winrt::get_activation_factory<GraphicsCaptureItem, IGraphicsCaptureItemInterop>();
        auto iid = winrt::guid_of<IGraphicsCaptureItem>();
        if (window)
            check_hresult(factory->CreateForWindow(window, iid, winrt::put_abi(item)));
        else
            check_hresult(factory->CreateForMonitor(MonitorFromPoint({0, 0}, MONITOR_DEFAULTTOPRIMARY), iid,
                                                    winrt::put_abi(item)));
        item.Closed([signal = ended](auto &&, auto &&) { signal->request(); });
        size = item.Size();
        pool = Direct3D11CaptureFramePool::CreateFreeThreaded(device, format, 3, size);
        session = pool.CreateCaptureSession(item);
        session.IsCursorCaptureEnabled(false);

        auto compile = [&](Shader &shader, auto &code) {
            check_hresult(dev->CreateComputeShader(code, sizeof(code), nullptr, shader.put()));
        };
        compile(reduce, shader_reduce4);
        compile(gaussian, shader_gaussian);
        compile(composite, shader_composite);
        compile(nv12, shader_nv12);
        D3D11_SAMPLER_DESC sd{};
        sd.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
        sd.MaxLOD = D3D11_FLOAT32_MAX;
        check_hresult(dev->CreateSamplerState(&sd, sampler.put()));
        auto state = sampler.get();
        ctx->CSSetSamplers(0, 1, &state);

        output.init(dev.get(), w, h);
        D3D11_BUFFER_DESC bd{};
        bd.ByteWidth = sizeof(Scene);
        bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        check_hresult(dev->CreateBuffer(&bd, nullptr, constants.put()));
        auto buffer = constants.get();
        ctx->CSSetConstantBuffers(0, 1, &buffer);
        bd.ByteWidth = w * h * 3 / 2;
        bd.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
        bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS;
        check_hresult(dev->CreateBuffer(&bd, nullptr, packed.put()));
        D3D11_UNORDERED_ACCESS_VIEW_DESC ud{};
        ud.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
        ud.Format = DXGI_FORMAT_R32_TYPELESS;
        ud.Buffer.NumElements = bd.ByteWidth / 4;
        ud.Buffer.Flags = D3D11_BUFFER_UAV_FLAG_RAW;
        check_hresult(dev->CreateUnorderedAccessView(packed.get(), &ud, planes.put()));
        bd.BindFlags = bd.MiscFlags = 0;
        bd.Usage = D3D11_USAGE_STAGING;
        bd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        check_hresult(dev->CreateBuffer(&bd, nullptr, readback.put()));
        session.StartCapture();
    }

    ~Impl() {
        try {
            if (session) session.Close();
        } catch (...) {
        }
        try {
            if (pool) pool.Close();
        } catch (...) {
        }
    }

    int poll() {
        int count = 0;
        for (int i = 0; i < 3; ++i) {
            auto frame = pool.TryGetNextFrame();
            if (!frame) break;
            auto bounds = frame.ContentSize();
            if (bounds.Width < 2 || bounds.Height < 2) break;
            if (bounds.Width != size.Width || bounds.Height != size.Height) {
                // A resized frame may be clipped or contain undefined padding.
                // Keep the last complete image while the pool is rebuilt.
                frame.Close();
                size = bounds;
                pool.Recreate(device, format, 3, size);
                break;
            }
            auto surface = frame.Surface().as<Surface>();
            com_ptr<ID3D11Texture2D> pixels;
            check_hresult(surface->GetInterface(__uuidof(ID3D11Texture2D), pixels.put_void()));
            if (size.Width != src.w || size.Height != src.h)
                src.init(dev.get(), size.Width, size.Height, false);
            D3D11_BOX box{0, 0, 0, UINT(src.w), UINT(src.h), 1};
            ctx->CopySubresourceRegion(src.image.get(), 0, 0, 0, 0, pixels.get(), 0, &box);
            frame.Close();
            ++count;
        }
        return count;
    }

    void dispatch(Scene &scene, Shader &shader, Texture &input, Texture *dest, Texture *soft = nullptr,
                  float dx = 0, float dy = 0) {
        int w = dest ? dest->w : output.w, h = dest ? dest->h : output.h;
        scene.width = float(w);
        scene.height = float(h);
        scene.dx = dx;
        scene.dy = dy;
        ctx->UpdateSubresource(constants.get(), 0, nullptr, &scene, 0, 0);
        ctx->CSSetShader(shader.get(), nullptr, 0);
        ID3D11ShaderResourceView *views[] = {input.view.get(), soft ? soft->view.get() : nullptr};
        ID3D11UnorderedAccessView *targets[] = {dest ? dest->target.get() : nullptr,
                                                dest ? nullptr : planes.get()};
        ctx->CSSetShaderResources(0, 2, views);
        ctx->CSSetUnorderedAccessViews(0, 2, targets, nullptr);
        if (!dest) {
            w /= 4;
            h /= 2;
        }
        ctx->Dispatch((w + 7) / 8, (h + 7) / 8, 1);
        ID3D11ShaderResourceView *noViews[2]{};
        ID3D11UnorderedAccessView *noTargets[2]{};
        ctx->CSSetShaderResources(0, 2, noViews);
        ctx->CSSetUnorderedAccessViews(0, 2, noTargets, nullptr);
    }

    void draw(Scene &scene, void *data) {
        if (scene.click.z > 0) {
            int w = (src.w + 3) / 4, h = (src.h + 3) / 4;
            if (w != blurX.w || h != blurX.h) {
                blurX.init(dev.get(), w, h);
                blurY.init(dev.get(), w, h);
            }
            dispatch(scene, reduce, src, &blurX);
            dispatch(scene, gaussian, blurX, &blurY, nullptr, 1.f / w, 0);
            dispatch(scene, gaussian, blurY, &blurX, nullptr, 0, 1.f / h);
        }
        dispatch(scene, composite, src, &output, &blurX);
        dispatch(scene, nv12, output, nullptr);
        ctx->CopyResource(readback.get(), packed.get());
        D3D11_MAPPED_SUBRESOURCE memory{};
        check_hresult(ctx->Map(readback.get(), 0, D3D11_MAP_READ, 0, &memory));
        memcpy(data, memory.pData, output.w * output.h * 3 / 2);
        ctx->Unmap(readback.get(), 0);
    }
};

Render::Render(HWND window, int width, int height) : p(new Impl(window, width, height)) {}
Render::~Render() = default;
int Render::poll() {
    return p->poll();
}
std::shared_ptr<StopSignal> Render::closeSignal() const {
    return p->ended;
}
int Render::width() const {
    return p->src.w;
}
int Render::height() const {
    return p->src.h;
}
void Render::draw(Scene &scene, void *nv12) {
    p->draw(scene, nv12);
}
