/*
 * Minimal declarations for the few OpenSSL 3 libcrypto functions used by the
 * Betterlife secure channel. libcrypto itself is embedded in (and exported by)
 * libfprint-2.2.dylib, so no OpenSSL installation is needed to build fp_tool.
 */
#pragma once

#include <stddef.h>

typedef struct bignum_st BIGNUM;
typedef struct bignum_ctx BN_CTX;
typedef struct ec_group_st EC_GROUP;
typedef struct ec_point_st EC_POINT;
