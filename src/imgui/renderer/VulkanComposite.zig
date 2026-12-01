//! Vulkan's HDR: ImGui draws as SDR into an 8-bit image of ours, then one pass converts that onto the
//! game's HDR image. Blending's then done the way SDR does it, so see-through things look the same as
//! out of the game.

const Composite = @This();

const std = @import("std");

const c = @import("../root.zig").c;
const hdr = @import("hdr.zig");

/// `s` is the renderer's state: its device, `fns`, `extent`, game pass, output and device memory.
image: c.VkImage = zero(c.VkImage),
memory: c.VkDeviceMemory = zero(c.VkDeviceMemory),
view: c.VkImageView = zero(c.VkImageView),
sampler: c.VkSampler = zero(c.VkSampler),
/// ImGui's pipeline's made for this, so it draws into the image.
render_pass: c.VkRenderPass = zero(c.VkRenderPass),
framebuffer: c.VkFramebuffer = zero(c.VkFramebuffer),
set_layout: c.VkDescriptorSetLayout = zero(c.VkDescriptorSetLayout),
pool: c.VkDescriptorPool = zero(c.VkDescriptorPool),
set: c.VkDescriptorSet = zero(c.VkDescriptorSet),
layout: c.VkPipelineLayout = zero(c.VkPipelineLayout),
pipeline: c.VkPipeline = zero(c.VkPipeline),
width: u32 = 0,
height: u32 = 0,

fn zero(comptime T: type) T {
    return std.mem.zeroes(T);
}

fn isNull(h: anytype) bool {
    return switch (@typeInfo(@TypeOf(h))) {
        .optional => h == null,
        .int => h == 0,
        else => @compileError("not a Vulkan handle"),
    };
}

fn ok(result: c.VkResult) bool {
    return result >= 0;
}

const format = c.VK_FORMAT_R8G8B8A8_UNORM;

