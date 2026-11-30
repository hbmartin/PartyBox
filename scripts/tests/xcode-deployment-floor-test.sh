#!/bin/bash
set -euo pipefail

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$scripts_dir/create-verification-simulator.sh"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
project="$tmp_dir/Floor.xcodeproj"
mkdir -p "$project"
cat > "$tmp_dir/Target.xcconfig" <<'CONFIG'
IPHONEOS_DEPLOYMENT_TARGET[sdk=iphonesimulator*] = $(FLOOR_FOR_SIMULATOR)
CONFIG
cat > "$project/project.pbxproj" <<'PBX'
// !$*UTF8*$!
{
    archiveVersion = 1;
    classes = {};
    objectVersion = 56;
    rootObject = PROJECT;
    objects = {
        PROJECT = { isa = PBXProject; buildConfigurationList = PROJECT_CONFIGS; compatibilityVersion = "Xcode 14.0"; mainGroup = GROUP; targets = (APP); };
        GROUP = { isa = PBXGroup; children = (FILE, PRODUCT); sourceTree = "<group>"; };
        FILE = { isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Target.xcconfig; sourceTree = "<group>"; };
        PRODUCT = { isa = PBXFileReference; explicitFileType = wrapper.application; path = Floor.app; sourceTree = BUILT_PRODUCTS_DIR; };
        APP = { isa = PBXNativeTarget; buildConfigurationList = APP_CONFIGS; buildPhases = (); buildRules = (); dependencies = (); name = Floor; productName = Floor; productReference = PRODUCT; productType = "com.apple.product-type.application"; };
        PROJECT_CONFIGS = { isa = XCConfigurationList; buildConfigurations = (PROJECT_DEBUG); defaultConfigurationName = Debug; };
        APP_CONFIGS = { isa = XCConfigurationList; buildConfigurations = (APP_DEBUG); defaultConfigurationName = Debug; };
        PROJECT_DEBUG = { isa = XCBuildConfiguration; name = Debug; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 26.0; FLOOR_FOR_SIMULATOR = 26.2; }; };
        APP_DEBUG = { isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = FILE; buildSettings = {}; };
    };
}
PBX
check_floor() {
    local sdk=$1 expected=$2 actual
    actual="$(deployment_floor "$project" "$sdk" Debug IPHONEOS_DEPLOYMENT_TARGET Floor)"
    [[ $actual == "$expected" ]] || { echo "Expected $sdk floor $expected, got $actual." >&2; return 1; }
}
check_floor iphoneos 26.0
check_floor iphonesimulator 26.2
echo "Xcode deployment floor tests passed"
