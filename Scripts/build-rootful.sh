#!/bin/sh
# build-rootful.sh [clean]   the argument is passed on to build-rootless.sh

set -eu

# Rootful package for iOS 11-13. It reuses the rootless build (same sources,
# same upstream UI resources) with an 11.0 deployment target, then repackages
# the binaries with rootful paths (/Applications, /usr/libexec,
# /Library/LaunchDaemons) from the iOS/Package template.

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
THEOS_ROOT=${THEOS:-}
ROOTLESS_TREE="$PROJECT_DIR/iOS/RootlessPackage/var/jb"
ROOTFUL_TEMPLATE="$PROJECT_DIR/iOS/Package"
STAGING="$PROJECT_DIR/work/rootful-build/staging"

if [ -z "$THEOS_ROOT" ]; then
	echo "Set THEOS to a Theos installation containing vendor/dm.pl/dm.pl." >&2
	exit 1
fi

if [ "${ROOTFUL_SKIP_BUILD:-0}" != "1" ]; then
	ROOTLESS_DEPLOYMENT_TARGET=11.0 ROOTLESS_SKIP_PACKAGE=1 "$PROJECT_DIR/Scripts/build-rootless.sh" "$@"
fi

for required in "$ROOTLESS_TREE/Applications/ReProvision.app/ReProvision" "$ROOTLESS_TREE/usr/libexec/reprovisiond"; do
	if [ ! -f "$required" ]; then
		echo "Missing build output: $required" >&2
		exit 1
	fi
done

rm -rf "$STAGING"
mkdir -p "$STAGING/Applications" "$STAGING/usr/libexec" "$STAGING/Library/LaunchDaemons"

/usr/bin/ditto "$ROOTLESS_TREE/Applications/ReProvision.app" "$STAGING/Applications/ReProvision.app"
cp "$ROOTLESS_TREE/usr/libexec/reprovisiond" "$STAGING/usr/libexec/reprovisiond"
cp "$ROOTFUL_TEMPLATE/Library/LaunchDaemons/jp.soh.reprovisiond.plist" "$STAGING/Library/LaunchDaemons/"
/usr/bin/ditto "$ROOTFUL_TEMPLATE/DEBIAN" "$STAGING/DEBIAN"

chmod 0755 "$STAGING/DEBIAN/postinst" "$STAGING/DEBIAN/prerm" \
	"$STAGING/Applications/ReProvision.app/ReProvision" \
	"$STAGING/Applications/ReProvision.app/PlugIns/Share.appex/Share" \
	"$STAGING/usr/libexec/reprovisiond"
chmod 0644 "$STAGING/Library/LaunchDaemons/jp.soh.reprovisiond.plist"
find "$STAGING" -name .DS_Store -delete

if grep -rq "/var/jb" "$STAGING/DEBIAN" "$STAGING/Library"; then
	echo "rootful package still references /var/jb" >&2
	exit 1
fi

mkdir -p "$PROJECT_DIR/iOS/CydiaPackages"
/usr/bin/perl "$THEOS_ROOT/vendor/dm.pl/dm.pl" -Zgzip "$STAGING" "$PROJECT_DIR/iOS/CydiaPackages"

echo "rootful package created in $PROJECT_DIR/iOS/CydiaPackages"
