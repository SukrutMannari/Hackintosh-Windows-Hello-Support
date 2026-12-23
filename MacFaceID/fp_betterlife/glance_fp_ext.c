/*
 * Out-of-tree libfprint drivers linked into fp_tool.
 *
 * libfprint has no plugin interface, but libfprint-2.2.dylib exports its driver
 * API. Drivers that upstream does not ship can thus live here, and the bundled
 * dylib stays an unmodified upstream build.
 *
 * Copyright (C) 2026 Hackintosh-Windows-Hello-Support contributors
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */

#include "glance_fp_ext.h"
#include "drivers_api.h"

GType fpi_device_betterlife347d_get_type (void);
GType fpi_device_betterlife347d_moc_get_type (void);

/* The dylib embeds libfprint 1.94.100; the drivers rely on its class layout. */
G_STATIC_ASSERT (sizeof (FpDeviceClass) == 0x130);

typedef struct
{
  gboolean  done;
  FpDevice *device;
} InitData;

static void
init_done_cb (GObject *source, GAsyncResult *res, gpointer user_data)
{
  g_autoptr(GError) error = NULL;
  InitData *data = user_data;
  GObject *obj = g_async_initable_new_finish (G_ASYNC_INITABLE (source), res, &error);

  if (obj)
    data->device = FP_DEVICE (obj);
  else
    g_message ("Ignoring fingerprint reader: %s", error ? error->message : "unknown error");
  data->done = TRUE;
}

static gboolean
already_supported (GPtrArray *devs, GUsbDevice *usb)
{
  for (guint i = 0; i < devs->len; i++)
    {
      g_autoptr(GUsbDevice) other = NULL;

      g_object_get (g_ptr_array_index (devs, i), "fpi-usb-device", &other, NULL);
      if (other && g_usb_device_get_vid (other) == g_usb_device_get_vid (usb) &&
          g_usb_device_get_pid (other) == g_usb_device_get_pid (usb))
        return TRUE;
    }
  return FALSE;
}

static FpDevice *
create_device (GUsbDevice *usb, GType type, const FpIdEntry *id, gboolean needs_probe)
{
  g_autoptr(GUsbDevice) parent = NULL;
  InitData data = { FALSE, NULL };

  /* Without a probe vfunc, asynchronous initialisation only changes the Linux
   * sysfs wakeup setting. libfprint 1.94.100 aborts there when the reader has no
   * parent hub (it truncates an empty string), so skip it. */
  if (!needs_probe)
    return g_object_new (type, "fpi-usb-device", usb, "fpi-driver-data", id->driver_data, NULL);

  parent = g_usb_device_get_parent (usb);
  if (!parent)
    {
      g_message ("Reader %04x:%04x has no parent hub, libfprint cannot probe it",
                 id->vid, id->pid);
      return NULL;
    }

  g_async_initable_new_async (type, G_PRIORITY_DEFAULT, NULL, init_done_cb, &data,
                              "fpi-usb-device", usb,
                              "fpi-driver-data", id->driver_data,
                              NULL);
  while (!data.done)
    g_main_context_iteration (NULL, TRUE);
  return data.device;
}

static void
try_device (GPtrArray *devs, GUsbDevice *usb, GType type)
{
  g_autoptr(GTypeClass) klass = g_type_class_ref (type);
  FpDeviceClass *cls = FP_DEVICE_CLASS (klass);

  for (const FpIdEntry *id = cls->id_table; id->vid; id++)
    {
      FpDevice *dev;

      if (id->vid != g_usb_device_get_vid (usb) || id->pid != g_usb_device_get_pid (usb) ||
          already_supported (devs, usb))
        continue;

      dev = create_device (usb, type, id, cls->probe != NULL);
      if (dev)
        g_ptr_array_add (devs, dev);
      return;
    }
}

void
glance_fp_enumerate (FpContext *ctx)
{
  const GType types[] = {
    fpi_device_betterlife347d_get_type (),
    fpi_device_betterlife347d_moc_get_type (),
  };
  g_autoptr(GPtrArray) usb_devs = NULL;
  GPtrArray *devs;
  GUsbContext *usb;

  fp_context_enumerate (ctx);
  devs = fp_context_get_devices (ctx);
  usb = devs ? g_usb_context_new (NULL) : NULL;
  if (!usb)
    return;

  /* USB devices need their context: tie its lifetime to the FpContext. */
  g_object_set_data_full (G_OBJECT (ctx), "glance-usb-context", usb, g_object_unref);

  usb_devs = g_usb_context_get_devices (usb);
  for (guint i = 0; i < usb_devs->len; i++)
    for (guint t = 0; t < G_N_ELEMENTS (types); t++)
      try_device (devs, g_ptr_array_index (usb_devs, i), types[t]);
}

gboolean
glance_fp_is_host_matched (FpDevice *dev)
{
  return g_type_is_a (G_OBJECT_TYPE (dev), fpi_device_betterlife347d_get_type ());
}
