/*
 * sift_lite - dependency-free SIFT detector/descriptor for small 8-bit images.
 *
 * C port of the scalar float path of OpenCV 4.x SIFT with its default settings
 * (3 layers per octave, contrast 0.04, edge 10, sigma 1.6), so that SIGFM keeps
 * the behaviour its threshold was tuned for without shipping OpenCV.
 *
 * Copyright (c) 2006-2010, Rob Hess <hess@eecs.oregonstate.edu>
 * Copyright (C) 2009, Willow Garage Inc., all rights reserved.
 * Copyright (C) 2020, Intel Corporation, all rights reserved.
 * C port: Copyright (C) 2026 Hackintosh-Windows-Hello-Support contributors
 *
 * SPDX-License-Identifier: Apache-2.0
 *   Licensed under the Apache License, Version 2.0;
 *   see http://www.apache.org/licenses/LICENSE-2.0
 */

#include "sift_lite.h"

#include <float.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define LAYERS          3
#define GAUSS_PER_OCT   (LAYERS + 3)
#define DOG_PER_OCT     (LAYERS + 2)
#define MAX_OCTAVES     10
#define MAX_DIM         1024
#define CONTRAST_THR    0.04f
#define EDGE_THR        10.0f
#define SIGMA           1.6
#define INIT_SIGMA      0.5f
#define IMG_BORDER      5
#define MAX_INTERP      5
#define ORI_BINS        36
#define DESCR_W         4
#define DESCR_BINS      8
#define DEG2RAD         ((float) (3.14159265358979323846 / 180.0))

typedef struct
{
  int    w, h;
  float *d;
} Img;

#define AT(im, r, c) ((im)->d[(size_t) (r) * (im)->w + (c)])

typedef struct
{
  SiftLiteKeypoint *v;
  int               n, cap;
} KpVec;

static int
iround (double v)
{
  return (int) lrint (v);
}

static int
img_alloc (Img *im, int w, int h)
{
  im->w = w;
  im->h = h;
  im->d = malloc (sizeof (float) * (size_t) w * h);
  return im->d ? 0 : -1;
}

static int
reflect101 (int p, int len)
{
  if (len == 1)
    return 0;
  while (p < 0 || p >= len)
    p = p < 0 ? -p : 2 * (len - 1) - p;
  return p;
}

/* Separable Gaussian, BORDER_REFLECT_101, kernel size as cv::GaussianBlur. */
static int
gaussian (const Img *src, Img *dst, double sigma)
{
  int ksize = iround (sigma * 4 * 2 + 1) | 1;
  int rad = ksize / 2;
  float *k = malloc (sizeof (float) * ksize);
  double *kd = malloc (sizeof (double) * ksize);
  float *tmp = malloc (sizeof (float) * (size_t) src->w * src->h);
  double sum = 0;
  int rc = -1;

  if (!k || !kd || !tmp || img_alloc (dst, src->w, src->h) != 0)
    goto out;

  for (int i = 0; i < ksize; i++)
    {
      double x = i - rad;
      kd[i] = exp (-0.5 * x * x / (sigma * sigma));
      sum += kd[i];
    }
  for (int i = 0; i < ksize; i++)
    k[i] = (float) (kd[i] / sum);

  for (int r = 0; r < src->h; r++)
    for (int c = 0; c < src->w; c++)
      {
        float s = k[rad] * AT (src, r, c);
        for (int i = 1; i <= rad; i++)
          s += k[rad + i] * (AT (src, r, reflect101 (c - i, src->w)) +
                             AT (src, r, reflect101 (c + i, src->w)));
        tmp[(size_t) r * src->w + c] = s;
      }
  for (int r = 0; r < src->h; r++)
    for (int c = 0; c < src->w; c++)
      {
        float s = k[rad] * tmp[(size_t) r * src->w + c];
        for (int i = 1; i <= rad; i++)
          s += k[rad + i] * (tmp[(size_t) reflect101 (r - i, src->h) * src->w + c] +
                             tmp[(size_t) reflect101 (r + i, src->h) * src->w + c]);
        AT (dst, r, c) = s;
      }
  rc = 0;

out:
  free (k);
  free (kd);
  free (tmp);
  return rc;
}

