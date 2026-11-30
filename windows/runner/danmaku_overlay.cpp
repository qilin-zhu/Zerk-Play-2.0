#include "danmaku_overlay.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cmath>
#include <dwmapi.h>

#include <functional>
#include <mutex>

#pragma comment(lib, "d2d1.lib")
#pragma comment(lib, "dwrite.lib")
#pragma comment(lib, "dwmapi.lib")

namespace {

constexpr wchar_t kClassName[] = L"ZERK_DANMAKU_OVERLAY";
constexpr double kBaseFont = 44.0;   // 1080p reference, same as the Lua script
constexpr double kBaseDuration = 11.0;
constexpr double kStaticSeconds = 5.0;


const flutter::EncodableValue* Find(const flutter::EncodableMap& map,
                                    const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

double Num(const flutter::EncodableMap& map, const char* key, double fallback) {
  const auto* value = Find(map, key);
  if (!value) return fallback;
  if (const auto* v = std::get_if<double>(value)) return *v;
  if (const auto* v = std::get_if<int32_t>(value)) return *v;
  if (const auto* v = std::get_if<int64_t>(value)) return static_cast<double>(*v);
  return fallback;
}

bool Flag(const flutter::EncodableMap& map, const char* key, bool fallback) {
  const auto* value = Find(map, key);
  if (!value) return fallback;
  if (const auto* v = std::get_if<bool>(value)) return *v;
  return fallback;
}

std::wstring Widen(const std::string& text) {
  if (text.empty()) return {};
  const int size = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                       static_cast<int>(text.size()), nullptr, 0);
  if (size <= 0) return {};
  std::wstring out(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      out.data(), size);
  return out;
}

double QpcSeconds() {
  static const double frequency = [] {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    return static_cast<double>(f.QuadPart);
  }();
  LARGE_INTEGER counter;
  QueryPerformanceCounter(&counter);
  return static_cast<double>(counter.QuadPart) / frequency;
}

// Same estimate the Lua layout uses, so slot collisions behave identically.
float EstimateWidth(const std::wstring& text, float font) {
  float ascii = 0;
  float wide = 0;
  for (wchar_t ch : text) {
    if (ch < 0x80) {
      ascii += 1;
    } else {
      wide += 1;
    }
  }
  return (ascii * 0.55f + wide) * font;
}

bool Overlaps(float y1, float height, float y2, float line) {
  return y1 < y2 + line && y2 < y1 + height;
}

}  // namespace

DanmakuOverlay::DanmakuOverlay(HWND parent, flutter::BinaryMessenger* messenger)
    : parent_(parent) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "zerk/danmaku_overlay", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& method = call.method_name();
    if (method == "load") {
      if (const auto* arguments = call.arguments()) HandleLoad(*arguments);
      result->Success();
    } else if (method == "clock") {
      if (const auto* arguments = call.arguments()) HandleClock(*arguments);
      result->Success();
    } else if (method == "show") {
      Show();
      result->Success();
    } else if (method == "hide") {
      Hide();
      result->Success();
    } else if (method == "clear") {
      Clear();
      result->Success();
    } else {
      result->NotImplemented();
    }
  });
  StartThread();
}

DanmakuOverlay::~DanmakuOverlay() {
  channel_->SetMethodCallHandler(nullptr);
  StopThread();
  if (hwnd_) {
    DestroyWindow(hwnd_);
    hwnd_ = nullptr;
  }
}

