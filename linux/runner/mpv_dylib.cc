#include "mpv_dylib.h"

#include <dlfcn.h>
#include <gtk/gtk.h>

namespace {

void* OpenFirst(std::string* loaded) {
  const char* names[] = {"libmpv.so.2", "libmpv.so.1", "libmpv.so"};
  for (const char* name : names) {
    void* h = dlopen(name, RTLD_NOW | RTLD_GLOBAL);
    if (h) {
      *loaded = name;
      return h;
    }
  }
  return nullptr;
}

}  // namespace

MpvLibrary::MpvLibrary() {
  std::string loaded;
  handle_ = OpenFirst(&loaded);
  if (!handle_) {
    g_warning("mpv: could not dlopen libmpv.so.2 / libmpv.so.1 (install libmpv2): %s", dlerror());
    return;
  }
#define ZERK_MPV_SYM(field, name)                                            \
  field = reinterpret_cast<decltype(field)>(dlsym(handle_, #name));          \
  if (!field) g_warning("mpv: missing symbol %s in %s", #name, loaded.c_str());
  ZERK_MPV_SYM(render_context_create, mpv_render_context_create)
  ZERK_MPV_SYM(render_context_free, mpv_render_context_free)
  ZERK_MPV_SYM(render_context_set_update_callback, mpv_render_context_set_update_callback)
  ZERK_MPV_SYM(render_context_update, mpv_render_context_update)
  ZERK_MPV_SYM(render_context_render, mpv_render_context_render)
  ZERK_MPV_SYM(render_context_report_swap, mpv_render_context_report_swap)
#undef ZERK_MPV_SYM
  if (!render_context_create || !render_context_free || !render_context_set_update_callback ||
      !render_context_update || !render_context_render || !render_context_report_swap) {
    dlclose(handle_);
    handle_ = nullptr;
  }
}

MpvLibrary& MpvLibrary::Instance() {
  static MpvLibrary instance;
  return instance;
}
