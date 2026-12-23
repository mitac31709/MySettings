// Lightweight Vulkan Compute runtime for Loyal Puli 30B (Intel iGPU / AMD / NVIDIA).
// Compiles to libpulivk.so and exposes a minimal C ABI for puli_local.py.

#include <vulkan/vulkan.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr uint32_t MAX_BATCH_W = 8;
constexpr size_t WORK_X_BYTES = MAX_BATCH_W * 24576 * sizeof(float);  // covers K up to 24576
constexpr size_t WORK_Y_BYTES = MAX_BATCH_W * 204800 * sizeof(float); // covers M up to 204800 (lm_head)
constexpr uint32_t MAX_MULTI_MATS = 4;

struct VkBuf {
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    VkDeviceSize size = 0;
    void* mapped = nullptr;
};

struct Matrix {
    uint32_t kind = 0; // 0 = ternary, 1 = quant4, 2 = quant8
    uint32_t M = 0;
    uint32_t K = 0;
    VkBuf q;
    VkBuf g; // ternary only
    VkBuf s; // fp16
    VkBuf d; // fp32
};

struct Context {
    VkInstance instance = VK_NULL_HANDLE;
    VkPhysicalDevice phys = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    uint32_t queue_family = 0;
    uint32_t host_mem_type = UINT32_MAX;
    uint64_t heap_bytes = 0;
    std::string device_name;
    std::string info_json;

    VkCommandPool cmd_pool = VK_NULL_HANDLE;
    VkCommandBuffer cmd_buf = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;

    VkDescriptorSetLayout dsl_rot = VK_NULL_HANDLE;
    VkPipelineLayout pl_rot = VK_NULL_HANDLE;
    VkPipeline pipe_rot = VK_NULL_HANDLE;

    VkDescriptorSetLayout dsl_tern = VK_NULL_HANDLE;
    VkPipelineLayout pl_tern = VK_NULL_HANDLE;
    VkPipeline pipe_tern = VK_NULL_HANDLE;

    VkDescriptorSetLayout dsl_quant = VK_NULL_HANDLE;
    VkPipelineLayout pl_quant = VK_NULL_HANDLE;
    VkPipeline pipe_quant = VK_NULL_HANDLE;

    VkDescriptorPool desc_pool = VK_NULL_HANDLE;
    VkDescriptorSet ds_rot[MAX_MULTI_MATS] = {};
    VkDescriptorSet ds_tern[MAX_MULTI_MATS] = {};
    VkDescriptorSet ds_quant[MAX_MULTI_MATS] = {};

    VkBuf work_x;
    VkBuf work_z[MAX_MULTI_MATS];
    VkBuf work_y[MAX_MULTI_MATS];
};

static uint16_t float_to_fp16(float f) {
    uint32_t bits;
    std::memcpy(&bits, &f, sizeof(bits));
    uint32_t sign = (bits >> 16) & 0x8000u;
    int32_t exp = static_cast<int32_t>((bits >> 23) & 0xFFu) - 127 + 15;
    uint32_t mant = bits & 0x007FFFFFu;
    if (exp <= 0) {
        if (exp < -10) return static_cast<uint16_t>(sign);
        mant |= 0x00800000u;
        uint32_t shift = static_cast<uint32_t>(14 - exp);
        return static_cast<uint16_t>(sign | (mant >> shift));
    }
    if (exp >= 31) {
        return static_cast<uint16_t>(sign | 0x7C00u);
    }
    uint32_t rounded = mant + 0x00001000u;
    if (rounded & 0x00800000u) {
        rounded = 0;
        exp += 1;
        if (exp >= 31) return static_cast<uint16_t>(sign | 0x7C00u);
    }
    return static_cast<uint16_t>(sign | (static_cast<uint32_t>(exp) << 10) | (rounded >> 13));
}

static bool read_file_u32(const std::string& path, std::vector<uint32_t>& out) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return false;
    std::streamsize sz = f.tellg();
    if (sz <= 0 || (sz % 4) != 0) return false;
    f.seekg(0, std::ios::beg);
    out.resize(static_cast<size_t>(sz) / 4);
    return static_cast<bool>(f.read(reinterpret_cast<char*>(out.data()), sz));
}

