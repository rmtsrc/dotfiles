#!/bin/bash
set -e

for major in $(fnm list | grep -oE 'v[0-9]+' | sort -uV); do
  fnm list | grep -oE "v${major#v}\.[0-9]+\.[0-9]+" | sort -V | sed '$d' |
    while read -r v; do fnm uninstall "$v"; done
done