/* 2x bilinear upscale with half-pixel centres (cv::resize INTER_LINEAR). */
static int
upscale2 (const uint8_t *pix, int w, int h, Img *dst)
{
  if (img_alloc (dst, w * 2, h * 2) != 0)
    return -1;
  for (int r = 0; r < dst->h; r++)
    {
      float fy = (r + 0.5f) * 0.5f - 0.5f;
      int y0 = (int) floorf (fy);
      float ay = fy - y0;
      int ya = y0 < 0 ? 0 : y0, yb = y0 + 1 >= h ? h - 1 : y0 + 1;

      for (int c = 0; c < dst->w; c++)
        {
          float fx = (c + 0.5f) * 0.5f - 0.5f;
          int x0 = (int) floorf (fx);
          float ax = fx - x0;
          int xa = x0 < 0 ? 0 : x0, xb = x0 + 1 >= w ? w - 1 : x0 + 1;
          float t = pix[ya * w + xa] * (1 - ax) + pix[ya * w + xb] * ax;
          float b = pix[yb * w + xa] * (1 - ax) + pix[yb * w + xb] * ax;
          AT (dst, r, c) = t * (1 - ay) + b * ay;
        }
    }
  return 0;
}

/* cv::fastAtan2 in degrees (same polynomial, so bins agree with OpenCV). */
static float
fast_atan2 (float y, float x)
{
  const float p1 = 0.9997878412794807f * (float) (180 / 3.14159265358979323846);
  const float p3 = -0.3258083974640975f * (float) (180 / 3.14159265358979323846);
  const float p5 = 0.1555786518463281f * (float) (180 / 3.14159265358979323846);
  const float p7 = -0.04432655554792128f * (float) (180 / 3.14159265358979323846);
  float ax = fabsf (x), ay = fabsf (y), a, c, c2;

  if (ax >= ay)
    {
      c = ay / (ax + (float) DBL_EPSILON);
      c2 = c * c;
      a = (((p7 * c2 + p5) * c2 + p3) * c2 + p1) * c;
    }
  else
    {
      c = ax / (ay + (float) DBL_EPSILON);
      c2 = c * c;
      a = 90.f - (((p7 * c2 + p5) * c2 + p3) * c2 + p1) * c;
    }
  if (x < 0)
    a = 180.f - a;
  if (y < 0)
    a = 360.f - a;
  return a;
}

static float
orientation_hist (const Img *img, int px, int py, int radius, float sigma, float *hist)
{
  float raw[ORI_BINS + 4] = { 0 }, *t = raw + 2, scale = -1.f / (2.f * sigma * sigma), maxval;

  for (int i = -radius; i <= radius; i++)
    {
      int y = py + i;
      if (y <= 0 || y >= img->h - 1)
        continue;
      for (int j = -radius; j <= radius; j++)
        {
          int x = px + j, bin;
          float dx, dy;
          if (x <= 0 || x >= img->w - 1)
            continue;
          dx = AT (img, y, x + 1) - AT (img, y, x - 1);
          dy = AT (img, y - 1, x) - AT (img, y + 1, x);
          bin = iround ((ORI_BINS / 360.f) * fast_atan2 (dy, dx));
          if (bin >= ORI_BINS)
            bin -= ORI_BINS;
          if (bin < 0)
            bin += ORI_BINS;
          t[bin] += expf ((i * i + j * j) * scale) * sqrtf (dx * dx + dy * dy);
        }
    }

  t[-1] = t[ORI_BINS - 1];
  t[-2] = t[ORI_BINS - 2];
  t[ORI_BINS] = t[0];
  t[ORI_BINS + 1] = t[1];
  for (int i = 0; i < ORI_BINS; i++)
    hist[i] = (t[i - 2] + t[i + 2]) * (1.f / 16.f) +
              (t[i - 1] + t[i + 1]) * (4.f / 16.f) + t[i] * (6.f / 16.f);

  maxval = hist[0];
  for (int i = 1; i < ORI_BINS; i++)
    if (hist[i] > maxval)
      maxval = hist[i];
  return maxval;
}