static bool create_buffer(Context* ctx, VkDeviceSize size, VkBuf& out) {
    out = {};
    VkDeviceSize alloc_sz = std::max<VkDeviceSize>(size, 64);
    VkBufferCreateInfo bci{};
    bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size = alloc_sz;
    bci.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (vkCreateBuffer(ctx->device, &bci, nullptr, &out.buffer) != VK_SUCCESS) {
        return false;
    }

    VkMemoryRequirements req{};
    vkGetBufferMemoryRequirements(ctx->device, out.buffer, &req);

    VkPhysicalDeviceMemoryProperties mp{};
    vkGetPhysicalDeviceMemoryProperties(ctx->phys, &mp);

    uint32_t chosen = UINT32_MAX;
    // Prefer HOST_VISIBLE | HOST_COHERENT | DEVICE_LOCAL (Intel UMA), fallback to HOST_VISIBLE | HOST_COHERENT.
    const VkMemoryPropertyFlags ideal =
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkMemoryPropertyFlags fallback =
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

    for (uint32_t pass = 0; pass < 2 && chosen == UINT32_MAX; ++pass) {
        VkMemoryPropertyFlags want = (pass == 0) ? ideal : fallback;
        for (uint32_t i = 0; i < mp.memoryTypeCount; ++i) {
            if ((req.memoryTypeBits & (1u << i)) && ((mp.memoryTypes[i].propertyFlags & want) == want)) {
                chosen = i;
                break;
            }
        }
    }
    if (chosen == UINT32_MAX) {
        vkDestroyBuffer(ctx->device, out.buffer, nullptr);
        out.buffer = VK_NULL_HANDLE;
        return false;
    }

    VkMemoryAllocateInfo mai{};
    mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.allocationSize = req.size;
    mai.memoryTypeIndex = chosen;
    if (vkAllocateMemory(ctx->device, &mai, nullptr, &out.memory) != VK_SUCCESS) {
        vkDestroyBuffer(ctx->device, out.buffer, nullptr);
        out.buffer = VK_NULL_HANDLE;
        return false;
    }
    if (vkBindBufferMemory(ctx->device, out.buffer, out.memory, 0) != VK_SUCCESS) {
        vkFreeMemory(ctx->device, out.memory, nullptr);
        vkDestroyBuffer(ctx->device, out.buffer, nullptr);
        out = {};
        return false;
    }
    if (vkMapMemory(ctx->device, out.memory, 0, alloc_sz, 0, &out.mapped) != VK_SUCCESS) {
        vkFreeMemory(ctx->device, out.memory, nullptr);
        vkDestroyBuffer(ctx->device, out.buffer, nullptr);
        out = {};
        return false;
    }
    out.size = alloc_sz;
    return true;
}

static void destroy_buffer(Context* ctx, VkBuf& b) {
    if (!ctx || ctx->device == VK_NULL_HANDLE) return;
    if (b.mapped && b.memory != VK_NULL_HANDLE) {
        vkUnmapMemory(ctx->device, b.memory);
    }
    if (b.buffer != VK_NULL_HANDLE) {
        vkDestroyBuffer(ctx->device, b.buffer, nullptr);
    }
    if (b.memory != VK_NULL_HANDLE) {
        vkFreeMemory(ctx->device, b.memory, nullptr);
    }
    b = {};
}

