# cubietruck-nand

Debian 13 (armhf) with **Debian's unmodified kernel**, booting from the **8 GB SK Hynix
MLC raw NAND** of the Cubietruck (Allwinner A20), **apt-updatable** including kernel
upgrades. Everything the stock Debian kernel lacks for this flash ships as small
out-of-tree modules in Debian packages (**DKMS**), plus a patched U-Boot.

**Status:** work in progress. The design is validated in simulation and in QEMU
(Debian's armmp kernel, UBI/UBIFS on a simulated MLC NAND, power-cut campaigns).
**Hardware validation on the board is pending.**

## Why this is hard

- The chip is **MLC**: a power cut while programming an upper page can destroy the
  data in its paired lower page, which was written and acknowledged earlier. UBI
  therefore refuses MLC devices outright.
- Mainline Linux has **no read-retry** for the H27UCG8T2ATR, so retention margin is
  lost as the flash ages.
- The vendor alternative, Allwinner's BSP NAND FTL, **masks uncorrectable ECC errors**
  and has **stubbed read-retry**; it was ported to Linux 6.x first and then reviewed
  and retired ([designs/01-driver-review.md](designs/01-driver-review.md),
  [legacy/sunxi-nand-bsp-port](legacy/sunxi-nand-bsp-port)).

## Architecture

```
  Boot (raw NAND, ctnand-u-boot)
    BROM -> SPL (blocks 0-3, BROM format, several copies)
         -> U-Boot 2023.01, patched (blocks 4-7)
              UBI attach read-only -> UBIFS -> /boot/extlinux/extlinux.conf
              fallback: raw FIT slots boot-a / boot-b (kernel + initrd + DTB)
         -> Debian armmp kernel 6.12 (unmodified)
            + Debian's sun7i-a20-cubietruck.dtb + ctnand.dtbo (ctnand-dt)

  Linux storage stack (rootfs = one UBIFS on full-MLC NAND, including /boot)
    UBIFS     / and /boot, zstd, journal              Debian, unmodified
    UBI       wear levelling, bad PEBs, scrubbing     Debian, unmodified
    mlcguard  MTD "rootfs": lower-page backup log,    DKMS module (mlcguard)
              presents a non-MLC device to UBI
    MTD       "rootfs-raw" (full MLC) and the boot    partitions from ctnand-dt
              partitions
    rawnand   + ctnand_rr: Hynix read-retry           DKMS module (ctnand-readretry)
    sunxi_nand  BCH 40 bit/1 KiB, scrambler           Debian, unmodified

  Flash layout (4096 blocks of 2 MiB, single source of truth: ctnand-dt/layout.json)
    0-3 spl | 4-7 uboot | 8-11 bootenv | 12-35 boot-a | 36-59 boot-b |
    60-4091 rootfs-raw (60-187 mlcguard pool, 188-4091 UBI "rootfs") | 4092-4095 BBT
```

## Modules

Each module is its own repository, included here as a git submodule.

| Path | Status | Content |
|---|---|---|
| [ctnand-dt/](ctnand-dt) | available | Flash layout (single source of truth) and the device-tree overlay for Debian's unmodified DTB, with a generator and a check suite |
| `mlcguard/` | available | Stacked MTD module: protects MLC lower pages against paired-page corruption on power loss (backup log), so UBI/UBIFS can run on full-MLC NAND |
| `ctnand-readretry/` | available | Hynix H27UCG8T2ATR read-retry for Linux (`ctnand_rr`) and U-Boot |
| `ctnand-u-boot/` | available | U-Boot 2023.01 patch series: NAND SPL, UBIFS/extlinux boot, raw fallback slots |
| `ctnand-qemu-rig/` | available | Test rig: QEMU with Debian's armmp kernel, UBI/UBIFS on a simulated MLC NAND, power-cut campaigns |
| [legacy/sunxi-nand-bsp-port/](legacy/sunxi-nand-bsp-port) | archived | First approach: the Allwinner BSP NAND FTL ported to Linux 6.x, with its build scripts and packaging |
| [legacy/cubietruck-esp32-rig/](legacy/cubietruck-esp32-rig) | legacy | Bench rig: ESP32 presses RESET/FEL, serial console capture, USB power switching |

The modules marked "coming" are added as submodules once their code is final.

## Design documents

| Document | Content |
|---|---|
| [designs/01-driver-review.md](designs/01-driver-review.md) | Stability review of the BSP FTL driver: why it was retired |
| [designs/02-new-driver-design.md](designs/02-new-driver-design.md) | Storage stack design and source analysis (SLC-mode variant) |
| [designs/02b-mlc-design.md](designs/02b-mlc-design.md) | Storage stack in full MLC mode: `mlcguard`, read-retry, layout, test plan |
| [designs/03-uboot-design.md](designs/03-uboot-design.md) | Bootloader design: SPL, U-Boot, UBIFS/extlinux boot, fallback slots |

## Getting the code

```sh
git clone --recurse-submodules https://github.com/Vicy-DE/cubietruck-nand.git
# or, in an existing clone:
git submodule update --init --recursive
```

The submodule URLs assume the GitHub owner `Vicy-DE`. For a fork or a different
owner, run `tools/set-github-owner.sh <owner>`; it rewrites `.gitmodules` and the
links in the READMEs and syncs the submodule configuration.

## License

GPL-2.0-or-later, see [LICENSE](LICENSE). Each submodule carries its own license file;
third-party code keeps its original license (see the `NOTICE` file of
[legacy/sunxi-nand-bsp-port](legacy/sunxi-nand-bsp-port)).
