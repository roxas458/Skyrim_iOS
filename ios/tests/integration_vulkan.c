#include <vulkan/vulkan.h>
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL skyrim_ios_vk_get_instance_proc_addr(VkInstance i,const char *name) {return vkGetInstanceProcAddr(i,name);}
