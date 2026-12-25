cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# libmpv is dlopen'ed at runtime (see mpv_dylib.*): linking it here would bake
# the build host's SONAME (libmpv.so.1 on Ubuntu 22.04) into NEEDED and break
# Ubuntu 24.04 / Debian 13 where only libmpv.so.2 exists. Headers only.
find_path(MPV_INCLUDE_DIR mpv/client.h PATH_SUFFIXES mpv)
if(NOT MPV_INCLUDE_DIR)
  message(FATAL_ERROR "mpv headers not found (install libmpv-dev / libmpv2 headers)")
endif()
pkg_check_modules(EPOXY REQUIRED IMPORTED_TARGET epoxy)

add_executable(${BINARY_NAME}
  "gl_platform.cc"
  "main.cc"
  "mpv_dylib.cc"
  "my_application.cc"
  "native_window.cc"
  "trailer_texture.cc"
  "video_host.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

apply_standard_settings(${BINARY_NAME})
target_compile_features(${BINARY_NAME} PUBLIC cxx_std_17)

add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK PkgConfig::EPOXY ${CMAKE_DL_LIBS})

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}" "${MPV_INCLUDE_DIR}")