static bool create_compute_pipeline(
    Context* ctx,
    const std::string& spv_path,
    uint32_t num_bindings,
    uint32_t push_size,
    VkDescriptorSetLayout& dsl,
    VkPipelineLayout& pl,
    VkPipeline& pipe
) {
    std::vector<uint32_t> code;
    if (!read_file_u32(spv_path, code)) {
        std::fprintf(stderr, "[pulivk] failed to read SPIR-V: %s\n", spv_path.c_str());
        return false;
    }

    VkShaderModuleCreateInfo smci{};
    smci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    smci.codeSize = code.size() * sizeof(uint32_t);
    smci.pCode = code.data();
    VkShaderModule mod = VK_NULL_HANDLE;
    if (vkCreateShaderModule(ctx->device, &smci, nullptr, &mod) != VK_SUCCESS) {
        return false;
    }

    std::vector<VkDescriptorSetLayoutBinding> bindings(num_bindings);
    for (uint32_t i = 0; i < num_bindings; ++i) {
        bindings[i].binding = i;
        bindings[i].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        bindings[i].descriptorCount = 1;
        bindings[i].stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
    }
    VkDescriptorSetLayoutCreateInfo dslci{};
    dslci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    dslci.bindingCount = num_bindings;
    dslci.pBindings = bindings.data();
    if (vkCreateDescriptorSetLayout(ctx->device, &dslci, nullptr, &dsl) != VK_SUCCESS) {
        vkDestroyShaderModule(ctx->device, mod, nullptr);
        return false;
    }

    VkPushConstantRange pcr{};
    pcr.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT;
    pcr.offset = 0;
    pcr.size = push_size;

    VkPipelineLayoutCreateInfo plci{};
    plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    plci.setLayoutCount = 1;
    plci.pSetLayouts = &dsl;
    plci.pushConstantRangeCount = 1;
    plci.pPushConstantRanges = &pcr;
    if (vkCreatePipelineLayout(ctx->device, &plci, nullptr, &pl) != VK_SUCCESS) {
        vkDestroyShaderModule(ctx->device, mod, nullptr);
        return false;
    }

    VkComputePipelineCreateInfo cpci{};
    cpci.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.module = mod;
    cpci.stage.pName = "main";
    cpci.layout = pl;
    VkResult res = vkCreateComputePipelines(ctx->device, VK_NULL_HANDLE, 1, &cpci, nullptr, &pipe);
    vkDestroyShaderModule(ctx->device, mod, nullptr);
    return res == VK_SUCCESS;
}

static void update_desc_set(Context* ctx, VkDescriptorSet ds, const std::vector<VkBuf*>& bufs) {
    std::vector<VkDescriptorBufferInfo> infos(bufs.size());
    std::vector<VkWriteDescriptorSet> writes(bufs.size());
    for (size_t i = 0; i < bufs.size(); ++i) {
        infos[i].buffer = bufs[i]->buffer;
        infos[i].offset = 0;
        infos[i].range = VK_WHOLE_SIZE;
        writes[i].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[i].dstSet = ds;
        writes[i].dstBinding = static_cast<uint32_t>(i);
        writes[i].descriptorCount = 1;
        writes[i].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        writes[i].pBufferInfo = &infos[i];
    }
    vkUpdateDescriptorSets(ctx->device, static_cast<uint32_t>(writes.size()), writes.data(), 0, nullptr);
}