void DanmakuOverlay::HandleLoad(const flutter::EncodableValue& args) {
  const auto* map = std::get_if<flutter::EncodableMap>(&args);
  if (!map) return;

  Options options;
  options.opacity = Num(*map, "opacity", 1.0);
  options.scale = Num(*map, "scale", 1.0);
  options.speed = Num(*map, "speed", 1.0);
  options.bold = Flag(*map, "bold", false);
  options.line_gap = Num(*map, "lineGap", 4.0);
  options.scroll_lines = static_cast<int>(Num(*map, "scrollLines", 5));
  options.top_lines = static_cast<int>(Num(*map, "topLines", 1));
  options.bottom_lines = static_cast<int>(Num(*map, "bottomLines", 3));

  std::vector<Item> items;
  if (const auto* list = Find(*map, "comments")) {
    if (const auto* rows = std::get_if<flutter::EncodableList>(list)) {
      items.reserve(rows->size());
      for (const auto& row : *rows) {
        const auto* cols = std::get_if<flutter::EncodableList>(&row);
        if (!cols || cols->size() < 4) continue;
        auto number = [&](size_t index) -> double {
          if (const auto* v = std::get_if<double>(&(*cols)[index])) return *v;
          if (const auto* v = std::get_if<int32_t>(&(*cols)[index])) return *v;
          if (const auto* v = std::get_if<int64_t>(&(*cols)[index])) {
            return static_cast<double>(*v);
          }
          return 0;
        };
        const auto* text = std::get_if<std::string>(&(*cols)[3]);
        if (!text || text->empty()) continue;
        Item item;
        item.t = number(0);
        item.kind = static_cast<int>(number(1));
        item.color = static_cast<unsigned int>(number(2)) & 0xFFFFFFu;
        item.text = Widen(*text);
        if (item.text.empty()) continue;
        items.push_back(std::move(item));
      }
    }
  }

  std::stable_sort(items.begin(), items.end(),
                   [](const Item& a, const Item& b) { return a.t < b.t; });

  {
    std::lock_guard<std::mutex> guard(pending_mu_);
    pending_ = std::move(items);
    pending_options_ = options;
    has_pending_ = true;
    dirty_.store(true);
  }
}

void DanmakuOverlay::HandleClock(const flutter::EncodableValue& args) {
  const auto* map = std::get_if<flutter::EncodableMap>(&args);
  if (!map) return;
  clock_pos_.store(Num(*map, "pos", 0.0));
  clock_stamp_.store(QpcSeconds());
  clock_rate_.store(std::max(0.05, Num(*map, "rate", 1.0)));
  clock_playing_.store(Flag(*map, "playing", false));
  clock_reset_.store(true);
  dirty_.store(true);
}

