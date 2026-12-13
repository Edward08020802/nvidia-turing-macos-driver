Disassemble a kext inside BootKernelExtensions.kc with its own symbols (written 2026-11-12 for the S3 entry work).
  python3 tools/kcre/bootkc/kx2.py com.apple.driver.AppleACPIPlatform 'sleep|wake'     # sections + matching symbols
  python3 tools/kcre/bootkc/dis.py _AcpiHwLegacySleep __ZN23AppleACPIPlatformExpert13sleepPlatformEv
  KX=com.apple.kernel python3 tools/kcre/bootkc/dis.py __Z16IOCPUSleepKernelv
  dis.py NAME (to the next symbol) or 0xADDR:LEN. Calls into the kernel are shown as "K:symbol".
Run it from a scratch directory: it writes blob.bin / blob.s / blob.o there. Needs Xcode (clang, llvm-objdump).
ACPI: build/iasl/iasl (ACPICA R2025_04_04, built here) and the disassembled tables in p15/acpi-dsl/.
