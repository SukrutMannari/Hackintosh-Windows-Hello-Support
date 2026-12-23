#pragma once
#include "types.h"
EC_GROUP     *EC_GROUP_new_curve_GFp (const BIGNUM *p, const BIGNUM *a, const BIGNUM *b, BN_CTX *ctx);
void          EC_GROUP_free (EC_GROUP *group);
int           EC_GROUP_set_generator (EC_GROUP *group, const EC_POINT *generator,
                                      const BIGNUM *order, const BIGNUM *cofactor);
const BIGNUM *EC_GROUP_get0_order (const EC_GROUP *group);
EC_POINT     *EC_POINT_new (const EC_GROUP *group);
void          EC_POINT_free (EC_POINT *point);
int           EC_POINT_set_affine_coordinates (const EC_GROUP *group, EC_POINT *p,
                                               const BIGNUM *x, const BIGNUM *y, BN_CTX *ctx);
int           EC_POINT_get_affine_coordinates (const EC_GROUP *group, const EC_POINT *p,
                                               BIGNUM *x, BIGNUM *y, BN_CTX *ctx);
int           EC_POINT_is_on_curve (const EC_GROUP *group, const EC_POINT *point, BN_CTX *ctx);
int           EC_POINT_mul (const EC_GROUP *group, EC_POINT *r, const BIGNUM *n,
                            const EC_POINT *q, const BIGNUM *m, BN_CTX *ctx);