static int run_chunk_multi(
    Context* ctx,
    Matrix** mats,
    uint32_t count,
    const float* x,
    float** ys,
    uint32_t W
) {
    if (count == 0 || count > MAX_MULTI_MATS || W == 0 || W > MAX_BATCH_W) return -1;
    uint32_t K = mats[0]->K;
    for (uint32_t i = 0; i < count; ++i) {
        if (mats[i]->K != K) return -2;
    }

    std::memcpy(ctx->work_x.mapped, x, static_cast<size_t>(W) * K * sizeof(float));

    for (uint32_t i = 0; i < count; ++i) {
        Matrix* m = mats[i];
        update_desc_set(ctx, ctx->ds_rot[i], {&ctx->work_x, &m->d, &ctx->work_z[i]});
        if (m->kind == 0) {
            update_desc_set(ctx, ctx->ds_tern[i], {&ctx->work_z[i], &m->q, &m->g, &m->s, &ctx->work_y[i]});
        } else {
            update_desc_set(ctx, ctx->ds_quant[i], {&ctx->work_z[i], &m->q, &m->s, &ctx->work_y[i]});
        }
    }

    vkResetFences(ctx->device, 1, &ctx->fence);
    vkResetCommandBuffer(ctx->cmd_buf, 0);

    VkCommandBufferBeginInfo bi{};
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    if (vkBeginCommandBuffer(ctx->cmd_buf, &bi) != VK_SUCCESS) return -3;

    // 1. Dispatch rot512 for each matrix (unique diagonal d per matrix).
    vkCmdBindPipeline(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pipe_rot);
    uint32_t rot_groups = W * (K / 512u);
    for (uint32_t i = 0; i < count; ++i) {
        vkCmdBindDescriptorSets(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pl_rot, 0, 1, &ctx->ds_rot[i], 0, nullptr);
        vkCmdPushConstants(ctx->cmd_buf, ctx->pl_rot, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(uint32_t), &K);
        vkCmdDispatch(ctx->cmd_buf, rot_groups, 1, 1);
    }

    // Barrier: rot512 writes -> mv reads.
    VkMemoryBarrier mb{};
    mb.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER;
    mb.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    mb.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    vkCmdPipelineBarrier(
        ctx->cmd_buf,
        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
        VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
        0, 1, &mb, 0, nullptr, 0, nullptr
    );

    // 2. Dispatch tern_mv or quant_mv for each matrix.
    for (uint32_t i = 0; i < count; ++i) {
        Matrix* m = mats[i];
        if (m->kind == 0) {
            struct { uint32_t M, K, W; } pc = {m->M, m->K, W};
            vkCmdBindPipeline(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pipe_tern);
            vkCmdBindDescriptorSets(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pl_tern, 0, 1, &ctx->ds_tern[i], 0, nullptr);
            vkCmdPushConstants(ctx->cmd_buf, ctx->pl_tern, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            vkCmdDispatch(ctx->cmd_buf, (m->M + 3u) / 4u, 1, 1);
        } else {
            struct { uint32_t M, K, W, bits; } pc = {m->M, m->K, W, m->kind == 1 ? 4u : 8u};
            vkCmdBindPipeline(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pipe_quant);
            vkCmdBindDescriptorSets(ctx->cmd_buf, VK_PIPELINE_BIND_POINT_COMPUTE, ctx->pl_quant, 0, 1, &ctx->ds_quant[i], 0, nullptr);
            vkCmdPushConstants(ctx->cmd_buf, ctx->pl_quant, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
            vkCmdDispatch(ctx->cmd_buf, m->M, 1, 1);
        }
    }

    if (vkEndCommandBuffer(ctx->cmd_buf) != VK_SUCCESS) return -4;

    VkSubmitInfo si{};
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &ctx->cmd_buf;
    if (vkQueueSubmit(ctx->queue, 1, &si, ctx->fence) != VK_SUCCESS) return -5;
    if (vkWaitForFences(ctx->device, 1, &ctx->fence, VK_TRUE, UINT64_MAX) != VK_SUCCESS) return -6;

    for (uint32_t i = 0; i < count; ++i) {
        std::memcpy(ys[i], ctx->work_y[i].mapped, static_cast<size_t>(W) * mats[i]->M * sizeof(float));
    }
    return 0;
}

} // namespace

extern "C" {

void* pulivk_init(const char* spv_dir, int prefer_gpu) {
    auto* ctx = new Context();

    VkApplicationInfo ai{};
    ai.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    ai.pApplicationName = "puli-vulkan";
    ai.apiVersion = VK_API_VERSION_1_2;

    VkInstanceCreateInfo ici{};
    ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ici.pApplicationInfo = &ai;
    if (vkCreateInstance(&ici, nullptr, &ctx->instance) != VK_SUCCESS) {
        delete ctx;
        return nullptr;
    }

    uint32_t dev_count = 0;
    vkEnumeratePhysicalDevices(ctx->instance, &dev_count, nullptr);
    if (dev_count == 0) {
        vkDestroyInstance(ctx->instance, nullptr);
        delete ctx;
        return nullptr;
    }
    std::vector<VkPhysicalDevice> devs(dev_count);
    vkEnumeratePhysicalDevices(ctx->instance, &dev_count, devs.data());

    // Score devices: prefer integrated/discrete GPU with compute + 8-bit/16-bit storage.
    int best_score = -1;
    for (VkPhysicalDevice pd : devs) {
        VkPhysicalDeviceProperties props{};
        vkGetPhysicalDeviceProperties(pd, &props);

        uint32_t qf_count = 0;
        vkGetPhysicalDeviceQueueFamilyProperties(pd, &qf_count, nullptr);
        std::vector<VkQueueFamilyProperties> qfs(qf_count);
        vkGetPhysicalDeviceQueueFamilyProperties(pd, &qf_count, qfs.data());
        uint32_t compute_qf = UINT32_MAX;
        for (uint32_t i = 0; i < qf_count; ++i) {
            if (qfs[i].queueFlags & VK_QUEUE_COMPUTE_BIT) {
                compute_qf = i;
                break;
            }
        }
        if (compute_qf == UINT32_MAX) continue;

        int score = 10;
        if (prefer_gpu) {
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) score = 100;
            else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU) score = 90;
            else if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) score = 5;
        } else {
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) score = 100;
        }

        if (score > best_score) {
            best_score = score;
            ctx->phys = pd;
            ctx->queue_family = compute_qf;
            ctx->device_name = props.deviceName;
            VkPhysicalDeviceMemoryProperties mp{};
            vkGetPhysicalDeviceMemoryProperties(pd, &mp);
            uint64_t max_heap = 0;
            for (uint32_t h = 0; h < mp.memoryHeapCount; ++h) {
                max_heap = std::max<uint64_t>(max_heap, mp.memoryHeaps[h].size);
            }
            ctx->heap_bytes = max_heap;
        }
    }

    if (ctx->phys == VK_NULL_HANDLE) {
        vkDestroyInstance(ctx->instance, nullptr);
        delete ctx;
        return nullptr;
    }

    VkPhysicalDeviceVulkan12Features f12{};
    f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    f12.storageBuffer8BitAccess = VK_TRUE;
    f12.shaderInt8 = VK_TRUE;
    f12.shaderFloat16 = VK_TRUE;

    VkPhysicalDevice16BitStorageFeatures f16{};
    f16.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES;
    f16.storageBuffer16BitAccess = VK_TRUE;
    f16.pNext = &f12;

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci{};
    qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qci.queueFamilyIndex = ctx->queue_family;
    qci.queueCount = 1;
    qci.pQueuePriorities = &prio;

    VkDeviceCreateInfo dci{};
    dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.pNext = &f16;
    dci.queueCreateInfoCount = 1;
    dci.pQueueCreateInfos = &qci;
    if (vkCreateDevice(ctx->phys, &dci, nullptr, &ctx->device) != VK_SUCCESS) {
        std::fprintf(stderr, "[pulivk] vkCreateDevice failed on %s\n", ctx->device_name.c_str());
        vkDestroyInstance(ctx->instance, nullptr);
        delete ctx;
        return nullptr;
    }
    vkGetDeviceQueue(ctx->device, ctx->queue_family, 0, &ctx->queue);

    VkCommandPoolCreateInfo cpci{};
    cpci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    cpci.queueFamilyIndex = ctx->queue_family;
    vkCreateCommandPool(ctx->device, &cpci, nullptr, &ctx->cmd_pool);

    VkCommandBufferAllocateInfo cbai{};
    cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    cbai.commandPool = ctx->cmd_pool;
    cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    cbai.commandBufferCount = 1;
    vkAllocateCommandBuffers(ctx->device, &cbai, &ctx->cmd_buf);

    VkFenceCreateInfo fci{};
    fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    vkCreateFence(ctx->device, &fci, nullptr, &ctx->fence);

    std::string dir(spv_dir ? spv_dir : ".");
    bool ok = true;
    ok &= create_compute_pipeline(ctx, dir + "/rot512.spv", 3, sizeof(uint32_t), ctx->dsl_rot, ctx->pl_rot, ctx->pipe_rot);
    ok &= create_compute_pipeline(ctx, dir + "/tern_mv.spv", 5, 3 * sizeof(uint32_t), ctx->dsl_tern, ctx->pl_tern, ctx->pipe_tern);
    ok &= create_compute_pipeline(ctx, dir + "/quant_mv.spv", 4, 4 * sizeof(uint32_t), ctx->dsl_quant, ctx->pl_quant, ctx->pipe_quant);
    if (!ok) {
        std::fprintf(stderr, "[pulivk] failed to create compute pipelines\n");
        return nullptr;
    }

    VkDescriptorPoolSize dps{};
    dps.type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    dps.descriptorCount = MAX_MULTI_MATS * (3 + 5 + 4);
    VkDescriptorPoolCreateInfo dpci{};
    dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    dpci.maxSets = MAX_MULTI_MATS * 3;
    dpci.poolSizeCount = 1;
    dpci.pPoolSizes = &dps;
    vkCreateDescriptorPool(ctx->device, &dpci, nullptr, &ctx->desc_pool);

    auto alloc_sets = [&](VkDescriptorSetLayout dsl, VkDescriptorSet* out) {
        std::vector<VkDescriptorSetLayout> layouts(MAX_MULTI_MATS, dsl);
        VkDescriptorSetAllocateInfo dsai{};
        dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dsai.descriptorPool = ctx->desc_pool;
        dsai.descriptorSetCount = MAX_MULTI_MATS;
        dsai.pSetLayouts = layouts.data();
        return vkAllocateDescriptorSets(ctx->device, &dsai, out) == VK_SUCCESS;
    };
    if (!alloc_sets(ctx->dsl_rot, ctx->ds_rot) ||
        !alloc_sets(ctx->dsl_tern, ctx->ds_tern) ||
        !alloc_sets(ctx->dsl_quant, ctx->ds_quant)) {
        return nullptr;
    }

    if (!create_buffer(ctx, WORK_X_BYTES, ctx->work_x)) return nullptr;
    for (uint32_t i = 0; i < MAX_MULTI_MATS; ++i) {
        if (!create_buffer(ctx, WORK_X_BYTES, ctx->work_z[i])) return nullptr;
        if (!create_buffer(ctx, WORK_Y_BYTES, ctx->work_y[i])) return nullptr;
    }

    std::ostringstream oss;
    oss << "{\"device\":\"" << ctx->device_name << "\",\"heap_bytes\":" << ctx->heap_bytes << "}";
    ctx->info_json = oss.str();
    return ctx;
}

