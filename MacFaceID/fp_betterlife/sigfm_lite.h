/*
 * sigfm_lite - OpenCV-free SIGFM matcher for small fingerprint sensors.
 *
 * Copyright (C) 2022 Matthieu Charette, Natasha England-Elbro, Timur Mangliev
 * C port: Copyright (C) 2026 Hackintosh-Windows-Hello-Support contributors
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */
#pragma once

#include <stddef.h>
#include <stdint.h>

/* One feature: integer position (0..255) and 128-byte SIFT descriptor. */
#define SIGFM_LITE_FEATURE_LEN 130
/* Upper bound accepted for one captured image. */
#define SIGFM_LITE_MAX_FEATURES 512

/* Extracts features from an 8-bit image (max 255x255). Returns the feature count
 * and a malloc()ed buffer of count * SIGFM_LITE_FEATURE_LEN bytes, or -1. */
int sigfm_lite_extract (const uint8_t *pix,
                        int            width,
                        int            height,
                        uint8_t      **features);

/* Geometric-consistency score between an enrolled sample and a fresh scan.
 * 0 means "reject", -1 means malformed input or out of memory. */
int sigfm_lite_score (const uint8_t *enrolled,
                      size_t         enrolled_len,
                      const uint8_t *scan,
                      size_t         scan_len);
