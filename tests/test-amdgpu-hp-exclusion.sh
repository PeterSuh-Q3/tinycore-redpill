#!/usr/bin/env bash
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/amdgpu-hp-test.XXXXXXXX")"
trap 'rm -rf "${TEST_DIR}"' EXIT
mkdir -p "${TEST_DIR}/bin" "${TEST_DIR}/addons"

printf '%s\n' '#!/bin/sh' 'if [ "${1:-}" = /proc/cpuinfo ]; then printf "model name : %s\n" "$TEST_CPU"; else exec /bin/cat "$@"; fi' > "${TEST_DIR}/bin/cat"
printf '%s\n' '#!/bin/sh' 'echo "00:01.0 0300: 1002:1234"' > "${TEST_DIR}/bin/lspci"
chmod +x "${TEST_DIR}/bin/cat" "${TEST_DIR}/bin/lspci"
printf '%s\n' '{"packages":{"amd_gpu_runtime":{"assets":[{"name":"syno-amdgpu-runtime-0.5.4-7.4-x86_64-kernel5.10.55.spk","url":"https://example.invalid/syno-amdgpu-runtime-0.5.4-7.4-x86_64-kernel5.10.55.spk","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":1}]}}}' > "${TEST_DIR}/manifest.json"
export PATH="${TEST_DIR}/bin:${PATH}"

for TEST_CPU in 'AMD Athlon(tm) II Neo N36L Dual-Core Processor' 'AMD Turion(tm) II Neo N40L Dual-Core Processor' 'AMD Turion(tm) II Neo N54L Dual-Core Processor'; do
  export TEST_CPU
  printf stale > "${TEST_DIR}/addons/amdgpu-driver.json"
  printf stale > "${TEST_DIR}/addons/syno-amdgpu-runtime-old.spk"
  output="$(bash "${ROOT}/tools/install-amdgpu-addon.sh" epyc7002 7.4.1 5.10.55 "${TEST_DIR}/addons" "${TEST_DIR}/manifest.json")"
  [[ "$output" == *'runtime auto-install skipped'* ]]
  [ ! -e "${TEST_DIR}/addons/amdgpu-driver.json" ]
  [ ! -e "${TEST_DIR}/addons/syno-amdgpu-runtime-old.spk" ]
done

for TEST_CPU in 'AMD Ryzen 5 5600G with Radeon Graphics' 'AMD Model N54LX Processor' 'Intel N54L Compatibility Test'; do
  export TEST_CPU
  bash "${ROOT}/tools/install-amdgpu-addon.sh" epyc7002 7.4.1 5.10.55 "${TEST_DIR}/addons" "${TEST_DIR}/manifest.json" >/dev/null
  jq -e '.package_id == "syno-amdgpu-runtime"' "${TEST_DIR}/addons/amdgpu-driver.json" >/dev/null
done
echo 'PASS: three HP CPU models excluded; unrelated CPUs still stage metadata'