/* Solve the symmetric 3x3 system H x = b with partial pivoting. */
static int
solve3 (float a[3][3], float b[3], float x[3])
{
  for (int i = 0; i < 3; i++)
    {
      int p = i;
      for (int j = i + 1; j < 3; j++)
        if (fabsf (a[j][i]) > fabsf (a[p][i]))
          p = j;
      if (fabsf (a[p][i]) < FLT_EPSILON)
        return -1;
      if (p != i)
        {
          float tb = b[i];
          b[i] = b[p];
          b[p] = tb;
          for (int k = 0; k < 3; k++)
            {
              float t = a[i][k];
              a[i][k] = a[p][k];
              a[p][k] = t;
            }
        }
      for (int j = i + 1; j < 3; j++)
        {
          float f = a[j][i] / a[i][i];
          for (int k = i; k < 3; k++)
            a[j][k] -= f * a[i][k];
          b[j] -= f * b[i];
        }
    }
  for (int i = 2; i >= 0; i--)
    {
      float s = b[i];
      for (int k = i + 1; k < 3; k++)
        s -= a[i][k] * x[k];
      x[i] = s / a[i][i];
    }
  return 0;
}

static int
adjust_extremum (const Img *dog, SiftLiteKeypoint *kp, int oct, int *layer, int *r, int *c)
{
  const float is = 1.f / 255.f, ds = is * 0.5f, ss = is, cs = is * 0.25f;
  const Img *img, *prev, *next;
  float xi = 0, xr = 0, xc = 0, contr, t, dx, dy, dz, v2, dxx, dyy, dxy, tr, det;
  int i;

  for (i = 0; i < MAX_INTERP; i++)
    {
      float H[3][3], b[3], X[3] = { 0, 0, 0 };
      float dss, dxs, dys;

      img = &dog[oct * DOG_PER_OCT + *layer];
      prev = img - 1;
      next = img + 1;

      b[0] = (AT (img, *r, *c + 1) - AT (img, *r, *c - 1)) * ds;
      b[1] = (AT (img, *r + 1, *c) - AT (img, *r - 1, *c)) * ds;
      b[2] = (AT (next, *r, *c) - AT (prev, *r, *c)) * ds;

      v2 = AT (img, *r, *c) * 2;
      dxx = (AT (img, *r, *c + 1) + AT (img, *r, *c - 1) - v2) * ss;
      dyy = (AT (img, *r + 1, *c) + AT (img, *r - 1, *c) - v2) * ss;
      dss = (AT (next, *r, *c) + AT (prev, *r, *c) - v2) * ss;
      dxy = (AT (img, *r + 1, *c + 1) - AT (img, *r + 1, *c - 1) -
             AT (img, *r - 1, *c + 1) + AT (img, *r - 1, *c - 1)) * cs;
      dxs = (AT (next, *r, *c + 1) - AT (next, *r, *c - 1) -
             AT (prev, *r, *c + 1) + AT (prev, *r, *c - 1)) * cs;
      dys = (AT (next, *r + 1, *c) - AT (next, *r - 1, *c) -
             AT (prev, *r + 1, *c) + AT (prev, *r - 1, *c)) * cs;

      H[0][0] = dxx; H[0][1] = dxy; H[0][2] = dxs;
      H[1][0] = dxy; H[1][1] = dyy; H[1][2] = dys;
      H[2][0] = dxs; H[2][1] = dys; H[2][2] = dss;
      if (solve3 (H, b, X) != 0)
        X[0] = X[1] = X[2] = 0;

      xi = -X[2];
      xr = -X[1];
      xc = -X[0];
      if (fabsf (xi) < 0.5f && fabsf (xr) < 0.5f && fabsf (xc) < 0.5f)
        break;
      if (!(fabsf (xi) <= (float) (INT_MAX / 3)) ||
          !(fabsf (xr) <= (float) (INT_MAX / 3)) ||
          !(fabsf (xc) <= (float) (INT_MAX / 3)))
        return 0;

      *c += iround (xc);
      *r += iround (xr);
      *layer += iround (xi);
      if (*layer < 1 || *layer > LAYERS ||
          *c < IMG_BORDER || *c >= img->w - IMG_BORDER ||
          *r < IMG_BORDER || *r >= img->h - IMG_BORDER)
        return 0;
    }
  if (i >= MAX_INTERP)
    return 0;

  img = &dog[oct * DOG_PER_OCT + *layer];
  prev = img - 1;
  next = img + 1;
  dx = (AT (img, *r, *c + 1) - AT (img, *r, *c - 1)) * ds;
  dy = (AT (img, *r + 1, *c) - AT (img, *r - 1, *c)) * ds;
  dz = (AT (next, *r, *c) - AT (prev, *r, *c)) * ds;
  t = dx * xc + dy * xr + dz * xi;
  contr = AT (img, *r, *c) * is + t * 0.5f;
  if (fabsf (contr) * LAYERS < CONTRAST_THR)
    return 0;

  v2 = AT (img, *r, *c) * 2.f;
  dxx = (AT (img, *r, *c + 1) + AT (img, *r, *c - 1) - v2) * ss;
  dyy = (AT (img, *r + 1, *c) + AT (img, *r - 1, *c) - v2) * ss;
  dxy = (AT (img, *r + 1, *c + 1) - AT (img, *r + 1, *c - 1) -
         AT (img, *r - 1, *c + 1) + AT (img, *r - 1, *c - 1)) * cs;
  tr = dxx + dyy;
  det = dxx * dyy - dxy * dxy;
  if (det <= 0 || tr * tr * EDGE_THR >= (EDGE_THR + 1) * (EDGE_THR + 1) * det)
    return 0;

  kp->x = (*c + xc) * (1 << oct);
  kp->y = (*r + xr) * (1 << oct);
  kp->octave = oct + (*layer << 8) + (iround ((xi + 0.5) * 255) << 16);
  kp->size = (float) SIGMA * powf (2.f, (*layer + xi) / LAYERS) * (1 << oct) * 2;
  kp->response = fabsf (contr);
  return 1;
}

