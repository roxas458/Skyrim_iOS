# Metal integration audit — 0.3.0
Target: D3D9 -> bundled DXVK Native 1.9.2b -> Vulkan -> static MoltenVK -> Metal.

The diagnostic uses Vulkan 1.1 and a separate CAMetalLayer. It queries
the graphics/presentation queue, enables advertised portability extensions,
creates a logical device, submits a buffer fill and reads it back.
It does NOT present a swapchain image, compile game shaders or link DXVK.

The existing DXVK source has opt-in SKYRIM_IOS changes for portability
enumeration, portability subset and Darwin executable paths. They are
not compiled by the diagnostic and do not yet constitute an iOS DXVK build.

Remaining before first game frame:
- Build SDL2 for iOS; connect its window/lifecycle to the game entrypoint.
- Build bundled DXVK against MoltenVK and suitable Vulkan headers.
  Replace Linux-only dependencies, check native Windows ABI types and
  avoid duplicate Vulkan symbol providers.
- Ensure SDL2 WSI supplies the actual iOS SDL_Window and supports
  the chosen statically linked Vulkan provider. Verify surface extensions.
- Inspect required VK_KHR_image_format_list and swapchain support.
- Measure BC textures (existing CPU decode path can be investigated),
  vertex formats, geometry shaders, clip/cull distance, depth clamp,
  shader translation and presentation. Do not claim features unsupported
  by the device; add emulation only where semantics are understood.
- Create swapchain, draw/verify a frame and handle lifecycle/resizing.
- Validate on physical iPhone; simulator support differs from device.

Reference: https://github.com/KhronosGroup/MoltenVK/blob/v1.2.11/Docs/MoltenVK_Runtime_UserGuide.md
