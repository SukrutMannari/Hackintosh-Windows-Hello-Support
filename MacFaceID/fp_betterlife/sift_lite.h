/*
 * sift_lite - dependency-free SIFT detector/descriptor for small 8-bit images.
 *
 * C port of the scalar float path of OpenCV 4.x SIFT with its default settings
 * (modules/features2d/src/sift.simd.hpp and sift.dispatch.cpp).
 * SPDX-License-Identifier: Apache-2.0 (same as OpenCV; see sift_lite.c)
 */
#pragma once

#include <stdint.h>

#define SIFT_LITE_DESC_LEN 128

typedef struct
{
  float   x, y, size, angle, response;
  int     octave;
  uint8_t desc[SIFT_LITE_DESC_LEN];
} SiftLiteKeypoint;

/* Returns the number of keypoints (sorted, duplicates removed) and stores a
 * malloc()ed array in *out, or -1 on bad arguments / out of memory. */
int sift_lite_extract (const uint8_t     *pix,
                       int                width,
                       int                height,
                       SiftLiteKeypoint **out);
