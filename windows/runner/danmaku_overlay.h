#ifndef RUNNER_DANMAKU_OVERLAY_H_
#define RUNNER_DANMAKU_OVERLAY_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <d2d1_1.h>
#include <d3d11.h>
#include <dcomp.h>
#include <dwrite.h>
#include <dxgi1_2.h>
#include <wrl/client.h>

#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// A click-through, always-on-top popup that paints danmaku on its own frame
// clock (DwmFlush), so scrolling no longer inherits the video's frame rate.
//
// The video keeps living in its native child window: mpv is untouched. This
// window only ever draws text on a transparent surface.
class DanmakuOverlay {
 public:
  DanmakuOverlay(HWND parent, flutter::BinaryMessenger* messenger);
  ~DanmakuOverlay();

  // Parent moved / resized / entered or left full screen.
  void OnParentGeometryChanged();

  // Hiding while the app is in the background keeps a topmost window from
  // hovering over whatever the user switched to.
  void OnParentActivated(bool active);

 private:
  struct Item {
    double t = 0;
    int kind = 1;
    unsigned int color = 0xFFFFFF;
    std::wstring text;
    float width = 0;
    float y = -1;
    float v = 0;
    double end_time = 0;
    bool dropped = false;
    Microsoft::WRL::ComPtr<ID2D1Bitmap> bitmap;
    float bitmap_w = 0;
    float bitmap_h = 0;
    unsigned long long last_used = 0;
  };

  struct Options {
    double opacity = 1.0;
    double scale = 1.0;
    double speed = 1.0;
    bool bold = false;
    double line_gap = 4.0;
    int scroll_lines = 5;
    int top_lines = 1;
    int bottom_lines = 3;
  };

  void HandleLoad(const flutter::EncodableValue& args);
  void HandleClock(const flutter::EncodableValue& args);
  void Show();
  void Hide();
  void Clear();

  void EnsureWindow();
  void MoveToParent();

  void StartThread();
  void StopThread();
  void Loop();

  void Layout(int width, int height);
  void Render(double position);

  // On the display clock the whole cost used to be CPU work: a software D2D
  // redraw of a full-screen 32bpp DIB followed by UpdateLayeredWindow copying
  // it again for the compositor. At 3840x2160 that moves ~66 MB per frame and
  // the scroll visibly drops frames on 4K TVs. The GPU path keeps the very
  // same window and draw list but composites through DirectComposition: text
  // bitmaps live on the GPU, each frame is only draw commands, and the swap
  // chain content reaches DWM without a single byte copied by this process.
  // The software path stays as the fallback whenever D3D11 or DComp cannot be
  // created (or the device is lost mid-playback).
  bool EnsureGpuPipeline(int width, int height);
  void ResizeGpu(int width, int height);
  void DropGpu();
  void RenderGpu(double position);
  Microsoft::WRL::ComPtr<ID2D1Bitmap> BuildGpuTextBitmap(Item& item,
                                                         float font_px,
                                                         float border);
  void PublishStats(double frame_seconds, bool gpu);

  /// Font size for a 1080p-referenced request, already corrected for the
  /// difference between DirectWrite's em size and the ascent+descent cell that
  /// libass (and therefore the Lua OSD) calls the font size.
  float FontPixels(int height);
  float EmRatio();

  void TrimBitmapCache();
  BOOL PushLayered();
  void EnsureSurface(int width, int height);
  void DropSurface();
  Microsoft::WRL::ComPtr<ID2D1Bitmap> BuildTextBitmap(Item& item,
                                                      float font_px,
                                                      float border);

  double Now() const;

  static LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam,
                                  LPARAM lparam);

  HWND parent_;
  HWND hwnd_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  std::thread thread_;
  std::atomic<bool> running_{false};
  std::atomic<bool> visible_{false};
  std::atomic<bool> active_{true};
  std::atomic<int> width_{0};
  std::atomic<int> height_{0};
  std::atomic<int> pos_x_{0};
  std::atomic<int> pos_y_{0};

  std::mutex pending_mu_;
  std::vector<Item> pending_;
  bool has_pending_ = false;
  Options pending_options_;

  std::atomic<double> clock_pos_{0};
  std::atomic<double> clock_stamp_{0};
  std::atomic<double> clock_rate_{1};
  std::atomic<bool> clock_playing_{false};
  std::atomic<bool> clock_reset_{true};
  std::atomic<bool> dirty_{true};

  // Render-thread-only state.
  std::vector<Item> items_;
  Options options_;
  bool loaded_ = false;
  int surface_w_ = 0;
  int surface_h_ = 0;
  unsigned long long cache_clock_ = 0;
  float em_ratio_ = 0.0f;
  double last_pos_ = -1;

  Microsoft::WRL::ComPtr<ID2D1Factory> d2d_;
  Microsoft::WRL::ComPtr<IDWriteFactory> dwrite_;
  Microsoft::WRL::ComPtr<ID2D1DCRenderTarget> target_;
  HDC memory_dc_ = nullptr;
  HBITMAP dib_ = nullptr;
  HGDIOBJ old_bitmap_ = nullptr;
  void* dib_bits_ = nullptr;
  bool com_ready_ = false;

  // GPU pipeline, tried first; any failure below falls back to the software
  // surface above. Everything here is render-thread only.
  bool gpu_ready_ = false;
  bool gpu_failed_ = false;
  int swap_w_ = 0;
  int swap_h_ = 0;
  unsigned stats_frames_ = 0;
  double stats_start_ = 0;
  double stats_render_ms_ = 0;
  // One bad statistic is worth a screenshot: per-window counters the Dart side
  // logs every 5 s, so a "no danmaku" report says which stage came up empty.
  unsigned stats_build_fail_ = 0;
  unsigned stats_drawn_ = 0;
  // Last frame's rejection counts: [0] not yet on screen, [1] already past,
  // [2] wrong pass, [3] off-screen x, [4] bitmap missing.
  unsigned stats_rejects_[5] = {};
  long stats_build_hr_ = 0;
  long stats_frame_hr_ = 0;
  long stats_present_hr_ = 0;
  bool diag_marker_ = false;
  Microsoft::WRL::ComPtr<ID3D11Device> d3d_;
  Microsoft::WRL::ComPtr<IDXGISwapChain1> swap_;
  Microsoft::WRL::ComPtr<ID2D1Device> d2d_device_;
  Microsoft::WRL::ComPtr<ID2D1DeviceContext> ctx_;
  Microsoft::WRL::ComPtr<ID2D1Bitmap1> backbuffer_;
  Microsoft::WRL::ComPtr<IDCompositionDevice> dcomp_;
  Microsoft::WRL::ComPtr<IDCompositionTarget> dcomp_target_;
  Microsoft::WRL::ComPtr<IDCompositionVisual> dcomp_visual_;
};

#endif  // RUNNER_DANMAKU_OVERLAY_H_
