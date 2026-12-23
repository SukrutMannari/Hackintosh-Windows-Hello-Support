/*
 * Out-of-tree libfprint drivers linked into fp_tool.
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */
#pragma once

#include <libfprint-2/fprint.h>

/* fp_context_enumerate() plus the drivers built into fp_tool. Their devices are
 * added to fp_context_get_devices(), so callers need no special case. */
void     glance_fp_enumerate (FpContext *ctx);

/* TRUE if the device only delivers images and is matched by its own driver. */
gboolean glance_fp_is_host_matched (FpDevice *dev);
