#!/bin/sh
# Builds the Mac test driver for the new core into $1 (default: ./build/bf_cli). Run from the project root.
OUT=${1:-build/bf_cli}
mkdir -p "$(dirname "$OUT")"
clang -fobjc-arc -O2 -Wall -Wno-deprecated-declarations -I. -IEngine -ICommon tests/bf_cli.m Engine/BFAnalyzer.m Engine/BFAudio.m Engine/BFSeam.m \
	core/bf_mel.c core/bf_beats.c core/bf_song.c core/bf_plan.c core/bf_seam.c \
	-framework Foundation -framework AVFoundation -framework CoreML -framework CoreMedia -framework Accelerate -framework AudioToolbox -o "$OUT"
