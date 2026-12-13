/*
 * SSDT-NVSBN (NvidiaTuringDriver/tools/nvrtd3, 2026-12-06): accessors for the T2000 runtime power-off on the Lenovo P15.
 *
 * Why: the firmware's switchable-graphics power methods \_SB.PCI0.PGOF/PGON (SSDT6, with NVPO/NVFE) reach the GPU's own
 * config space at ECAM bus SBN0, the GPU's bus number as the BIOS numbered the buses (1). macOS renumbers PCI buses: the
 * GPU is bus 4 and bus 1 is the NVMe SSD. PGOF only reads there, but PGON writes the "GPU" BAR0 (NVFE: NVB0 = B0SV),
 * link control (LCT0), subsystem ids (S0VI/S0DI, SVIW) and LMS0 - into the SSD. On 2026-12-06 21:02 that moved the SSD's
 * BAR0 and the machine panicked ("nvme: Loss of MMIO space").
 * NVRM (nv_rtd3.cpp) sets SBN0 to the GPU's live bus number through NVBS before every PGOF/PGON and refuses to call them
 * when these methods are missing. Apple's IOACPIPlatformDevice::evaluateObject only takes a 4-character name relative to
 * the device (PCI0 here), hence short methods in \_SB.PCI0. Only the TEST OpenCore config loads this table.
 */
DefinitionBlock ("", "SSDT", 2, "P15", "NVSBN", 0x00001000)
{
    External (SBN0, FieldUnitObj)
    External (SGGP, FieldUnitObj)
    External (OSYS, FieldUnitObj)
    External (_SB_.SKOF, IntObj)
    External (_SB_.PCI0, DeviceObj)

    Scope (\_SB.PCI0)
    {
        Method (NVBG, 0, Serialized)    // the GPU bus number the SG methods use
        {
            Return (SBN0)
        }

        Method (NVBS, 1, Serialized)    // set it (NVRM passes the GPU's bus number as macOS numbered it); returns it read back
        {
            SBN0 = Arg0
            Return (SBN0)
        }

        Method (NVGP, 0, Serialized)    // PGOF/PGON act only when this is 1
        {
            Return (SGGP)
        }

        Method (NVOS, 0, Serialized)
        {
            Return (OSYS)
        }

        Method (NVSK, 0, Serialized)    // PGOF does nothing while this is 1
        {
            Return (\_SB.SKOF)
        }
    }
}
