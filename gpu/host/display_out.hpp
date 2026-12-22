// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once
// Where the panel's pictures go: a CAMetalLayer of this process's own, in a Core Animation context
// the app shows in its window (display_out_mac.mm). The library draws each present into the layer,
// and the window server composites it, with no copy and no buffer crossing. `socket_path` is a Unix
// socket this process listens on for the app: it tells the app the context's ID and whether the
// layer shows the guest's picture, and the app tells it whether its window is on screen.
#include <stdint.h>

#include <memory>
#include <string>

// Whether this Mac's Metal makes a heap pinned at the GPU address: 1 it does, 0 it refuses,
// -1 it could not be asked (no device, or no such descriptor method).
int metal_pins_gpu_address(uint64_t address);

class DisplayOut {
 public:
  explicit DisplayOut(void (*say)(const char* fmt, ...));
  ~DisplayOut();
  bool start(uint32_t width, uint32_t height, const std::string& socket_path);
  void* window() const;  // the CAMetalLayer
  uint32_t width() const { return width_; }
  uint32_t height() const { return height_; }
  bool showing();
  void note_presented();
  // Whether the layer has the guest's picture (presents drawn), else the app shows its own.
  void set_live(bool live);
  // The panel shown is another size (an iPhone Duo's other screen): what is drawn next goes to
  // that size's layer. The app is told of it by tell(), after the present that follows, when a
  // picture is in it (or none could be drawn, and the app shows its own).
  void resize(uint32_t width, uint32_t height);
  void tell();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
  uint32_t width_ = 0, height_ = 0;
};