void DanmakuOverlay::Show() {
  EnsureWindow();
  if (!hwnd_) return;
  MoveToParent();
  visible_.store(true);
  dirty_.store(true);
  if (!active_.load()) return;
  ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  SetWindowPos(hwnd_, HWND_TOPMOST, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
}

void DanmakuOverlay::Hide() {
  visible_.store(false);
  if (hwnd_) ShowWindow(hwnd_, SW_HIDE);
}

void DanmakuOverlay::Clear() {
  {
    std::lock_guard<std::mutex> guard(pending_mu_);
    pending_.clear();
    has_pending_ = true;
  }
}

void DanmakuOverlay::EnsureWindow() {
  if (hwnd_) return;
  static std::once_flag once;
  std::call_once(once, [] {
    WNDCLASSEX wc = {};
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = DanmakuOverlay::WndProc;
    wc.hInstance = GetModuleHandle(nullptr);
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.lpszClassName = kClassName;
    RegisterClassEx(&wc);
  });

  // Owned by the player window: it inherits the player's z-order group and is
  // hidden together with it, while WS_EX_TOPMOST keeps it above the native
  // video child window that mpv pushes to HWND_TOP on every show.
  DWORD ex_style = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE |
                   WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
  hwnd_ = CreateWindowExW(ex_style, kClassName, L"", WS_POPUP, 0, 0, 0, 0,
                          parent_, nullptr, GetModuleHandle(nullptr), this);
  if (hwnd_) {
    SetWindowLongPtr(hwnd_, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
  }
}

void DanmakuOverlay::MoveToParent() {
  if (!hwnd_ || !parent_) return;
  if (IsIconic(parent_)) {
    ShowWindow(hwnd_, SW_HIDE);
    return;
  }
  RECT client;
  GetClientRect(parent_, &client);
  POINT origin{0, 0};
  ClientToScreen(parent_, &origin);
  const int width = client.right - client.left;
  const int height = client.bottom - client.top;
  width_.store(width);
  height_.store(height);
  pos_x_.store(origin.x);
  pos_y_.store(origin.y);
  SetWindowPos(hwnd_, HWND_TOPMOST, origin.x, origin.y, width, height,
               SWP_NOACTIVATE | SWP_NOOWNERZORDER);
  if (visible_.load() && active_.load() && !IsWindowVisible(hwnd_)) {
    ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
  }
}

void DanmakuOverlay::OnParentGeometryChanged() { MoveToParent(); }

void DanmakuOverlay::OnParentActivated(bool active) {
  active_.store(active);
  if (!hwnd_) return;
  if (active) {
    if (visible_.load()) {
      MoveToParent();
      ShowWindow(hwnd_, SW_SHOWNOACTIVATE);
    }
  } else {
    ShowWindow(hwnd_, SW_HIDE);
  }
}

void DanmakuOverlay::StartThread() {
  running_.store(true);
  thread_ = std::thread([this] { Loop(); });
}

void DanmakuOverlay::StopThread() {
  running_.store(false);
  if (thread_.joinable()) thread_.join();
}

void DanmakuOverlay::Loop() {
  if (SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED))) {
    com_ready_ = true;
  }
  D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, d2d_.GetAddressOf());
  if (d2d_) {
    // SHARED: the isolated factory does not reach the system font collection
    // reliably outside a UI thread.
    DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                        reinterpret_cast<IUnknown**>(dwrite_.GetAddressOf()));
  }

  bool needs_layout = true;
  while (running_.load()) {
    if (!visible_.load() || !active_.load()) {
      Sleep(12);
      continue;
    }

    {
      std::lock_guard<std::mutex> guard(pending_mu_);
      if (has_pending_) {
        items_.swap(pending_);
        pending_.clear();
        has_pending_ = false;
        options_ = pending_options_;
        loaded_ = !items_.empty();
        needs_layout = true;
      }
    }

    const int width = width_.load();
    const int height = height_.load();
    if (width <= 0 || height <= 0) {
      Sleep(12);
      continue;
    }

    if (width != surface_w_ || height != surface_h_) {
      EnsureSurface(width, height);
      needs_layout = true;
    }
    if (!target_) {
      Sleep(12);
      continue;
    }

    if (needs_layout) {
      Layout(width, height);
      needs_layout = false;
      int placed = 0;
      for (const auto& item : items_) {
        if (!item.dropped && item.y >= 0) ++placed;
      }
    }

    if (clock_reset_.exchange(false)) {
      // A seek can land anywhere; the scan below does not keep a cursor, so
      // there is nothing else to reset.
    }

    const double position = Now();
    // Frozen picture, unchanged timeline: the surface already holds this very
    // frame. Re-submitting it 75 times a second only burns CPU.
    if (!clock_playing_.load() && !dirty_.exchange(false) &&
        std::abs(position - last_pos_) < 1e-4) {
      Sleep(10);
      continue;
    }
    dirty_.store(false);

    Render(position);
    last_pos_ = position;

    // Sleeping on the compositor instead of a timer keeps the scroll on the
    // display's own cadence, and costs nothing while the screen is idle.
    if (FAILED(DwmFlush())) Sleep(16);
  }

  target_.Reset();
  DropSurface();
  d2d_.Reset();
  dwrite_.Reset();
  if (com_ready_) {
    CoUninitialize();
    com_ready_ = false;
  }
}

