// Hand-written Vulkan writers for AHardwareBuffer-backed pages.
//
// This translation unit deliberately includes the real Vulkan headers, while the
// rest of the native layer talks to ncnn (which ships its own trimmed "simplevk"
// declarations). To keep the two apart, the JNI side hands us opaque pointers to
// the VkDevice / VkQueue that ncnn created, plus the SPIR-V blob of the shader to
// run; everything else is created and destroyed here.
//
// Two entry points share the same machinery:
//   * VeneraAhbWriteWithVulkan   - diagnostic pattern writer (storage image only)
//   * VeneraAhbCopyPackedBuffer  - copies ncnn's packed RGBA8888 GPU buffer into
//                                  the page's AHardwareBuffer (the zero-copy hop)
//
// The copy also rescales: ACNet's 2x result is area-averaged down to the size
// the reader actually draws, so Flutter samples the texture at 1:1 instead of
// minifying a 26 MB surface on the raster thread every frame. See
// waifu2x_ahb_copy.comp.
//
// Nothing is read back to the CPU: the GL side samples the same AHardwareBuffer
// through an EGLImage (see flutter_texture.cpp).

#include <android/hardware_buffer.h>
#include <android/log.h>

#include <vulkan/vulkan.h>
#include <vulkan/vulkan_android.h>

#include <cstdio>
#include <cstring>
#include <mutex>

#define AHB_LOG_TAG "ReaderTexture"
#define AHB_LOGI(...) __android_log_print(ANDROID_LOG_INFO, AHB_LOG_TAG, __VA_ARGS__)
#define AHB_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, AHB_LOG_TAG, __VA_ARGS__)

