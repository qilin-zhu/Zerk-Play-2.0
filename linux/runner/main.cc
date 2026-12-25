#include <locale.h>

#include "my_application.h"

int main(int argc, char** argv) {
  // Dart's entry point initializes the process locale from the environment
  // with setlocale(LC_ALL, "") (e.g. zh_CN.UTF-8). libmpv refuses to create
  // an instance — mpv_create() returns NULL with "Non-C locale detected" —
  // unless LC_NUMERIC is "C", so restore that category to C.
  setlocale(LC_NUMERIC, "C");
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