pub fn create(s: anytype) !Composite {
    var self: Composite = .{ .width = s.extent.width, .height = s.extent.height };
    errdefer self.destroy(s);
    const f = s.fns;
    const device = s.cDevice();

    var image_info = std.mem.zeroes(c.VkImageCreateInfo);
    image_info.sType = c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    image_info.imageType = c.VK_IMAGE_TYPE_2D;
    image_info.format = format;
    image_info.extent = .{ .width = self.width, .height = self.height, .depth = 1 };
    image_info.mipLevels = 1;
    image_info.arrayLayers = 1;
    image_info.samples = c.VK_SAMPLE_COUNT_1_BIT;
    image_info.tiling = c.VK_IMAGE_TILING_OPTIMAL;
    image_info.usage = c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT;
    image_info.sharingMode = c.VK_SHARING_MODE_EXCLUSIVE;
    image_info.initialLayout = c.VK_IMAGE_LAYOUT_UNDEFINED;
    if (!ok(f.vkCreateImage(device, &image_info, null, &self.image))) return error.VulkanCallFailed;
    var needs = std.mem.zeroes(c.VkMemoryRequirements);
    f.vkGetImageMemoryRequirements(device, self.image, &needs);
    const memory_type = s.deviceMemoryType(needs.memoryTypeBits) orelse return error.NoMemoryType;
    var alloc = std.mem.zeroes(c.VkMemoryAllocateInfo);
    alloc.sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    alloc.allocationSize = needs.size;
    alloc.memoryTypeIndex = memory_type;
    if (!ok(f.vkAllocateMemory(device, &alloc, null, &self.memory))) return error.VulkanCallFailed;
    if (!ok(f.vkBindImageMemory(device, self.image, self.memory, 0))) return error.VulkanCallFailed;

    var view_info = std.mem.zeroes(c.VkImageViewCreateInfo);
    view_info.sType = c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    view_info.image = self.image;
    view_info.viewType = c.VK_IMAGE_VIEW_TYPE_2D;
    view_info.format = format;
    view_info.subresourceRange = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 };
    if (!ok(f.vkCreateImageView(device, &view_info, null, &self.view))) return error.VulkanCallFailed;

    var sampler_info = std.mem.zeroes(c.VkSamplerCreateInfo);
    sampler_info.sType = c.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    sampler_info.magFilter = c.VK_FILTER_NEAREST;
    sampler_info.minFilter = c.VK_FILTER_NEAREST;
    sampler_info.addressModeU = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sampler_info.addressModeV = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sampler_info.addressModeW = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    if (!ok(f.vkCreateSampler(device, &sampler_info, null, &self.sampler))) return error.VulkanCallFailed;

    try self.createRenderPass(s);
    var fb_info = std.mem.zeroes(c.VkFramebufferCreateInfo);
    fb_info.sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
    fb_info.renderPass = self.render_pass;
    fb_info.attachmentCount = 1;
    fb_info.pAttachments = &self.view;
    fb_info.width = self.width;
    fb_info.height = self.height;
    fb_info.layers = 1;
    if (!ok(f.vkCreateFramebuffer(device, &fb_info, null, &self.framebuffer))) return error.VulkanCallFailed;

    // One sampled image for the conversion
    const binding: c.VkDescriptorSetLayoutBinding = .{
        .binding = 0,
        .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
        .descriptorCount = 1,
        .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT,
        .pImmutableSamplers = &self.sampler,
    };
    var set_layout_info = std.mem.zeroes(c.VkDescriptorSetLayoutCreateInfo);
    set_layout_info.sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    set_layout_info.bindingCount = 1;
    set_layout_info.pBindings = &binding;
    if (!ok(f.vkCreateDescriptorSetLayout(device, &set_layout_info, null, &self.set_layout))) return error.VulkanCallFailed;
    const pool_size: c.VkDescriptorPoolSize = .{ .type = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1 };
    var pool_info = std.mem.zeroes(c.VkDescriptorPoolCreateInfo);
    pool_info.sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
    pool_info.maxSets = 1;
    pool_info.poolSizeCount = 1;
    pool_info.pPoolSizes = &pool_size;
    if (!ok(f.vkCreateDescriptorPool(device, &pool_info, null, &self.pool))) return error.VulkanCallFailed;
    var set_info = std.mem.zeroes(c.VkDescriptorSetAllocateInfo);
    set_info.sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
    set_info.descriptorPool = self.pool;
    set_info.descriptorSetCount = 1;
    set_info.pSetLayouts = &self.set_layout;
    if (!ok(f.vkAllocateDescriptorSets(device, &set_info, &self.set))) return error.VulkanCallFailed;
    const image_desc: c.VkDescriptorImageInfo = .{ .sampler = self.sampler, .imageView = self.view, .imageLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
    var write = std.mem.zeroes(c.VkWriteDescriptorSet);
    write.sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    write.dstSet = self.set;
    write.dstBinding = 0;
    write.descriptorCount = 1;
    write.descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    write.pImageInfo = &image_desc;
    f.vkUpdateDescriptorSets(device, 1, &write, 0, null);

    var layout_info = std.mem.zeroes(c.VkPipelineLayoutCreateInfo);
    layout_info.sType = c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    layout_info.setLayoutCount = 1;
    layout_info.pSetLayouts = &self.set_layout;
    if (!ok(f.vkCreatePipelineLayout(device, &layout_info, null, &self.layout))) return error.VulkanCallFailed;
    try self.makePipeline(s);
    return self;
}