static int
is_extremum (const Img *img, int r, int c)
{
  float val = AT (img, r, c);

  for (int l = -1; l <= 1; l++)
    for (int y = -1; y <= 1; y++)
      for (int x = -1; x <= 1; x++)
        {
          float o = AT (img + l, r + y, c + x);
          if (val > 0 ? o > val : o < val)
            return 0;
        }
  return 1;
}

static int
push (KpVec *v, const SiftLiteKeypoint *kp)
{
  if (v->n == v->cap)
    {
      int cap = v->cap ? v->cap * 2 : 128;
      SiftLiteKeypoint *n = realloc (v->v, sizeof *n * (size_t) cap);
      if (!n)
        return -1;
      v->v = n;
      v->cap = cap;
    }
  v->v[v->n++] = *kp;
  return 0;
}

static void
descriptor (const Img *img, float ptx, float pty, float ori, float scl, uint8_t *dst)
{
  enum { D = DESCR_W, N = DESCR_BINS };
  float hist[(D + 2) * (D + 2) * (N + 2)] = { 0 }, raw[D * D * N];
  int px = iround (ptx), py = iround (pty);
  float cos_t = cosf (ori * DEG2RAD), sin_t = sinf (ori * DEG2RAD);
  float width = 3.f * scl, nrm2 = 0, thr;
  int radius = iround (width * 1.4142135623730951f * (D + 1) * 0.5f);
  int diag = (int) sqrt ((double) img->w * img->w + (double) img->h * img->h);

  if (radius > diag)
    radius = diag;
  cos_t /= width;
  sin_t /= width;

  for (int i = -radius; i <= radius; i++)
    for (int j = -radius; j <= radius; j++)
      {
        float c_rot = j * cos_t - i * sin_t, r_rot = j * sin_t + i * cos_t;
        float rbin = r_rot + D / 2 - 0.5f, cbin = c_rot + D / 2 - 0.5f, obin, mag;
        float dx, dy, r1, rc11, rc10, rc01, rc00;
        int r = py + i, c = px + j, r0, c0, o0;
        float *h;

        if (!(rbin > -1 && rbin < D && cbin > -1 && cbin < D &&
              r > 0 && r < img->h - 1 && c > 0 && c < img->w - 1))
          continue;

        dx = AT (img, r, c + 1) - AT (img, r, c - 1);
        dy = AT (img, r - 1, c) - AT (img, r + 1, c);
        obin = (fast_atan2 (dy, dx) - ori) * (N / 360.f);
        mag = sqrtf (dx * dx + dy * dy) *
              expf ((c_rot * c_rot + r_rot * r_rot) * (-1.f / (D * D * 0.5f)));

        r0 = (int) floorf (rbin);
        c0 = (int) floorf (cbin);
        o0 = (int) floorf (obin);
        rbin -= r0;
        cbin -= c0;
        obin -= o0;
        if (o0 < 0)
          o0 += N;
        if (o0 >= N)
          o0 -= N;

        r1 = mag * rbin;
        rc11 = r1 * cbin;
        rc10 = r1 - rc11;
        rc01 = (mag - r1) * cbin;
        rc00 = (mag - r1) - rc01;
        h = hist + ((r0 + 1) * (D + 2) + c0 + 1) * (N + 2) + o0;
        h[0] += rc00 - rc00 * obin;
        h[1] += rc00 * obin;
        h[N + 2] += rc01 - rc01 * obin;
        h[N + 3] += rc01 * obin;
        h[(D + 2) * (N + 2)] += rc10 - rc10 * obin;
        h[(D + 2) * (N + 2) + 1] += rc10 * obin;
        h[(D + 3) * (N + 2)] += rc11 - rc11 * obin;
        h[(D + 3) * (N + 2) + 1] += rc11 * obin;
      }

  for (int i = 0; i < D; i++)
    for (int j = 0; j < D; j++)
      {
        float *h = hist + ((i + 1) * (D + 2) + (j + 1)) * (N + 2);
        h[0] += h[N];
        h[1] += h[N + 1];
        for (int k = 0; k < N; k++)
          raw[(i * D + j) * N + k] = h[k];
      }

  for (int k = 0; k < D * D * N; k++)
    nrm2 += raw[k] * raw[k];
  thr = sqrtf (nrm2) * 0.2f;
  nrm2 = 0;
  for (int k = 0; k < D * D * N; k++)
    {
      if (raw[k] > thr)
        raw[k] = thr;
      nrm2 += raw[k] * raw[k];
    }
  nrm2 = 512.f / fmaxf (sqrtf (nrm2), FLT_EPSILON);
  for (int k = 0; k < D * D * N; k++)
    {
      int v = iround (raw[k] * nrm2);
      dst[k] = (uint8_t) (v < 0 ? 0 : v > 255 ? 255 : v);
    }
}

