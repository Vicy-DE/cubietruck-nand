# Design documents

| Document | Content |
|---|---|
| [01-driver-review.md](01-driver-review.md) | Stability review of the out-of-tree BSP FTL driver (`sunxi_nand`) |
| [02-new-driver-design.md](02-new-driver-design.md) | NAND storage stack, clean design (SLC-mode variant) and the source analysis behind it |
| [02b-mlc-design.md](02b-mlc-design.md) | NAND storage stack in full MLC mode (supersedes the SLC choice of 02) |
| [03-uboot-design.md](03-uboot-design.md) | Bootloader design: SPL, U-Boot proper, UBIFS/extlinux boot, fallback slots |

Notes for reading:

- Paths in the documents refer to the working tree they were written in. They map to
  the repositories as follows: `repo/` is
  [legacy/sunxi-nand-bsp-port](../legacy/sunxi-nand-bsp-port); `esp32-rig/` is
  [legacy/cubietruck-esp32-rig](../legacy/cubietruck-esp32-rig); `ctnand/dt/` is
  [ctnand-dt](../ctnand-dt); the other `ctnand/` directories become the modules
  listed in the top-level README. The reviewed driver tree `armbian/sunxi-nand-6188/`
  has the same sources as `drivers/sunxi-nand-v12/` in the legacy repository, so the
  `file:line` references of 01 apply there.
- Kernel and U-Boot paths (`kernel/linux-6.12/`, `u-boot-2023.01/`, `uboot-mainline/`)
  are unmodified upstream source trees, not part of this project.
- "Project log §A.n/§B.n" refers to the bench log kept during the BSP-port phase. It
  is not published; the statements taken from it are marked as such.
- Evidence labels (`[verified]`, `[inferred]`, `[assumed]`, `[reported]`,
  `[project record]`) are defined at the top of each document.
