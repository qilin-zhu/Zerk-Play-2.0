#version 460 core
// 「音域回响」：以屏幕中心为圆心的环形频谱 + 外扩涟漪。
//
// 72 根极坐标频谱柱，长度由「时间 + 柱号 hash」的模拟频谱决定；柱色取自
// 封面极坐标采样，随当前歌曲封面变化；uEnergy 同粒子专辑，先由 Dart 侧
// 时间包络提供，后续接入真实 PCM FFT 后直接改取值即可。
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
uniform float uEnergy;
uniform float uReveal;
uniform float uSeed;
uniform sampler2D uCover;

out vec4 fragColor;

float hash11(float p) {
  p = fract(p * 0.1031);
  p *= p + 33.33;
  p *= p + p;
  return fract(p);
}

void main() {
  vec2 res = max(uSize, vec2(1.0));
  vec2 frag = FlutterFragCoord().xy;
  vec2 p = (frag - res * 0.5) / min(res.x, res.y);
  float r = length(p);
  float ang = atan(p.y, p.x) + uSeed * 0.13;

  vec3 tint = texture(uCover, clamp(vec2(0.5) + p * 0.35, 0.0, 1.0)).rgb;
  vec3 bg = vec3(0.024, 0.024, 0.034) + tint * 0.075;

  // 72 根环形频谱柱。
  const float N = 72.0;
  float a01 = fract(ang / 6.2831853 + 0.5);
  float bin = floor(a01 * N);
  float af = fract(a01 * N) - 0.5;
  float h = hash11(bin + floor(uSeed));
  float wave = 0.5 + 0.5 * sin(bin * 0.41 + uTime * 1.9 + h * 2.2);
  wave *= 0.55 + 0.45 * sin(bin * 0.93 - uTime * 1.15 + 1.7 + uSeed);
  float spec = 0.16 + 0.84 * wave * (0.55 + 0.45 * uEnergy);

  float r0 = 0.19;
  float len = 0.03 + spec * 0.21;
  float barMask = 1.0 - smoothstep(0.34, 0.46, abs(af));
  float inBar = smoothstep(r0 - 0.004, r0 + 0.004, r) *
      (1.0 - smoothstep(r0 + len - 0.007, r0 + len + 0.004, r));
  float grad = 1.0 - clamp((r - r0) / max(0.0001, len), 0.0, 1.0);

  vec3 barCol = mix(vec3(0.58, 0.55, 1.0), tint * 1.25 + vec3(0.10), 0.55);
  float m = barMask * inBar * (0.30 + 0.70 * grad) * smoothstep(0.0, 0.18, uReveal);

  vec3 outCol = mix(bg, barCol, m * 0.92);

  // 中心圆环（随能量脉动）。
  float ringR = 0.155 + 0.012 * sin(uTime * 1.7 + uSeed);
  float ring = 1.0 - smoothstep(0.002, 0.009, abs(r - ringR));
  outCol += barCol * ring * (0.30 + 0.40 * uEnergy) * smoothstep(0.0, 0.2, uReveal);

  // 三圈外扩涟漪。
  for (int i = 0; i < 3; i++) {
    float fi = float(i);
    float rr = fract(uTime * 0.15 + fi / 3.0) * 0.95;
    float fade = 1.0 - rr / 0.95;
    float ripple = 1.0 - smoothstep(0.002, 0.012, abs(r - rr));
    outCol += vec3(0.50, 0.55, 0.95) * ripple * fade * fade * 0.20 * (0.4 + 0.6 * uEnergy);
  }

  // 暗角。
  outCol *= 1.0 - smoothstep(0.45, 1.05, r) * 0.55;
  fragColor = vec4(max(outCol, vec3(0.0)), 1.0);
}