namespace {

enum class BindingKind {
    // binding 0 = storage image (diagnostic pattern writer)
    kImageOnly,
    // binding 0 = storage buffer holding packed RGBA, binding 1 = storage image
    kBufferAndImage,
};

struct Writer {
    VkDevice device = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    uint32_t queue_family = 0;
    VkShaderModule shader = VK_NULL_HANDLE;
    VkDescriptorSetLayout set_layout = VK_NULL_HANDLE;
    VkPipelineLayout pipeline_layout = VK_NULL_HANDLE;
    VkPipeline pipeline = VK_NULL_HANDLE;
    VkDescriptorPool pool = VK_NULL_HANDLE;
    PFN_vkGetAndroidHardwareBufferPropertiesANDROID get_ahb_props = nullptr;
    bool ready = false;
    bool failed = false;
};

Writer g_pattern_writer;
Writer g_copy_writer;
std::mutex g_pattern_lock;
std::mutex g_copy_lock;

bool Fail(const char* what, VkResult result, char* error, int error_len) {
    AHB_LOGE("%s failed %d", what, static_cast<int>(result));
    snprintf(error, error_len, "%s failed %d", what, static_cast<int>(result));
    return false;
}

bool EnsureReady(Writer& writer, BindingKind kind, void* device, void* queue,
                 unsigned queue_family, const uint32_t* spv, size_t spv_size, char* error,
                 int error_len) {
    if (writer.ready) {
        return true;
    }
    if (writer.failed) {
        snprintf(error, error_len, "vulkan writer unusable");
        return false;
    }
    writer.device = reinterpret_cast<VkDevice>(device);
    writer.queue = reinterpret_cast<VkQueue>(queue);
    writer.queue_family = queue_family;
    const VkDevice vk_device = writer.device;

    writer.get_ahb_props = reinterpret_cast<PFN_vkGetAndroidHardwareBufferPropertiesANDROID>(
        vkGetDeviceProcAddr(vk_device, "vkGetAndroidHardwareBufferPropertiesANDROID"));
    if (writer.get_ahb_props == nullptr) {
        snprintf(error, error_len,
                 "vkGetAndroidHardwareBufferPropertiesANDROID missing: the device was not "
                 "created with VK_ANDROID_external_memory_android_hardware_buffer");
        AHB_LOGE("%s", error);
        writer.failed = true;
        return false;
    }

    VkShaderModuleCreateInfo module_info = {};
    module_info.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    module_info.codeSize = spv_size;
    module_info.pCode = spv;
    VkResult result = vkCreateShaderModule(vk_device, &module_info, nullptr, &writer.shader);
    if (result != VK_SUCCESS) {
        writer.failed = true;
        return Fail("vkCreateShaderModule", result, error, error_len);
    }

    VkDescriptorSetLayoutBinding bindings[2] = {};
    uint32_t binding_count = 1;
    bindings[0].binding = 0;
    bindings[0].descriptorCount = 1;
    bindings[0].stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
    bindings[0].descriptorType = kind == BindingKind::kImageOnly
                                     ? VK_DESCRIPTOR_TYPE_STORAGE_IMAGE
                                     : VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    if (kind == BindingKind::kBufferAndImage) {
        bindings[1].binding = 1;
        bindings[1].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        bindings[1].descriptorCount = 1;
        bindings[1].stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
        binding_count = 2;
    }
    VkDescriptorSetLayoutCreateInfo set_info = {};
    set_info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    set_info.bindingCount = binding_count;
    set_info.pBindings = bindings;
    result = vkCreateDescriptorSetLayout(vk_device, &set_info, nullptr, &writer.set_layout);
    if (result != VK_SUCCESS) {
        writer.failed = true;
        return Fail("vkCreateDescriptorSetLayout", result, error, error_len);
    }

    VkPushConstantRange push_range = {};
    push_range.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
    // 5 dwords: the copy shader takes source and destination dimensions so it
    // can rescale. The pattern writer only reads the first three.
    push_range.size = sizeof(int32_t) * 5;
    VkPipelineLayoutCreateInfo layout_info = {};
    layout_info.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    layout_info.setLayoutCount = 1;
    layout_info.pSetLayouts = &writer.set_layout;
    layout_info.pushConstantRangeCount = 1;
    layout_info.pPushConstantRanges = &push_range;
    result = vkCreatePipelineLayout(vk_device, &layout_info, nullptr, &writer.pipeline_layout);
    if (result != VK_SUCCESS) {
        writer.failed = true;
        return Fail("vkCreatePipelineLayout", result, error, error_len);
    }

    VkComputePipelineCreateInfo pipeline_info = {};
    pipeline_info.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    pipeline_info.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    pipeline_info.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    pipeline_info.stage.module = writer.shader;
    pipeline_info.stage.pName = "main";
    pipeline_info.layout = writer.pipeline_layout;
    result = vkCreateComputePipelines(vk_device, VK_NULL_HANDLE, 1, &pipeline_info, nullptr,
                                      &writer.pipeline);
    if (result != VK_SUCCESS) {
        writer.failed = true;
        return Fail("vkCreateComputePipelines", result, error, error_len);
    }

    VkDescriptorPoolSize pool_sizes[2] = {};
    pool_sizes[0].type = kind == BindingKind::kImageOnly ? VK_DESCRIPTOR_TYPE_STORAGE_IMAGE
                                                        : VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    pool_sizes[0].descriptorCount = 32;
    uint32_t pool_size_count = 1;
    if (kind == BindingKind::kBufferAndImage) {
        pool_sizes[1].type = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        pool_sizes[1].descriptorCount = 32;
        pool_size_count = 2;
    }
    VkDescriptorPoolCreateInfo pool_info = {};
    pool_info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    // Descriptor sets are allocated and freed for every page copy. Without
    // FREE_DESCRIPTOR_SET_BIT, vkFreeDescriptorSets is a no-op and the 32-set
    // pool is exhausted after roughly 32 pages, breaking every later present.
    pool_info.flags = VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT;
    pool_info.maxSets = 32;
    pool_info.poolSizeCount = pool_size_count;
    pool_info.pPoolSizes = pool_sizes;
    result = vkCreateDescriptorPool(vk_device, &pool_info, nullptr, &writer.pool);
    if (result != VK_SUCCESS) {
        writer.failed = true;
        return Fail("vkCreateDescriptorPool", result, error, error_len);
    }

    writer.ready = true;
    AHB_LOGI("%s writer ready (queue family %u)",
             kind == BindingKind::kImageOnly ? "pattern" : "copy", writer.queue_family);
    return true;
}

// Imports the AHardwareBuffer as a storage image we can write to.
bool ImportImage(Writer& writer, AHardwareBuffer* ahb, int width, int height, VkImage* out_image,
                 VkDeviceMemory* out_memory, VkImageView* out_view, char* error,
                 int error_len) {
    const VkDevice vk_device = writer.device;
    VkAndroidHardwareBufferFormatPropertiesANDROID format_props = {};
    format_props.sType = VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_FORMAT_PROPERTIES_ANDROID;
    VkAndroidHardwareBufferPropertiesANDROID props = {};
    props.sType = VK_STRUCTURE_TYPE_ANDROID_HARDWARE_BUFFER_PROPERTIES_ANDROID;
    props.pNext = &format_props;
    writer.get_ahb_props(vk_device, ahb, &props);
    if (props.memoryTypeBits == 0u) {
        snprintf(error, error_len, "hardware buffer reported no memory types");
        return false;
    }
    uint32_t memory_type_index = 0;
    while (memory_type_index < 32u && (props.memoryTypeBits & (1u << memory_type_index)) == 0u) {
        ++memory_type_index;
    }
    if (memory_type_index >= 32u) {
        snprintf(error, error_len, "no usable memory type for the hardware buffer");
        return false;
    }

    VkExternalMemoryImageCreateInfo external_info = {};
    external_info.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
    external_info.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_ANDROID_HARDWARE_BUFFER_BIT_ANDROID;
    VkImageCreateInfo image_info = {};
    image_info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    image_info.pNext = &external_info;
    image_info.imageType = VK_IMAGE_TYPE_2D;
    image_info.format = VK_FORMAT_R8G8B8A8_UNORM;
    image_info.extent.width = static_cast<uint32_t>(width);
    image_info.extent.height = static_cast<uint32_t>(height);
    image_info.extent.depth = 1;
    image_info.mipLevels = 1;
    image_info.arrayLayers = 1;
    image_info.samples = VK_SAMPLE_COUNT_1_BIT;
    image_info.tiling = VK_IMAGE_TILING_OPTIMAL;
    image_info.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    image_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    image_info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    VkResult result = vkCreateImage(vk_device, &image_info, nullptr, out_image);
    if (result != VK_SUCCESS) {
        Fail("vkCreateImage", result, error, error_len);
        return false;
    }
    VkMemoryRequirements requirements = {};
    vkGetImageMemoryRequirements(vk_device, *out_image, &requirements);

    VkImportAndroidHardwareBufferInfoANDROID import_info = {};
    import_info.sType = VK_STRUCTURE_TYPE_IMPORT_ANDROID_HARDWARE_BUFFER_INFO_ANDROID;
    import_info.buffer = ahb;
    VkMemoryDedicatedAllocateInfo dedicated = {};
    dedicated.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
    dedicated.pNext = &import_info;
    dedicated.image = *out_image;
    VkMemoryAllocateInfo allocate_info = {};
    allocate_info.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    allocate_info.pNext = &dedicated;
    allocate_info.allocationSize = requirements.size;
    allocate_info.memoryTypeIndex = memory_type_index;
    result = vkAllocateMemory(vk_device, &allocate_info, nullptr, out_memory);
    if (result != VK_SUCCESS) {
        vkDestroyImage(vk_device, *out_image, nullptr);
        *out_image = VK_NULL_HANDLE;
        Fail("vkAllocateMemory", result, error, error_len);
        return false;
    }
    result = vkBindImageMemory(vk_device, *out_image, *out_memory, 0);
    if (result != VK_SUCCESS) {
        vkFreeMemory(vk_device, *out_memory, nullptr);
        vkDestroyImage(vk_device, *out_image, nullptr);
        *out_memory = VK_NULL_HANDLE;
        *out_image = VK_NULL_HANDLE;
        Fail("vkBindImageMemory", result, error, error_len);
        return false;
    }

    VkImageViewCreateInfo view_info = {};
    view_info.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    view_info.image = *out_image;
    view_info.viewType = VK_IMAGE_VIEW_TYPE_2D;
    view_info.format = VK_FORMAT_R8G8B8A8_UNORM;
    view_info.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    view_info.subresourceRange.levelCount = 1;
    view_info.subresourceRange.layerCount = 1;
    result = vkCreateImageView(vk_device, &view_info, nullptr, out_view);
    if (result != VK_SUCCESS) {
        vkFreeMemory(vk_device, *out_memory, nullptr);
        vkDestroyImage(vk_device, *out_image, nullptr);
        *out_memory = VK_NULL_HANDLE;
        *out_image = VK_NULL_HANDLE;
        Fail("vkCreateImageView", result, error, error_len);
        return false;
    }
    return true;
}

// Runs one dispatch writing into `ahb`, with `src_buffer` bound when the writer
// kind needs it. Blocking: submits and waits for idle.
bool Dispatch(Writer& writer, AHardwareBuffer* ahb, int width, int height, void* src_buffer,
              uint32_t src_size_bytes, uint32_t src_offset_bytes, const int32_t* constants,
              uint32_t constant_count, char* error, int error_len) {
    const VkDevice vk_device = writer.device;
    VkImage image = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkImageView view = VK_NULL_HANDLE;
    if (!ImportImage(writer, ahb, width, height, &image, &memory, &view, error, error_len)) {
        return false;
    }

    VkDescriptorSetAllocateInfo set_allocate = {};
    set_allocate.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
    set_allocate.descriptorPool = writer.pool;
    set_allocate.descriptorSetCount = 1;
    set_allocate.pSetLayouts = &writer.set_layout;
    VkDescriptorSet set = VK_NULL_HANDLE;
    VkResult result = vkAllocateDescriptorSets(vk_device, &set_allocate, &set);
    if (result != VK_SUCCESS) {
        vkDestroyImageView(vk_device, view, nullptr);
        vkFreeMemory(vk_device, memory, nullptr);
        vkDestroyImage(vk_device, image, nullptr);
        Fail("vkAllocateDescriptorSets", result, error, error_len);
        return false;
    }

    VkDescriptorImageInfo image_descriptor = {};
    image_descriptor.imageView = view;
    image_descriptor.imageLayout = VK_IMAGE_LAYOUT_GENERAL;
    VkDescriptorBufferInfo buffer_descriptor = {};
    VkWriteDescriptorSet writes[2] = {};
    uint32_t write_count = 1;
    const bool uses_buffer = src_buffer != nullptr;
    if (uses_buffer) {
        buffer_descriptor.buffer = reinterpret_cast<VkBuffer>(src_buffer);
        buffer_descriptor.offset = 0;
        buffer_descriptor.range = src_size_bytes;
        writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[0].dstSet = set;
        writes[0].dstBinding = 0;
        writes[0].descriptorCount = 1;
        writes[0].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        writes[0].pBufferInfo = &buffer_descriptor;
        writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[1].dstSet = set;
        writes[1].dstBinding = 1;
        writes[1].descriptorCount = 1;
        writes[1].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        writes[1].pImageInfo = &image_descriptor;
        write_count = 2;
    } else {
        writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[0].dstSet = set;
        writes[0].dstBinding = 0;
        writes[0].descriptorCount = 1;
        writes[0].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
        writes[0].pImageInfo = &image_descriptor;
    }
    vkUpdateDescriptorSets(vk_device, write_count, writes, 0, nullptr);

    VkCommandPoolCreateInfo command_pool_info = {};
    command_pool_info.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    command_pool_info.flags = VK_COMMAND_POOL_CREATE_TRANSIENT_BIT;
    command_pool_info.queueFamilyIndex = writer.queue_family;
    VkCommandPool command_pool = VK_NULL_HANDLE;
    result = vkCreateCommandPool(vk_device, &command_pool_info, nullptr, &command_pool);
    if (result != VK_SUCCESS) {
        vkFreeDescriptorSets(vk_device, writer.pool, 1, &set);
        vkDestroyImageView(vk_device, view, nullptr);
        vkFreeMemory(vk_device, memory, nullptr);
        vkDestroyImage(vk_device, image, nullptr);
        Fail("vkCreateCommandPool", result, error, error_len);
        return false;
    }

    VkCommandBufferAllocateInfo command_info = {};
    command_info.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    command_info.commandPool = command_pool;
    command_info.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    command_info.commandBufferCount = 1;
    VkCommandBuffer command = VK_NULL_HANDLE;
    vkAllocateCommandBuffers(vk_device, &command_info, &command);

    VkCommandBufferBeginInfo begin_info = {};
    begin_info.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    begin_info.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    vkBeginCommandBuffer(command, &begin_info);

    VkImageMemoryBarrier barrier = {};
    barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    barrier.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    barrier.newLayout = VK_IMAGE_LAYOUT_GENERAL;
    barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.image = image;
    barrier.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    barrier.subresourceRange.levelCount = 1;
    barrier.subresourceRange.layerCount = 1;
    barrier.dstAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, nullptr, 0, nullptr, 1,
                         &barrier);

