#pragma once
#include "types.h"
BIGNUM       *BN_new (void);
void          BN_free (BIGNUM *a);
void          BN_clear_free (BIGNUM *a);
int           BN_hex2bn (BIGNUM **a, const char *str);
BIGNUM       *BN_bin2bn (const unsigned char *s, int len, BIGNUM *ret);
int           BN_bn2binpad (const BIGNUM *a, unsigned char *to, int tolen);
int           BN_rand_range (BIGNUM *rnd, const BIGNUM *range);
int           BN_is_zero (const BIGNUM *a);
const BIGNUM *BN_value_one (void);
BN_CTX       *BN_CTX_new (void);
void          BN_CTX_free (BN_CTX *c);
