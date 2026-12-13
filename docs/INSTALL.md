# Installing Skyrim_iOS

This project targets iOS and iPadOS 18 or later and Skyrim (2011, 32-bit) version 1.9.32.0.8. Special Edition and Anniversary Edition are not compatible.

Build the unsigned IPA from source or use a verified project release when available. Sign and install it using a supported iOS development or installation workflow. Bring your own legally obtained game files; do not share game executables or assets.

## Device build

On a Mac with Xcode and the iPhoneOS SDK, follow [Building from source](../README.md#building-from-source). Run `scripts/build-ios.sh --check-only` before compiling. Check the exit code of the build command and verify the current `build/game-validation.json` against the IPA. A failed build can leave an older package in place.

Without a Mac, download both artifacts from a successful private [Codemagic game build](CODEMAGIC.md). The host and audio checks do not produce a playable app. Before signing, compare the IPA size and SHA-256 with the receipt. On Windows, run this in PowerShell from the download directory.

```powershell
$receipt = Get-Content -Raw -LiteralPath .\game-validation.json | ConvertFrom-Json
$ipa = Get-Item -LiteralPath .\Skyrim_iOS.ipa
if ($receipt.target -ne 'game' -or $receipt.platform -ne 'iPhoneOS' -or
    $receipt.architecture -ne 'arm64' -or $ipa.Length -ne $receipt.bytes -or
    (Get-FileHash -LiteralPath $ipa.FullName -Algorithm SHA256).Hash -ne $receipt.sha256) {
    throw 'The downloaded IPA does not match the game build receipt.'
}
Write-Output "Verified iPhoneOS build $($receipt.build_version)"
```

For a Windows installation, use a signing tool such as AltStore Classic with AltServer for Windows. With AltServer running, install AltStore on your registered iPhone using your own Apple account. Transfer the IPA to Files on the iPhone. In AltStore open **My Apps**, tap **+** and select the IPA. Keep the computer available for signing and refreshes. Check the expiry shown in the app. Keep credentials and signing files private.

For a development installation, sign the app with an Apple Development identity and a matching provisioning profile covering the bundle identifier and test device. Enable Developer Mode on the device when required. Install the signed app using Xcode’s Devices and Simulators window. An unsigned IPA cannot be installed directly this way.

## Game folder

Launch the app once, then copy your installation into its Documents folder:

```text
Documents/
  Skyrim/
    TESV.exe
    Skyrim_default.ini
    Data/
      Skyrim.esm
      ... original archives and DLC ...
```

Open the launcher and tap **Recheck Folder**. The executable must match the SHA-256 used when compiling the IPA. Check **Game Files** and wait for first-launch preparation. Start with **Play** and the original game data before enabling mods.

## Updating

Keep the original bundle identifier and signing team when updating in place. A different signing identity or identifier may require a separate installation. Back up the entire existing data container before installing an update. Do not delete the old installation until the new build and save loading are verified.

Open **Save Manager** and export each important save to Files outside the app. To import, select one `.ess` with its matching `.skse` and `.skse_plugins.json` if present. Restore creates a new copy. The latest launch snapshot and previous Cloud slots rotate. Manual copies under `Skyrim/UserDocuments/My Games/Skyrim/Save Backups` are still local. Steam Cloud transfers only `.ess` files.

## Validation

Check launcher readiness, the game menu, camera and movement, dialogue, audio, interior/exterior transitions and saving/loading on your own device. Preserve Documents/fnv.log before restarting if a problem occurs.

For build prerequisites and source instructions, see [README](../README.md).
