#!/bin/zsh
# 用法：build.sh [输出目录] [--release]   加 --release 才会把安装包放进 Releases/
set -eu
cd "${0:A:h}"
out="$(mktemp -d)"; release=0
for a in "$@"; do [[ "$a" == --release ]] && release=1 || out="$a"; done
mkdir -p "$out"; out="${out:A}"
version=$(sed -n 's/.*CFBundleShortVersionString: "\(.*\)"/\1/p' project.yml)
build=$(sed -n 's/.*CFBundleVersion: "\(.*\)"/\1/p' project.yml)
# 必须用 Developer ID：AppSync 只装本团队签名的包，临时签名另一台收不到更新，权限也会丢
sign="${SIGN_ID:-Developer ID Application}"
app="$out/DuetCast.app"
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
xcodegen generate --quiet
cp -X Artwork/DuetCast.icns "$app/Contents/Resources/"
sed -e 's/$(EXECUTABLE_NAME)/DuetCast/g' -e 's/$(PRODUCT_NAME)/DuetCast/g' -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.denis.DuetCast/g' -e 's/$(DEVELOPMENT_LANGUAGE)/en/g' Info.plist > "$app/Contents/Info.plist"
swiftc -O -target arm64-apple-macos14.4 -module-cache-path "$out/cache" Sources/[A-Z]*.swift -o "$app/Contents/MacOS/DuetCast"
codesign --force --options runtime --timestamp --entitlements DuetCast.entitlements -s "$sign" "$app"
codesign --verify --deep --strict "$app"
if (( release )); then
  codesign --verify --deep --strict -R '=anchor apple generic and certificate leaf[subject.OU] = "D53PZCN22U"' "$app"
  zip="Releases/DuetCast-$version-$build.zip"
  [[ -e "$zip" ]] && { echo "✗ $zip 已存在，先把构建号加 1"; exit 1; }
  ditto -c -k --norsrc --keepParent "$app" "$zip"
  echo "$zip"
fi
echo "$app"