void DanmakuOverlay::EnsureSurface(int width, int height) {
  DropSurface();
  if (!d2d_ || width <= 0 || height <= 0) return;

  HDC screen = GetDC(nullptr);
  BITMAPINFO info = {};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = width;
  info.bmiHeader.biHeight = -height;  // top-down
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  dib_ = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &dib_bits_, nullptr, 0);
  memory_dc_ = CreateCompatibleDC(screen);
  if (dib_ && memory_dc_) old_bitmap_ = SelectObject(memory_dc_, dib_);
  ReleaseDC(nullptr, screen);
  if (!dib_ || !memory_dc_) {
    DropSurface();
    return;
  }

  const D2D1_RENDER_TARGET_PROPERTIES properties = D2D1::RenderTargetProperties(
      D2D1_RENDER_TARGET_TYPE_DEFAULT,
      D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                        D2D1_ALPHA_MODE_PREMULTIPLIED),
      96.0f, 96.0f, D2D1_RENDER_TARGET_USAGE_NONE,
      D2D1_FEATURE_LEVEL_DEFAULT);
  if (FAILED(d2d_->CreateDCRenderTarget(&properties, target_.GetAddressOf()))) {
    target_.Reset();
    DropSurface();
    return;
  }
  RECT bounds{0, 0, width, height};
  target_->BindDC(memory_dc_, &bounds);
  surface_w_ = width;
  surface_h_ = height;
}

void DanmakuOverlay::DropSurface() {
  for (auto& item : items_) item.bitmap.Reset();
  target_.Reset();
  if (memory_dc_) {
    if (old_bitmap_) SelectObject(memory_dc_, old_bitmap_);
    DeleteDC(memory_dc_);
    memory_dc_ = nullptr;
    old_bitmap_ = nullptr;
  }
  if (dib_) {
    DeleteObject(dib_);
    dib_ = nullptr;
  }
  dib_bits_ = nullptr;
  surface_w_ = 0;
  surface_h_ = 0;
}

void DanmakuOverlay::Layout(int width, int height) {
  const float height_f = static_cast<float>(height);
  const float width_f = static_cast<float>(width);
  const float factor = height_f / 1080.0f;
  const float font = FontPixels(height);
  const float gap = static_cast<float>(options_.line_gap) * factor;
  const float line = font + gap;
  const double duration = kBaseDuration / std::max(0.2, options_.speed);

  const float top_limit = std::max(0, options_.top_lines) * line;
  const float scroll_limit =
      top_limit + std::max(1, options_.scroll_lines) * line;
  const float bottom_limit = std::floor(height_f * 0.92f);
  const float bottom_floor = std::max(
      scroll_limit, bottom_limit - std::max(0, options_.bottom_lines) * line);

  std::vector<int> active;
  for (size_t i = 0; i < items_.size(); ++i) {
    Item& item = items_[i];
    item.y = -1;
    item.dropped = false;
    item.width = EstimateWidth(item.text, font);

    for (int k = static_cast<int>(active.size()) - 1; k >= 0; --k) {
      if (items_[active[static_cast<size_t>(k)]].end_time <= item.t) {
        active.erase(active.begin() + k);
      }
    }

    auto slot_down = [&](float from, float limit,
                         const std::function<bool(const Item&)>& collides) -> float {
      float y = from;
      while (y + line <= limit) {
        bool found = false;
        float next = 0;
        for (int index : active) {
          const Item& previous = items_[static_cast<size_t>(index)];
          if (Overlaps(y, line, previous.y, line) && collides(previous)) {
            const float below = previous.y + line;
            next = found ? std::max(next, below) : below;
            found = true;
          }
        }
        if (!found) return y;
        y = next;
      }
      return -1.0f;
    };

    auto slot_up = [&](float floor_y, float limit) -> float {
      float y = limit - line;
      while (y >= floor_y) {
        bool found = false;
        float next = 0;
        for (int index : active) {
          const Item& previous = items_[static_cast<size_t>(index)];
          if (Overlaps(y, line, previous.y, line)) {
            const float above = previous.y - line;
            next = found ? std::min(next, above) : above;
            found = true;
          }
        }
        if (!found) return y;
        y = next;
      }
      return -1.0f;
    };

    float y = -1;
    if (item.kind == 4) {
      if (options_.bottom_lines > 0) y = slot_up(bottom_floor, bottom_limit);
    } else if (item.kind == 5) {
      if (options_.top_lines > 0) {
        y = slot_down(0, top_limit, [](const Item&) { return true; });
      }
    } else {
      const float velocity = (item.width + width_f) / static_cast<float>(duration);
      y = slot_down(top_limit, scroll_limit, [&](const Item& previous) {
        const float delta_x =
            static_cast<float>((item.t - previous.t) * previous.v) - previous.width;
        if (delta_x < 0) return true;
        const float delta_v = velocity - previous.v;
        if (delta_v <= 0) return false;
        return (delta_x / delta_v) < (previous.end_time - item.t);
      });
      item.v = velocity;
    }

    if (y >= 0) {
      item.y = y;
      item.end_time = (item.kind == 4 || item.kind == 5)
                          ? item.t + kStaticSeconds
                          : item.t + duration;
      active.push_back(static_cast<int>(i));
    } else {
      item.dropped = true;
    }
  }
}

