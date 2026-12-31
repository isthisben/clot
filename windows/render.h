#pragma once
#include "clot.h"
#include <memory>

struct Scene {
    struct Vec {
        float x, y, z, w;
    };
    Vec box, camera, pointer, click;
    Vec rects[8];
    float width, height, dx, dy;
};

// Only the selected GraphicsCaptureItem is bound to this session. No
// desktop crop fallback, including when the selected HWND goes away.
class Render {
    struct Impl;
    std::unique_ptr<Impl> p;

  public:
    Render(HWND window, int width, int height);
    ~Render();
    int poll();
    std::shared_ptr<StopSignal> closeSignal() const;
    int width() const;
    int height() const;
    void draw(Scene &scene, void *nv12);
};
bool captureSupported();
