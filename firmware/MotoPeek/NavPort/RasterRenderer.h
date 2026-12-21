#pragma once
// 位图地图采样和绘制。由 MotoNav.ino 按依赖顺序包含，仅编译一次。
// v5.7 改成按行分给两个核心画（参数放在全局变量里）
struct { float cx, cy, sc, cs, sn; uint16_t pal[16]; uint16_t *fb; bool pix2; bool extrude; uint16_t wall; int32_t viceGain; int viceRotation; } RM;
#define PIXB 3                                      // v6.1 掌机像素：3×3 个屏幕像素当一个大像素
// v1.5.11 伪 3D 平视：建筑抬升高度随屏幕纵向变化——远处（屏幕上方）矮、近处（车附近）高，
// 形成近大远小的立体楼群观感（类似车机 2.5D 平视导航）。罪恶都市等主题不启用。
// v1.5.13 加大远近差：远处矮、近处高，配合更暗的侧面形成参考图那种俯视倾斜立体楼群。
// v1.5.16 用户要「建筑建模好看点」：进一步抬高纵深（8/44 → 12/60），楼体更高更立体；
// 侧面改为随远近明暗渐变（远处暗、近处亮），比单一暗色更有光照层次。
#define EXTRUDE_FAR 12                              // 屏幕顶部（最远）楼块抬升像素
#define EXTRUDE_NEAR 60                             // 车标附近（最近）楼块抬升像素

