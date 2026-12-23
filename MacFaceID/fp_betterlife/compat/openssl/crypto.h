#pragma once
#include "types.h"
void OPENSSL_cleanse (void *ptr, size_t len);
int  CRYPTO_memcmp (const void *a, const void *b, size_t len);