// Em size / (ascent + descent) of the font we actually draw with.
//
// libass calls a `\fs44` run "44 px" when its ascent+descent measures 44, while
// DirectWrite's font size is the em size -- which for Segoe UI (2048/2724) makes
// the very same number render a quarter taller. That mismatch is why the native
// overlay looked oversized next to the Lua path at the same `scale`.
float DanmakuOverlay::EmRatio() {
  if (em_ratio_ > 0) return em_ratio_;
  em_ratio_ = 0.75f;  // Segoe UI, used if the lookup below fails
  if (!dwrite_) return em_ratio_;
  Microsoft::WRL::ComPtr<IDWriteFontCollection> collection;
  if (FAILED(dwrite_->GetSystemFontCollection(collection.GetAddressOf()))) {
    return em_ratio_;
  }
  UINT32 index = 0;
  BOOL exists = FALSE;
  if (FAILED(collection->FindFamilyName(L"Segoe UI", &index, &exists)) || !exists) {
    return em_ratio_;
  }
  Microsoft::WRL::ComPtr<IDWriteFontFamily> family;
  if (FAILED(collection->GetFontFamily(index, family.GetAddressOf()))) {
    return em_ratio_;
  }
  Microsoft::WRL::ComPtr<IDWriteFont> font;
  if (FAILED(family->GetFirstMatchingFont(
          options_.bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
          DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL,
          font.GetAddressOf()))) {
    return em_ratio_;
  }
  DWRITE_FONT_METRICS metrics = {};
  font->GetMetrics(&metrics);
  const float cell = static_cast<float>(metrics.ascent + metrics.descent);
  if (cell > 0 && metrics.designUnitsPerEm > 0) {
    em_ratio_ = static_cast<float>(metrics.designUnitsPerEm) / cell;
  }
  return em_ratio_;
}

float DanmakuOverlay::FontPixels(int height) {
  const float factor = static_cast<float>(height) / 1080.0f;
  const float requested = std::floor(
      static_cast<float>(kBaseFont) * static_cast<float>(options_.scale) * factor + 0.5f);
  return std::max(8.0f, requested * EmRatio());
}