void __attribute__((optimize("O3"))) rasterRows(int y0, int y1, int step) {
  uint16_t *fb = RM.fb;
  const uint16_t *pal = RM.pal;
  float cx = RM.cx, cy = RM.cy, sc = RM.sc, cs = RM.cs, sn = RM.sn;
  float inv = 1.0f / sc, kpx = inv / rasMpp;
  int32_t DU = (int32_t)(cs * kpx * 65536.0f), DV = (int32_t)(sn * kpx * 65536.0f);
  const bool extrude = RM.extrude;                    // v1.5.8 伪 2.5D：仅原版主题启用
  uint16_t wall = RM.wall;                            // v1.5.16 逐行按远近更新明暗（见下方 EU/EV 计算处）
  const bool useBack=rasterBackValid && rasterBackHeader.frame==rasterFrame && rasterBackHeader.mm==(uint16_t)lroundf(rasMpp*1000) && !rasterBackHeader.palette && !rasHasPal && !rasterViceValid;
  const int backU=useBack ? (int)lroundf((rasX0-rasterBackHeader.x0)/rasMpp) : 0;
  const int backV=useBack ? (int)lroundf((rasterBackHeader.y0-rasY0)/rasMpp) : 0;
#if MOTONAV_RASTER_SMOOTHING
  const bool smooth=rasterTilesValid && themeIdx>=1 && themeIdx<=3 && !RM.pix2 && !rasHasPal && !rasterViceValid;
  const RasterHeader header=currentRasterHeader();
  const uint8_t *smoothBack=useBack?rasterBackBuf:nullptr;
#endif
  const float R = 212;
  for (int y = y0; y < y1; y += step) {
    float dyc = y + 0.5f - CX;
    if (RM.pix2 && (y % PIXB) && y > y0 && fabsf(dyc) < R - 2) {  // v6.1 掌机像素：每 3 行只算第一行，其余照抄
      int xa = mapCircleRows.left[y], xb = mapCircleRows.right[y];
      memcpy(fb + y * LCD_WIDTH + xa, fb + (y - 1) * LCD_WIDTH + xa, (xb - xa + 1) * 2);
      continue;
    }
    if (fabsf(dyc) >= R) continue;
    int xa = mapCircleRows.left[y], xb = mapCircleRows.right[y];
    if (RM.pix2) xa -= xa % PIXB;                       // 掌机像素：列也按 3 个一组对齐
    float rx = (xa + 0.5f - CX) * inv, ry = (MAP_PY - (y + 0.5f)) * inv;
    float dx = rx * cs + ry * sn, dy = -rx * sn + ry * cs;
    float u = (cx + dx - rasX0) / rasMpp, v = (rasY0 - (cy + dy)) / rasMpp;
    int32_t U = (int32_t)(u * 65536.0f), V = (int32_t)(v * 65536.0f);
    // v1.5.11 伪 3D 平视：抬升量随屏幕纵向线性变化——顶部（远）矮、车标（近）高。
    // 每行只算一次 kUp，逐像素仍是一次整数加法，不增加每像素开销。
    //   uUp = u - H*inv*sn/mpp ; vUp = v + H*inv*cs/mpp
    int32_t EU = 0, EV = 0;
    if (extrude) {
      float t = (y + 0.5f - (CX - 212.0f)) / (MAP_PY - (CX - 212.0f));
      if (t < 0.0f) t = 0.0f; else if (t > 1.0f) t = 1.0f;
      float eh = EXTRUDE_FAR + (EXTRUDE_NEAR - EXTRUDE_FAR) * t;
      float kUp = eh * inv / rasMpp * 65536.0f;
      EU = (int32_t)(-kUp * sn);
      EV = (int32_t)( kUp * cs);
      // v1.5.16 侧面明暗渐变：远处暗(≈31%)、近处亮(≈62%)，楼体有光照层次而不是一片死黑。
      wall = dim565(pal[4], (uint32_t)(10 + 10 * t));
    }
    uint16_t *row = fb+y*LCD_WIDTH;
    int xstep = RM.pix2 ? PIXB : 1;
    if (RM.pix2) { DU *= PIXB; DV *= PIXB; }
    for (int x = xa; x <= xb; x += xstep) {
      int32_t ui = U >> 16, vi = V >> 16;
      uint8_t idx = 0;
      if ((uint32_t)ui < (uint32_t)rasW && (uint32_t)vi < (uint32_t)rasH) {
        uint32_t k = ((uint32_t)((vi >> 4) * rasBW + (ui >> 4)) << 8) | ((vi & 15) << 4) | (ui & 15);
        if (rasterViceValid) {
          idx = (rasterVice[k] >> viceBaseShift) & 3;
        } else {
          uint8_t b = rasterBuf[k >> 1];
          idx = (k & 1) ? (b >> 4) : (b & 15);
        }
      } else if (useBack) {
        rasterRead(rasterBackBuf,rasterBackHeader,ui+backU,vi+backV,idx);
      }
      uint16_t color=pal[idx];
      if (extrude) {
        // 抬升点若是建筑，屋顶画在当前位置；当前点若是建筑而抬升点不是，则是被抬升后留下的墙面。
        int32_t uui = (U + EU) >> 16, vvi = (V + EV) >> 16;
        uint8_t up = 0;
        if ((uint32_t)uui < (uint32_t)rasW && (uint32_t)vvi < (uint32_t)rasH) {
          uint32_t k2 = ((uint32_t)((vvi >> 4) * rasBW + (uui >> 4)) << 8) | ((vvi & 15) << 4) | (uui & 15);
          uint8_t b2 = rasterBuf[k2 >> 1];
          up = (k2 & 1) ? (b2 >> 4) : (b2 & 15);
        } else if (useBack) {
          rasterRead(rasterBackBuf, rasterBackHeader, uui + backU, vvi + backV, up);
        }
        if (up >= 4 && up <= 7) color = pal[up];
        else if (idx >= 4 && idx <= 7) color = wall;
      }
#if MOTONAV_RASTER_SMOOTHING
      if(smooth)color=rasterSmoothColor(rasterBuf,header,rasterTilesValid?rasterTiles:nullptr,
          smoothBack,rasterBackHeader,pal,U,V,color);
#endif
      row[x] = color;
      for (int k = 1; k < xstep && x + k <= xb; k++) row[x + k] = color;
      U += DU; V += DV;
    }
    if (RM.pix2) { DU /= PIXB; DV /= PIXB; }
  }
}

