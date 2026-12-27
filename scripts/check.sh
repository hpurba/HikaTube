#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/test_operations.py
python3 scripts/test_external_storage.py
python3 scripts/test_mount_external_storage.py
python3 scripts/test_private_access.py
python3 scripts/test_public_access.py
python3 deploy/cloudfront-free/test_prepare.py
docker compose config --quiet
docker build --target test -t hikatube-tests backend
docker run --rm --network none hikatube-tests
docker run --rm --network none -i hikatube-tests python < scripts/overview_smoke_test.py
docker run --rm --network none -i hikatube-tests python < scripts/retention_smoke_test.py
if xcodebuild -version >/dev/null 2>&1; then
  (cd ios && swift test)
else
  ios/scripts/test-core.sh
fi
if command -v xcodegen >/dev/null 2>&1; then
  (cd ios && xcodegen generate)
fi
if xcodebuild -version >/dev/null 2>&1; then
  xcodebuild -project ios/HikaTube.xcodeproj -scheme HikaTube -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
else
  printf '%s\n' 'iOS build skipped: install full Xcode and select its developer directory.'
fi
