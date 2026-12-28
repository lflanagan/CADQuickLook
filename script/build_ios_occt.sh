#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=${1:-iphoneos}
case "$sdk" in iphoneos|iphonesimulator) ;; *) echo "Expected iphoneos or iphonesimulator" >&2; exit 1;; esac
mkdir -p .build/ios
cd .build/ios
if [[ ! -d OCCT-7_9_3 ]]; then
    curl -fLSs --retry 3 https://codeload.github.com/Open-Cascade-SAS/OCCT/tar.gz/refs/tags/V7_9_3 -o occt.tar.gz
    echo "5ecf094ec6b12d5413dfb851d8c3590c354058aee556e32e408bdfbf8c357d57  occt.tar.gz" | shasum -a 256 -c -
    tar xzf occt.tar.gz
fi
cmake -S OCCT-7_9_3 -B "$sdk" -G Ninja \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    "-DCMAKE_CXX_FLAGS=-ffile-prefix-map=$PWD/OCCT-7_9_3=OCCT-7_9_3" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_LIBRARY_TYPE=Static -DUSE_FREETYPE=OFF -DUSE_TCL=OFF -DUSE_TK=OFF \
    -DBUILD_MODULE_Draw=OFF -DBUILD_MODULE_DETools=OFF -DBUILD_MODULE_Visualization=OFF \
    -DBUILD_MODULE_ApplicationFramework=OFF -DBUILD_MODULE_DataExchange=OFF \
    -DBUILD_MODULE_ModelingAlgorithms=OFF -DBUILD_ADDITIONAL_TOOLKITS="TKDESTEP TKDEIGES TKDESTL TKMesh"
cmake --build "$sdk" --parallel "$(sysctl -n hw.ncpu)"
