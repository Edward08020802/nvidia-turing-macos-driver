# Licenses in this folder

- `patches/*.patch`: changes to NullMoth's AIR-to-SPIR-V translator (`translator/` and `wrapper/` of
  https://github.com/nullmoth/nvidia-macos-driver, releases 2.9 and 3.2), which is based on metal2vulkan,
  Copyright (C) Anees Iqbal (https://github.com/steelbrain/metal2vulkan). Licensed under the **GNU Lesser General
  Public License v3.0 or later** (`../../LICENSES/LGPL-3.0.txt` with `../../LICENSES/GPL-3.0.txt`).
  - `translator-2.9-gl-tess.patch`: against the 2.9 translator: GL multisample texel fetches, GL texture-unit
    specialization, tessellation stage-in and control points.
  - `translator-3.2-port.patch`: the same fixes ported onto the 3.2 translator.
  - `translator-3.2-port-ext.patch`: on top of the 3.2 port; hands the stage-in extension to the large-stack translate
    thread, so Apple GL tessellation kernels are no longer refused (built, not installed).
  - `translator-3.2-sim.patch`: on top of the 3.2 port; shaders of the iOS Simulator (unions, texture selection, ASTC).
- Everything else here (build, install and regression scripts, `xlrun.c`): this project's own code, MIT
  (`../../LICENSE`).