/// Cleared each frame and left for sampling. The dependencies order it against last frame's
/// conversion reading it and this frame's.
fn createRenderPass(self: *Composite, s: anytype) !void {
    var attachment = std.mem.zeroes(c.VkAttachmentDescription);
    attachment.format = format;
    attachment.samples = c.VK_SAMPLE_COUNT_1_BIT;
    attachment.loadOp = c.VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachment.storeOp = c.VK_ATTACHMENT_STORE_OP_STORE;
    attachment.stencilLoadOp = c.VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachment.stencilStoreOp = c.VK_ATTACHMENT_STORE_OP_DONT_CARE;
    attachment.initialLayout = c.VK_IMAGE_LAYOUT_UNDEFINED;
    attachment.finalLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    const reference: c.VkAttachmentReference = .{ .attachment = 0, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    var subpass = std.mem.zeroes(c.VkSubpassDescription);
    subpass.pipelineBindPoint = c.VK_PIPELINE_BIND_POINT_GRAPHICS;
    subpass.colorAttachmentCount = 1;
    subpass.pColorAttachments = &reference;
    var dependencies = std.mem.zeroes([2]c.VkSubpassDependency);
    dependencies[0].srcSubpass = c.VK_SUBPASS_EXTERNAL;
    dependencies[0].dstSubpass = 0;
    dependencies[0].srcStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    dependencies[0].dstStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    dependencies[0].srcAccessMask = c.VK_ACCESS_SHADER_READ_BIT;
    dependencies[0].dstAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT | c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    dependencies[1].srcSubpass = 0;
    dependencies[1].dstSubpass = c.VK_SUBPASS_EXTERNAL;
    dependencies[1].srcStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    dependencies[1].dstStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    dependencies[1].srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
    dependencies[1].dstAccessMask = c.VK_ACCESS_SHADER_READ_BIT;
    var info = std.mem.zeroes(c.VkRenderPassCreateInfo);
    info.sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    info.attachmentCount = 1;
    info.pAttachments = &attachment;
    info.subpassCount = 1;
    info.pSubpasses = &subpass;
    info.dependencyCount = dependencies.len;
    info.pDependencies = &dependencies;
    if (!ok(s.fns.vkCreateRenderPass(s.cDevice(), &info, null, &self.render_pass))) return error.VulkanCallFailed;
}

/// For the game's pass, specialized for the output. Remade when that changes.
pub fn makePipeline(self: *Composite, s: anytype) !void {
    const f = s.fns;
    const device = s.cDevice();
    if (!isNull(self.pipeline)) f.vkDestroyPipeline(device, self.pipeline, null);
    self.pipeline = zero(c.VkPipeline);

    var vert = zero(c.VkShaderModule);
    var frag = zero(c.VkShaderModule);
    defer if (!isNull(vert)) f.vkDestroyShaderModule(device, vert, null);
    defer if (!isNull(frag)) f.vkDestroyShaderModule(device, frag, null);
    for ([_]struct { []const u32, *c.VkShaderModule }{ .{ &hdr.composite_vert, &vert }, .{ &hdr.composite_frag, &frag } }) |shader| {
        var info = std.mem.zeroes(c.VkShaderModuleCreateInfo);
        info.sType = c.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        info.codeSize = shader[0].len * @sizeOf(u32);
        info.pCode = shader[0].ptr;
        if (!ok(f.vkCreateShaderModule(device, &info, null, shader[1]))) return error.VulkanCallFailed;
    }

    const constants = extern struct { mode: i32, white: f32 }{ .mode = s.output.mode(), .white = s.output.sdr_white_nits };
    const entries = [_]c.VkSpecializationMapEntry{
        .{ .constantID = 0, .offset = 0, .size = 4 },
        .{ .constantID = 1, .offset = 4, .size = 4 },
    };
    const specialization: c.VkSpecializationInfo = .{ .mapEntryCount = entries.len, .pMapEntries = &entries, .dataSize = @sizeOf(@TypeOf(constants)), .pData = &constants };
    var stages = std.mem.zeroes([2]c.VkPipelineShaderStageCreateInfo);
    for (&stages, [_]c.VkShaderStageFlagBits{ c.VK_SHADER_STAGE_VERTEX_BIT, c.VK_SHADER_STAGE_FRAGMENT_BIT }, [_]c.VkShaderModule{ vert, frag }) |*stage, kind, module| {
        stage.sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stage.stage = kind;
        stage.module = module;
        stage.pName = @ptrCast("main");
    }
    stages[1].pSpecializationInfo = &specialization;

    var vertex_input = std.mem.zeroes(c.VkPipelineVertexInputStateCreateInfo);
    vertex_input.sType = c.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    var assembly = std.mem.zeroes(c.VkPipelineInputAssemblyStateCreateInfo);
    assembly.sType = c.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    assembly.topology = c.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    var viewport = std.mem.zeroes(c.VkPipelineViewportStateCreateInfo);
    viewport.sType = c.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    viewport.viewportCount = 1;
    viewport.scissorCount = 1;
    var raster = std.mem.zeroes(c.VkPipelineRasterizationStateCreateInfo);
    raster.sType = c.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    raster.polygonMode = c.VK_POLYGON_MODE_FILL;
    raster.cullMode = c.VK_CULL_MODE_NONE;
    raster.frontFace = c.VK_FRONT_FACE_COUNTER_CLOCKWISE;
    raster.lineWidth = 1;
    var multisample = std.mem.zeroes(c.VkPipelineMultisampleStateCreateInfo);
    multisample.sType = c.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    multisample.rasterizationSamples = c.VK_SAMPLE_COUNT_1_BIT;
    // Premultiplied
    var attachment = std.mem.zeroes(c.VkPipelineColorBlendAttachmentState);
    attachment.blendEnable = c.VK_TRUE;
    attachment.srcColorBlendFactor = c.VK_BLEND_FACTOR_ONE;
    attachment.dstColorBlendFactor = c.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    attachment.colorBlendOp = c.VK_BLEND_OP_ADD;
    attachment.srcAlphaBlendFactor = c.VK_BLEND_FACTOR_ONE;
    attachment.dstAlphaBlendFactor = c.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    attachment.alphaBlendOp = c.VK_BLEND_OP_ADD;
    attachment.colorWriteMask = c.VK_COLOR_COMPONENT_R_BIT | c.VK_COLOR_COMPONENT_G_BIT | c.VK_COLOR_COMPONENT_B_BIT | c.VK_COLOR_COMPONENT_A_BIT;
    var depth = std.mem.zeroes(c.VkPipelineDepthStencilStateCreateInfo);
    depth.sType = c.VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    var blend = std.mem.zeroes(c.VkPipelineColorBlendStateCreateInfo);
    blend.sType = c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    blend.attachmentCount = 1;
    blend.pAttachments = &attachment;
    const dynamic_states = [_]c.VkDynamicState{ c.VK_DYNAMIC_STATE_VIEWPORT, c.VK_DYNAMIC_STATE_SCISSOR };
    var dynamic = std.mem.zeroes(c.VkPipelineDynamicStateCreateInfo);
    dynamic.sType = c.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dynamic.dynamicStateCount = dynamic_states.len;
    dynamic.pDynamicStates = &dynamic_states;

    var info = std.mem.zeroes(c.VkGraphicsPipelineCreateInfo);
    info.sType = c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    info.stageCount = stages.len;
    info.pStages = &stages;
    info.pVertexInputState = &vertex_input;
    info.pInputAssemblyState = &assembly;
    info.pViewportState = &viewport;
    info.pRasterizationState = &raster;
    info.pMultisampleState = &multisample;
    info.pDepthStencilState = &depth;
    info.pColorBlendState = &blend;
    info.pDynamicState = &dynamic;
    info.layout = self.layout;
    info.renderPass = s.render_pass;
    info.subpass = 0;
    if (!ok(f.vkCreateGraphicsPipelines(device, zero(c.VkPipelineCache), 1, &info, null, &self.pipeline))) return error.VulkanCallFailed;
}

/// Inside the game's pass: draws the image onto it, converted.
pub fn draw(self: *const Composite, s: anytype, cb: c.VkCommandBuffer) void {
    const f = s.fns;
    f.vkCmdBindPipeline(cb, c.VK_PIPELINE_BIND_POINT_GRAPHICS, self.pipeline);
    f.vkCmdBindDescriptorSets(cb, c.VK_PIPELINE_BIND_POINT_GRAPHICS, self.layout, 0, 1, &self.set, 0, null);
    const vp: c.VkViewport = .{ .x = 0, .y = 0, .width = @floatFromInt(self.width), .height = @floatFromInt(self.height), .minDepth = 0, .maxDepth = 1 };
    f.vkCmdSetViewport(cb, 0, 1, &vp);
    const scissor: c.VkRect2D = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = self.width, .height = self.height } };
    f.vkCmdSetScissor(cb, 0, 1, &scissor);
    f.vkCmdDraw(cb, 3, 1, 0, 0);
}

/// After the GPU's done with it.
pub fn destroy(self: *Composite, s: anytype) void {
    const f = s.fns;
    const device = s.cDevice();
    if (!isNull(self.pipeline)) f.vkDestroyPipeline(device, self.pipeline, null);
    if (!isNull(self.layout)) f.vkDestroyPipelineLayout(device, self.layout, null);
    if (!isNull(self.pool)) f.vkDestroyDescriptorPool(device, self.pool, null);
    if (!isNull(self.set_layout)) f.vkDestroyDescriptorSetLayout(device, self.set_layout, null);
    if (!isNull(self.framebuffer)) f.vkDestroyFramebuffer(device, self.framebuffer, null);
    if (!isNull(self.render_pass)) f.vkDestroyRenderPass(device, self.render_pass, null);
    if (!isNull(self.sampler)) f.vkDestroySampler(device, self.sampler, null);
    if (!isNull(self.view)) f.vkDestroyImageView(device, self.view, null);
    if (!isNull(self.image)) f.vkDestroyImage(device, self.image, null);
    if (!isNull(self.memory)) f.vkFreeMemory(device, self.memory, null);
    self.* = .{};
}
