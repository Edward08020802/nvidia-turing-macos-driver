// waittest.c: runs the patched library's new completion wait (waitloop.s, the 94 bytes at 0x7794) on its own and checks
// its four ways out: semaphore already there, semaphore released later by another thread (latency), error notifier set,
// and the timeout. usage: waittest <patched libnvdec_h264_t2d dylib>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void *code;
static volatile uint32_t sem;
static volatile uint16_t notifier[8];   // status at +0xe

// r14 = &sem, r15d = target, rbx = notifier, r12 = scratch; the snippet ends in a jump to its offset 0x5e, where we put ret
static void run(uint32_t target)
{
    uint8_t scratch[16];
    volatile uint32_t *sp = &sem;
    volatile uint16_t *np = notifier;
    uint8_t *bp = scratch;
    void *cp = code;
    // inputs in fixed caller-saved registers (which the snippet may change, hence "+"), so the moves into
    // rbx / r12 / r14 / r15 cannot overwrite one another
    __asm__ volatile(
        "pushq %%rbx\n pushq %%r12\n pushq %%r14\n pushq %%r15\n subq $8, %%rsp\n"
        "movq %%rsi, %%r14\n movl %%edx, %%r15d\n movq %%rdi, %%rbx\n movq %%rcx, %%r12\n"
        "callq *%%rax\n"
        "addq $8, %%rsp\n popq %%r15\n popq %%r14\n popq %%r12\n popq %%rbx\n"
        : "+S"(sp), "+d"(target), "+D"(np), "+c"(bp), "+a"(cp)
        : : "r8", "r9", "r10", "r11", "memory", "cc");
}

static volatile double released;
static void *later(void *arg)
{
    usleep(5000);
    released = now_ms();
    if (arg) notifier[7] = 1; else sem = 7;
    return NULL;
}

int main(int argc, char **argv)
{
    if (argc != 2) { fprintf(stderr, "usage: waittest <patched dylib>\n"); return 2; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 2; }
    uint8_t snip[0x5e];
    fseek(f, 0x7794, SEEK_SET);
    if (fread(snip, 1, sizeof snip, f) != sizeof snip) { fprintf(stderr, "short read\n"); return 2; }
    fclose(f);
    code = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    memcpy(code, snip, sizeof snip);
    ((uint8_t *)code)[0x5e] = 0xc3;                        // ret where the library's code after the loop starts
    mprotect(code, 4096, PROT_READ | PROT_EXEC);
    int fails = 0;
    double t;

    sem = 5; t = now_ms(); run(5);
    printf("already signalled: back in %.3f ms\n", now_ms() - t);
    fails += now_ms() - t > 1;

    sem = 2; t = now_ms(); run(0xfffffffe);   // the counter wrapped past the target: signed compare, as the original
    printf("counter wrapped past the target: back in %.3f ms\n", now_ms() - t);
    fails += now_ms() - t > 1;

    pthread_t th; double worst = 0, sum = 0;
    for (int i = 0; i < 20; i++) {
        sem = 6; pthread_create(&th, NULL, later, NULL); run(7); double ms = now_ms() - released; pthread_join(th, NULL);
        sum += ms; if (ms > worst) worst = ms;
    }
    printf("released ~5 ms later by another thread: noticed %.3f ms after the release on average, %.3f at worst\n", sum / 20, worst);
    fails += sum / 20 > 0.2;

    sem = 0; notifier[7] = 0; pthread_create(&th, NULL, later, (void *)1); run(7); double em = now_ms() - released; pthread_join(th, NULL);
    printf("error notifier set ~5 ms later: noticed %.3f ms after\n", em);
    fails += em > 0.3;
    notifier[7] = 0;

    clock_t c0 = clock(); sem = 0; t = now_ms(); run(7); double tm = now_ms() - t; double cpu = (double)(clock() - c0) * 1000 / CLOCKS_PER_SEC;
    printf("never released: timed out after %.0f ms, using %.0f ms of CPU (%.1f%%)\n", tm, cpu, cpu / tm * 100);
    fails += tm < 2000 || tm > 5000 || cpu / tm > 0.2;
    printf(fails ? "FAIL\n" : "PASS\n");
    return fails != 0;
}