/* cv::KeyPointsFilter::removeDuplicatedSorted ordering. */
static int
kp_cmp (const void *pa, const void *pb)
{
  const SiftLiteKeypoint *a = pa, *b = pb;

  if (a->x != b->x)
    return a->x < b->x ? -1 : 1;
  if (a->y != b->y)
    return a->y < b->y ? -1 : 1;
  if (a->size != b->size)
    return a->size > b->size ? -1 : 1;
  if (a->angle != b->angle)
    return a->angle < b->angle ? -1 : 1;
  if (a->response != b->response)
    return a->response > b->response ? -1 : 1;
  if (a->octave != b->octave)
    return a->octave > b->octave ? -1 : 1;
  return 0;
}

static int
find_keypoints (const Img *gauss, const Img *dog, int noct, KpVec *kps)
{
  const int threshold = (int) floor (0.5 * 0.04 / LAYERS * 255);

  for (int o = 0; o < noct; o++)
    for (int i = 1; i <= LAYERS; i++)
      {
        const Img *img = &dog[o * DOG_PER_OCT + i];

        for (int r = IMG_BORDER; r < img->h - IMG_BORDER; r++)
          for (int c = IMG_BORDER; c < img->w - IMG_BORDER; c++)
            {
              SiftLiteKeypoint kp;
              int r1 = r, c1 = c, layer = i;
              float hist[ORI_BINS], scl, omax, thr;

              if (fabsf (AT (img, r, c)) <= threshold || !is_extremum (img, r, c))
                continue;
              memset (&kp, 0, sizeof kp);
              if (!adjust_extremum (dog, &kp, o, &layer, &r1, &c1))
                continue;

              scl = kp.size * 0.5f / (1 << o);
              omax = orientation_hist (&gauss[o * GAUSS_PER_OCT + layer], c1, r1,
                                       iround (4.5f * scl), 1.5f * scl, hist);
              thr = omax * 0.8f;
              for (int j = 0; j < ORI_BINS; j++)
                {
                  float lv = hist[j > 0 ? j - 1 : ORI_BINS - 1];
                  float rv = hist[j < ORI_BINS - 1 ? j + 1 : 0];
                  float bin;

                  if (!(hist[j] > lv && hist[j] > rv && hist[j] >= thr))
                    continue;
                  bin = j + 0.5f * (lv - rv) / (lv - 2 * hist[j] + rv);
                  bin = bin < 0 ? ORI_BINS + bin : bin >= ORI_BINS ? bin - ORI_BINS : bin;
                  kp.angle = 360.f - (360.f / ORI_BINS) * bin;
                  if (fabsf (kp.angle - 360.f) < FLT_EPSILON)
                    kp.angle = 0.f;
                  if (push (kps, &kp) != 0)
                    return -1;
                }
            }
      }
  return 0;
}

