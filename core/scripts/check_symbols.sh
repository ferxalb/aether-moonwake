#!/bin/sh
# Check undefined symbols with and without stack protection on Linux.
set -eu
Z=$1; OUT=$2; mkdir -p "$OUT"; rc=0
mem='^_{0,2}(memcpy|memmove|memset|bzero)$'
ssp='^_{0,2}(memcpy|memmove|memset|bzero|stack_chk_fail|stack_chk_guard)$'
for t in x86_64-linux-gnu aarch64-linux-gnu x86_64-linux-musl aarch64-linux-musl x86_64-macos.14.0 aarch64-macos.14.0; do
  for m in ReleaseSmall ReleaseFast ReleaseSafe; do
    for flavor in on off; do
      f="$OUT/libmoonwake_core-$t-$m-ssp$flavor.a"
      if [ $flavor = on ]; then fl="-fstack-protector -lc"; allow=$ssp; crit=C4a; else fl="-fno-stack-protector"; allow=$mem; crit=C4; fi
      "$Z" build-lib src/root.zig -target "$t" -O "$m" -fstrip -fPIC $fl --name moonwake -femit-bin="$f"
      all=$(llvm-nm -u "$f" | grep -v ':$' | awk '{print $NF}' | sed 's/^_//' | sort -u)
      bad=$(echo "$all" | grep -Ev "$allow" | grep -v '^$' || true)
      ok=PASS; [ -z "$bad" ] || { ok=FAIL; rc=1; }
      printf '%s %s ssp=%s bytes=%s undefined=[%s] %s=%s\n' "$t" "$m" "$flavor" "$(wc -c < "$f" | tr -d ' ')" "$(echo $all)" "$crit" "$ok"
    done
  done
done
exit $rc