const char* pulivk_device_info(void* vctx) {
    auto* ctx = static_cast<Context*>(vctx);
    return ctx ? ctx->info_json.c_str() : "{}";
}

void pulivk_destroy(void* vctx) {
    auto* ctx = static_cast<Context*>(vctx);
    if (!ctx) return;
    if (ctx->device != VK_NULL_HANDLE) {
        vkDeviceWaitIdle(ctx->device);
        destroy_buffer(ctx, ctx->work_x);
        for (uint32_t i = 0; i < MAX_MULTI_MATS; ++i) {
            destroy_buffer(ctx, ctx->work_z[i]);
            destroy_buffer(ctx, ctx->work_y[i]);
        }
        if (ctx->desc_pool) vkDestroyDescriptorPool(ctx->device, ctx->desc_pool, nullptr);
        if (ctx->pipe_rot) vkDestroyPipeline(ctx->device, ctx->pipe_rot, nullptr);
        if (ctx->pl_rot) vkDestroyPipelineLayout(ctx->device, ctx->pl_rot, nullptr);
        if (ctx->dsl_rot) vkDestroyDescriptorSetLayout(ctx->device, ctx->dsl_rot, nullptr);
        if (ctx->pipe_tern) vkDestroyPipeline(ctx->device, ctx->pipe_tern, nullptr);
        if (ctx->pl_tern) vkDestroyPipelineLayout(ctx->device, ctx->pl_tern, nullptr);
        if (ctx->dsl_tern) vkDestroyDescriptorSetLayout(ctx->device, ctx->dsl_tern, nullptr);
        if (ctx->pipe_quant) vkDestroyPipeline(ctx->device, ctx->pipe_quant, nullptr);
        if (ctx->pl_quant) vkDestroyPipelineLayout(ctx->device, ctx->pl_quant, nullptr);
        if (ctx->dsl_quant) vkDestroyDescriptorSetLayout(ctx->device, ctx->dsl_quant, nullptr);
        if (ctx->fence) vkDestroyFence(ctx->device, ctx->fence, nullptr);
        if (ctx->cmd_pool) vkDestroyCommandPool(ctx->device, ctx->cmd_pool, nullptr);
        vkDestroyDevice(ctx->device, nullptr);
    }
    if (ctx->instance != VK_NULL_HANDLE) {
        vkDestroyInstance(ctx->instance, nullptr);
    }
    delete ctx;
}

