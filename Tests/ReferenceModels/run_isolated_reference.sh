#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vector_dir="${script_dir}/../ReferenceVectors"
vector_file="${vector_dir}/gapless_handoff_v3_1.json"
expected_sha="43307ea015eb67cd2ee9b8ad323f10157b86a9aaef4df98fbda56deef5f7f514"

if command -v sha256sum >/dev/null 2>&1; then
    actual_sha="$(sha256sum "${vector_file}" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
    actual_sha="$(shasum -a 256 "${vector_file}" | awk '{print $1}')"
else
    echo "SHA-256 tool unavailable" >&2
    exit 126
fi

if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    echo "sealed vector SHA-256 mismatch" >&2
    exit 1
fi

swift_compiler="$(command -v swiftc || true)"
if [[ -z "${swift_compiler}" ]]; then
    echo "swiftc unavailable; isolated reference was not compiled" >&2
    exit 127
fi

temporary_dir="$(mktemp -d)"
trap 'rm -rf "${temporary_dir}"' EXIT

"${swift_compiler}" \
    "${script_dir}/GaplessHandoffReference.swift" \
    "${script_dir}/GaplessHandoffVectorHarness.swift" \
    "${script_dir}/GaplessHandoffVectorRunner.swift" \
    -o "${temporary_dir}/g5-reference"

"${temporary_dir}/g5-reference" "${vector_file}"
