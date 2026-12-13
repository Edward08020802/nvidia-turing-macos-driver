/* nvperf: what the T2000 is really doing - perf state, programmed GPC/DRAM clocks, GR/FB busy - read from nullmoth's
 * RM through NVK's own RM transport (nvRmApi.c + nvrm_xnu.c from nullmoth's NVK patches), the way nvmtl-smi/-boost do.
 * nvmtl-smi itself does not work with the installed 2.9 kexts: mapping the RUSD block (class 0xde) fails 0x1f.
 *
 *   nvperf [-i ms] [-n count] [-c]        poll; one line per sample (-c = CSV with a header)
 *   nvperf --boost [-i ms] ...            same, but holds BOOST_TO_MAX (infinite) for as long as it runs; Ctrl-C ends it,
 *                                         and RM drops the request when this client closes (exit, crash or kill)
 *   nvperf --clear                        one CLEAR from a fresh client (only clears that client's own request)
 * Read-only apart from --boost (an RM perf request, the same call NVK makes per burst of work).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <signal.h>
#include <time.h>
#include "nvRmApi.h"
#include "ctrl/ctrl0000/ctrl0000gpu.h"
#include "ctrl/ctrl2080/ctrl2080perf.h"
#include "ctrl/ctrl2080/ctrl2080clk.h"
#include "ctrl/ctrl2080/ctrl2080gpumon.h"
#include "class/cl0080.h"
#include "class/cl2080.h"

static volatile sig_atomic_t gStop;
static void onsig(int s) { (void)s; gStop = 1; }

static struct NvRmApi rm;
static NvHandle hClient, hDevice, hSub;

static int rm_up(void)
{
    memset(&rm, 0, sizeof rm);
    rm.fd = NVRM_OPEN(NVRM_CTL_NODE_NAME);
    if (rm.fd < 0) { fprintf(stderr, "nvperf: cannot open %s (driver loaded?)\n", NVRM_CTL_NODE_NAME); return -1; }
    if (nvRmApiAlloc(&rm, 0, &hClient, NV01_ROOT_CLIENT, NULL) != NV_OK) { fprintf(stderr, "nvperf: no RM client\n"); return -1; }
    rm.hClient = hClient;
    NV0000_CTRL_GPU_GET_ATTACHED_IDS_PARAMS ids; memset(&ids, 0xff, sizeof ids);
    if (nvRmApiControl(&rm, hClient, NV0000_CTRL_CMD_GPU_GET_ATTACHED_IDS, &ids, sizeof ids) != NV_OK ||
        ids.gpuIds[0] == NV0000_CTRL_GPU_INVALID_ID) { fprintf(stderr, "nvperf: no GPU\n"); return -1; }
    NV0000_CTRL_GPU_GET_ID_INFO_V2_PARAMS info = { .gpuId = ids.gpuIds[0] };
    if (nvRmApiControl(&rm, hClient, NV0000_CTRL_CMD_GPU_GET_ID_INFO_V2, &info, sizeof info) != NV_OK) { fprintf(stderr, "nvperf: no id info\n"); return -1; }
    NV0080_ALLOC_PARAMETERS dp = { .deviceId = info.deviceInstance, .hClientShare = hClient };
    NV2080_ALLOC_PARAMETERS sp = { .subDeviceId = info.subDeviceInstance };
    if (nvRmApiAlloc(&rm, hClient, &hDevice, NV01_DEVICE_0, &dp) != NV_OK || nvRmApiAlloc(&rm, hDevice, &hSub, NV20_SUBDEVICE_0, &sp) != NV_OK) {
        fprintf(stderr, "nvperf: no device\n"); return -1;
    }
    return 0;
}

static NvU32 boost(NvU32 cmd)
{
    NV2080_CTRL_PERF_BOOST_PARAMS p; memset(&p, 0, sizeof p);
    p.flags = cmd;
    p.duration = cmd == NV2080_CTRL_PERF_BOOST_FLAGS_CMD_CLEAR ? 0 : NV2080_CTRL_PERF_BOOST_DURATION_INFINITE;
    return nvRmApiControl(&rm, hSub, NV2080_CTRL_CMD_PERF_BOOST, &p, sizeof p);
}

static int pstate_num(NvU32 mask)   /* NV2080_CTRL_PERF_PSTATES_P0 = bit 0 ... */
{
    for (int i = 0; i < 32; i++) if (mask == (1u << i)) return i;
    return -1;
}

