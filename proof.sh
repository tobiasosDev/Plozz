#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS-'safe.bareRepository=all'}"
SIM_ID="${PLOZZ_SIM_ID:-524BCE26-DA9C-4F3A-B56A-60A00FA01500}"
DERIVED_DATA="${PLOZZ_DERIVED_DATA:-$PWD/.build/test-derived-data}"
CLONED_PACKAGES="${PLOZZ_CLONED_SOURCE_PACKAGES:-$DERIVED_DATA/SourcePackages}"
SCHEME_DIR=".swiftpm/xcode/xcshareddata/xcschemes"
SCHEME_NAME="Plozz-Proof"
SCHEME_PATH="$SCHEME_DIR/$SCHEME_NAME.xcscheme"
# Set PLOZZ_PROOF_LOG_DIR to keep the build/test logs for a failing point.
LOG_DIR="${PLOZZ_PROOF_LOG_DIR:-$(mktemp -d)}"
KEEP_LOGS="${PLOZZ_PROOF_LOG_DIR:+1}"
mkdir -p "$LOG_DIR"
MOVED_PROJECT=0

cleanup() {
  rm -f "$SCHEME_PATH"
  if [[ "$MOVED_PROJECT" == "1" && -d "Plozz.xcodeproj.proof-bak" ]]; then
    mv "Plozz.xcodeproj.proof-bak" "Plozz.xcodeproj"
  fi
  if [[ "$KEEP_LOGS" != "1" ]]; then
    rm -rf "$LOG_DIR"
  fi
}
trap cleanup EXIT

if [[ -d "Plozz.xcodeproj" ]]; then
  mv "Plozz.xcodeproj" "Plozz.xcodeproj.proof-bak"
  MOVED_PROJECT=1
fi

mkdir -p "$SCHEME_DIR"
cat > "$SCHEME_PATH" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="CoreModelsTests" BuildableName="CoreModelsTests" BlueprintName="CoreModelsTests" ReferencedContainer="container:"></BuildableReference>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="AppRuntimeTests" BuildableName="AppRuntimeTests" BlueprintName="AppRuntimeTests" ReferencedContainer="container:"></BuildableReference>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="CoreUITests" BuildableName="CoreUITests" BlueprintName="CoreUITests" ReferencedContainer="container:"></BuildableReference>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="FeatureHomeTests" BuildableName="FeatureHomeTests" BlueprintName="FeatureHomeTests" ReferencedContainer="container:"></BuildableReference>
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="AppShellTests" BuildableName="AppShellTests" BlueprintName="AppShellTests" ReferencedContainer="container:"></BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="CoreModelsTests" BuildableName="CoreModelsTests" BlueprintName="CoreModelsTests" ReferencedContainer="container:"></BuildableReference></TestableReference>
         <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="AppRuntimeTests" BuildableName="AppRuntimeTests" BlueprintName="AppRuntimeTests" ReferencedContainer="container:"></BuildableReference></TestableReference>
         <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="CoreUITests" BuildableName="CoreUITests" BlueprintName="CoreUITests" ReferencedContainer="container:"></BuildableReference></TestableReference>
         <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="FeatureHomeTests" BuildableName="FeatureHomeTests" BlueprintName="FeatureHomeTests" ReferencedContainer="container:"></BuildableReference></TestableReference>
         <TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="AppShellTests" BuildableName="AppShellTests" BlueprintName="AppShellTests" ReferencedContainer="container:"></BuildableReference></TestableReference>
      </Testables>
   </TestAction>
</Scheme>
EOF

ARCH_OK=1
if ! python3 tools/arch-guard.py >"$LOG_DIR/arch.log" 2>&1; then
  ARCH_OK=0
fi

BUILD_OK=1
if ! xcodebuild build-for-testing \
  -scheme "$SCHEME_NAME" \
  -destination "platform=tvOS Simulator,id=$SIM_ID" \
  -derivedDataPath "$DERIVED_DATA" \
  -clonedSourcePackagesDirPath "$CLONED_PACKAGES" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  DEBUG_INFORMATION_FORMAT=dwarf \
  ONLY_ACTIVE_ARCH=YES \
  >"$LOG_DIR/build.log" 2>&1; then
  BUILD_OK=0
