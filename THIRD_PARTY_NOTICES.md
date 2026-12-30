# Third-party notices

This project's own code is under the MIT license (`LICENSE`). The parts below come from, or change, other
projects and keep those projects' licenses. Full license texts are in `LICENSES/`.

## NullMoth NVIDIA macOS driver: PolyForm Noncommercial 1.0.0

Files: `tools/nvdpmst/*.patch`, `tools/nvrtd3/*.patch`, `tools/nvmtl32/*.patch`, `tools/nvdockpower/*.patch`,
`tools/nvffsurf/*.patch`, `tools/nvpass/*.patch`, `tools/nvsurfin/*.patch`, `tools/nvxsurf/*.patch`,
`tools/nvtex/plugin-texture.patch`, `tools/nvtess/plugin-stagein.patch`. `tools/nvdec264` changes a library of the
installed driver on your own Mac; that library is not included.

These are changes to NullMoth's NVRMFB/NVRM kernel extensions and Metal plugin
(https://github.com/nullmoth/nvidia-macos-driver, releases 2.9 and 3.2). They are distributed under the PolyForm
Noncommercial License 1.0.0 (`LICENSES/PolyForm-Noncommercial-1.0.0.md`,
https://polyformproject.org/licenses/noncommercial/1.0.0) and may only be used for noncommercial purposes.

Required Notice: Copyright (c) 2026 NullMoth Systems (https://nullmothsystems.com)

## NullMoth translator (based on metal2vulkan): LGPL-3.0-or-later

Files: `tools/xlate/patches/*.patch`, `tools/nvtex/translator-texture.patch`, `tools/nvtess/translator-stagein.patch`.

Changes to NullMoth's AIR-to-SPIR-V translator, which is based on metal2vulkan, Copyright (C) Anees Iqbal
(https://github.com/steelbrain/metal2vulkan). Licensed under the GNU Lesser General Public License v3.0 or later
(`LICENSES/LGPL-3.0.txt`, which supplements `LICENSES/GPL-3.0.txt`). The scripts in `tools/xlate/` that build,
install and test the translator are this project's own (MIT).

## NVIDIA open-gpu-kernel-modules: MIT

https://github.com/NVIDIA/open-gpu-kernel-modules (570.144 and 620.70.06), Copyright (c) NVIDIA CORPORATION.
`tools/nvgsp/nv_static_info.h` carries the `GspStaticConfigInfo` struct verbatim from
`src/nvidia/inc/kernel/gpu/gsp/gsp_static_config.h`. The GSP boot code follows RM's Turing boot path, and register
and class definitions come from its published headers, which the build reads from a local checkout (not included).
License: `LICENSES/NVIDIA-open-gpu-kernel-modules-COPYING.txt`.

## NVIDIA open-gpu-doc: MIT

https://github.com/NVIDIA/open-gpu-doc, Copyright (c) 2019 NVIDIA CORPORATION. Turing register manuals and class
headers (TURING_A, TURING_COMPUTE_A with QMD, DMA copy). License: `LICENSES/NVIDIA-open-gpu-doc-LICENSE.md`.

## Mesa (NAK): MIT

https://gitlab.freedesktop.org/mesa/mesa, `src/nouveau/compiler`. The sm_75 instruction encodings and scheduling
latencies in `tools/sass.py` are ported from `nak/sm70_encode.rs` and `sm75_instr_latencies.rs`.
License: `LICENSES/Mesa-license.rst`.

## Lilu: BSD-3-Clause

https://github.com/acidanthera/Lilu, Copyright (c) 2016-2018 vit9696. `tools/nvwakeprobe` and
`tools/nvdpmst/attic-lilu-logger` are Lilu plugins and build against Lilu's SDK (not included).
License: `LICENSES/Lilu-LICENSE.txt`.

## Not included

- NVIDIA GPU firmware (GSP-RM, booter, bootloaders: linux-firmware `nvidia/tu1*`) is read at run time from your
  own copy and stays under NVIDIA's license.
- VBIOS images and FWSEC (`tools/nvboot/nvfw_blobs.h`) are generated from your own card; see `README.md`.
- systemd-boot (LGPL-2.1-or-later), used only by the `tools/nvwindow/efi` host test, is not included.
- No Apple code or binaries are included.
