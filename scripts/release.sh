#!/usr/bin/env zsh
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "Usage: $0 <version>   (e.g. $0 2.0.0)"
  exit 1
fi

RAW_VER="$1"
VERSION="${RAW_VER#v}"
TAG="v${VERSION}"

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "Error: Invalid semantic version '${VERSION}'. Expected format: X.Y.Z or X.Y.Z-beta.1" >&2
  exit 1
fi

echo "==> Running FoldedCore tests before tagging ${TAG}..."
swift test --package-path Packages/FoldedCore

echo "==> Updating MARKETING_VERSION -> ${VERSION} in project.yml"
sed -i '' "s/MARKETING_VERSION: \".*\"/MARKETING_VERSION: \"${VERSION}\"/" project.yml

if command -v xcodegen >/dev/null 2>&1; then
  echo "==> Regenerating FoldedCloud.xcodeproj..."
  xcodegen generate
fi

echo ""
echo "Ready to release ${TAG}!"
echo "Next steps:"
echo "  git add project.yml FoldedCloud.xcodeproj CHANGELOG.md"
echo "  git commit -m \"chore(release): ${TAG}\""
echo "  git tag -a \"${TAG}\" -m \"Folded Cloud ${TAG}\""
echo "  git push origin HEAD && git push origin \"${TAG}\""