int main(int argc, char **argv)
{
    int interval = 500, count = -1, csv = 0, hold = 0, clear = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-i") && i + 1 < argc) interval = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-n") && i + 1 < argc) count = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-c")) csv = 1;
        else if (!strcmp(argv[i], "--boost")) hold = 1;
        else if (!strcmp(argv[i], "--clear")) clear = 1;
        else { fprintf(stderr, "usage: nvperf [--boost|--clear] [-i ms] [-n count] [-c]\n"); return 2; }
    }
    if (rm_up()) return 2;
    if (clear) { NvU32 st = boost(NV2080_CTRL_PERF_BOOST_FLAGS_CMD_CLEAR); printf("clear -> 0x%x\n", st); return st ? 1 : 0; }
    signal(SIGINT, onsig); signal(SIGTERM, onsig); signal(SIGHUP, onsig);
    if (hold) {
        NvU32 st = boost(NV2080_CTRL_PERF_BOOST_FLAGS_CMD_BOOST_TO_MAX);
        fprintf(stderr, "nvperf: BOOST_TO_MAX infinite -> 0x%x%s\n", st, st ? " (refused)" : " (held until exit)");
    }

    static NV2080_CTRL_CLK_PMUMON_CLK_DOMAINS_GET_SAMPLES_PARAMS clk;
    static NV2080_CTRL_PERF_GET_GPUMON_PERFMON_UTIL_SAMPLES_V2_PARAMS ut;
    memset(&clk, 0, sizeof clk);
    clk.super.retrievalMode = NV2080_CTRL_PMUMON_RETRIEVAL_MODE_LATEST_SAMPLE_ONLY;
    int warned = 0;
    if (csv) printf("time,pstate,gpc_mhz,dram_mhz,gr_pct,fb_pct\n");
    for (int n = 0; !gStop && (count < 0 || n < count); n++) {
        NV2080_CTRL_PERF_GET_CURRENT_PSTATE_PARAMS ps = { 0 };
        NvU32 s1 = nvRmApiControl(&rm, hSub, NV2080_CTRL_CMD_PERF_GET_CURRENT_PSTATE, &ps, sizeof ps);
        NvU32 s2 = nvRmApiControl(&rm, hSub, NV2080_CTRL_CMD_CLK_PMUMON_CLK_DOMAINS_GET_SAMPLES, &clk, sizeof clk);
        memset(&ut, 0, sizeof ut);
        ut.type = NV2080_CTRL_GPUMON_SAMPLE_TYPE_PERFMON_UTIL;
        ut.bufSize = sizeof ut.samples;
        NvU32 s3 = nvRmApiControl(&rm, hSub, NV2080_CTRL_CMD_PERF_GET_GPUMON_PERFMON_UTIL_SAMPLES_V2, &ut, sizeof ut);
        if (!warned && (s1 || s2 || s3)) { fprintf(stderr, "nvperf: status pstate 0x%x clk 0x%x util 0x%x\n", s1, s2, s3); warned = 1; }

        double gpc = -1, dram = -1, gr = -1, fb = -1;
        if (!s2 && clk.super.numSamples > 0) {
            NV2080_CTRL_CLK_PMUMON_CLK_DOMAINS_SAMPLE *c = &clk.samples[clk.super.numSamples - 1];
            if (c->gpcClkFreqKHz != NV2080_CTRL_CLK_PMUMON_CLK_DOMAINS_SAMPLE_INVALID) gpc = c->gpcClkFreqKHz / 1000.0;
            if (c->dramClkFreqKHz != NV2080_CTRL_CLK_PMUMON_CLK_DOMAINS_SAMPLE_INVALID) dram = c->dramClkFreqKHz / 1000.0;
        }
        if (!s3) {   /* newest entry sits just before tracker */
            unsigned cnt = NV2080_CTRL_PERF_GPUMON_SAMPLE_COUNT_PERFMON_UTIL, k = (ut.tracker + cnt - 1) % cnt;
            if (ut.samples[k].base.timeStamp) { gr = ut.samples[k].gr.util / 100.0; fb = ut.samples[k].fb.util / 100.0; }
        }
        char ts[32]; time_t t = time(NULL); strftime(ts, sizeof ts, "%H:%M:%S", localtime(&t));
        int p = s1 ? -1 : pstate_num(ps.currPstate);
        if (csv) printf("%s,%d,%.0f,%.0f,%.1f,%.1f\n", ts, p, gpc, dram, gr, fb);
        else printf("%s  P%-2d  gpc %6.0f MHz  dram %6.0f MHz  gr %5.1f %%  fb %5.1f %%\n", ts, p, gpc, dram, gr, fb);
        fflush(stdout);
        if (count < 0 || n + 1 < count) usleep((useconds_t)interval * 1000);
    }
    if (hold) { NvU32 st = boost(NV2080_CTRL_PERF_BOOST_FLAGS_CMD_CLEAR); fprintf(stderr, "nvperf: boost cleared -> 0x%x\n", st); }
    return 0;
}
