# 0.9.8.6 Native Build Preparation

Move from host checks to a downloadable unsigned public diagnostic IPA. This artifact builds the existing UIKit/MetalKit diagnostic app for the iphoneos ARM64 SDK, not the experimental game target. It uses no proprietary game files, generated code or MoltenVK package. The public diagnostic app can test memory, x87, MetalKit, audio and touch/controller diagnostics. Vulkan/DXVK game rendering and actual Skyrim startup are not tested by this artifact.

The isolated diagnostic bundle ID is org.skyrimport.ios.diagnostic, with the name Skyrim iOS Diagnostic. The existing diagnostic app's version metadata remains 0.9.0/9; 0.9.8.6 is the project preparation milestone. The artifact is unsigned and needs authorized device signing before installation. It will be available from the workflow artifact after successful compilation and packaging. Do not import game resources for this smoke test. No physical device launch has occurred.

On a Mac the public diagnostic can be built with sh ios/build.sh iphoneos, then packaged with sh ios/tools/package-diagnostic.sh /absolute/new/SkyrimIOS-Diagnostic.ipa. The workflow verifies device architecture and bundle metadata, and the archive packer refuses common private inputs, links and signing files. The exclusion checks are defense in depth, not a guarantee of content provenance; the public workflow builds only the diagnostic from a clean checkout.

Private native game compilation still needs access to a trusted Mac, independent exact-build compatibility evidence, an authorized matching generated source set and an authentication-respecting integration path. This update does not modify game authentication, approve the game files, or create a playable game IPA.
