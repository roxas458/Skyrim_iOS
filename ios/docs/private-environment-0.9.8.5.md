# 0.9.8.5 Private Build Environment

Windows remains the local project and packaging host. A trusted remote Mac with Xcode and access authorized by its owner is still needed for actual iOS compilation. This update does not provision or rent a Mac. Do not copy proprietary files to public CI, even if a workflow has a manual trigger.

## Windows
From the repository root:

    py -3 ios/tests/test_private_environment.py
    py -3 ios/tools/private_environment.py

The Windows report is informational; Xcode and iOS SDK checks are expected to be false. No game files are read, no network requests or uploads are made by the checker, and it cannot approve game generation.

## Trusted Mac
Install Xcode with iOS platform support, accept the license as required, and install Git, Python 3.10+ and CMake 3.22+. Clone the public repository. Run the following from the clone, replacing the path with an unused directory under a private account:

    sh ios/prepare-private-mac.sh "$HOME/SkyrimPublicDeps"

The setup builds only public MoltenVK dependencies at the same pinned revision as the device compile fixture. It refuses CI and existing dependency directories. On success it prints the package location. The environment checker validates the SDK and the device static-package layout, not the contents of proprietary modules or their rights, nor a complete native link. The package build is not executed in this update's public CI.

Only after independent compatibility review and an authentication-respecting integration path are available may a properly authorized matching generated source set be used in the existing private build procedure. Keep any such inputs, output and receipts outside public repositories and CI. A private repo alone does not establish permission to transfer or process them. No real-game build or IPA has been produced.
