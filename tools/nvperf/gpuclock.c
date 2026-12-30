/* gpuclock: holds the T2000 at its top perf state for as long as stdin stays open (2026-12-22).
 *
 * NVDEC runs on the GPU's own clocks, and decoding alone never raises them: a 1080p60 stream decodes at P8 (300 MHz).
 * Relaydesk starts this helper while a stream is on screen and closes the pipe to end it. If Relaydesk quits or crashes
 * the pipe closes too, and RM drops the request when this client goes away. The request is a 30 s lease renewed every
 * 10 s. RM on the T2000 only accepts BOOST_TO_MAX here: BOOST_1LEVEL returns NV_ERR_INVALID_ARGUMENT.
 *
 * Exit status: 0 stdin closed, 1 the driver refused, 2 no NVIDIA driver.
 */
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "nvRmApi.h"
#include "ctrl/ctrl0000/ctrl0000gpu.h"
#include "ctrl/ctrl2080/ctrl2080perf.h"
#include "class/cl0080.h"
#include "class/cl2080.h"

static struct NvRmApi rm;
static NvHandle client, device, sub;

static int open_gpu(void)
{
    memset(&rm, 0, sizeof rm);
    rm.fd = NVRM_OPEN(NVRM_CTL_NODE_NAME);
    if (rm.fd < 0 || nvRmApiAlloc(&rm, 0, &client, NV01_ROOT_CLIENT, NULL) != NV_OK) return -1;
    rm.hClient = client;
    NV0000_CTRL_GPU_GET_ATTACHED_IDS_PARAMS ids; memset(&ids, 0xff, sizeof ids);
    if (nvRmApiControl(&rm, client, NV0000_CTRL_CMD_GPU_GET_ATTACHED_IDS, &ids, sizeof ids) != NV_OK ||
        ids.gpuIds[0] == NV0000_CTRL_GPU_INVALID_ID) return -1;
    NV0000_CTRL_GPU_GET_ID_INFO_V2_PARAMS info = { .gpuId = ids.gpuIds[0] };
    if (nvRmApiControl(&rm, client, NV0000_CTRL_CMD_GPU_GET_ID_INFO_V2, &info, sizeof info) != NV_OK) return -1;
    NV0080_ALLOC_PARAMETERS dp = { .deviceId = info.deviceInstance, .hClientShare = client };
    NV2080_ALLOC_PARAMETERS sp = { .subDeviceId = info.subDeviceInstance };
    return nvRmApiAlloc(&rm, client, &device, NV01_DEVICE_0, &dp) != NV_OK ||
           nvRmApiAlloc(&rm, device, &sub, NV20_SUBDEVICE_0, &sp) != NV_OK ? -1 : 0;
}

static NvU32 boost(NvU32 command, NvU32 seconds)
{
    NV2080_CTRL_PERF_BOOST_PARAMS p = { .flags = command, .duration = seconds };
    return nvRmApiControl(&rm, sub, NV2080_CTRL_CMD_PERF_BOOST, &p, sizeof p);
}

int main(void)
{
    if (open_gpu()) { fprintf(stderr, "gpuclock: no NVIDIA driver\n"); return 2; }
    for (;;) {
        NvU32 status = boost(NV2080_CTRL_PERF_BOOST_FLAGS_CMD_BOOST_TO_MAX, 30);
        if (status) { fprintf(stderr, "gpuclock: refused (0x%x)\n", status); return 1; }
        struct pollfd in = { .fd = STDIN_FILENO, .events = POLLIN };
        int n = poll(&in, 1, 10000);
        if (n < 0 && errno != EINTR) break;
        char buf[64];
        if (n > 0 && read(STDIN_FILENO, buf, sizeof buf) <= 0) break;
    }
    boost(NV2080_CTRL_PERF_BOOST_FLAGS_CMD_CLEAR, 0);
    return 0;
}