int
sift_lite_extract (const uint8_t *pix, int width, int height, SiftLiteKeypoint **out)
{
  Img gauss[MAX_OCTAVES * GAUSS_PER_OCT], dog[MAX_OCTAVES * DOG_PER_OCT], dbl = { 0, 0, NULL };
  KpVec kps = { NULL, 0, 0 };
  double sig[GAUSS_PER_OCT], k = pow (2, 1. / LAYERS);
  int noct, mindim, rc = -1, n = 0;

  if (!pix || !out || width < 16 || height < 16 || width > MAX_DIM || height > MAX_DIM)
    return -1;
  *out = NULL;
  memset (gauss, 0, sizeof gauss);
  memset (dog, 0, sizeof dog);

  if (upscale2 (pix, width, height, &dbl) != 0 ||
      gaussian (&dbl, &gauss[0],
                sqrtf (fmaxf ((float) SIGMA * (float) SIGMA - INIT_SIGMA * INIT_SIGMA * 4, 0.01f))) != 0)
    goto out;

  mindim = dbl.w < dbl.h ? dbl.w : dbl.h;
  noct = iround (log ((double) mindim) / log (2.) - 2) + 1;
  if (noct > MAX_OCTAVES)
    noct = MAX_OCTAVES;

  for (int i = 1; i < GAUSS_PER_OCT; i++)
    {
      double prev = pow (k, i - 1) * SIGMA, total = prev * k;
      sig[i] = sqrt (total * total - prev * prev);
    }
  for (int o = 0; o < noct; o++)
    {
      Img *g = &gauss[o * GAUSS_PER_OCT];

      if (o > 0)
        {
          const Img *src = &gauss[(o - 1) * GAUSS_PER_OCT + LAYERS];
          if (img_alloc (g, src->w / 2, src->h / 2) != 0)
            goto out;
          for (int r = 0; r < g->h; r++)
            for (int c = 0; c < g->w; c++)
              {
                int sr = (int) floor (r * ((double) src->h / g->h));
                int sc = (int) floor (c * ((double) src->w / g->w));
                AT (g, r, c) = AT (src, sr < src->h ? sr : src->h - 1, sc < src->w ? sc : src->w - 1);
              }
        }
      for (int i = 1; i < GAUSS_PER_OCT; i++)
        if (gaussian (&g[i - 1], &g[i], sig[i]) != 0)
          goto out;
      for (int i = 0; i < DOG_PER_OCT; i++)
        {
          Img *d = &dog[o * DOG_PER_OCT + i];
          if (img_alloc (d, g->w, g->h) != 0)
            goto out;
          for (int p = 0; p < g->w * g->h; p++)
            d->d[p] = g[i + 1].d[p] - g[i].d[p];
        }
    }

  if (find_keypoints (gauss, dog, noct, &kps) != 0)
    goto out;

  if (kps.n > 0)
    {
      qsort (kps.v, kps.n, sizeof *kps.v, kp_cmp);
      n = 1;
      for (int i = 1; i < kps.n; i++)
        {
          const SiftLiteKeypoint *a = &kps.v[n - 1], *b = &kps.v[i];
          if (a->x != b->x || a->y != b->y || a->size != b->size || a->angle != b->angle)
            kps.v[n++] = *b;
        }
    }

  for (int i = 0; i < n; i++)
    {
      SiftLiteKeypoint *kp = &kps.v[i];
      int o = kp->octave & 255, layer = (kp->octave >> 8) & 255;
      float angle = 360.f - kp->angle, scale = 1.f / (1 << o);

      if (fabsf (angle - 360.f) < FLT_EPSILON)
        angle = 0.f;
      descriptor (&gauss[o * GAUSS_PER_OCT + layer], kp->x * scale, kp->y * scale,
                  angle, kp->size * scale * 0.5f, kp->desc);
      /* first octave is the 2x upscaled image: report original coordinates */
      kp->x *= 0.5f;
      kp->y *= 0.5f;
      kp->size *= 0.5f;
      kp->octave = (kp->octave & ~255) | ((o - 1) & 255);
    }
  *out = kps.v;
  kps.v = NULL;
  rc = n;

out:
  free (kps.v);
  free (dbl.d);
  for (int i = 0; i < MAX_OCTAVES * GAUSS_PER_OCT; i++)
    free (gauss[i].d);
  for (int i = 0; i < MAX_OCTAVES * DOG_PER_OCT; i++)
    free (dog[i].d);
  return rc;
}