    vkCmdBindPipeline(command, VK_PIPELINE_BIND_POINT_COMPUTE, writer.pipeline);
    vkCmdBindDescriptorSets(command, VK_PIPELINE_BIND_POINT_COMPUTE, writer.pipeline_layout, 0,
                            1, &set, 0, nullptr);
    vkCmdPushConstants(command, writer.pipeline_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0,
                       sizeof(int32_t) * constant_count, constants);
    vkCmdDispatch(command, (static_cast<uint32_t>(width) + 7) / 8,
                  (static_cast<uint32_t>(height) + 7) / 8, 1);

    VkImageMemoryBarrier release = barrier;
    release.oldLayout = VK_IMAGE_LAYOUT_GENERAL;
    release.newLayout = VK_IMAGE_LAYOUT_GENERAL;
    release.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    release.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT;
    vkCmdPipelineBarrier(command, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr, 0, nullptr, 1,
                         &release);
    vkEndCommandBuffer(command);

    VkSubmitInfo submit_info = {};
    submit_info.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    submit_info.commandBufferCount = 1;
    submit_info.pCommandBuffers = &command;
    result = vkQueueSubmit(writer.queue, 1, &submit_info, VK_NULL_HANDLE);
    if (result == VK_SUCCESS) {
        result = vkQueueWaitIdle(writer.queue);
    }