Microsoft::WRL::ComPtr<ID2D1Bitmap> DanmakuOverlay::BuildTextBitmap(
    Item& item, float font, float border) {
  if (!dwrite_ || !target_ || item.text.empty()) return nullptr;

  Microsoft::WRL::ComPtr<IDWriteTextFormat> format;
  const HRESULT format_hr = dwrite_->CreateTextFormat(
      L"Segoe UI", nullptr,
      options_.bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
      DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, font, L"zh-CN",
      format.GetAddressOf());
  if (FAILED(format_hr)) {
    return nullptr;
  }
  format->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
  format->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
  format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_NEAR);

  Microsoft::WRL::ComPtr<IDWriteTextLayout> layout;
  const HRESULT layout_hr = dwrite_->CreateTextLayout(
      item.text.c_str(), static_cast<UINT32>(item.text.size()), format.Get(),
      4096.0f, 4096.0f, layout.GetAddressOf());
  if (FAILED(layout_hr)) {
    return nullptr;
  }
  DWRITE_TEXT_METRICS metrics = {};
  layout->GetMetrics(&metrics);
  const float text_w = std::ceil(metrics.widthIncludingTrailingWhitespace);
  const float text_h = std::ceil(metrics.height);
  if (text_w <= 0 || text_h <= 0) {
    return nullptr;
  }

  const float padding = border + 1.0f;
  const float bitmap_w = text_w + padding * 2;
  const float bitmap_h = text_h + padding * 2;

  const D2D1_SIZE_F size = D2D1::SizeF(bitmap_w, bitmap_h);
  const D2D1_SIZE_U pixels =
      D2D1::SizeU(static_cast<UINT32>(std::ceil(bitmap_w)),
                  static_cast<UINT32>(std::ceil(bitmap_h)));
  const D2D1_PIXEL_FORMAT format_pixels =
      D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                        D2D1_ALPHA_MODE_PREMULTIPLIED);
  Microsoft::WRL::ComPtr<ID2D1BitmapRenderTarget> surface;
  const HRESULT render_hr = target_->CreateCompatibleRenderTarget(
      &size, &pixels, &format_pixels,
      D2D1_COMPATIBLE_RENDER_TARGET_OPTIONS_NONE,
      surface.GetAddressOf());
  if (FAILED(render_hr)) {
    return nullptr;
  }

  surface->BeginDraw();
  surface->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));

  const float alpha = static_cast<float>(
      std::clamp(options_.opacity, 0.1, 1.0));
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> outline;
  surface->CreateSolidColorBrush(D2D1::ColorF(0.0f, 0.0f, 0.0f, alpha),
                                 outline.GetAddressOf());
  if (outline) {
    const float offsets[8][2] = {
        {-border, 0.0f},        {border, 0.0f},         {0.0f, -border},
        {0.0f, border},         {-border, -border},     {border, -border},
        {-border, border},      {border, border}};
    for (const auto& offset : offsets) {
      surface->DrawTextLayout(
          D2D1::Point2F(padding + offset[0], padding + offset[1]), layout.Get(),
          outline.Get());
    }
  }

  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> fill;
  surface->CreateSolidColorBrush(D2D1::ColorF(item.color, alpha),
                                 fill.GetAddressOf());
  if (fill) {
    surface->DrawTextLayout(D2D1::Point2F(padding, padding), layout.Get(),
                            fill.Get());
  }

  Microsoft::WRL::ComPtr<ID2D1Bitmap> bitmap;
  const HRESULT end_hr = surface->EndDraw();
  if (FAILED(end_hr)) {
    return nullptr;
  }
  if (FAILED(surface->GetBitmap(bitmap.GetAddressOf()))) {
    return nullptr;
  }

  item.width = text_w;
  item.bitmap_w = bitmap_w;
  item.bitmap_h = bitmap_h;
  return bitmap;
}

/// A full episode can carry thousands of comments; one D2D bitmap each would
/// cost hundreds of megabytes. Only the ones on screen right now matter, so
/// the cache is capped and the coldest entry is dropped.
void DanmakuOverlay::TrimBitmapCache() {
  static constexpr size_t kBudget = 128;
  size_t live = 0;
  for (const auto& item : items_) {
    if (item.bitmap) ++live;
  }
  while (live > kBudget) {
    size_t victim = items_.size();
    unsigned long long coldest = ~0ull;
    for (size_t i = 0; i < items_.size(); ++i) {
      if (items_[i].bitmap && items_[i].last_used < coldest) {
        coldest = items_[i].last_used;
        victim = i;
      }
    }
    if (victim == items_.size()) return;
    items_[victim].bitmap.Reset();
    --live;
  }
}

