#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p assets
cp content/fonts/SmileySans-Oblique.ttf resources/Eri.png assets/
