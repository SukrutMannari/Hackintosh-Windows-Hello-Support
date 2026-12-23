# Blestech / Betterlife `347d` drivers

Drivers for fingerprint readers that upstream `libfprint` does not support. They are compiled into `fp_tool` and use the driver API exported by the bundled `libfprint-2.2.dylib`, which stays an unmodified upstream build.

| USB ID | Mode | Driver | Status on macOS |
|---|---|---|---|
| `347d:0304` | Match-on-Host, 96×112 image | `betterlife347d_moh.c` | Enrollment and lock screen unlock tested on a Ninkear A15 Pro (firmware 7.0.14.0) |
| `347d:0302` | Match-on-Chip | `betterlife347d_moc.c` (unmodified from arqueon) | Compiles and links; not tested |

## Files

- `glance_fp_ext.c`: adds these drivers to the devices found by `FpContext`
- `betterlife347d-proto.c`, `sm3.c`, `sm4.c`: framing and SM2/SM3/SM4 secure channel
- `sigfm_lite.c`, `sift_lite.c`: SIGFM matcher and SIFT features in plain C, without OpenCV
- `internal/`: private headers of libfprint 1.94.100. Refresh them whenever the dylib is updated
- `compat/openssl/`: prototypes of the libcrypto functions exported by the dylib

## Matching threshold

`BTL_SCORE_THRESHOLD` is 60, the Linux driver uses 20. This was measured on 96×112 crops of the public NIST and libfprint sample prints with 10 enrolled samples per finger, not on images from the real sensor:

| Threshold | Other finger accepted | Right finger accepted |
|---|---|---|
| 20 | 2 / 6120 | 97.5 % |
| 50 | 0 / 6120 | 96.7 % |
| 100 | 0 / 6120 | 96.1 % |

## Safety

Only commands `A0`, `A2` and `B4` are sent to `0304`. Never add `D0`, `D1`, `D2` or `C3`: they restore or update the firmware, switch to the bootloader or control JTAG, and can brick the reader.

## Troubleshooting

```bash
G_MESSAGES_DEBUG=libfprint-betterlife347d ./fp_tool enroll --user "$USER" --store /tmp/fp-test/test.json --name Test
```

The log contains frame types, feature counts and scores, never images.
