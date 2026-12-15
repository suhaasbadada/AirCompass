#!/bin/sh
set -eu
cd "$(dirname "$0")"
sh Tools/build-mac.sh Tools/main.swift -o .build/render
.build/render
