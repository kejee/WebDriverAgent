#!/bin/bash
# Inject Photos usage descriptions, UIFileSharingEnabled (for house_arrest
# VendDocuments media streaming), and optional custom display name into the
# outer XCTRunner host app Info.plist.

set -euo pipefail

PRODUCT="${PRODUCT_NAME:-WebDriverAgentRunner}"
if [ -n "${RUNNER_APP:-}" ]; then
    APP_DIR="$RUNNER_APP"
elif [ -n "${BUILT_PRODUCTS_DIR:-}" ]; then
    APP_DIR="${BUILT_PRODUCTS_DIR}/${PRODUCT}-Runner.app"
else
    echo "warning: RUNNER_APP and BUILT_PRODUCTS_DIR are unset; skipping plist patch"
    exit 0
fi

if [ ! -d "$APP_DIR" ] || [ ! -f "$APP_DIR/Info.plist" ]; then
    echo "warning: Runner app Info.plist not found at $APP_DIR; skipping plist patch"
    exit 0
fi

PLIST="$APP_DIR/Info.plist"
XCTEST_PLIST="$APP_DIR/PlugIns/${PRODUCT}.xctest/Info.plist"

PLIST_BACKUP=$(mktemp)
XCTEST_PLIST_BACKUP=""
CERT_DIR=$(mktemp -d)
cleanup() {
    rm -rf "$PLIST_BACKUP" "$CERT_DIR"
    if [ -n "$XCTEST_PLIST_BACKUP" ]; then
        rm -f "$XCTEST_PLIST_BACKUP"
    fi
}
trap cleanup EXIT

cp "$PLIST" "$PLIST_BACKUP"
if [ -f "$XCTEST_PLIST" ]; then
    XCTEST_PLIST_BACKUP=$(mktemp)
    cp "$XCTEST_PLIST" "$XCTEST_PLIST_BACKUP"
fi

restore_plists() {
    cp -f "$PLIST_BACKUP" "$PLIST"
    if [ -n "$XCTEST_PLIST_BACKUP" ] && [ -f "$XCTEST_PLIST" ]; then
        cp -f "$XCTEST_PLIST_BACKUP" "$XCTEST_PLIST"
    fi
}

set_plist_key() {
    local target="$1"
    local key="$2"
    local kind="$3"
    local val="$4"
    /usr/libexec/PlistBuddy -c "Set :${key} ${val}" "$target" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :${key} ${kind} ${val}" "$target"
}

set_plist_key "$PLIST" "NSPhotoLibraryAddUsageDescription" "string" "'Allow WDA to save pushed photos and videos to Photos'"
set_plist_key "$PLIST" "NSPhotoLibraryUsageDescription" "string" "'Allow WDA to access Photos library for media push'"
set_plist_key "$PLIST" "UIFileSharingEnabled" "bool" "true"

if [ -n "${WDA_DISPLAY_NAME:-}" ]; then
    set_plist_key "$PLIST" "CFBundleDisplayName" "string" "'${WDA_DISPLAY_NAME}'"
    if [ -f "$XCTEST_PLIST" ]; then
        set_plist_key "$XCTEST_PLIST" "CFBundleDisplayName" "string" "'${WDA_DISPLAY_NAME}'"
    fi
fi

# Re-codesign only if Xcode already signed the bundle (e.g., direct Run/Test).
if [ -d "$APP_DIR/_CodeSignature" ]; then
    SIGN_INFO=$(codesign -dvv "$APP_DIR" 2>&1 || true)
    if grep -q '^Signature=adhoc' <<< "$SIGN_INFO"; then
        EXISTING_IDENT="-"
    else
        EXISTING_IDENT=""
        if codesign -d --extract-certificates="$CERT_DIR/leaf" "$APP_DIR" 2>/dev/null \
                && [ -f "$CERT_DIR/leaf0" ]; then
            EXISTING_IDENT=$(shasum -a 1 "$CERT_DIR/leaf0" | awk '{print toupper($1)}')
        fi
        if [ -z "$EXISTING_IDENT" ]; then
            EXISTING_IDENT=$(awk -F'=' '/^Authority/ {print $2; exit}' <<< "$SIGN_INFO")
        fi
    fi

    if [ -z "$EXISTING_IDENT" ] || ! codesign --force --sign "$EXISTING_IDENT" \
            --preserve-metadata=identifier,entitlements "$APP_DIR"; then
        restore_plists
        echo "warning: could not re-sign $APP_DIR; reverted plist patch"
        exit 0
    fi
fi

echo "patched Runner Info.plist in $APP_DIR"