BOOL DanmakuOverlay::PushLayered() {
  if (!hwnd_ || !memory_dc_) return FALSE;
  POINT source{0, 0};
  POINT destination{pos_x_.load(), pos_y_.load()};
  SIZE size{surface_w_, surface_h_};
  BLENDFUNCTION blend = {};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;
  HDC screen = GetDC(nullptr);
  // The window is created 0x0 and resized afterwards, so the layered surface
  // must be told its size explicitly on every push: passing NULL keeps
  // whatever the surface had, which is nothing.
  const BOOL updated = UpdateLayeredWindow(hwnd_, screen, &destination, &size,
                                           memory_dc_, &source, 0, &blend,
                                           ULW_ALPHA);
  if (screen) ReleaseDC(nullptr, screen);
  return updated;
}

double DanmakuOverlay::Now() const {
  const double position = clock_pos_.load();
  if (!clock_playing_.load()) return position;
  const double elapsed = QpcSeconds() - clock_stamp_.load();
  return position + elapsed * clock_rate_.load();
}

void DanmakuOverlay::Render(double position) {
  if (!target_ || surface_w_ <= 0 || surface_h_ <= 0) return;

  const float width = static_cast<float>(surface_w_);
  const float factor = static_cast<float>(surface_h_) / 1080.0f;
  const float font = FontPixels(surface_h_);
  const float border = std::max(1.0f, 2.0f * factor);
  const double duration = kBaseDuration / std::max(0.2, options_.speed);

  target_->BeginDraw();
  target_->SetTransform(D2D1::Matrix3x2F::Identity());
  target_->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));

  // Two passes: scrolling first, then the pinned top/bottom ones on top of it.
  for (int pass = 0; pass < 2; ++pass) {
    for (auto& item : items_) {
      if (item.dropped || item.y < 0) continue;
      const bool pinned = item.kind == 4 || item.kind == 5;
      if (pinned != (pass == 1)) continue;
      if (item.t > position || item.end_time < position) continue;
      if (!item.bitmap) {
        item.bitmap = BuildTextBitmap(item, font, border);
        if (!item.bitmap) continue;
      }
      item.last_used = ++cache_clock_;
      float x;
      if (pinned) {
        x = (width - item.width) * 0.5f;
      } else {
        const float progress =
            static_cast<float>((position - item.t) / duration);
        x = width - progress * (width + item.width);
      }
      if (x > width || x + item.width < 0) continue;
      const float left = std::round(x - border - 1.0f);
      const float top = std::round(item.y - border - 1.0f);
      const D2D1_RECT_F destination =
          D2D1::RectF(left, top, left + item.bitmap_w, top + item.bitmap_h);
      target_->DrawBitmap(item.bitmap.Get(), &destination, 1.0f,
                          D2D1_BITMAP_INTERPOLATION_MODE_NEAREST_NEIGHBOR,
                          nullptr);
    }
  }

  const HRESULT drawn = target_->EndDraw();
  if (FAILED(drawn)) {
    DropSurface();
    return;
  }

  TrimBitmapCache();

  PushLayered();
}

LRESULT CALLBACK DanmakuOverlay::WndProc(HWND hwnd, UINT message,
                                         WPARAM wparam, LPARAM lparam) {
  switch (message) {
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      // The layered surface is pushed from the render thread; there is nothing
      // GDI could paint here.
      ValidateRect(hwnd, nullptr);
      return 0;
    }
  }
  return DefWindowProc(hwnd, message, wparam, lparam);
}
