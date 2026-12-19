#version 460 core
// 「粒子专辑」：把当前专辑封面采样成满屏点阵粒子。
//
// 每个网格格点按封面亮度决定半径、按封面颜色着色；整片网格做低频流动起伏，
// 入场时按径向距离 + hash 错峰从中心向外聚拢（uReveal 0→1，切歌/首次进入触发）。
// 频谱暂由 Dart 侧的时间包络模拟（uEnergy），后续接 PCM FFT 时直接替换这个
// uniform 的取值即可，着色器不用改。
#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
uniform float uTime;
uniform float uEnergy;
uniform float uReveal;
uniform float uSeed;
uniform sampler2D uCover;

out vec4 fragColor;

float hash21(vec2 p) {
  vec3 p3 = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
  p3 += dot(p3, p3.yzx + 33.33);
  return fract((p3.x + p3.y) * p3.z);
}

void main() {
  vec2 res = max(uSize, vec2(1.0));
  vec2 frag = FlutterFragCoord().xy;
  vec2 uv = frag / res;

  // 粒子画布：以屏幕短边为边的正方形，整幅画面都是封面粒子。
  float side = min(res.x, res.y) * 1.16;
  vec2 center = vec2(res.x * 0.5, res.y * 0.46);
  vec2 c = (frag - center) / side + 0.5;

  // 底：暗化后大尺度拉伸的封面色彩，只提供氛围。
  vec3 amb = texture(uCover, clamp((uv - 0.5) * 0.55 + 0.5, 0.0, 1.0)).rgb;
  vec3 bg = vec3(0.024, 0.024, 0.034) + amb * 0.115;

  // 整片网格的缓慢起伏；能量（节拍）越高起伏越明显。
  float amp = 0.009 * (1.0 + 0.7 * uEnergy);
  vec2 q = c;
  q.x += sin(c.y * 6.5 + uTime * 0.52 + uSeed) * amp;
  q.y += cos(c.x * 5.5 - uTime * 0.41 + uSeed * 1.7) * amp * 1.15;

  const float COLS = 100.0;
  vec2 g = q * COLS;
  vec2 cell = floor(g);
  vec2 f = fract(g) - 0.5;
  vec2 cellUV = (cell + 0.5) / COLS;

  vec3 col = texture(uCover, clamp(cellUV, 0.001, 0.999)).rgb;
  float lum = dot(col, vec3(0.2126, 0.7152, 0.0722));

  float h1 = hash21(cell + uSeed);
  float h2 = hash21(cell * 1.71 + 17.0 + uSeed * 0.5);

  // 入场：离中心越远出现越晚（再带一点 hash 错峰），从四周向格位聚拢。
  float radial = length(cellUV - 0.5) * 1.35;
  float stag = clamp(radial + h1 * 0.35, 0.0, 1.0);
  float appear = smoothstep(stag * 0.66, stag * 0.66 + 0.30, uReveal);
  vec2 dir = normalize(vec2(h2 - 0.5 + 1e-4, h1 - 0.5 + 1e-4));
  vec2 scatter = dir * (1.0 - appear) * (0.18 + h2 * 0.42);

  // 每颗粒子的呼吸缩放（相位错开）。
  float breathe = 0.86 + 0.14 * sin(uTime * (0.8 + h1 * 1.5) + h2 * 6.2831);
  float radius = mix(0.055, 0.43, pow(lum, 0.82));
  radius *= breathe * (0.94 + 0.14 * uEnergy * (0.4 + h2));

  // 正方形之外不加粒子（避免画面边角硬切）。
  float edge = min(min(c.x, 1.0 - c.x), min(c.y, 1.0 - c.y));
  radius *= smoothstep(0.0, 0.07, edge);
  // 底部再压一截，给控制行留出干净底色。
  radius *= 1.0 - 0.55 * smoothstep(0.62, 1.0, uv.y);

  float dist = length(f - scatter);
  float aa = max(0.05, 1.1 / (side / COLS));
  float mask = 1.0 - smoothstep(radius - aa, radius + aa, dist);

  vec3 dotCol = col * 1.12 + vec3(0.03 + 0.10 * lum);
  // 粒子中心一点高光，有体积感。
  dotCol += vec3(0.10 + 0.12 * lum) * (1.0 - smoothstep(0.0, radius * 0.85, dist));

  float weight = mask * appear * (0.20 + 0.80 * lum);
  vec3 outCol = mix(bg, dotCol, weight);

  // 亮粒子周围一点柔光。
  float halo = 1.0 - smoothstep(radius, radius + aa * 7.0, dist);
  outCol += col * halo * 0.07 * lum * appear * smoothstep(0.0, 0.07, edge);

  // 暗角：四边压暗，把画面收在中间。
  vec2 v = (uv - 0.5) * vec2(res.x / res.y, 1.0);
  float vig = smoothstep(0.42, 1.02, length(v));
  outCol *= 1.0 - vig * 0.50;

  fragColor = vec4(max(outCol, vec3(0.0)), 1.0);
}
