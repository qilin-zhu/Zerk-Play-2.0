#version 460 core
// Paper Shaders 风格「流动色团」着色器（飞牛音乐网页版首页收藏/最近/最近添加
// 三张入口卡的动态背景），参数与原页面一致：speed / scale / distortion /
// swirl / 4 个颜色，fit=contain，rotation=0，grain 两路都为 0。
//
// 坐标与网页 1:1：网页在片元里拿到的是顶点着色器算好的 v_objectUV，
//   uv = (fragCoord / uSize - 0.5) / uScale        // 只做缩放（fit=contain、world=0 时）
//   frag 里 uv += 0.5 再用。第一版把 (uv - 0.5)/uScale 又 /uScale 了一次，
//   还丢了 0.5 居中，色团跑到了画布外，整张卡只剩一片纯色 → 看起来就是「没动」。
//
// 网页动画：30fps，currentFrame += dt * speed，u_time = frame 秒数，
//   t = 0.5 * (u_time + 41.5)。tt 从 41.5 起步（帧数，秒），与网页首帧同相。

#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float tt;
uniform float uScale;
uniform float uDistortion;
uniform float uSwirl;
uniform vec4 uC0;
uniform vec4 uC1;
uniform vec4 uC2;
uniform vec4 uC3;

out vec4 fragColor;

vec2 rot2(vec2 p, float th) {
  float c = cos(th);
  float s = sin(th);
  return vec2(c * p.x - s * p.y, s * p.x + c * p.y);
}

vec2 blobPos(int i, float t) {
  float fi = float(i);
  float a = fi * 0.37;
  float b = 0.6 + fract(fi / 3.0) * 0.9;
  float c = 0.8 + fract((fi + 1.0) / 4.0);
  float x = sin(t * b + a);
  float y = cos(t * c + a * 1.5);
  return vec2(0.5) + 0.5 * vec2(x, y);
}

void main() {
  // 与网页一致：先居中再除以 scale（不是先除 scale 再加 0.5）。
  vec2 uv = (FlutterFragCoord().xy / uSize - 0.5) / uScale + 0.5;

  float t = 0.5 * (tt + 41.5);

  float radius = smoothstep(0.0, 1.0, length(uv - 0.5));
  float center = 1.0 - radius;
  for (float i = 1.0; i <= 2.0; i++) {
    uv.x += uDistortion * center / i *
        sin(t + i * 0.4 * smoothstep(0.0, 1.0, uv.y)) *
        cos(0.2 * t + i * 2.4 * smoothstep(0.0, 1.0, uv.y));
    uv.y += uDistortion * center / i * cos(t + i * 2.0 * smoothstep(0.0, 1.0, uv.x));
  }

  vec2 uvRotated = uv - 0.5;
  float angle = 3.0 * uSwirl * radius;
  uvRotated = rot2(uvRotated, -angle);
  uvRotated += 0.5;

  vec3 color = vec3(0.0);
  float opacity = 0.0;
  float totalWeight = 0.0;

  // 与网页版同：每个色团按 1/(dist^3.5 + 1e-3) 加权求平均，共 4 个颜色。
  vec4 cols[4];
  cols[0] = uC0;
  cols[1] = uC1;
  cols[2] = uC2;
  cols[3] = uC3;
  for (int i = 0; i < 4; i++) {
    vec2 pos = blobPos(i, t);
    vec3 colorFraction = cols[i].rgb * cols[i].a;
    float opacityFraction = cols[i].a;
    float dist = length(uvRotated - pos);
    dist = pow(dist, 3.5);
    float weight = 1.0 / (dist + 1e-3);
    color += colorFraction * weight;
    opacity += opacityFraction * weight;
    totalWeight += weight;
  }
  color /= max(1e-4, totalWeight);
  opacity /= max(1e-4, totalWeight);
  opacity = clamp(opacity, 0.0, 1.0);

  fragColor = vec4(color, opacity);
}
