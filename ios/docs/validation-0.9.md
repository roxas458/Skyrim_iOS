# 0.9.0 validation scope
The requested workflow is iOS 0.9 Validation Build. It runs on manual dispatch
or a push changing ios/VALIDATION_REQUEST.txt on main. Existing manual
workflows are not auto-triggered. Parallel independent jobs are host tests
on Linux and macOS, diagnostic application on device and simulator SDKs,
and static DXVK archive on the device SDK. Every job captures logs; artifacts
contain logs only, not binaries. The diagnostic has no game files or generated
game code. No MoltenVK package is supplied in this public CI configuration.
The DXVK archive check is compile-only and not a final link or execution test.

The private game build still requires matching authorized generated modules,
a compatible MoltenVK package and Xcode. Signing and real-device validation
remain necessary. A successful diagnostic build is not a playable release.
Do not publish game-derived assets or binaries. Verify upstream permissions.

Validation checks: seven host groups, ARM64 architecture, actual Mach-O SDK
platform, bundle version and executable. The portable runtime check includes
integer-overflow and reservation bounds cases. Simulator compilation does
not imply simulator launch. If this fork has Actions disabled or the push
does not generate a run, enable Actions and manually select the workflow.
Review the job logs before advancing the release version.
