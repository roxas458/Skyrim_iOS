#pragma once
#include <stdint.h>
typedef struct {
    int compiled, instance, physical_device, surface, present_queue, device, transfer;
    int portability_enumeration, portability_subset, image_format_list, bc_texture;
    int geometry_shader, depth_clamp, shader_clip_distance, shader_cull_distance;
    int32_t error;
    uint32_t api_version;
    char gpu[256];
} SkyrimVulkanProbe;
/* Pass a CAMetalLayer pointer from UIKit on the main thread; never share
 * this layer with a simultaneous Metal renderer. */
SkyrimVulkanProbe skyrim_vulkan_probe(const void *metal_layer);