static inline uint16_t vicePatchColor(uint16_t cell, int fx, int fy) {
  uint16_t base = RM.pal[(cell >> 14) & 3];
  uint32_t index = cell & 2047;
  if (index >= vicePatchCount || !vicePatchData) return base;
  const uint16_t *q = vicePatchData + index * 4;
  int tx = max(0, min(256, fx + 128)), ty = max(0, min(256, fy + 128));
  uint32_t r = 0, g = 0, b = 0;
  for (int c = 0; c < 4; c++) {
    int shift = c * 4;
    int a = (q[0] >> shift) & 15, e = (q[1] >> shift) & 15;
    int f = (q[2] >> shift) & 15, d = (q[3] >> shift) & 15;
    int top = a * 256 + (e - a) * tx, bottom = f * 256 + (d - f) * tx;
    uint32_t mass = top * (256 - ty) + bottom * ty;
    uint16_t color = RM.pal[c];
    r += (color >> 11) * mass;
    g += ((color >> 5) & 63) * mass;
    b += (color & 31) * mass;
  }
  // 每个顶点的四材质权重之和固定为 15；双线性权重之和固定为 65536。
  return (uint16_t)((((r + 491520) / 983040) << 11) |
      (((g + 491520) / 983040) << 5) | ((b + 491520) / 983040));
}

static inline bool viceReadColor(int x, int y, int fx, int fy, uint16_t &color) {
  if ((uint32_t)x >= (uint32_t)rasW || (uint32_t)y >= (uint32_t)rasH) return false;
  uint32_t k = ((uint32_t)((y >> 4) * rasBW + (x >> 4)) << 8) | ((y & 15) << 4) | (x & 15);
  uint16_t cell = rasterVice[k];
  int pair = (cell >> 11) & 7;
  color = RM.pal[(cell >> 14) & 3];
  if (pair == 7) { color = vicePatchColor(cell, fx, fy); return true; }
  if (pair == 0) return true;
  int direction = cell & 63, offset = (cell >> 6) & 31;
  int distance = viceNX[direction] * fx + viceNY[direction] * fy + viceOffsets[1][offset];
  int index = 128 + (int)((distance * RM.viceGain) >> 16);
  index = max(0, min(256, index));
  int angle = (direction - RM.viceRotation) & 15;
  if (angle > 8) angle = 16 - angle;
  color = viceEdgePal[pair][viceCoverage[angle][index]];
  return true;
}

static inline uint16_t viceJoinColor(uint16_t color, int x, int y, int qx, int qy) {
  // 仅在格子交界的 1/8 源像素带内过渡；内部轮廓保持原来的清晰度。
  int sx = qx < 32 ? -1 : (qx > 224 ? 1 : 0);
  int sy = qy < 32 ? -1 : (qy > 224 ? 1 : 0);
  int wx = sx < 0 ? (32 - qx) * 4 : (sx > 0 ? (qx - 224) * 4 : 0);
  int wy = sy < 0 ? (32 - qy) * 4 : (sy > 0 ? (qy - 224) * 4 : 0);
  int fx = qx - 128, fy = qy - 128;
  uint16_t bx = color, by = color, diagonal = color;
  if (wx && !viceReadColor(x + sx, y, fx - sx * 256, fy, bx)) wx = 0;
  if (wy && !viceReadColor(x, y + sy, fx, fy - sy * 256, by)) wy = 0;
  if (!wx) return wy ? blendF(color, by, wy) : color;
  if (!wy) return blendF(color, bx, wx);
  if (!viceReadColor(x + sx, y + sy, fx - sx * 256, fy - sy * 256, diagonal)) diagonal = by;
  uint32_t weights[4] = {(uint32_t)((256 - wx) * (256 - wy)),
    (uint32_t)(wx * (256 - wy)), (uint32_t)((256 - wx) * wy), (uint32_t)(wx * wy)};
  uint16_t colors[4] = {color, bx, by, diagonal};
  uint32_t r = 0, g = 0, b = 0;
  for (int i = 0; i < 4; i++) {
    r += (colors[i] >> 11) * weights[i];
    g += ((colors[i] >> 5) & 63) * weights[i];
    b += (colors[i] & 31) * weights[i];
  }
  return (uint16_t)((((r + 32768) >> 16) << 11) |
      (((g + 32768) >> 16) << 5) | ((b + 32768) >> 16));
}

