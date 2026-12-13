#!/bin/bash
# Regenerate tools/nvgsp/nv_static_info.h: keep the hand-written preamble, replace the struct with NVIDIA's text.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
H=$ROOT/tools/nvgsp/nv_static_info.h
SRC=$ROOT/ref/open-gpu-kernel-modules/src/nvidia/inc/kernel/gpu/gsp/gsp_static_config.h
{ sed '/^typedef struct GspStaticConfigInfo_t/,$d' "$H"; sed -n '/^typedef struct GspStaticConfigInfo_t/,/} GspStaticConfigInfo;/p' "$SRC"; } > "$H.new"
mv "$H.new" "$H"
