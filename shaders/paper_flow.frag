#version 460 core
// Paper Shaders 风格「流动色团」着色器（飞牛音乐网页版首页收藏/最近/最近添加
// 三张入口卡的动态背景），参数与原页面一致：speed / scale / distortion /
// swirl / 4 个颜色，fit=contain，rotation=0，grain 两路都为 0。
//
// 坐标约定（与网页顶点着色器同构）：顶点位置把画面铺满，算出的 ux/uy 再交给
// 片元里的 uv = ux/uy + 0.5。这样不需要原版那套 worldWidth/worldHeight。

#include <flutter/runtime_effect.glsl>

uniform float2 uSize;     // 绘制矩形逻辑尺寸（像素）
uniform float uTime;      // 已乘 speed 的秒数
uniform float uScale;
uniform float uDistortion;
uniform float uSwirl;
uniform float4 uC0;
uniform float4 uC1;
uniform float4 uC2;
uniform float4 uC3;

out vec4 fragColor;

const float PI = 3.14159265358979323846;

vec2 rot2(vec2 p, float th) {
  float c = cos(th);
  float s = sin(th);
  return vec2(c * p.x - s * p.y, s * p.x + c * p.y);
}

float hash21(vec2 p) {
  p = fract(p * vec2(0.3183099, 0.3678794)) + 0.1;
  p += dot(p, p + 19.19);
  return fract(p.x * p.y);
}

float valueNoise(vec2 st) {
  vec2 i = floor(st);
  vec2 f = fract(st);
  float a = hash21(i);
  float b = hash21(i + vec2(1.0, 0.0));
  float c = hash21(i + vec2(0.0, 1.0));
  float d = hash21(i + vec2(1.0, 1.0));
  vec2 u = f * f * (3.0 - 2.0 * f);
  float x1 = mix(a, b, u.x);
  float x2 = mix(c, d, u.x);
  return mix(x1, x2, u.y);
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
  vec2 fc = FlutterFragCoord().xy;
  vec2 uv = (fc / uSize) - 0.5;
  uv += 0.5;

  // fit=contain、world 为 0 时 objectBoxSize 就是整块画布：仅剩缩放与旋转。
  // 这里世界坐标与画布同形，scale 之外再没有其它变换。
  vec2 p = uv - 0.5;
  p /= uScale;
  p = rot2(p, 0.0);
  uv = p + 0.5;

  const float firstFrameOffset = 41.5;
  float t = 0.5 * (uTime + firstFrameOffset);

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
