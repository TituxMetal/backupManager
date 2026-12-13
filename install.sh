#!/bin/bash

# Name: install.sh
# Description: Install backupManager.sh into ${PREFIX:-$HOME/bin}.
# Author: Titux Metal <tituxmetal[at]lgdweb[dot]fr>
# Url: https://github.com/TituxMetal/backupManager
# License: MIT License
#
# Run from the clone:
#   ./install.sh
#   PREFIX="$HOME/.local/bin" ./install.sh

set -u

PREFIX="${PREFIX:-${HOME:-}/bin}"
SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$SOURCE_DIR/backupManager.sh"

if [ -z "$PREFIX" ] || [ "$PREFIX" = "/bin" ]; then
  echo "Cannot determine the installation directory: set PREFIX or HOME." >&2
  exit 1
fi

TARGET="$PREFIX/backupManager.sh"

if [ ! -f "$SOURCE" ]; then
  echo "Cannot find $SOURCE" >&2
  exit 1
fi

if [ "$SOURCE" -ef "$TARGET" ]; then
  echo "$TARGET is this clone: nothing to install."
  exit 0
fi

missing=false
for command in rsync ssh; do
  if ! command -v "$command" > /dev/null 2>&1; then
    echo "Missing required command: $command" >&2
    missing=true
  fi
done
if [ "$missing" = true ]; then
  exit 1
fi

if ! mkdir -p "$PREFIX"; then
  echo "Cannot create $PREFIX" >&2
  exit 1
fi

# The installed copy cannot know where the clone lives, so nothing is updated
# automatically: a difference between both files is surfaced instead.
if [ -f "$TARGET" ] && ! diff -q "$SOURCE" "$TARGET" > /dev/null 2>&1; then
  echo "Warning: $TARGET differs from the copy being installed, overwriting it."
fi

if ! install -m 755 "$SOURCE" "$TARGET"; then
  echo "Cannot install $TARGET" >&2
  exit 1
fi

echo "Installed $TARGET"
