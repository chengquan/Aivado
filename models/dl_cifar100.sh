#!/bin/bash
# robust CIFAR-100 downloader: retry/resume until md5 matches torchvision's expected hash.
set -u
DIR=~/cifar_data
EXP=eb9058c3a382ffc7106e4002c42a8d85
URL=https://www.cs.toronto.edu/~kriz/cifar-100-python.tar.gz
mkdir -p "$DIR"; cd "$DIR"
for i in $(seq 1 12); do
  cur=$(md5sum cifar-100-python.tar.gz 2>/dev/null | cut -d' ' -f1)
  if [ "$cur" = "$EXP" ]; then echo "COMPLETE md5=$cur (attempt $i)"; exit 0; fi
  echo "attempt $i: size=$(stat -c%s cifar-100-python.tar.gz 2>/dev/null || echo 0)"
  timeout 240 curl -C - -sL --retry 5 --retry-delay 3 -o cifar-100-python.tar.gz "$URL"
done
cur=$(md5sum cifar-100-python.tar.gz 2>/dev/null | cut -d' ' -f1)
echo "FINAL md5=$cur expect=$EXP size=$(stat -c%s cifar-100-python.tar.gz 2>/dev/null || echo 0)"
[ "$cur" = "$EXP" ] && exit 0 || exit 1