void rasterViceRows(int y0, int y1, int step) {
  uint16_t *fb = RM.fb;
  const uint16_t *pal = RM.pal;
  const uint16_t *cells = rasterVice;
  float inv = 1.0f / RM.sc, kpx = inv / rasMpp;
  int32_t du = (int32_t)(RM.cs * kpx * 65536.0f), dv = (int32_t)(RM.sn * kpx * 65536.0f);
  const int32_t gain = RM.viceGain;
  const int pairShift = rasterViceFine ? 11 : 10;
  const int offsetShift = rasterViceFine ? 6 : 5;
  const int baseShift = viceBaseShift;
  const int32_t *offsets = viceOffsets[rasterViceFine ? 1 : 0];
  const bool fine = rasterViceFine;
  const bool joins = rasterViceVersion == 3;
  const int rotation = RM.viceRotation;
  for (int y = y0; y < y1; y += step) {
    float dyc = y + 0.5f - CX;
    if (fabsf(dyc) >= 212) continue;
    int xa = mapCircleRows.left[y], xb = mapCircleRows.right[y];
    float rx = (xa + 0.5f - CX) * inv, ry = (MAP_PY - (y + 0.5f)) * inv;
    float dx = rx * RM.cs + ry * RM.sn, dy = -rx * RM.sn + ry * RM.cs;
    int32_t u = (int32_t)(((RM.cx + dx - rasX0) / rasMpp) * 65536.0f);
    int32_t v = (int32_t)(((rasY0 - (RM.cy + dy)) / rasMpp) * 65536.0f);
    uint16_t *out = fb + y * LCD_WIDTH;
    for (int x = xa; x <= xb; x++, u += du, v += dv) {
      int ui = u >> 16, vi = v >> 16;
      uint16_t color = pal[0];
      if ((uint32_t)ui < (uint32_t)rasW && (uint32_t)vi < (uint32_t)rasH) {
        uint32_t k = ((uint32_t)((vi >> 4) * rasBW + (ui >> 4)) << 8) | ((vi & 15) << 4) | (ui & 15);
        uint16_t cell = cells[k];
        uint32_t pair = (cell >> pairShift) & 7;
        color = pal[(cell >> baseShift) & 3];
        if (pair > 0 && (pair <= 6 || joins)) {
          int qx = (u >> 8) & 255, qy = (v >> 8) & 255;
          int fx = qx - 128, fy = qy - 128;
          if (pair <= 6) {
            int direction = fine ? (cell & 63) : ((cell & 31) << 1);
            int offset = (cell >> offsetShift) & 31;
            int distance = viceNX[direction] * fx + viceNY[direction] * fy + offsets[offset];
            int index = 128 + (int)((distance * gain) >> 16);
            index = max(0, min(256, index));
            int angle = (direction - rotation) & 15;
            if (angle > 8) angle = 16 - angle;
            color = viceEdgePal[pair][viceCoverage[angle][index]];
          } else {
            color = vicePatchColor(cell, fx, fy);
          }
          if (joins && (qx < 32 || qx > 224 || qy < 32 || qy > 224))
            color = viceJoinColor(color, ui, vi, qx, qy);
        }
      }
      out[x] = color;
    }
  }
}

