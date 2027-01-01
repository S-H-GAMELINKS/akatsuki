/*
 * TSC frequency (docs/spec.md §12.5)
 *
 * Includes sDDF's util/arch_timestamp_counter.c (sddf_read_counter and sddf_read_freq) and wraps sddf_read_freq. sDDF
 * returns a value only on Intel CPUs with an invariant TSC where CPUID 0x15 (and 0x16) report the frequency. If that
 * does not give the frequency, use the value the VMM reports in CPUID 0x40000010 (hypervisor leaf; EAX is TSC kHz).
 * This is a KVM VMM convention (QEMU with invtsc, Cloud Hypervisor when the host TSC is invariant), and Linux uses it
 * too. It also gives the frequency on AMD hosts.
 *
 * runtime.mk puts this into libsddf_util (each PD) and the ruby PD (sddf_timestamp.o) instead of the sDDF file
 * (the location of the sDDF file is passed in SDDF_TSC_C).
 */
#define sddf_read_freq sddf_read_freq_intel
#include SDDF_TSC_C
#undef sddf_read_freq

#if defined(CONFIG_ARCH_X86)

#define CPUID_HYPERVISOR_BIT 31           /* ECX of CPUID 1: running inside a VMM */
#define CPUID_HYPERVISOR_BASE 0x40000000u /* EAX: highest hypervisor leaf */
#define CPUID_HYPERVISOR_TSC 0x40000010u  /* EAX: TSC kHz, EBX: local APIC timer kHz */

static uint64_t hypervisor_tsc_frequency(void)
{
    uint32_t a, b, c, d;
    cpuid(1, 0, &a, &b, &c, &d);
    if (!(c & BIT(CPUID_HYPERVISOR_BIT))) {
        return 0;
    }
    cpuid(CPUID_HYPERVISOR_BASE, 0, &a, &b, &c, &d);
    if (a < CPUID_HYPERVISOR_TSC) {
        return 0;
    }
    cpuid(CPUID_HYPERVISOR_TSC, 0, &a, &b, &c, &d);
    return (uint64_t)a * 1000u;
}

static bool akatsuki_checked_tsc_frequency = false;
static uint64_t akatsuki_tsc_frequency = 0;

uint64_t sddf_read_freq(void)
{
    if (!akatsuki_checked_tsc_frequency) {
        akatsuki_tsc_frequency = sddf_read_freq_intel();
        if (!akatsuki_tsc_frequency) {
            akatsuki_tsc_frequency = hypervisor_tsc_frequency();
        }
        akatsuki_checked_tsc_frequency = true;
    }
    return akatsuki_tsc_frequency;
}

#endif