    vkDestroyCommandPool(vk_device, command_pool, nullptr);
    vkFreeDescriptorSets(vk_device, writer.pool, 1, &set);
    vkDestroyImageView(vk_device, view, nullptr);
    vkFreeMemory(vk_device, memory, nullptr);
    vkDestroyImage(vk_device, image, nullptr);

    if (result != VK_SUCCESS) {
        Fail("vkQueueSubmit/vkQueueWaitIdle", result, error, error_len);
        return false;
    }
    return true;
}

}  // namespace

// Diagnostic pattern writer: proves a compute shader can write the AHB.
// Returns 0 on success, otherwise writes the reason into `error`.
extern "C" int VeneraAhbWriteWithVulkan(void* device, void* queue, unsigned queue_family,
                                        AHardwareBuffer* ahb, int width, int height,
                                        int phase, const uint32_t* spv, size_t spv_size,
                                        char* error, int error_len) {
    if (error == nullptr || error_len <= 0) {
        return -1;
    }
    error[0] = '\0';
    std::lock_guard<std::mutex> guard(g_pattern_lock);
    if (!EnsureReady(g_pattern_writer, BindingKind::kImageOnly, device, queue, queue_family, spv,
                     spv_size, error, error_len)) {
        return -1;
    }
    const int32_t constants[3] = {width, height, phase};
    if (!Dispatch(g_pattern_writer, ahb, width, height, nullptr, 0, 0, constants, 3, error,
                  error_len)) {
        return -1;
    }
    return 0;
}

