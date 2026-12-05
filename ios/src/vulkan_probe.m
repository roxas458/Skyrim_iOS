#import "vulkan_probe.h"
#import <QuartzCore/CAMetalLayer.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#ifdef SKYRIM_MOLTENVK
#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan.h>

static int has_extension(const VkExtensionProperties *props, uint32_t count,
                         const char *name) {
    for (uint32_t i = 0; i < count; ++i)
        if (!strcmp(props[i].extensionName, name)) return 1;
    return 0;
}
static VkExtensionProperties *extensions(VkPhysicalDevice physical,
                                        uint32_t *count, VkResult *status) {
    *count = 0;
    *status = physical ? vkEnumerateDeviceExtensionProperties(physical, NULL, count, NULL)
                       : vkEnumerateInstanceExtensionProperties(NULL, count, NULL);
    if (*status != VK_SUCCESS) return NULL;
    VkExtensionProperties *p = calloc(*count ? *count : 1, sizeof(*p));
    if (!p) { *status = VK_ERROR_OUT_OF_HOST_MEMORY; return NULL; }
    *status = physical ? vkEnumerateDeviceExtensionProperties(physical, NULL, count, p)
                       : vkEnumerateInstanceExtensionProperties(NULL, count, p);
    if (*status != VK_SUCCESS) { free(p); return NULL; }
    return p;
}