void* pulivk_upload_ternary(
    void* vctx,
    uint32_t M,
    uint32_t K,
    const uint8_t* q_base3,
    size_t q_len,
    const uint8_t* s_u8,
    const uint8_t* g_u8,
    const float* r_f32,
    const float* d_f32
) {
    auto* ctx = static_cast<Context*>(vctx);
    if (!ctx || (K % 512) != 0) return nullptr;

    auto* mat = new Matrix();
    mat->kind = 0;
    mat->M = M;
    mat->K = K;

    const size_t n_words = static_cast<size_t>(M) * (K / 16);
    const size_t n_scales = static_cast<size_t>(M) * (K / 128);
    const size_t n_gains = static_cast<size_t>(M) * (K / 64);

    if (!create_buffer(ctx, n_words * sizeof(uint32_t), mat->q) ||
        !create_buffer(ctx, n_gains * sizeof(uint8_t), mat->g) ||
        !create_buffer(ctx, n_scales * sizeof(uint16_t), mat->s) ||
        !create_buffer(ctx, static_cast<size_t>(K) * sizeof(float), mat->d)) {
        destroy_buffer(ctx, mat->q);
        destroy_buffer(ctx, mat->g);
        destroy_buffer(ctx, mat->s);
        destroy_buffer(ctx, mat->d);
        delete mat;
        return nullptr;
    }

    // Recode 5-trits-per-byte base-3 stream into 16 2-bit codes per uint32 in parallel.
    // Lookup table for base-3 byte -> 5 trits (each in {0, 1, 2}).
    static uint8_t lut5[243][5];
    static bool lut_init = false;
    if (!lut_init) {
        for (int b = 0; b < 243; ++b) {
            int x = b;
            for (int j = 0; j < 5; ++j) {
                lut5[b][j] = static_cast<uint8_t>(x % 3);
                x /= 3;
            }
        }
        lut_init = true;
    }

    auto* q_out = static_cast<uint32_t*>(mat->q.mapped);
    auto* s_out = static_cast<uint16_t*>(mat->s.mapped);

    // Precompute exp2((code - 128)/24) table.
    float exp_lut[256];
    for (int c = 0; c < 256; ++c) {
        exp_lut[c] = std::exp2((static_cast<float>(c) - 128.0f) / 24.0f);
    }

    uint32_t n_threads = std::max(1u, std::min(8u, std::thread::hardware_concurrency()));
    std::vector<std::thread> workers;
    workers.reserve(n_threads);
    const size_t k16 = K / 16;
    const size_t k128 = K / 128;

    for (uint32_t tid = 0; tid < n_threads; ++tid) {
        uint32_t r0 = (M * tid) / n_threads;
        uint32_t r1 = (M * (tid + 1)) / n_threads;
        workers.emplace_back([&, r0, r1]() {
            for (uint32_t row = r0; row < r1; ++row) {
                // Fuse scale = exp2((s - 128)/24) * r[row] into fp16.
                float rv = r_f32[row];
                const uint8_t* sr = s_u8 + static_cast<size_t>(row) * k128;
                uint16_t* so = s_out + static_cast<size_t>(row) * k128;
                for (size_t j = 0; j < k128; ++j) {
                    so[j] = float_to_fp16(exp_lut[sr[j]] * rv);
                }

                // Recode row's base-3 weights into 2-bit uint32 words.
                size_t base_idx = static_cast<size_t>(row) * K;
                uint32_t* qo = q_out + static_cast<size_t>(row) * k16;
                for (size_t w = 0; w < k16; ++w) {
                    uint32_t packed = 0;
                    size_t elem = base_idx + w * 16;
                    for (uint32_t j = 0; j < 16; ++j) {
                        size_t idx = elem + j;
                        size_t bidx = idx / 5;
                        uint8_t byte = (bidx < q_len) ? q_base3[bidx] : 121;
                        uint8_t code = (byte < 243) ? lut5[byte][idx % 5] : 1;
                        packed |= (static_cast<uint32_t>(code) << (2u * j));
                    }
                    qo[w] = packed;
                }
            }
        });
    }
    for (auto& th : workers) th.join();

    std::memcpy(mat->g.mapped, g_u8, n_gains);
    std::memcpy(mat->d.mapped, d_f32, static_cast<size_t>(K) * sizeof(float));
    return mat;
}

