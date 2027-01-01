/* pngeq A B [alpha]: exit 0 if both PNGs decode to identical RGBA16 pixels. Deliberately independent of
   bpng: system zlib plus a plain reference unfilter. With "alpha", colour under zero alpha is ignored. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
typedef struct { uint32_t w, h; uint16_t *p; } Img;
static uint32_t be(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static void die(const char *f, const char *m) { printf("%s: %s\n", f, m); exit(3); }
static Img load(const char *f) {
  FILE *fp = fopen(f, "rb"); if (!fp) die(f, "open");
  fseek(fp, 0, SEEK_END); long n = ftell(fp); rewind(fp); uint8_t *d = malloc(n); if (fread(d, 1, n, fp) != (size_t)n) die(f, "read"); fclose(fp);
  if (n < 45 || memcmp(d, "\x89PNG\r\n\x1a\n", 8)) die(f, "signature");
  uint8_t pal[256][4]; int npal = 0, ntr = 0, iend = 0; memset(pal, 255, sizeof pal); uint16_t key[3]; int haskey = 0;
  uint8_t *z = malloc(n); size_t zn = 0; uint32_t w = 0, h = 0; int bd = 0, ct = 0, il = 0;
  for (long i = 8; i + 12 <= n;) {
    uint32_t l = be(d + i); if (l > n - i - 12) die(f, "chunk length"); const uint8_t *t = d + i + 4, *b = t + 4;
    if (crc32(0, t, l + 4) != be(b + l)) die(f, "crc");
    if (!memcmp(t, "IHDR", 4)) w = be(b), h = be(b + 4), bd = b[8], ct = b[9], il = b[12];
    else if (!memcmp(t, "PLTE", 4)) { npal = l / 3; for (int k = 0; k < npal; k++) memcpy(pal[k], b + 3 * k, 3); }
    else if (!memcmp(t, "tRNS", 4)) { if (ct == 3) for (ntr = 0; ntr < (int)l; ntr++) pal[ntr][3] = b[ntr]; else { haskey = 1; for (int k = 0; k < (int)l / 2; k++) key[k] = b[2 * k] << 8 | b[2 * k + 1]; } }
    else if (!memcmp(t, "IDAT", 4)) memcpy(z + zn, b, l), zn += l;
    else if (!memcmp(t, "IEND", 4)) iend = 1;
    i += l + 12;
  }
  if (!iend) die(f, "no IEND");
  int ch = ct == 2 ? 3 : ct == 6 ? 4 : ct == 4 ? 2 : 1, bits = ch * bd, bpp = bits < 8 ? 1 : bits / 8;
  static const int X0[] = {0,4,0,2,0,1,0}, Y0[] = {0,0,4,0,2,0,1}, DX[] = {8,8,4,4,2,2,1}, DY[] = {8,8,8,4,4,2,2};
  size_t tot = 0; for (int p = 0; p < (il ? 7 : 1); p++) { size_t pw = il ? (w + DX[p] - 1 - X0[p]) / DX[p] : w, ph = il ? (h + DY[p] - 1 - Y0[p]) / DY[p] : h; if (pw) tot += ph * (1 + (pw * bits + 7) / 8); }
  uint8_t *r = malloc(tot + 1); uLongf out = tot + 1; if (uncompress(r, &out, z, zn) != Z_OK || out != tot) die(f, "zlib");
  Img im = {w, h, malloc((size_t)w * h * 8)}; uint8_t *s = r;
  for (int p = 0; p < (il ? 7 : 1); p++) {
    size_t pw = il ? (w + DX[p] - 1 - X0[p]) / DX[p] : w, ph = il ? (h + DY[p] - 1 - Y0[p]) / DY[p] : h; if (!pw) continue;
    size_t rb = (pw * bits + 7) / 8; uint8_t *up = calloc(rb, 1), *u0 = up;
    for (size_t y = 0; y < ph; y++, s += rb) {
      int ft = *s++; if (ft > 4) die(f, "filter");
      for (size_t x = 0; x < rb; x++) {
        int a = x >= (size_t)bpp ? s[x - bpp] : 0, b = up[x], c = x >= (size_t)bpp ? up[x - bpp] : 0, v = 0;
        if (ft == 1) v = a; else if (ft == 2) v = b; else if (ft == 3) v = (a + b) / 2;
        else if (ft == 4) { int q = a + b - c, pa = abs(q - a), pb = abs(q - b), pc = abs(q - c); v = pa <= pb && pa <= pc ? a : pb <= pc ? b : c; }
        s[x] += v;
      }
      up = s;
      for (size_t x = 0; x < pw; x++) {
        uint32_t v[4]; for (int c = 0; c < ch; c++) { size_t k = x * ch + c; v[c] = bd == 16 ? s[2 * k] << 8 | s[2 * k + 1] : bd == 8 ? s[k] : (s[k * bd / 8] >> (8 - bd - k * bd % 8)) & ((1 << bd) - 1); }
        uint16_t *o = im.p + 4 * ((il ? Y0[p] + y * DY[p] : y) * w + (il ? X0[p] + x * DX[p] : x)); uint32_t m = 65535 / ((1u << bd) - 1);
        if (ct == 3) { if ((int)v[0] >= npal) die(f, "palette index"); for (int c = 0; c < 4; c++) o[c] = pal[v[0]][c] * 257; }
        else { o[3] = 65535; if (ch < 3) { o[0] = o[1] = o[2] = v[0] * m; if (ch == 2) o[3] = v[1] * m; if (haskey && v[0] == key[0]) o[3] = 0; }
               else { for (int c = 0; c < ch; c++) o[c] = v[c] * m; if (haskey && v[0] == key[0] && v[1] == key[1] && v[2] == key[2]) o[3] = 0; } }
      }
    }
    free(u0);
  }
  free(d); free(z); free(r); return im;
}
int main(int c, char **v) {
  Img a = load(v[1]), b = load(v[2]); if (a.w != b.w || a.h != b.h) { puts("size differs"); return 2; }
  size_t n = 0, N = (size_t)a.w * a.h; for (size_t i = 0; i < N; i++) if (memcmp(a.p + 4 * i, b.p + 4 * i, 8) && !(c > 3 && !a.p[4 * i + 3] && !b.p[4 * i + 3])) n++;
  if (n) printf("%zu pixels differ\n", n); return n ? 1 : 0;
}
