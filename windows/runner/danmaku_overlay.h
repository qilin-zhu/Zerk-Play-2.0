#ifndef RUNNER_DANMAKU_OVERLAY_H_
#define RUNNER_DANMAKU_OVERLAY_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <d2d1.h>
#include <dwrite.h>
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
  std::atomic<double> clock_playing_{false};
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
};

#endif  // RUNNER_DANMAKU_OVERLAY_H_
