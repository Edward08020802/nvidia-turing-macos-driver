#!/bin/bash
# NVIDIA Turing driver installer: ./install.sh --help
# (the work is done by tools/installer/nvinstall.py; macOS's own python3 is enough)
cd "$(dirname "$0")" || exit 1
exec /usr/bin/python3 -I tools/installer/nvinstall.py "$@"