void* pulivk_upload_quant(
    void* vctx,
    uint32_t M,
    uint32_t K,
    uint32_t bits,
    const uint8_t* q_bytes,
    size_t q_len,
    const uint16_t* s_f16,
    const float* d_f32
) {
    auto* ctx = static_cast<Context*>(vctx);
    if (!ctx || (K % 512) != 0 || (bits != 4 && bits != 8)) return nullptr;

    auto* mat = new Matrix();
    mat->kind = (bits == 4) ? 1 : 2;
    mat->M = M;
    mat->K = K;

    const size_t n_scales = static_cast<size_t>(M) * (K / 64);
    if (!create_buffer(ctx, q_len, mat->q) ||
        !create_buffer(ctx, n_scales * sizeof(uint16_t), mat->s) ||
        !create_buffer(ctx, static_cast<size_t>(K) * sizeof(float), mat->d)) {
        destroy_buffer(ctx, mat->q);
        destroy_buffer(ctx, mat->s);
        destroy_buffer(ctx, mat->d);
        delete mat;
        return nullptr;
    }

    std::memcpy(mat->q.mapped, q_bytes, q_len);
    std::memcpy(mat->s.mapped, s_f16, n_scales * sizeof(uint16_t));
    std::memcpy(mat->d.mapped, d_f32, static_cast<size_t>(K) * sizeof(float));
    return mat;
}

