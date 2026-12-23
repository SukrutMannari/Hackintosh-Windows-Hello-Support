/*
 * sigfm_lite - OpenCV-free SIGFM matcher for small fingerprint sensors.
 *
 * Same algorithm and constants as sigfm.cpp (libfprint merge request !418), on
 * top of sift_lite instead of OpenCV.
 *
 * Copyright (C) 2022 Matthieu Charette <matthieu.charette@gmail.com>
 * Copyright (c) 2022 Natasha England-Elbro <natasha@natashaee.me>
 * Copyright (c) 2022 Timur Mangliev <tigrmango@gmail.com>
 * C port: Copyright (C) 2026 Hackintosh-Windows-Hello-Support contributors
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */

#include "sigfm_lite.h"
#include "sift_lite.h"

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define DISTANCE_MATCH 0.75
#define LENGTH_MATCH   0.05
#define ANGLE_MATCH    0.05
#define MIN_MATCH      5

typedef struct
{
  int x1, y1, x2, y2;
} Match;

typedef struct
{
  double c, s;
} Angle;

static int
clamp255 (long v)
{
  return v < 0 ? 0 : v > 255 ? 255 : (int) v;
}

int
sigfm_lite_extract (const uint8_t *pix, int width, int height, uint8_t **features)
{
  SiftLiteKeypoint *kps = NULL;
  uint8_t *buf;
  int n;

  if (!features || width > 255 || height > 255)
    return -1;
  *features = NULL;
  n = sift_lite_extract (pix, width, height, &kps);
  if (n < 0)
    return -1;
  if (n > SIGFM_LITE_MAX_FEATURES)
    n = SIGFM_LITE_MAX_FEATURES;

  buf = malloc ((size_t) (n ? n : 1) * SIGFM_LITE_FEATURE_LEN);
  if (!buf)
    {
      free (kps);
      return -1;
    }
  for (int i = 0; i < n; i++)
    {
      uint8_t *f = buf + (size_t) i * SIGFM_LITE_FEATURE_LEN;
      f[0] = (uint8_t) clamp255 (lrintf (kps[i].x));
      f[1] = (uint8_t) clamp255 (lrintf (kps[i].y));
      memcpy (f + 2, kps[i].desc, SIFT_LITE_DESC_LEN);
    }
  free (kps);
  *features = buf;
  return n;
}

static int
desc_dist2 (const uint8_t *a, const uint8_t *b)
{
  int s = 0;

  for (int i = 0; i < SIFT_LITE_DESC_LEN; i++)
    {
      int d = (int) a[i] - b[i];
      s += d * d;
    }
  return s;
}

/* 1 - min/max <= tol, false for 0/0 and NaN exactly like the C++ original. */
static int
close_ratio (double a, double b, double tol)
{
  double lo = b < a ? b : a, hi = a < b ? b : a;

  return 1 - lo / hi <= tol;
}

int
sigfm_lite_score (const uint8_t *enrolled, size_t enrolled_len,
                  const uint8_t *scan, size_t scan_len)
{
  size_t ne = enrolled_len / SIGFM_LITE_FEATURE_LEN, ns = scan_len / SIGFM_LITE_FEATURE_LEN;
  Match m[256];
  unsigned char row_used[256] = { 0 };
  Angle *ang = NULL;
  int nm = 0, matched = 0, na = 0, count = 0;

  if (!enrolled || !scan ||
      enrolled_len % SIGFM_LITE_FEATURE_LEN || scan_len % SIGFM_LITE_FEATURE_LEN ||
      ne > SIGFM_LITE_MAX_FEATURES || ns > SIGFM_LITE_MAX_FEATURES)
    return -1;
  if (ns < 2)
    return 0;

  /* 1. Lowe ratio test. The original std::set orders matches on p1.y only, so
   *    it keeps one match per enrolled row, sorted by row. */
  for (size_t i = 0; i < ne; i++)
    {
      const uint8_t *e = enrolled + i * SIGFM_LITE_FEATURE_LEN, *best = NULL;
      int d1 = INT_MAX, d2 = INT_MAX;

      for (size_t j = 0; j < ns; j++)
        {
          const uint8_t *f = scan + j * SIGFM_LITE_FEATURE_LEN;
          int d = desc_dist2 (e + 2, f + 2);
          if (d < d1)
            {
              d2 = d1;
              d1 = d;
              best = f;
            }
          else if (d < d2)
            {
              d2 = d;
            }
        }
      if (sqrtf ((float) d1) < DISTANCE_MATCH * sqrtf ((float) d2))
        {
          matched++;
          if (!row_used[e[1]])
            {
              row_used[e[1]] = 1;
              m[e[1]] = (Match) { e[0], e[1], best[0], best[1] };
            }
        }
    }
  if (matched < MIN_MATCH)
    return 0;
  for (int y = 0; y < 256; y++)
    if (row_used[y])
      m[nm++] = m[y];

  /* 2. Pairs of matches whose distance is preserved, with their rotation. */
  ang = malloc (sizeof *ang * ((size_t) nm * nm / 2 + 1));
  if (!ang)
    return -1;
  for (int j = 0; j < nm; j++)
    for (int k = j + 1; k < nm; k++)
      {
        double ax = m[j].x1 - m[k].x1, ay = m[j].y1 - m[k].y1;
        double bx = m[j].x2 - m[k].x2, by = m[j].y2 - m[k].y2;
        double l1 = sqrt (ax * ax + ay * ay), l2 = sqrt (bx * bx + by * by);

        if (close_ratio (l1, l2, LENGTH_MATCH))
          {
            double p = l1 * l2;
            ang[na].c = M_PI / 2 + asin ((ax * bx + ay * by) / p);
            ang[na].s = acos ((ax * by - ay * bx) / p);
            na++;
          }
      }

  /* 3. Count pairs that agree on one common rotation. */
  if (na >= MIN_MATCH)
    for (int j = 0; j < na; j++)
      for (int k = j + 1; k < na; k++)
        if (close_ratio (ang[j].s, ang[k].s, ANGLE_MATCH) &&
            close_ratio (ang[j].c, ang[k].c, ANGLE_MATCH))
          count++;
  free (ang);
  return count;
}