fi

run_point() {
  local point="$1"
  shift
  if [[ "$ARCH_OK" != "1" || "$BUILD_OK" != "1" ]]; then
    echo "FAIL $point"
    return 1
  fi
  local args=()
  for test_id in "$@"; do
    args+=("-only-testing:$test_id")
  done
  if xcodebuild test-without-building \
    -scheme "$SCHEME_NAME" \
    -destination "platform=tvOS Simulator,id=$SIM_ID" \
    -derivedDataPath "$DERIVED_DATA" \
    -clonedSourcePackagesDirPath "$CLONED_PACKAGES" \
    -parallel-testing-enabled NO \
    "${args[@]}" \
    >"$LOG_DIR/$point.log" 2>&1; then
    echo "PASS $point"
    return 0
  else
    echo "FAIL $point"
    return 1
  fi
}

FAILURES=0

run_point "point-1-fast-startup-and-non-blocking-home" \
  "AppRuntimeTests/StartupBackgroundWorkGateTests" \
  "CoreModelsTests/HomeLibraryVisibilityBackgroundRefreshTests" \
  "AppShellTests/StartupDeferralTests" || FAILURES=$((FAILURES + 1))

run_point "point-2-series-season-loading-and-row-isolation" \
  "FeatureHomeTests/SeriesDetailPerformanceTests" \
  "FeatureHomeTests/ItemDetailViewModelTests" \
  "CoreUITests/PerformanceContractTests/testMediaRowActivityLastFocusedIDDoesNotInvalidateObservedProperties" \
  "CoreUITests/PerformanceContractTests/testPresentationElementsFromUniqueItemsMatchesUniquedOutput" \
  "CoreUITests/PerformanceContractTests/testDetailEntranceTimingLegacyOnlyAdjustsStaggerAndEpisodeReveal" \
  "CoreUITests/PerformanceContractTests/testReleaseNavigationUnlocksIdempotentlyWithoutSkippingVisualStage" \
  "CoreUITests/PerformanceContractTests/testAllowsEarlyNavigationUnlocksAtControlsWhileRemainingStagesPlay" || FAILURES=$((FAILURES + 1))

run_point "point-3-hardware-tier-and-off-main-poster-indicators" \
  "CoreModelsTests/HardwarePerformanceTierTests" \
  "CoreUITests/PerformanceContractTests/testHardwareTierEnvironmentDefaultsAndForwardsIndependentlyOfTransparency" \
  "CoreUITests/PerformanceContractTests/testCoordinatorReconfigurationGatesSkipUnchangedKeysAndDetectChanges" \
  "CoreUITests/PerformanceContractTests/testRenderIndicatorExecutesOffMainAndSharesCacheWithIndicatorImage" \
  "CoreUITests/PerformanceContractTests/testCoreGraphicsIndicatorMatchesImageRendererGeometryAndColors" || FAILURES=$((FAILURES + 1))

run_point "point-4-smooth-home-and-showcase-navigation" \
  "CoreUITests/UIPerformanceRegressionTests/testUnchangedPosterUpdateKeepsHostedOverlayAndItsRasterization" \
  "CoreUITests/UIPerformanceRegressionTests/testPosterOverlayIsReHostedWhenItsContentTokenChanges" \
  "CoreUITests/UIPerformanceRegressionTests/testPosterOverlayWithoutContentTokenKeepsReHostingOnEveryUpdate" \
  "CoreUITests/UIPerformanceRegressionTests/testOverlayContentTokenComparesWrappedValuesAcrossTypes" \
  "CoreUITests/UIPerformanceRegressionTests/testRasterizationWritesOnlyRealChanges" \
  "CoreUITests/UIPerformanceRegressionTests/testAmbientMeshSnapsPaletteChangesOnlyOnLegacyHardware" \
  "FeatureHomeTests/LegacyCompositingUITests" || FAILURES=$((FAILURES + 1))

run_point "point-5-instant-series-and-season-detail" \
  "FeatureHomeTests/SeriesDetailPresentationUITests" \
  "CoreUITests/UIPerformanceRegressionTests/testOnlyTheSelectedSeasonChipMountsAGlassBacking" || FAILURES=$((FAILURES + 1))

exit "$FAILURES"