void pulivk_free_matrix(void* vctx, void* vmat) {
    auto* ctx = static_cast<Context*>(vctx);
    auto* mat = static_cast<Matrix*>(vmat);
    if (!ctx || !mat) return;
    destroy_buffer(ctx, mat->q);
    destroy_buffer(ctx, mat->g);
    destroy_buffer(ctx, mat->s);
    destroy_buffer(ctx, mat->d);
    delete mat;
}

int pulivk_linear(void* vctx, void* vmat, const float* x, float* y, uint32_t W) {
    auto* ctx = static_cast<Context*>(vctx);
    auto* mat = static_cast<Matrix*>(vmat);
    if (!ctx || !mat || !x || !y) return -1;
    uint32_t done = 0;
    while (done < W) {
        uint32_t chunk = std::min(W - done, MAX_BATCH_W);
        Matrix* ms[1] = {mat};
        float* ys[1] = {y + static_cast<size_t>(done) * mat->M};
        int rc = run_chunk_multi(ctx, ms, 1, x + static_cast<size_t>(done) * mat->K, ys, chunk);
        if (rc != 0) return rc;
        done += chunk;
    }
    return 0;
}

int pulivk_linear_multi(void* vctx, void** vmats, uint32_t count, const float* x, float** ys, uint32_t W) {
    auto* ctx = static_cast<Context*>(vctx);
    if (!ctx || !vmats || !x || !ys || count == 0 || count > MAX_MULTI_MATS) return -1;
    Matrix* ms[MAX_MULTI_MATS];
    for (uint32_t i = 0; i < count; ++i) ms[i] = static_cast<Matrix*>(vmats[i]);
    uint32_t K = ms[0]->K;

    uint32_t done = 0;
    while (done < W) {
        uint32_t chunk = std::min(W - done, MAX_BATCH_W);
        float* y_ptrs[MAX_MULTI_MATS];
        for (uint32_t i = 0; i < count; ++i) {
            y_ptrs[i] = ys[i] + static_cast<size_t>(done) * ms[i]->M;
        }
        int rc = run_chunk_multi(ctx, ms, count, x + static_cast<size_t>(done) * K, y_ptrs, chunk);
        if (rc != 0) return rc;
        done += chunk;
    }
    return 0;
}

} // extern "C"
