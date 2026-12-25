#ifndef RUNNER_MPV_DYLIB_H_
#define RUNNER_MPV_DYLIB_H_

// Linux runners use the mpv render API directly (VideoHost, TrailerTextures),
// but must NOT link libmpv at build time: the runner is built on Ubuntu 22.04
// (libmpv-dev ships libmpv.so.1, SONAME of libmpv 0.34) while Ubuntu 24.04 /
// Debian 13 only ship libmpv.so.2 (0.37+). A NEEDED entry against either
// soname breaks the other distro. Instead the library is dlopen'ed at startup
// (see MpvLibrary::Instance()) and only the render subset used here is
// resolved by name.

#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>

#include <string>

class MpvLibrary {
 public:
  // Loads libmpv.so.2 (Ubuntu 24.04+, Debian 13+, Fedora 40+), then
  // libmpv.so.1 (Ubuntu 22.04/24.04, Debian 12, Fedora <40). Prints a warning
  // and returns an object with ok() == false when neither is available; the
  // rest of the app keeps working, only video/trailer rendering fails.
  static MpvLibrary& Instance();

  bool ok() const { return handle_ != nullptr; }

  int (*render_context_create)(mpv_render_context**, mpv_handle*, mpv_render_param*) = nullptr;
  void (*render_context_free)(mpv_render_context*) = nullptr;
  void (*render_context_set_update_callback)(mpv_render_context*, mpv_render_update_fn, void*) = nullptr;
  int (*render_context_update)(mpv_render_context*) = nullptr;
  int (*render_context_render)(mpv_render_context*, mpv_render_param*) = nullptr;
  void (*render_context_report_swap)(mpv_render_context*) = nullptr;

 private:
  MpvLibrary();
  void* handle_ = nullptr;
};

#endif  // RUNNER_MPV_DYLIB_H_