// Copies ncnn's packed RGBA8888 GPU buffer into the hardware buffer, rescaling
// from src_w x src_h down to dst_w x dst_h in the same pass. `src_offset_bytes`
// is the buffer offset reported by ncnn::VkMat. Passing dst == src skips the
// rescale (every tap has weight one).
extern "C" int VeneraAhbCopyPackedBuffer(void* device, void* queue, unsigned queue_family,
                                         AHardwareBuffer* ahb, int src_w, int src_h, int dst_w,
                                         int dst_h, void* src_buffer, uint32_t src_size_bytes,
                                         uint32_t src_offset_bytes, const uint32_t* spv,
                                         size_t spv_size, char* error, int error_len) {
    if (error == nullptr || error_len <= 0 || src_buffer == nullptr) {
        return -1;
    }
    if (src_w <= 0 || src_h <= 0 || dst_w <= 0 || dst_h <= 0) {
        snprintf(error, error_len, "bad dimensions %dx%d -> %dx%d", src_w, src_h, dst_w, dst_h);
        return -1;
    }
    error[0] = '\0';
    std::lock_guard<std::mutex> guard(g_copy_lock);
    if (!EnsureReady(g_copy_writer, BindingKind::kBufferAndImage, device, queue, queue_family,
                     spv, spv_size, error, error_len)) {
        return -1;
    }
    // The copy shader indexes the buffer in 32-bit words, so fold ncnn's byte
    // offset into the push constant and bind the whole buffer from byte 0.
    const int32_t constants[5] = {src_w, src_h, static_cast<int32_t>(src_offset_bytes / 4u), dst_w,
                                  dst_h};
    if (!Dispatch(g_copy_writer, ahb, dst_w, dst_h, src_buffer,
                  src_size_bytes + src_offset_bytes, src_offset_bytes, constants, 5, error,
                  error_len)) {
        return -1;
    }
    return 0;
}