uint32_t rasMsAcc = 0;                     // v5.7 统计：底图用时
void drawRasterMap(float cx, float cy, float sc, float cs, float sn) {
  unsigned long t0 = millis();
  RM.fb = gfx->getFramebuffer();
  if (rasHasPal) {                                     // v6.1 卫星图：用照片自带的颜色（夜间压暗）
    for (int i = 0; i < 16; i++) RM.pal[i] = (themeIdx != 0 && nightOn) ? blendF(rasPal[i], C_BLACK, 110) : rasPal[i];
  } else {
    for (int i = 0; i < 16; i++) RM.pal[i] = C_BLOCK;
    RM.pal[1] = C_ROADM; RM.pal[2] = C_PARK; RM.pal[3] = C_WATER;
    // v1.5.19 双屏模拟器自查发现：原版 pal[4] 由 C_BLOCK+C_ROADM 混色得到的是中性灰，
    // 抬升算法只搬像素不改色，所以楼群永远是灰白 —— 与用户参考图的蓝灰立体楼不符。
    // 这里直接给原版一套蓝灰屋顶/轮廓（地面、道路、绿地、水面配色不变）；
    // 侧面 RM.wall 由 pal[4] 压暗得到，自动变成深蓝灰，远近明暗渐变照旧。
    // 罪恶都市(1~3) 仍由 GameMapStyle::palette 覆盖，不受影响。
    if (themeIdx == 0) {
      RM.pal[4] = nightOn ? 0x5C16 : 0x7D19;   // 屋顶：蓝灰（夜/日）
      RM.pal[5] = nightOn ? 0x7D3A : 0xA63C;   // 屋顶轮廓：较亮蓝灰
    } else {
      RM.pal[4] = blendF(C_BLOCK,C_ROADM,88);
      RM.pal[5] = blendF(C_BLOCK,C_ROADM,148);
    }
    if (themeIdx >= 1 && themeIdx <= 3) { const auto p=GameMapStyle::palette(themeIdx,nightOn); RM.pal[4]=p.roof; RM.pal[5]=p.outline; }
    RM.pal[6] = RM.pal[4]; RM.pal[7] = RM.pal[5]; // 保留原绿地类别的屋顶
  }
  if (styleIdx() == ST_MINIMAL) {
    for (int i=0;i<16;i++) RM.pal[i]=0x0000;
    RM.pal[1]=0x8410; // independent monochrome road mask; no building/park/water layer
  }
  RM.pix2 = styleIdx() == ST_PIXEL;
  // v1.5.8 伪 2.5D：只在「原版」(themeIdx=0) 的普通矢量底图上启用。
  // 罪恶都市(1)、卫星图、Vice、极简、像素等主题一律保持原样。
  RM.extrude = themeIdx == 0 && !rasHasPal && !rasterViceValid && !RM.pix2 && styleIdx() != ST_MINIMAL;
  RM.wall = dim565(RM.pal[4], 13);                    // v1.5.13 侧面压到约 40% 亮度，楼体高度一眼可辨
  RM.cx = cx; RM.cy = cy; RM.sc = sc; RM.cs = cs; RM.sn = sn;
  if (styleIdx() == 1 && !rasHasPal && rasterViceValid) {
    prepareVicePalette(RM.pal);
    // 按方形像素的面积覆盖率过渡，斜边的支撑范围自然扩展到约 1.414 像素。
    // v1.5.17 轮廓锐化：软化系数 1.5 → 1.2，街区/路网边缘更干净利落，
    // 罪恶都市底图不再是一团糊在一起的色块；仍保持 2D 风格，不做立体楼块。
    RM.viceGain = (int32_t)(sc * rasMpp * (65536.0f / (127.0f * 1.2f)));
    RM.viceRotation = (int)lroundf(atan2f(sn, cs) * (32.0f / PI));
    parallelRows(rasterViceRows, (int)(CX - 213), (int)(CX + 213));
  } else {
    parallelRows(rasterRows, (int)(CX - 213), (int)(CX + 213));
  }
  rasMsAcc += millis() - t0;
}