SkyrimVulkanProbe skyrim_vulkan_probe(const void *metal_layer) {
    SkyrimVulkanProbe r = {0};
    r.compiled = 1;
    VkInstance instance = VK_NULL_HANDLE;
    VkSurfaceKHR surface = VK_NULL_HANDLE;
    VkPhysicalDevice *physicals = NULL, physical = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    VkExtensionProperties *props = NULL;
    VkQueueFamilyProperties *queues = NULL;
    void *mapped = NULL;
    uint32_t count = 0, family = UINT32_MAX;
    VkResult status = VK_SUCCESS;
#define TRY(call) do { status = (call); if (status != VK_SUCCESS) goto done; } while (0)
    props = extensions(VK_NULL_HANDLE, &count, &status);
    if (!props) goto done;
    if (!has_extension(props, count, VK_KHR_SURFACE_EXTENSION_NAME) ||
        !has_extension(props, count, VK_EXT_METAL_SURFACE_EXTENSION_NAME)) {
        status = VK_ERROR_EXTENSION_NOT_PRESENT; goto done;
    }
    const char *instance_exts[3] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_EXT_METAL_SURFACE_EXTENSION_NAME};
    uint32_t instance_count = 2;
    VkInstanceCreateFlags flags = 0;
    if (has_extension(props, count, VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) {
        instance_exts[instance_count++] = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
        flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
        r.portability_enumeration = 1;
    }
    free(props); props = NULL;
    VkApplicationInfo app = {.sType=VK_STRUCTURE_TYPE_APPLICATION_INFO,
        .pApplicationName="Skyrim iOS diagnostic", .apiVersion=VK_API_VERSION_1_1};
    VkInstanceCreateInfo ci = {.sType=VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .flags=flags, .pApplicationInfo=&app, .enabledExtensionCount=instance_count,
        .ppEnabledExtensionNames=instance_exts};
    TRY(vkCreateInstance(&ci, NULL, &instance));
    r.instance = 1;
    PFN_vkCreateMetalSurfaceEXT create_surface = (PFN_vkCreateMetalSurfaceEXT)
        vkGetInstanceProcAddr(instance, "vkCreateMetalSurfaceEXT");
    if (!create_surface || !metal_layer) { status = VK_ERROR_INITIALIZATION_FAILED; goto done; }
    VkMetalSurfaceCreateInfoEXT si = {.sType=VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
        .pLayer=(__bridge CAMetalLayer *)metal_layer};
    TRY(create_surface(instance, &si, NULL, &surface));
    r.surface = 1;
    TRY(vkEnumeratePhysicalDevices(instance, &count, NULL));
    if (!count) { status = VK_ERROR_INITIALIZATION_FAILED; goto done; }
    physicals = calloc(count, sizeof(*physicals));
    if (!physicals) { status = VK_ERROR_OUT_OF_HOST_MEMORY; goto done; }
    TRY(vkEnumeratePhysicalDevices(instance, &count, physicals));
    for (uint32_t i = 0; i < count && !physical; ++i) {
        uint32_t n = 0;
        vkGetPhysicalDeviceQueueFamilyProperties(physicals[i], &n, NULL);
        queues = calloc(n ? n : 1, sizeof(*queues));
        if (!queues) { status = VK_ERROR_OUT_OF_HOST_MEMORY; goto done; }
        vkGetPhysicalDeviceQueueFamilyProperties(physicals[i], &n, queues);
        for (uint32_t q = 0; q < n; ++q) {
            VkBool32 present = VK_FALSE;
            if (!(queues[q].queueFlags & VK_QUEUE_GRAPHICS_BIT) || !queues[q].queueCount) continue;
            if (vkGetPhysicalDeviceSurfaceSupportKHR(physicals[i], q, surface, &present) == VK_SUCCESS && present) {
                physical = physicals[i]; family = q; break;
            }
        }
        free(queues); queues = NULL;
    }
    if (!physical) { status = VK_ERROR_INITIALIZATION_FAILED; goto done; }
    r.physical_device = r.present_queue = 1;
    VkPhysicalDeviceProperties gpu;
    VkPhysicalDeviceFeatures features;
    vkGetPhysicalDeviceProperties(physical, &gpu);
    vkGetPhysicalDeviceFeatures(physical, &features);
    snprintf(r.gpu, sizeof(r.gpu), "%s", gpu.deviceName);
    r.api_version = gpu.apiVersion;
    r.bc_texture = features.textureCompressionBC;
    r.geometry_shader = features.geometryShader;
    r.depth_clamp = features.depthClamp;
    r.shader_clip_distance = features.shaderClipDistance;
    r.shader_cull_distance = features.shaderCullDistance;
    props = extensions(physical, &count, &status);
    if (!props) goto done;
    if (!has_extension(props, count, VK_KHR_SWAPCHAIN_EXTENSION_NAME)) {
        status = VK_ERROR_EXTENSION_NOT_PRESENT; goto done;
    }
    const char *device_exts[3] = {VK_KHR_SWAPCHAIN_EXTENSION_NAME};
    uint32_t device_count = 1;
    /* Use the literal: portability subset is exposed by beta headers. */
    if (has_extension(props, count, "VK_KHR_portability_subset")) {
        r.portability_subset = 1;
        device_exts[device_count++] = "VK_KHR_portability_subset";
    }
    if (has_extension(props, count, VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME)) {
        r.image_format_list = 1;
        device_exts[device_count++] = VK_KHR_IMAGE_FORMAT_LIST_EXTENSION_NAME;
    }
    free(props); props = NULL;
    float priority = 1.0f;
    VkDeviceQueueCreateInfo qi = {.sType=VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueFamilyIndex=family, .queueCount=1, .pQueuePriorities=&priority};
    VkDeviceCreateInfo di = {.sType=VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount=1, .pQueueCreateInfos=&qi,
        .enabledExtensionCount=device_count, .ppEnabledExtensionNames=device_exts};
    TRY(vkCreateDevice(physical, &di, NULL, &device));
    r.device = 1;

    /* GPU command submission/readback: not a rendered or presented frame. */
    VkQueue queue;
    vkGetDeviceQueue(device, family, 0, &queue);
    VkBufferCreateInfo bi = {.sType=VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size=4096, .usage=VK_BUFFER_USAGE_TRANSFER_DST_BIT, .sharingMode=VK_SHARING_MODE_EXCLUSIVE};
    TRY(vkCreateBuffer(device, &bi, NULL, &buffer));
    VkMemoryRequirements req;
    VkPhysicalDeviceMemoryProperties mp;
    vkGetBufferMemoryRequirements(device, buffer, &req);
    vkGetPhysicalDeviceMemoryProperties(physical, &mp);
    uint32_t index = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; ++i) {
        VkMemoryPropertyFlags needed = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        if ((req.memoryTypeBits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & needed) == needed) {
            index = i; break;
        }
    }
    if (index == UINT32_MAX) { status = VK_ERROR_FEATURE_NOT_PRESENT; goto done; }
    VkMemoryAllocateInfo ai = {.sType=VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize=req.size, .memoryTypeIndex=index};
    TRY(vkAllocateMemory(device, &ai, NULL, &memory));
    TRY(vkBindBufferMemory(device, buffer, memory, 0));
    VkCommandPoolCreateInfo pi = {.sType=VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex=family};
    TRY(vkCreateCommandPool(device, &pi, NULL, &pool));
    VkCommandBuffer cmd;
    VkCommandBufferAllocateInfo cai = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool=pool, .level=VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount=1};
    TRY(vkAllocateCommandBuffers(device, &cai, &cmd));
    VkCommandBufferBeginInfo begin = {.sType=VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags=VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT};
    TRY(vkBeginCommandBuffer(cmd, &begin));
    vkCmdFillBuffer(cmd, buffer, 0, 4096, 0x534b5952u);
    VkBufferMemoryBarrier barrier = {.sType=VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,
        .srcAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask=VK_ACCESS_HOST_READ_BIT,
        .srcQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED,
        .buffer=buffer, .offset=0, .size=4096};
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                         0, 0, NULL, 1, &barrier, 0, NULL);
    TRY(vkEndCommandBuffer(cmd));
    VkFenceCreateInfo fi = {.sType=VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    TRY(vkCreateFence(device, &fi, NULL, &fence));
    VkSubmitInfo submit = {.sType=VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount=1, .pCommandBuffers=&cmd};
    TRY(vkQueueSubmit(queue, 1, &submit, fence));
    TRY(vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_C(5000000000)));
    TRY(vkMapMemory(device, memory, 0, 4096, 0, &mapped));
    r.transfer = 1;
    for (unsigned i = 0; i < 1024; ++i)
        if (((const uint32_t *)mapped)[i] != 0x534b5952u) { r.transfer = 0; break; }
    if (!r.transfer) status = VK_ERROR_UNKNOWN;
done:
    r.error = status;
    if (device) {
        vkDeviceWaitIdle(device);
        if (mapped) vkUnmapMemory(device, memory);
        if (fence) vkDestroyFence(device, fence, NULL);
        if (pool) vkDestroyCommandPool(device, pool, NULL);
        if (buffer) vkDestroyBuffer(device, buffer, NULL);
        if (memory) vkFreeMemory(device, memory, NULL);
        vkDestroyDevice(device, NULL);
    }
    if (surface) vkDestroySurfaceKHR(instance, surface, NULL);
    if (instance) vkDestroyInstance(instance, NULL);
    free(props); free(physicals); free(queues);
    return r;
#undef TRY
}
#else
SkyrimVulkanProbe skyrim_vulkan_probe(const void *metal_layer) {
    (void)metal_layer;
    SkyrimVulkanProbe r = {0};
    return r;
}
#endif
