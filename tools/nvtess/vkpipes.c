// vkpipes <libMoltenVK.dylib> <Intel|Quadro> <progs/*.txt>...: builds a graphics pipeline from each shader program (reflect.py) through the game's own
// MoltenVK, once with 32-bit float vertex data and once with packed 16-bit data, and says which the driver refuses.
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
static PFN_vkGetInstanceProcAddr gip; static VkInstance I; static VkDevice D;
#define FN(n) PFN_##n n = (PFN_##n)gip(I, #n)
static void *slurp(const char *p, size_t *n) { FILE *f = fopen(p, "rb"); if (!f) return NULL; fseek(f, 0, SEEK_END); *n = ftell(f); rewind(f); void *b = malloc(*n); fread(b, 1, *n, f); fclose(f); return b; }
int main(int c, char **v) {
    void *h = dlopen(v[1], RTLD_NOW); if (!h) { puts(dlerror()); return 2; }
    gip = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance ci = (PFN_vkCreateInstance)dlsym(h, "vkCreateInstance");
    VkApplicationInfo ai = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_0 };
    VkInstanceCreateInfo ic = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &ai }; if (ci(&ic, NULL, &I)) return 2;
    FN(vkEnumeratePhysicalDevices); FN(vkGetPhysicalDeviceProperties); FN(vkCreateDevice); FN(vkGetPhysicalDeviceFeatures);
    VkPhysicalDevice pd[8], P = 0; uint32_t n = 8; vkEnumeratePhysicalDevices(I, &n, pd); VkPhysicalDeviceProperties pr;
    for (uint32_t i = 0; i < n; i++) { vkGetPhysicalDeviceProperties(pd[i], &pr); if (strstr(pr.deviceName, v[2])) P = pd[i]; } if (!P) { puts("no such GPU"); return 2; }
    vkGetPhysicalDeviceProperties(P, &pr); printf("GPU %s\n", pr.deviceName);
    float q = 1; VkDeviceQueueCreateInfo qc = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &q }; VkPhysicalDeviceFeatures ft; vkGetPhysicalDeviceFeatures(P, &ft);
    VkDeviceCreateInfo dc = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qc, .pEnabledFeatures = &ft }; if (vkCreateDevice(P, &dc, NULL, &D)) { puts("device"); return 2; }
    FN(vkCreateShaderModule); FN(vkCreateDescriptorSetLayout); FN(vkCreatePipelineLayout); FN(vkCreateRenderPass); FN(vkCreateGraphicsPipelines); int ok = 0, bad = 0;
    for (int a = 3; a < c; a++) for (int packed = 0; packed < 2; packed++) {
        FILE *f = fopen(v[a], "r"); char l[2048], path[1800], k; if (!f) continue;
        VkPipelineShaderStageCreateInfo st[5]; uint32_t ns = 0, push = 0, patch = 0, nb[4] = { 0 }, nin = 0, nout = 0, at = 0; VkDescriptorSetLayoutBinding b[4][64]; VkVertexInputAttributeDescription in[16]; VkAttachmentDescription ad[9]; VkAttachmentReference ar[9];
        memset(ad, 0, sizeof ad);
        while (fgets(l, sizeof l, f)) { int x, y, z, w, u;
            if (sscanf(l, "stage %d %1799[^\n]", &x, path) == 2) { size_t sz; void *code = slurp(path, &sz); VkShaderModuleCreateInfo mi = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sz, .pCode = code }; VkShaderModule m; if (vkCreateShaderModule(D, &mi, NULL, &m)) puts("module");
                st[ns++] = (VkPipelineShaderStageCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = x, .module = m, .pName = "main" }; }
            else if (sscanf(l, "bind %d %d %d %d %d", &x, &y, &z, &w, &u) == 5) b[x][nb[x]++] = (VkDescriptorSetLayoutBinding){ y, z, w, u, NULL };
            else if (sscanf(l, "push %d", &x) == 1) push = x; else if (sscanf(l, "patch %d", &x) == 1) patch = x;
            else if (sscanf(l, "in %d %c %d", &x, &k, &y) == 3) {
                static const VkFormat F32[4] = { VK_FORMAT_R32_SFLOAT, VK_FORMAT_R32G32_SFLOAT, VK_FORMAT_R32G32B32_SFLOAT, VK_FORMAT_R32G32B32A32_SFLOAT }, S16[4] = { VK_FORMAT_R32_SFLOAT, VK_FORMAT_R16G16_SNORM, VK_FORMAT_R16G16B16A16_SNORM, VK_FORMAT_R16G16B16A16_SNORM }, U32[4] = { VK_FORMAT_R32_UINT, VK_FORMAT_R32G32_UINT, VK_FORMAT_R32G32B32_UINT, VK_FORMAT_R32G32B32A32_UINT }, I32[4] = { VK_FORMAT_R32_SINT, VK_FORMAT_R32G32_SINT, VK_FORMAT_R32G32B32_SINT, VK_FORMAT_R32G32B32A32_SINT };
                in[nin++] = (VkVertexInputAttributeDescription){ x, 0, k == 'u' ? U32[y - 1] : k == 'i' ? I32[y - 1] : packed ? S16[y - 1] : F32[y - 1], at }; at += k == 'f' && packed ? (y < 3 ? 4 : 8) : y * 4; }
            else if (sscanf(l, "out %d %c", &x, &k) == 2) { ad[nout] = (VkAttachmentDescription){ .format = k == 'f' ? VK_FORMAT_R16G16B16A16_SFLOAT : VK_FORMAT_R32_UINT, .samples = 1, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .finalLayout = VK_IMAGE_LAYOUT_GENERAL }; ar[nout] = (VkAttachmentReference){ nout, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL }; nout++; } }
        fclose(f); if (packed && !nin) continue;
        VkDescriptorSetLayout sl[4]; for (int s = 0; s < 4; s++) { VkDescriptorSetLayoutCreateInfo si = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = nb[s], .pBindings = b[s] }; vkCreateDescriptorSetLayout(D, &si, NULL, &sl[s]); }
        VkPushConstantRange pcr = { VK_SHADER_STAGE_ALL_GRAPHICS, 0, push }; VkPipelineLayoutCreateInfo li = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 4, .pSetLayouts = sl, .pushConstantRangeCount = push != 0, .pPushConstantRanges = &pcr }; VkPipelineLayout pl; vkCreatePipelineLayout(D, &li, NULL, &pl);
        ad[nout] = (VkAttachmentDescription){ .format = VK_FORMAT_D32_SFLOAT, .samples = 1, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .finalLayout = VK_IMAGE_LAYOUT_GENERAL }; VkAttachmentReference dr = { nout, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
        VkSubpassDescription sp = { .colorAttachmentCount = nout, .pColorAttachments = ar, .pDepthStencilAttachment = &dr }; VkRenderPassCreateInfo ri = { .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = nout + 1, .pAttachments = ad, .subpassCount = 1, .pSubpasses = &sp }; VkRenderPass rp; vkCreateRenderPass(D, &ri, NULL, &rp);
        VkVertexInputBindingDescription vb = { 0, at, VK_VERTEX_INPUT_RATE_VERTEX }; VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO, .vertexBindingDescriptionCount = nin != 0, .pVertexBindingDescriptions = &vb, .vertexAttributeDescriptionCount = nin, .pVertexAttributeDescriptions = in };
        VkPipelineInputAssemblyStateCreateInfo ia = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = patch ? VK_PRIMITIVE_TOPOLOGY_PATCH_LIST : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST }; VkPipelineTessellationStateCreateInfo te = { .sType = VK_STRUCTURE_TYPE_PIPELINE_TESSELLATION_STATE_CREATE_INFO, .patchControlPoints = patch };
        VkViewport vw = { 0, 0, 64, 64, 0, 1 }; VkRect2D sc = { { 0, 0 }, { 64, 64 } }; VkPipelineViewportStateCreateInfo vs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &vw, .scissorCount = 1, .pScissors = &sc };
        VkPipelineRasterizationStateCreateInfo rs = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1 }; VkPipelineMultisampleStateCreateInfo ms = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = 1 };
        VkPipelineDepthStencilStateCreateInfo ds = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO, .depthTestEnable = 1, .depthCompareOp = VK_COMPARE_OP_LESS }; VkPipelineColorBlendAttachmentState ba[8]; memset(ba, 0, sizeof ba); for (int i = 0; i < 8; i++) ba[i].colorWriteMask = 15;
        VkPipelineColorBlendStateCreateInfo cb = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = nout, .pAttachments = ba };
        VkGraphicsPipelineCreateInfo g = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = ns, .pStages = st, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pTessellationState = patch ? &te : NULL, .pViewportState = &vs, .pRasterizationState = &rs, .pMultisampleState = &ms, .pDepthStencilState = &ds, .pColorBlendState = &cb, .layout = pl, .renderPass = rp };
        VkPipeline p = 0; VkResult r = vkCreateGraphicsPipelines(D, VK_NULL_HANDLE, 1, &g, NULL, &p); const char *nm = strrchr(v[a], '/') ? strrchr(v[a], '/') + 1 : v[a];
        if (r || !p) { bad++; printf("REFUSED %s%s (%d)\n", nm, packed ? " with packed vertices" : "", r); } else ok++; fflush(stdout); }
    printf("%d pipelines built, %d refused\n", ok, bad); return bad != 0; }
