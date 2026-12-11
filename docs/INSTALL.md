# Installing Skyrim_iOS

This project targets iOS and iPadOS 18 or later and Skyrim (2011, 32-bit) version 1.9.32.0.8. Special Edition and Anniversary Edition are not compatible.

Build the unsigned IPA from source or use a verified project release when available. Sign and install it using a supported iOS development or installation workflow. Bring your own legally obtained game files; do not share game executables or assets.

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

Open the launcher and tap Recheck Folder. The executable must match the runtime's expected SHA-256. A renamed or different version of the executable will not work.

## Updating

The original bundle identifiers and preference keys remain unchanged in 0.1.0 to reduce migration risk. Signing tools may still assign a different identifier; back up the entire existing data container and saves before installing an update. Do not delete the old installation until the new build and save loading are verified.

## Validation

Check launcher readiness, the game menu, camera and movement, dialogue, audio, interior/exterior transitions and saving/loading on your own device. Preserve Documents/fnv.log before restarting if a problem occurs.

For build prerequisites and source instructions, see [README](../README.md).
