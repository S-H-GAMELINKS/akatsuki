/*
 * Replace PCI configuration space I/O port accesses with PPCs to the pci PD
 *
 * On x86, PCI configuration space is accessed through I/O ports 0xCF8 (address) and 0xCFC (data). Both the sDDF
 * virtio-net driver (virtio/transport/pci.c) and the NVMe driver (drivers/blk/nvme/nvme.h) use these ports themselves,
 * but Microkit cannot give the same I/O port to two PDs ("overlaps with I/O port id").
 *
 * So the I/O ports are given only to the pci PD (pcipd.c), and both drivers are compiled with this header read first
 * (-include pci_redirect.h). The drivers touch I/O ports only for PCI configuration space, so it is enough
 * to replace the libmicrokit I/O port functions with PPCs as they are. The sDDF sources are not changed.
 * The I/O port number passed in (ioport_id) is not used (the driver PDs have no I/O ports).
 */
#pragma once

#include <microkit.h>

/* Must match meta.py (the channel number to the pci PD in each driver PD) */
#define AKATSUKI_PCI_CH 60

#define AKATSUKI_PCI_OP_READ 0
#define AKATSUKI_PCI_OP_WRITE 1

static inline seL4_Word akatsuki_pci_io(seL4_Word op, seL4_Word port, seL4_Word size, seL4_Word value)
{
    microkit_mr_set(0, op);
    microkit_mr_set(1, port);
    microkit_mr_set(2, size);
    microkit_mr_set(3, value);
    microkit_ppcall(AKATSUKI_PCI_CH, microkit_msginfo_new(0, 4));
    return microkit_mr_get(0);
}

#define microkit_x86_ioport_read_8(id, port) ((seL4_Uint8)akatsuki_pci_io(AKATSUKI_PCI_OP_READ, (port), 1, 0))
#define microkit_x86_ioport_read_16(id, port) ((seL4_Uint16)akatsuki_pci_io(AKATSUKI_PCI_OP_READ, (port), 2, 0))
#define microkit_x86_ioport_read_32(id, port) ((seL4_Uint32)akatsuki_pci_io(AKATSUKI_PCI_OP_READ, (port), 4, 0))
#define microkit_x86_ioport_write_8(id, port, data) ((void)akatsuki_pci_io(AKATSUKI_PCI_OP_WRITE, (port), 1, (data)))
#define microkit_x86_ioport_write_16(id, port, data) ((void)akatsuki_pci_io(AKATSUKI_PCI_OP_WRITE, (port), 2, (data)))
#define microkit_x86_ioport_write_32(id, port, data) ((void)akatsuki_pci_io(AKATSUKI_PCI_OP_WRITE, (port), 4, (data)))
