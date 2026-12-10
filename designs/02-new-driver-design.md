# 02 — NAND storage stack for the Cubietruck, clean design

Status: design only. Nothing in this document was run on hardware. No device node, FEL tool or rig script was touched.
Date: 2026-12-10. Scope: the NAND storage stack below the root filesystem. The U-Boot itself is designed separately; section 9 states what this design needs from it.

Evidence labels used below:

- **[verified]** — read from source, or from the real Debian package, or executed on the PC during this design.
- **[inferred]** — follows from source, not yet observed on the board.
- **[assumed]** — needs a bench test or a datasheet check before it is relied on.

---

## 1. Recommendation

Use **mainline MTD (`sunxi_nand`) + UBI on an SLC-emulated partition + UBIFS as the root filesystem**, on Debian's own `linux-image-armmp` (trixie, 6.12.x), with kernel, initrd and DTB in two raw FIT slots that U-Boot reads with plain `nand read`.

"From scratch" should mean a new *design*, not new storage code. The recommended stack is about 95 % mainline:

| Layer | Component | Origin |
|---|---|---|
| Controller, ECC (BCH 40 bit/1 KiB), scrambler | `sunxi_nand.ko` | Debian kernel, unmodified |
| Chip detection, bad-block table | raw NAND core | Debian kernel, built in |
| Wear levelling, bad blocks, scrubbing | `ubi.ko` | Debian kernel, unmodified |
| Filesystem, journal, CRCs, compression | `ubifs.ko` | Debian kernel, unmodified |
| Root mount in the initramfs | `initramfs-tools` (`ubi.mtd=` support) | Debian, unmodified |
| Chip quirks: page pairing + read-retry | `ctnand_parts.ko`, about 250 lines | **new**, DKMS |
| DT overlay, FIT builder, slot writer, health timers | shell scripts | **new**, plain `.deb` |

The only new kernel code is one small module that uses public MTD and rawnand APIs only. It exists because Debian builds the raw NAND core into `vmlinux`, so the two chip quirks this NAND needs cannot be patched in any other way without a custom kernel (section 4.3). Both quirks are upstreamable as small `nand_hynix.c` patches; once a Debian kernel carries them the module becomes a no-op.

No Allwinner BSP code remains on the running system. The BSP FTL format is abandoned; the chip is reformatted once (section 11).

The price is capacity: SLC emulation uses one bit per cell, so the root volume is **3.72 GiB** instead of roughly 7 GiB. UBIFS compression (zstd) recovers a good part of that for a Debian root filesystem. Stability was ranked above capacity in the project requirements, and UBI refuses plain MLC outright, so there is no supported full-capacity variant of this option.

---

## 2. What the sources say about the earlier mainline attempt (project log §A.7)

§A.7 reports: chip detected as Hynix MLC, bad-block scan runs, blocks 224+ all "bad", `mtd_device_register` never completes, no `/dev/mtd0`, and a later raw operation hung the board.

### 2.1 Why almost every block looked bad [inferred, strong]

- The mainline driver keeps the 2-byte bad-block marker **unscrambled** on flash. On read it XORs the first two protected OOB bytes with the scrambler state (`sunxi_nfc_randomize_bbm()`, called from `sunxi_nfc_hw_ecc_get_prot_oob_bytes()` when `NAND_NEED_SCRAMBLING` is set — which the ID table sets for this chip).
- The BSP writes its spare bytes, including `BadBlkFlag`, through `NFC_REG_USER_DATA` with the randomizer enabled and no compensation (`lib/src/nfc/nfc_w.c`). On flash the flag is scrambled.
- The scan reads the **last page** of every block (`NAND_BBM_LASTPAGE`, set in `hynix_nand_init()` for MLC; the BSP table also says "bad block flag in the last page"). For page 255 the mainline seed is `0x3ccd`, so a BSP "good" flag `0xff` is seen as `0x32`. Every block whose last page the FTL has programmed therefore reads as bad. Erased blocks read as good, which fits "blocks 224+".
- Independent confirmation: the working ct3/ct4 U-Boot needed a `nand_block_checkbad() → 0` patch to read the raw region (project log §B.1). Same driver family, same symptom.

### 2.2 Why no MTD device appeared [inferred, strong]

The DT fragment used for that attempt (`repo/dts/nand-node.dtsi`) contains **`nand-on-flash-bbt`**. With that property the core does this in `nand_bbt.c`:

1. Search the last 4 blocks (`NAND_BBT_SCAN_MAXBLOCKS`) for a `Bbt0`/`1tbB` table. None exists on a vendor-formatted chip.
2. Scan the whole device and build a table (the false "bad" flood above).
3. **Write** the table: pick a good block among the last 4, erase it, program it (`write_bbt()`).

If all four candidate blocks look bad, `write_bbt()` prints `No space left to write bad block table` and returns `-ENOSPC`. That propagates through `nand_create_bbt()` → `nand_scan()` → `sunxi_nand_chip_init()` → probe failure. Result: no MTD device, no `/proc/mtd` entry, controller unbound. That matches the report exactly; it is a failed probe, not a stuck `mtd_device_register`.

If one of the four blocks looked good (erased), the kernel **did write** a table there. Such a table would list thousands of false bad blocks and would be honoured by every later boot that uses `nand-on-flash-bbt`. Any board that ran `felboot-mtd.sh` may carry one. The migration wipes blocks 4092–4095 for this reason, and bench stage 1 checks for it.

### 2.3 Other things checked

| Suspect | Finding |
|---|---|
| ECC/OOB layout | Data in-band, per 1 KiB step 4 user bytes + 70 ECC bytes in OOB; 8 × 74 = 592 ≤ 640. Same hardware layout as the BSP. ct4 U-Boot reads BSP-written blocks with it (project log §B.9). Not the cause. [verified in source; read compatibility observed in §B.9] |
| ECC strength | Chip table gives 40 bit/1 KiB, the controller supports 40. Matches vendor "ECC mode 4". [verified] |
| Read-retry | `hynix_nand_rr_init()` only acts on chips with a valid JEDEC ID **and** `id[5] >> 4 == 4` (1x nm). This chip has `id[5] = 0xc4`, so mainline installs **no read-retry**. Harmless for probing, a real gap for long-term use (section 4.3). [verified] |
| Timing | `h27ucg8t2atrbc_choose_interface_config()` forces SDR mode 4. Plausible against the vendor's 40 MHz. Cannot be judged from source alone. [assumed] |
| Unbounded waits | None. Every wait in `sunxi_nand.c` has a timeout (default 1 s), including the DMA path. [verified] |
| The hang | Not explained by the source. A bounded timeout repeated per ECC chunk (8 per page) over a large range looks like a hang on a serial console, but I cannot tell from the code what the script's raw operation hit once no MTD device existed. The logs were in a temporary directory that no longer exists. **Unknown.** |

### 2.4 Is it fixable?

Yes, and without changing mainline code:

- For a **read-only look at a BSP-formatted chip**: drop `nand-on-flash-bbt`, expose one read-only partition, ignore the in-RAM bad-block table. Nothing is written.
- For the **final system**: the chip is erased first, so the scan sees erased blocks and real bad blocks only, and the on-flash BBT is created once on a clean chip. The BSP/mainline marker mismatch stops mattering because no BSP-formatted data remains.

---

## 3. Facts checked for this design

### 3.1 Debian kernel configuration [verified]

Source: `linux-image-6.12.117+deb13-armmp_6.12.117-1_armhf.deb` downloaded from deb.debian.org and unpacked on the PC; `boot/config-6.12.117+deb13-armmp`. This is the real config, not an inference.

| Option | Value | Consequence |
|---|---|---|
| `CONFIG_MTD` | y | |
| `CONFIG_MTD_RAW_NAND` | **y** | `nand_hynix.c` is inside `vmlinux`; cannot be replaced by DKMS |
| `CONFIG_MTD_NAND_SUNXI` | m | `sunxi_nand.ko` shipped |
| `CONFIG_DMA_SUN4I` | y | DMA path available |
| `CONFIG_MTD_OF_PARTS` | m | |
| `CONFIG_MTD_CMDLINE_PARTS` | not set | `mtdparts=…slc` on the command line is **not** available; partitions must come from DT |
| `CONFIG_MTD_PARTITIONED_MASTER` | not set | |
| `CONFIG_MTD_UBI` | m | |
| `CONFIG_MTD_UBI_BEB_LIMIT` | 20 | |
| `CONFIG_MTD_UBI_WL_THRESHOLD` | 4096 | compile-time; see risks |
| `CONFIG_MTD_UBI_FASTMAP` | not set | full scan at attach |
| `CONFIG_MTD_UBI_BLOCK` | y | ubiblock available (option C) |
| `CONFIG_UBIFS_FS` | m, with LZO, ZLIB, ZSTD, XATTR, SECURITY | |
| `CONFIG_SQUASHFS`, `CONFIG_OVERLAY_FS` | m | option C possible |
| `CONFIG_MTD_NAND_NANDSIM` | m | host-side testing possible |
| `CONFIG_KEXEC` | y | |
| `CONFIG_MODVERSIONS` | y; `MODULE_SIG` y, not forced | DKMS modules load (unsigned taint) |
| `CONFIG_DEBUG_INFO_BTF` | not set | the §B.9 BTF trap does not exist here |
| `CONFIG_OF_OVERLAY` | not set | overlays must be applied before the kernel starts |

`CONFIG_MTD_SLC_ON_MLC_EMULATION` **does not exist**. SLC emulation is not a Kconfig option. It is the `MTD_SLC_ON_MLC_EMULATION` partition flag in `mtdcore.c`, always compiled in since 5.8, switched on per partition by the DT property `slc-mode`. It needs a page pairing scheme on the master device (`add_mtd_device()` returns `-EINVAL` without one).

`vmlinuz-6.12.117+deb13-armmp` is 6,074,880 bytes.

For comparison, the Armbian 6.18.38 config in `armbian/x-268-image/` has `MTD_RAW_NAND=m`, `MTD_NAND_SUNXI=m`, `MTD_UBI=y`, `UBIFS_FS=y`, `MTD_UBI_BLOCK` not set. The design also runs there.

### 3.2 Debian's stock DTB [verified]

`usr/lib/linux-image-6.12.117+deb13-armmp/sun7i-a20-cubietruck.dtb`, decompiled:

- `/soc/nand-controller@1c03000` exists, `compatible = "allwinner,sun4i-a10-nand"`, **`status = "disabled"`**, with clocks and the DMA channel.
- There are **no NAND pin groups**, no `nand@0` chip node, no partitions.
- The DTB has **no `__symbols__` node**, so overlays that reference base labels cannot be applied.

So the stock DTB is not usable as is. The overlay in appendix A uses `target-path` and overlay-local phandles only. It was compiled with `dtc` and applied to Debian's real DTB with `fdtoverlay` on the PC; the merged tree has the controller enabled, the three pin groups, the chip node and the partitions.

### 3.3 Read-retry for this exact chip [verified in source]

- Vendor: `read_retry_type 0x020708` = mode 2, 7 retry cycles, 8 registers. Registers `CC BF AA AB CD AD AE AF`. Values come from an OTP page: reset; `0x36`; addr `0xFF` = `0x40`; addr `0xCC` = `0x4D`; `0x16 0x17 0x04 0x19`; read page `0x200`; 2 header bytes `08 08`; 1024 bytes = 8 copies of (64 values + 64 inverted); reset; `0x38`.
- Mainline `nand_hynix.c` uses the **same 8 registers** and the same set/apply commands (`0x36`/`0x16`) for its 1x nm path, but a different OTP entry sequence and layout, and it gates on the JEDEC ID. It does not cover this chip.
- Boris Brezillon's 2014 RFC "mtd: nand: add hynix specific initializer" implements exactly the vendor sequence above for ID `ad de 94 da 74 c4`. It was not merged in that form. Two independent sources agree on the sequence.

### 3.4 Page pairing [assumed]

Mainline sets a pairing scheme only for the sibling `H27UCG8T2ETR` (`dist3_pairing_scheme`: LSB pages 0, 1, 3, 5 … 253; MSB pages 2, 4 … 254, 255). For the `ATR` chip nothing is set. I assume the same distance-3 scheme, which is the usual one for Hynix MLC of that generation. This must be confirmed (datasheet table, and bench test 2.3) before SLC mode is trusted.

### 3.5 initramfs-tools [verified]

Trixie's `initramfs-tools` parses `ubi.mtd=` in `init`, runs `modprobe ubi mtd=$UBIMTD` in `scripts/local`, and its hook adds `ubi`, `ubifs`, `deflate`, `zlib`, `lzo` when the root is UBIFS. `root=ubi0:rootfs rootfstype=ubifs ubi.mtd=rootfs` works without a custom mount script.

### 3.6 U-Boot [verified in `uboot-mainline/`, 2025.04]

No `MTD_SLC_ON_MLC_EMULATION` and no `slc-mode` support. U-Boot cannot attach a UBI device that Linux uses in SLC mode without new code. This is why the boot files do not live in UBI (section 6).

### 3.7 Compile check of the new module [verified]

The skeleton in appendix B was compiled for ARM against a private copy of the 6.12 tree: no compiler warnings. The seven symbols it imports (`__register_mtd_parser`, `deregister_mtd_parser`, `nand_select_target`, `nand_deselect_target`, `nand_reset_op`, `nand_read_page_op`, `nand_read_data_op`) are all `EXPORT_SYMBOL_GPL` in 6.12. It was not linked against a Debian `Module.symvers` and never ran.

---

## 4. Options compared

### 4.1 Summary

| | A. MTD + UBI (SLC mode) + UBIFS | B1. New FTL, full MLC, on MTD or on the controller | B2. New FTL block driver on top of UBI (SLC mode) | C1. UBI + ubiblock/squashfs + overlay | C2. BSP physical layer + new upper layers | Current (BSP FTL port) |
|---|---|---|---|---|---|---|
| Out-of-tree kernel code | ~250 lines | 6–10 k lines | 3–5 k lines + the 250 | ~250 lines | ~15 k lines BSP + new | ~25 k lines |
| Works on stock Debian kernel | yes | yes, DKMS | yes, DKMS | yes | per-kernel build pain stays | prebuilt per kernel |
| Root volume | **3.72 GiB**, compressed | ~6.5–6.9 GiB | ~3.2 GiB, uncompressed | 3.72 GiB split in two | — | ~7 GiB FTL disk (1.6 GiB image deployed) |
| Power-loss safety | designed in, field-proven | must be designed, proven from zero | mapping layer must be proven | as A | as B | weak: no-journal ext4 on a loop on an FTL with known bugs |
| Paired-page corruption | impossible (LSB pages only) | must be handled by the FTL | impossible | impossible | open | handled by BSP, unverified |
| Silent corruption | BCH + CRC32 on every node | only if built in | ext4 metadata checksums only | squashfs + UBIFS CRCs | — | possible |
| Effort to trustworthy | ~3 weeks + soak | 4–6 months + long soak | 2–3 months + soak | ~4 weeks | — | — |

### 4.2 Option A in detail

**MLC status of UBI.** `ubi_attach_mtd_dev()` refuses `MTD_MLCNANDFLASH` unless the partition has `MTD_SLC_ON_MLC_EMULATION` ("ubi: refuse attaching … MLC NAND is not supported"). Plain MLC under UBI is not offered by mainline and is unsafe: UBI and UBIFS assume that programming one page cannot damage another.

**SLC emulation.** With the flag, MTD maps the partition to the LSB page of each pair. A 2 MiB block becomes a 1 MiB erase block of 128 pages. MSB pages are never programmed. Consequences:

- A power cut while programming can only damage the page being written. Paired-page corruption cannot occur.
- Cells hold one bit, so read margins, retention and endurance are far better than in MLC use.
- Capacity halves.

**Capacity.** Root partition = blocks 60–4091 = 4032 PEBs of 1 MiB. LEB = 1 MiB − 2 pages = 1,032,192 bytes (no sub-page writes: the driver sets `NAND_NO_SUBPAGE_WRITE` for scrambled chips). UBI reserves 160 PEBs for bad blocks (20 per 1024 of the whole device counted in 1 MiB units) and 4 for itself. Volume = 3868 LEBs = **3.72 GiB** (3.99 GB). UBIFS overhead is a few percent. With zstd a typical Debian root filesystem compresses roughly 2:1, so expect about 5–7 GB of files to fit. That figure is an estimate, to be measured in stage 3.

**Read-retry.** Missing in mainline for this chip (3.3). In SLC mode it is less critical than in MLC mode, and a failed read is still reported as an error, never as data. It is still wanted for retention over years.

**What is missing in the stock kernel:** a pairing scheme for this chip, read-retry for this chip. Both are chip quirks that belong in `nand_hynix.c`.

### 4.3 Why a small module, and why it is a partition parser

Debian has `CONFIG_MTD_RAW_NAND=y`. `nand_hynix.c` is in `vmlinux`. DKMS cannot replace it. The choices are a custom kernel (violates the project requirements), or adding the quirks from outside through public interfaces.

The MTD core calls a partition parser with the master `mtd_info` **after** `nand_scan()` and **before** any partition is registered. A parser is a registered, public extension point (`module_mtd_part_parser()`), selected by the `compatible` of the DT `partitions` node. `ctnand_parts.ko` is such a parser. In its `parse_fn` it:

1. checks the chip ID (`ad de 94 da 74 c4`) and returns 0 for anything else;
2. calls `mtd_set_pairing_scheme()` if the master has none;
3. reads the read-retry OTP table through the controller's `exec_op` and sets `chip->ops.setup_read_retry` and `chip->read_retries = 8`, if the core has not done so; if the table cannot be read it logs a warning and continues without read-retry;
4. returns the partitions described in DT, with `MTD_SLC_ON_MLC_EMULATION` on those marked `slc-mode`.

Honest assessment: using a parser as the hook for chip quirks is a workaround. It is small, uses only exported symbols and public headers, and fails safe. The proper home for steps 2 and 3 is upstream `nand_hynix.c`, about 150 lines. Plan to send those patches; trixie will stay on 6.12, so the module is needed for the lifetime of trixie in any case.

**Failure behaviour.** The parser must be registered before `sunxi_nand` probes. The package ships `softdep sunxi_nand pre: ctnand_parts`, and the initramfs hook includes both. If the parser is absent anyway: the core finds no parser for the `compatible`, the generic `fixed-partitions` fallback ignores a `partitions` node with a foreign compatible, no partitions are created, `ubi.mtd=rootfs` finds nothing, and the boot stops in the initramfs shell. Nothing is written. The boot updater refuses to flash a kernel whose initrd lacks the module (section 10).

### 4.4 Option B — a new FTL block driver (sketch, not recommended)

The best form would sit on mainline MTD, never on the controller directly, so that ECC, scrambling and timing stay mainline.

- **Mapping:** page-level, log-structured. Logical 4 KiB or 8 KiB units → (block, page). Full map in RAM: 8 GiB / 8 KiB = 1 M entries × 4 bytes = 4 MiB; fine with 2 GB RAM. Each page's OOB user bytes (26 usable after the BBM) carry logical address, sequence number and a CRC, so the map can be rebuilt by scanning.
- **Checkpoints:** the map is written to reserved blocks every N writes and at clean shutdown, as chained, CRC-protected segments with a sequence number. Mount = newest valid checkpoint + replay of the blocks written since (listed in a small open-block log).
- **GC:** greedy or cost-benefit victim selection, hot/cold separation into two write frontiers, 7–10 % over-provisioning, background GC below a free-block watermark and foreground GC when free blocks run out.
- **Wear levelling:** per-block erase counters in the checkpoint; dynamic (allocate the least-worn free block) plus static (move cold data when the spread exceeds a threshold).
- **Power-loss protocol on MLC:** this is the hard part. Programming an MSB page can destroy the already acknowledged data in its paired LSB page. Options: (a) acknowledge a flush only when the whole pair is programmed and keep a copy of the LSB half in a dedicated SLC-mode log until then; (b) use SLC mode everywhere, which gives up the capacity that was the only reason to build this. On mount: detect the last written page per open block, verify by ECC and CRC, discard torn pairs, re-copy the tail of every open block to a fresh block because the pages after a power cut are unstable.
- **Read disturb / retention:** per-block read counters, relocation above a threshold; background patrol read; relocation when corrected bits exceed a threshold; read-retry.
- **Bad blocks:** program or erase status failure → relocate, mark bad in the BBT, shrink the spare pool, go read-only when it is empty.
- **Error reporting:** uncorrectable read → `BLK_STS_MEDIUM` for that request; metadata inconsistency → device goes read-only; per-device counters in sysfs.

Capacity: about 6.5–6.9 GiB in MLC mode. Variant B2 puts only the mapping/GC layer on UBI volumes in SLC mode: simpler, but about 3.2 GiB without compression, which is worse than UBIFS on the same medium.

Why not: it is the part of the current solution that is unstable, rebuilt from zero. An FTL is trusted after years of power-cut testing, not after it compiles. It needs the same two chip quirks as option A anyway. It is a large DKMS module that must follow block-layer API changes with every kernel. Choose it only if 3.7 GiB is truly not enough and several months are available.

### 4.5 Option C — hybrids

- **C1: UBI (SLC mode) with a static volume holding squashfs on ubiblock, plus a UBIFS volume as overlay upper.** Works on the stock kernel (`MTD_UBI_BLOCK=y`). Good for an appliance with factory reset. For a generic Debian that is upgraded with apt it is worse than A: every upgraded file exists twice, the read-only base turns into dead weight, the initramfs needs custom logic. Not chosen. It remains a valid variant of the same stack if an immutable base is wanted later.
- **C2: keep the BSP physical layer for raw access, write new upper layers.** Keeps the worst-maintained code, including the read-back path that reports false ECC errors (project log §B.9), and keeps the per-kernel build problem. Rejected.
- **C3: keep the BSP module only as a one-time migration or recovery tool.** Acceptable as a fallback for the wipe step (section 11); it is not installed on the final system.
- **ext4/f2fs on `mtdblock`:** no wear levelling, no bad-block handling. Rejected.

### 4.6 Decision

**Option A.**

---

## 5. Architecture

```
            apt / dpkg                         systemd timers
                |                                    |
  linux-image-armmp  ctnand-boot hooks        ctnand-health
                |          |                         |
          /boot (UBIFS)    | FIT                     | patrol read, counters
                |          v                         v
  +---------------------------+   +----------------------------------+
  | UBIFS  ubi0:rootfs  (/)   |   | boot-a / boot-b  (raw MTD, MLC)  |
  | journal, CRC32, zstd      |   | one FIT each, sha256             |
  +---------------------------+   +----------------------------------+
  | UBI  wear levelling, bad  |                  ^
  | PEBs, scrubbing           |                  | nand read (U-Boot)
  +---------------------------+                  |
  | MTD partition "rootfs", slc-mode (1 MiB PEBs)|
  +----------------------------------------------+-------------------+
  | MTD master: raw NAND core, on-flash BBT, read-retry (ctnand_parts)|
  | sunxi_nand: HW BCH 40 bit/1 KiB, scrambler, DMA                   |
  +-------------------------------------------------------------------+
  | SK Hynix H27UCG8T2ATR, 4096 x 2 MiB                               |
  +-------------------------------------------------------------------+
```

Kernel command line (stored in the DTB's `/chosen`, see section 9):

```
console=ttyS0,115200 ubi.mtd=rootfs root=ubi0:rootfs rootfstype=ubifs rw
```

`/etc/fstab`: `ubi0:rootfs / ubifs defaults,noatime 0 0`. No loop device, no fsck pass (UBIFS recovers by journal replay at mount).

---

## 6. On-flash layout

Physical blocks of 2 MiB. All numbers are inclusive.

| Blocks | Offset | Size | MTD name | Mode | Content | Written by |
|---|---|---|---|---|---|---|
| 0–3 | 0x0000_0000 | 8 MiB | `spl` | raw, BROM format (1 KiB ECC, seed 0x4a80) | SPL, one copy per block | U-Boot package, raw write |
| 4–7 | 0x0080_0000 | 8 MiB | `uboot` | ECC 40/1 KiB, MLC | U-Boot proper, copy 1 at block 4, copy 2 at block 6 | U-Boot package |
| 8–11 | 0x0100_0000 | 8 MiB | `bootenv` | ECC, MLC | reserved for the bootloader (environment, boot counter); unused by this design | bootloader, optional |
| 12–35 | 0x0180_0000 | 48 MiB | `boot-a` | ECC, MLC | FIT image: kernel + initrd + DTB (primary) | `ctnand-boot-update` |
| 36–59 | 0x0480_0000 | 48 MiB | `boot-b` | ECC, MLC | FIT image (previous known-good) | `ctnand-boot-update` |
| 60–4091 | 0x0780_0000 | 7.875 GiB raw | `rootfs` | **SLC mode**, 4032 PEBs of 1 MiB | UBI, one volume `rootfs`, UBIFS | kernel |
| 4092–4095 | 0x1_FF80_0000 | 8 MiB | not exposed | ECC | on-flash bad-block table, main + mirror | kernel NAND core only |

Notes:

- Everything from block 4 up uses one format: hardware BCH 40 bit/1 KiB, scrambler on, mainline OOB layout. Linux and mainline U-Boot both read and write it natively.
- The boot slots stay in MLC mode because U-Boot has no SLC emulation. They are protected differently: two slots, a hash over the content, periodic verification (section 7.5).
- 48 MiB per slot holds a 6.1 MiB kernel, an initrd of up to about 35 MiB and the DTB, with room to skip bad blocks. The updater refuses images larger than 40 MiB.
- The last page of each block in 0–3 must stay erased, so the one-time bad-block scan does not take the BROM-format data for bad-block markers. After the on-flash BBT exists this no longer matters.
- The reserve costs 120 MiB of 8 GiB.

---

## 7. Stability mechanisms and how errors surface

### 7.1 ECC and read-retry

- Hardware BCH, 40 bits per 1 KiB, the strength the chip table asks for.
- Read-retry: 8 modes from the chip's OTP table, driven by the NAND core's retry loop on uncorrectable reads.
- Uncorrectable after all retries → `-EBADMSG` from MTD. Never returned as data.
- Erased-page detection with bit-flip tolerance is in the driver (`nand_check_erased_ecc_chunk`).

### 7.2 Bad blocks

- One on-flash bad-block table (blocks 4092–4095), created once on the freshly erased chip, used by Linux and by U-Boot.
- Runtime: program or erase failure → UBI moves the data, tortures the PEB, marks it bad, takes a PEB from the reserve of 160. Reserve empty → UBI switches to read-only and says so.

### 7.3 Read disturb and retention

- MTD reports `-EUCLEAN` when corrected bits in a page reach `bitflip_threshold`. Default is 30 of 40. A udev rule from `ctnand-health` lowers it to 24 for an earlier reaction.
- UBI reacts by **scrubbing**: it copies the PEB elsewhere and erases the original.
- UBI only sees what is read. Cold data is covered by a monthly **patrol read** (`ctnand-patrol.timer`): `ubihealthd` from mtd-utils if the Debian package ships it, otherwise a sequential read of `/dev/ubi0_0`. Both make UBI scrub weak PEBs.

### 7.4 Wear levelling and power loss

- UBI levels wear over all 4032 PEBs with persistent erase counters.
- UBIFS: journal, out-of-place updates, CRC32 on every node, atomic LEB change in UBI, recovery of the journal tail and of interrupted garbage collection at mount.
- SLC mode removes paired-page corruption.
- What is durable: data that was `fsync`ed or `sync`ed. dpkg syncs. Unsynced data from the last seconds before a power cut may be lost; the filesystem stays consistent.
- No fsck is needed or possible; a failed mount is a real error and is reported.

### 7.5 Boot slots

- Each slot holds a FIT with sha256 hashes. U-Boot verifies and falls back to the other slot.
- The updater writes one slot at a time and verifies each by reading back and hashing. At every moment one slot is valid.
- `ctnand-boot-verify.timer` (monthly): reads both slots, compares hashes with the recorded ones, reads the corrected-bit statistics (`ECCGETSTATS`), rewrites a slot that mismatches or shows rising bit flips. MLC retention in the boot region is covered by this refresh.

### 7.6 Where the operator sees an error

| Event | What happens | Where it shows |
|---|---|---|
| Uncorrectable data page | UBI retries, then UBIFS returns `EIO` for that file | application error, kernel log `UBIFS error … bad node` |
| Corrupt metadata | UBIFS switches to read-only | mount flags, kernel log, `ctnand-health` exits non-zero |
| Bit flips above threshold | scrub, transparent | `ecc_stats` in sysfs, `ctnand-health` trend |
| Write/erase failure | PEB marked bad, reserve shrinks | `ubinfo -a`, journal warning when reserve < 40 |
| Reserve exhausted | UBI read-only | kernel log, health check fails |
| Slot hash mismatch | U-Boot boots the other slot; Linux rewrites the bad one | U-Boot console, journal |
| Module missing for a new kernel | slot not written, old kernel stays | dpkg output, journal |

There are two independent checks under every byte of the root filesystem (BCH and CRC32). The current stack has one (BCH) and an ext4 without journal on top.

---

## 8. Components and packages

| Package | Arch | Contents | Depends |
|---|---|---|---|
| `ctnand-quirks-dkms` | all | DKMS source of `ctnand_parts`; `/etc/modprobe.d/ctnand.conf` (`softdep sunxi_nand pre: ctnand_parts`) | `dkms`, `linux-headers-armmp` |
| `ctnand-boot` | all | `/usr/sbin/ctnand-boot-update`, `ctnand-boot-verify` + timer; hooks in `/etc/kernel/postinst.d/zz-ctnand-boot`, `/etc/kernel/postrm.d/`, `/etc/kernel/header_postinst.d/`, `/etc/initramfs/post-update.d/`; initramfs hook `/usr/share/initramfs-tools/hooks/ctnand` (forces `sunxi_nand`, `ofpart`, `ctnand_parts`, `ubi`, `ubifs`, `zstd`); `/usr/share/ctnand/ctnand.dtbo` and its source; `/etc/default/ctnand-boot` (command line, slot names, size limit) | `mtd-utils`, `u-boot-tools`, `device-tree-compiler`, `initramfs-tools`, `ctnand-quirks-dkms` |
| `ctnand-health` | all | patrol timer, udev rule for `bitflip_threshold`, `ctnand-health` report (bad PEBs, reserve, max erase count, corrected bits), optional journald size limit drop-in | `mtd-utils` |
| `ctnand-installer` | all | not installed on the target: `ctnand-bbscan`, `ctnand-format`, restore scripts, installer initramfs recipe | — |
| `u-boot-cubietruck-nand` | armhf | by the bootloader design; writes MTD `spl` and `uboot` | — |
| `ctnand-debian` | all | metapackage: the above + `linux-image-armmp` + `linux-headers-armmp` | — |

No file on the root filesystem is outside a package. Removed from the system: `sunxi-nand-bsp-*`, `ctnand-rawboot`, `nandloop-initramfs`, `ctnand-firstboot`.

On-board DKMS is expected to work here where it failed with Armbian: Debian's headers packages are complete (`linux-headers-*-armmp` depends on `linux-kbuild` and the matching gcc), and there is no BTF. The module is one C file.

---

## 9. Requirements on the bootloader

Precise contract for the parallel U-Boot design:

1. **SPL** in blocks 0–3, BROM boot0 format. It loads U-Boot proper from block 4 and falls back to block 6. The last page of each of these blocks stays erased.
2. **U-Boot proper** in blocks 4–7, two copies (4 and 6), in the standard format: BCH 40 bit/1 KiB, scrambler with the mainline seeds, mainline OOB layout. This is what mainline U-Boot's `sunxi_nand` does for this chip ID.
3. **Kernel, initrd and DTB come from a raw region, not from UBI.** U-Boot does not need UBI, UBIFS or SLC-mode support.
   - Slot A: offset `0x01800000`, length `0x03000000` (blocks 12–35).
   - Slot B: offset `0x04800000`, length `0x03000000` (blocks 36–59).
   - Each slot starts with one FIT image holding a zImage, an initramfs and a flattened device tree, each with a sha256 hash, one default configuration.
   - Read with bad-block skipping (`nand read` semantics). Reading the FIT header first and then `totalsize` bytes is enough.
4. **Boot order:** verify and boot slot A; if reading or hash verification fails, boot slot B. A boot counter with fallback to B is welcome but optional; blocks 8–11 are reserved for it.
5. **Bad blocks:** U-Boot uses the same on-flash bad-block table as Linux (`nand-on-flash-bbt` in its DT, or `CONFIG_SYS_NAND_USE_FLASH_BBT`; table without OOB markers, in the last 4 blocks). It must not create, move or rewrite the table and must not patch `nand_block_checkbad()` away.
6. **No writes in a normal boot.** U-Boot never erases or programs blocks 12–4095 on its own.
7. **Command line:** the DTB inside the FIT carries `/chosen/bootargs`. U-Boot must leave the `bootargs` environment variable unset so that it does not overwrite it. Standard fixups (memory, MAC address) are fine.
8. **Load addresses:** room for a FIT of up to 40 MiB.
9. **Installer build only:** `nand scrub` available, for the one-time wipe (section 11).
10. **Nice to have:** read-retry for this chip in U-Boot (same table as section 3.3), since the slots are in MLC mode.

What Linux provides to the bootloader package: writable MTD partitions `spl` and `uboot`. SPL images made with `sunxi-nand-image-builder` are written raw with OOB (`nandwrite -n -o`); U-Boot proper with `nandwrite -p`. No BSP writer is needed.

---

## 10. Kernel-upgrade flow

`apt upgrade` brings `linux-image-6.12.N-armmp` and, through `linux-headers-armmp`, the matching headers.

1. `/etc/kernel/postinst.d/dkms` builds `ctnand_parts.ko` for the new version. If the headers are configured later in the same run, `/etc/kernel/header_postinst.d/dkms` builds it then.
2. `/etc/kernel/postinst.d/initramfs-tools` creates `/boot/initrd.img-N`. Our initramfs hook adds the NAND modules and the softdep file.
3. `zz-ctnand-boot` runs `ctnand-boot-update N`. The same script is also called from `/etc/initramfs/post-update.d/` (any later `update-initramfs -u`) and from `header_postinst.d` (the late-headers case), so the result converges whatever the order.

`ctnand-boot-update N`:

1. **Checks before any write.** `ctnand_parts.ko` exists for N and is inside the initrd; `vmlinuz-N` and the stock DTB exist. Otherwise: print a warning, leave both slots alone, exit 0. The board keeps booting the old kernel.
2. Builds the DTB: `fdtoverlay` of Debian's `sun7i-a20-cubietruck.dtb` for version N with `ctnand.dtbo`, then sets `/chosen/bootargs` from `/etc/default/ctnand-boot`.
3. Builds the FIT with `mkimage` into `/boot/ctnand/N.fit` (temporary name, `fsync`, rename). Size limit 40 MiB, checked before any write.
4. If slot B does not already hold the FIT that is in slot A: erase B, write A's current FIT to B, read back, compare sha256.
5. Erase A, write the new FIT, read back, compare sha256. On mismatch retry once, then restore the previous FIT to A and report failure.
6. Records the hashes of both slots in `/var/lib/ctnand/slots`.

State after an upgrade: A = new kernel, B = previous kernel. A power cut in step 4 leaves A valid (old kernel). A power cut in step 5 leaves B valid (old kernel). The previous kernel's modules are still installed because Debian keeps the old kernel package until autoremove.

Writes use `flash_erase` and `nandwrite -p -m` (skip bad blocks, mark a block bad on write failure and continue).

Kernel removal (`postrm.d`): if the removed version is in slot B, B is rewritten with a copy of A.

There is no PC-side step for a kernel bump.

Debian's `flash-kernel` solves the same problem for other boards with the same hook points. It is not used because it has no two-slot write with verification; the hook layout follows its model.

---

## 11. Migration from the current boards

The existing v2.1 flash image stays the rollback path for every step.

**A. On the running BSP system (non-destructive)**

1. Install the new packages. With no MTD device present, the hooks only build `/boot/ctnand/*.fit` and skip flashing.
2. Install `linux-image-armmp`, `linux-headers-armmp`, `mtd-utils`, `u-boot-tools`. Change `fstab` to the UBIFS line in a staged copy, not on the live system.
3. Back up the root filesystem off the board: `tar --xattrs --acls --numeric-owner --one-file-system -cpf - /` to the PC over the network or to a USB/SATA disk; record a sha256 and a file count. Keep a list of installed packages.
4. Save the bad-block knowledge of the BSP format (bench stage 1 produces the tool): for every block, the BSP's view of the bad flag in the first and last page.

**B. Reformat (destructive; from RAM, FEL-booted)**

5. FEL-boot the new U-Boot. Erase all blocks 0–4095 **except the blocks in the bad list**, with `nand scrub` per range, driven by a generated script. This also removes any stale bad-block table in 4092–4095. Fallback if U-Boot's erase path misbehaves on this chip: the BSP module's `PHY_SimpleErase` through `ct_bootpoke`, which has erased these blocks reliably before.
   - Linux cannot do this step: with the BSP data present, its in-RAM table marks most blocks bad and `nand_erase_nand()` refuses bad blocks.
6. FEL-boot the installer (Debian armmp kernel, final DTB, initramfs with the NAND modules, mtd-utils and the installer scripts). First boot on the clean chip: the core scans, finds erased blocks and the remaining real bad blocks, and writes the on-flash BBT.
7. Mark any block from the saved bad list that the scan did not catch (`MEMSETBADBLOCK`).
8. Optional, recommended once per board: one write-and-verify pass over all blocks (`nandtest`), marking blocks that fail or need more than 24 corrected bits. Costs one erase cycle.
9. Write SPL (raw), U-Boot twice, the FIT to slot B then slot A, each verified.
10. `ubiformat` the `rootfs` partition, `ubiattach`, `ubimkvol -N rootfs -m`, mount with `compr=zstd`, unpack the backup, install the staged `fstab`, `sync`, unmount, detach.
    - For fleet flashing, build one UBI image on the PC (`mkfs.ubifs -m 8192 -e 1032192 -c 3868 -x zstd`, `ubinize -p 1MiB -m 8192`) and write it with `ubiformat -f`. UBIFS grows to the volume size on first mount.

**C. First boot**

11. Power-cycle without FEL. Check the kernel log (UBI attach summary, bad PEB count, read-retry line), run `ctnand-health`, compare file checksums with the backup.

---

## 12. Bench test plan

Stage 0 needs no board. Stage 1 writes nothing to flash. Stages 2–4 run on one test board that has a verified backup.

**Stage 0 — PC only**

- 0.1 Build `ctnand_parts` against Debian's headers in an armhf chroot through DKMS; check `modinfo` and symbol versions.
- 0.2 QEMU with the Debian armmp kernel and `nandsim` configured as an MLC chip: parser, SLC partition, UBI attach, UBIFS mount, the full hook chain including a simulated kernel bump.
- 0.3 UBI/UBIFS power-cut emulation (debugfs fault injection) under `fsstress`; the `integck` test from mtd-utils.

**Stage 1 — read-only probe (FEL-booted RAM kernel, nothing written)**

DT for this stage: controller enabled, **no `nand-on-flash-bbt`**, one partition covering the chip marked `read-only`.

- 1.1 Probe: ID, geometry, ECC 40/1024, timing mode, DMA in use, no timeout messages. Probe time.
- 1.2 Record the bad-block scan result. Expectation from section 2: programmed BSP blocks appear bad. Confirms or refutes the analysis.
- 1.3 `nanddump` of blocks 6–11 (kernel written by the BSP writer) with ECC; compare the hash with the known file. Record corrected-bit statistics. Shows mainline reads of BSP-written pages and the health of the cells.
- 1.4 Dump blocks 4092–4095 and look for a `Bbt0`/`1tbB` signature left by the earlier attempt.
- 1.5 Load `ctnand_parts`; read the read-retry OTP table; check header `08 08` and the inverted copies; compare the table across boards. (Changes chip mode temporarily, programs nothing.)
- 1.6 `ctnand-bbscan`: read first and last page of every block, undo the marker XOR, classify each block as erased / BSP-good / BSP-bad / factory-bad / unreadable. Save the list off the board.
- 1.7 Read throughput, DMA versus PIO.

**Stage 2 — confined write tests (test board, after backup)**

- 2.1 Erase, program, read back on 16 blocks through mainline with ECC and scrambling (`nandtest`); power-cycle; read again.
- 2.2 Raw write of an SPL image to block 0 and a BROM boot test. Proves the raw write path that replaces `ct_bootpoke`.
- 2.3 **Pairing check:** program a block page by page and time each program operation. LSB pages are markedly faster than MSB pages; the pattern must match 0, 1, 3, 5 … Then program only the presumed LSB pages of a block, power-cut during programming of an MSB page in a second block, and verify the LSB data in both.
- 2.4 Create an `slc-mode` partition on a few blocks; `nandtest`; UBI on it; forced scrubbing.
- 2.5 Read-retry: check that mode 0 reproduces normal reads; step through all 8 modes on a good page and record corrected bits per mode.

**Stage 3 — full format on the test board**

- 3.1 Wipe, BBT creation, compare the BBT with the list from 1.6.
- 3.2 Full layout, UBI format, restore, boot through FEL-loaded U-Boot, then cold boot from NAND.
- 3.3 Measure: UBI attach time (no fastmap), boot time, write and read throughput, real compression ratio and free space.

**Stage 4 — soak and faults**

- 4.1 Write/verify cycles with reboots, 1 GB each, at least 20 rounds; `fsstress` overnight.
- 4.2 Power cuts with the rig: at least 300 cuts at random times during `apt install`, large copies and `sync` storms. After each: mount succeeds, kernel log clean, every file that was synced before the cut has the right checksum.
- 4.3 Kernel bump through apt, then power cuts placed in each slot write. The board must boot every time.
- 4.4 Corrupt slot A on purpose; U-Boot must boot B; `ctnand-boot-verify` must repair A.
- 4.5 Boot without `ctnand_parts` in the initrd: must stop in the initramfs shell with the flash untouched.
- 4.6 Run the patrol read; watch scrub counts and the bit-flip trend over two weeks.

**Stage 5 — fleet.** Migrate the remaining boards with the UBI image.

Exit criteria for stage 4: zero corrupted synced files, zero unbootable states, no growth of bad PEBs beyond single digits.

---

## 13. Effort estimate

| Work item | Days |
|---|---|
| Stage 0 and 1: module build, read-only probe, `ctnand-bbscan` | 2–3 |
| `ctnand_parts` to production quality, read-retry and pairing proven (stage 2) | 3–4 |
| `ctnand-boot` (overlay, FIT, slot writer, hooks, verify timer) and `ctnand-health` | 3–4 |
| Installer initramfs, wipe and format scripts, UBI image build | 3–4 |
| Stage 3 and 4 execution and fixes | 3–5 of work, about 2 weeks elapsed |
| Upstream patches for pairing and read-retry (optional) | 2–3, plus review time |

Total about **3 weeks of work, 4–5 weeks elapsed** with soak. This assumes the bootloader from the parallel design is available for stage 3. Option B would be 4–6 months before a comparable level of trust.

---

## 14. Risks and unknowns

1. **Pairing scheme assumed, not confirmed.** If it is wrong, SLC mode gives no protection and wastes half the chip. Test 2.3 and the datasheet decide. Blocking.
2. **Mainline program/erase path never ran on these boards.** Only reads through the U-Boot port are proven; U-Boot's raw write once failed with `-5` (§A.7). Stage 2.1 and 2.2 decide. Fallback inside the same design: PIO instead of DMA.
3. **Read-retry through `exec_op`.** The OTP sequence is known from two sources but the address-plus-data instruction without a command is untested on `sunxi_nfc_exec_op`. If it fails, the system still works without read-retry, with less retention margin.
4. **The §A.7 hang is unexplained.** Stage 1 must reproduce the conditions carefully and watch for timeouts.
5. **Bad-block knowledge after BSP formatting.** Factory markers were overwritten by BSP conventions. Mitigation: saved list, marker scan, optional full write-verify pass. Some weak block may only show up later; UBI handles that at run time.
6. **Parser as quirk hook.** Depends on module load order. Fails safe, but a kernel update whose module build fails leaves the board on the old kernel until someone notices. `ctnand-health` reports a version mismatch between the installed and the flashed kernel.
7. **`CONFIG_MTD_UBI_WL_THRESHOLD=4096` is compile-time.** Static data is only moved after a spread of 4096 erase cycles. At about 1 GiB written per day into roughly 1500 free PEBs this takes many years; with heavy write loads it matters. Mitigation: noatime, bounded journal, tmpfs for `/tmp`, erase-counter reporting.
8. **No fastmap.** UBI reads two pages of each of 4032 PEBs at attach. Expect several seconds of extra boot time; measured in 3.3.
9. **Capacity.** 3.72 GiB volume. If the fleet needs more, the answer is external storage for data, not MLC mode.
10. **Boot slots in MLC mode** without read-retry in U-Boot. Mitigated by two slots, hashes and monthly refresh.
11. **Unknown wear** from the BSP period; UBI starts its erase counters at zero.
12. **`ubihealthd` availability** in Debian's mtd-utils not checked; a plain patrol read is the fallback.
13. **Driver fixes after 6.12.** `sunxi_nand.c` received fixes in later kernels. Review the stable 6.12.y log for this file before stage 2.
14. **Kernel command line in the DTB** depends on U-Boot not setting `bootargs`; part of the bootloader contract.

---

## Appendix A — DT overlay (applies to Debian's stock DTB, checked with `fdtoverlay`)

```dts
/dts-v1/;
/plugin/;
/ {
	fragment@0 {
		target-path = "/soc/pinctrl@1c20800";
		__overlay__ {
			ct_nand_pins: ct-nand-pins {
				pins = "PC0", "PC1", "PC2", "PC5",
				       "PC8", "PC9", "PC10", "PC11",
				       "PC12", "PC13", "PC14", "PC15", "PC16";
				function = "nand0";
			};
			ct_nand_cs0: ct-nand-cs0-pin { pins = "PC4"; function = "nand0"; };
			ct_nand_rb0: ct-nand-rb0-pin { pins = "PC6"; function = "nand0"; };
		};
	};
	fragment@1 {
		target-path = "/soc/nand-controller@1c03000";
		__overlay__ {
			pinctrl-names = "default";
			pinctrl-0 = <&ct_nand_pins>, <&ct_nand_cs0>, <&ct_nand_rb0>;
			status = "okay";

			nand@0 {
				reg = <0>;
				allwinner,rb = <0>;
				nand-ecc-strength = <40>;
				nand-ecc-step-size = <1024>;
				nand-on-flash-bbt;

				partitions {
					compatible = "ctnand,hynix-f20-partitions";
					#address-cells = <2>;
					#size-cells = <2>;

					partition@0       { label = "spl";     reg = <0x0 0x00000000 0x0 0x00800000>; };
					partition@800000  { label = "uboot";   reg = <0x0 0x00800000 0x0 0x00800000>; };
					partition@1000000 { label = "bootenv"; reg = <0x0 0x01000000 0x0 0x00800000>; };
					partition@1800000 { label = "boot-a";  reg = <0x0 0x01800000 0x0 0x03000000>; };
					partition@4800000 { label = "boot-b";  reg = <0x0 0x04800000 0x0 0x03000000>; };
					partition@7800000 { label = "rootfs";  reg = <0x0 0x07800000 0x1 0xf8000000>; slc-mode; };
					/* blocks 4092-4095: on-flash BBT, not exposed */
				};
			};
		};
	};
	fragment@2 {
		target-path = "/";
		__overlay__ {
			chosen {
				bootargs = "console=ttyS0,115200 ubi.mtd=rootfs root=ubi0:rootfs rootfstype=ubifs rw";
			};
		};
	};
};
```

The stage-1 variant drops `nand-on-flash-bbt` and replaces the partitions with a single `read-only` one with `compatible = "fixed-partitions"`.

## Appendix B — `ctnand_parts.c` skeleton (compile-checked only, never run)

```c
// SPDX-License-Identifier: GPL-2.0
#include <linux/module.h>
#include <linux/of.h>
#include <linux/slab.h>
#include <linux/mtd/mtd.h>
#include <linux/mtd/partitions.h>
#include <linux/mtd/rawnand.h>

#define CT_RR_MODES	8
#define CT_RR_REGS	8

static const u8 ct_chip_id[] = { 0xad, 0xde, 0x94, 0xda, 0x74, 0xc4 };
static const u8 ct_rr_regs[CT_RR_REGS] = {
	0xcc, 0xbf, 0xaa, 0xab, 0xcd, 0xad, 0xae, 0xaf
};
static u8 ct_rr_values[CT_RR_MODES * CT_RR_REGS];	/* one chip per board */

/* pairing: LSB pages 0,1,3,5..253 / MSB pages 2,4,..254,255 (to be confirmed) */
static int ct_pair_get_info(struct mtd_info *mtd, int page,
			    struct mtd_pairing_info *info)
{
	int lastpage = (mtd->erasesize / mtd->writesize) - 1;
	int dist = (page == lastpage) ? 2 : 3;

	if (!page || (page & 1)) {
		info->group = 0;
		info->pair = (page + 1) / 2;
	} else {
		info->group = 1;
		info->pair = (page + 1 - dist) / 2;
	}
	return 0;
}

static int ct_pair_get_wunit(struct mtd_info *mtd,
			     const struct mtd_pairing_info *info)
{
	int lastpair = ((mtd->erasesize / mtd->writesize) - 1) / 2;
	int page = info->pair * 2;
	int dist = 3;

	if (!info->group && !info->pair)
		return 0;
	if (info->pair == lastpair && info->group)
		dist = 2;
	if (!info->group)
		page--;
	else if (info->pair)
		page += dist - 1;
	if (page >= mtd->erasesize / mtd->writesize)
		return -EINVAL;
	return page;
}

static const struct mtd_pairing_scheme ct_pairing = {
	.ngroups = 2,
	.get_info = ct_pair_get_info,
	.get_wunit = ct_pair_get_wunit,
};

static int ct_exec(struct nand_chip *chip, const struct nand_operation *op)
{
	if (!chip->controller->ops || !chip->controller->ops->exec_op)
		return -EOPNOTSUPP;
	return chip->controller->ops->exec_op(chip, op, false);
}

static int ct_cmd(struct nand_chip *chip, u8 cmd)
{
	struct nand_op_instr instrs[] = { NAND_OP_CMD(cmd, 0) };
	struct nand_operation op = NAND_OPERATION(chip->cur_cs, instrs);

	return ct_exec(chip, &op);
}

static int ct_reg_write(struct nand_chip *chip, u8 addr, u8 val)
{
	struct nand_op_instr instrs[] = {
		NAND_OP_ADDR(1, &addr, 0),
		NAND_OP_8BIT_DATA_OUT(1, &val, 0),
	};
	struct nand_operation op = NAND_OPERATION(chip->cur_cs, instrs);

	return ct_exec(chip, &op);
}

static int ct_setup_read_retry(struct nand_chip *chip, int mode)
{
	const u8 *v = ct_rr_values + mode * CT_RR_REGS;
	int i, ret;

	if (mode < 0 || mode >= CT_RR_MODES)
		return -EINVAL;
	ret = ct_cmd(chip, 0x36);
	if (ret)
		return ret;
	for (i = 0; i < CT_RR_REGS; i++) {
		ret = ct_reg_write(chip, ct_rr_regs[i], v[i]);
		if (ret)
			return ret;
	}
	return ct_cmd(chip, 0x16);
}

/* OTP read: sequence shared by the Allwinner BSP (mode 2) and the 2014 RFC */
static int ct_rr_init(struct nand_chip *chip)
{
	u8 *buf, hdr[2];
	int ret, set, i;

	buf = kmalloc(1024, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;

	nand_select_target(chip, 0);
	ret = nand_reset_op(chip);
	if (!ret)
		ret = ct_cmd(chip, 0x36);
	if (!ret)
		ret = ct_reg_write(chip, 0xff, 0x40);
	if (!ret)
		ret = ct_reg_write(chip, 0xcc, 0x4d);
	if (!ret)
		ret = ct_cmd(chip, 0x16);
	if (!ret)
		ret = ct_cmd(chip, 0x17);
	if (!ret)
		ret = ct_cmd(chip, 0x04);
	if (!ret)
		ret = ct_cmd(chip, 0x19);
	if (!ret)
		ret = nand_read_page_op(chip, 0x200, 0, hdr, sizeof(hdr));
	if (!ret)
		ret = nand_read_data_op(chip, buf, 1024, false, false);
	nand_reset_op(chip);		/* always leave OTP mode */
	ct_cmd(chip, 0x38);
	nand_deselect_target(chip);
	if (ret)
		goto out;

	ret = -EIO;
	if (hdr[0] != CT_RR_MODES || hdr[1] != CT_RR_REGS)
		goto out;
	for (set = 0; set < 8; set++) {
		const u8 *p = buf + set * 128;

		for (i = 0; i < 64; i++)
			if ((u8)(p[i] ^ p[i + 64]) != 0xff)
				break;
		if (i == 64) {
			memcpy(ct_rr_values, p, 64);
			ret = 0;
			break;
		}
	}
out:
	kfree(buf);
	return ret;
}

static int ct_parse(struct mtd_info *master,
		    const struct mtd_partition **pparts,
		    struct mtd_part_parser_data *data)
{
	struct nand_chip *chip;
	struct device_node *np, *pp;
	struct mtd_partition *parts;
	int n, i = 0, ret;

	if (master->type != MTD_MLCNANDFLASH)
		return 0;
	chip = mtd_to_nand(master);
	if (chip->id.len < sizeof(ct_chip_id) ||
	    memcmp(chip->id.data, ct_chip_id, sizeof(ct_chip_id)))
		return 0;

	if (!master->pairing)
		mtd_set_pairing_scheme(master, &ct_pairing);

	if (!chip->ops.setup_read_retry) {
		ret = ct_rr_init(chip);
		if (ret) {
			pr_warn("ctnand: read-retry table unavailable (%d), continuing without\n", ret);
		} else {
			chip->ops.setup_read_retry = ct_setup_read_retry;
			chip->read_retries = CT_RR_MODES;
			pr_info("ctnand: read-retry enabled (%d modes)\n", CT_RR_MODES);
		}
	}

	np = of_get_child_by_name(mtd_get_of_node(master), "partitions");
	if (!np)
		return 0;
	n = of_get_child_count(np);
	parts = kcalloc(n, sizeof(*parts), GFP_KERNEL);
	if (!parts) {
		of_node_put(np);
		return -ENOMEM;
	}
	for_each_child_of_node(np, pp) {
		u64 off, len;

		if (of_property_read_u64_index(pp, "reg", 0, &off) ||
		    of_property_read_u64_index(pp, "reg", 1, &len))
			continue;
		parts[i].offset = off;
		parts[i].size = len;
		parts[i].of_node = pp;
		if (of_property_read_string(pp, "label", &parts[i].name))
			parts[i].name = pp->name;
		if (of_property_read_bool(pp, "read-only"))
			parts[i].mask_flags |= MTD_WRITEABLE;
		if (of_property_read_bool(pp, "slc-mode"))
			parts[i].add_flags |= MTD_SLC_ON_MLC_EMULATION;
		i++;
	}
	of_node_put(np);
	if (!i) {
		kfree(parts);
		return 0;
	}
	*pparts = parts;
	return i;
}

static const struct of_device_id ct_parser_of_match[] = {
	{ .compatible = "ctnand,hynix-f20-partitions" },
	{ }
};
MODULE_DEVICE_TABLE(of, ct_parser_of_match);

static struct mtd_part_parser ct_parser = {
	.parse_fn = ct_parse,
	.name = "ctnand-parts",
	.of_match_table = ct_parser_of_match,
};
module_mtd_part_parser(ct_parser);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Partition parser with SLC-mode pairing and read-retry quirks for H27UCG8T2ATR on sunxi_nand");
```

## Appendix C — Sources

- Local: `kernel/linux-6.12/drivers/mtd/nand/raw/{sunxi_nand.c,nand_hynix.c,nand_ids.c,nand_bbt.c,nand_base.c}`, `drivers/mtd/{mtdcore.c,mtdpart.c}`, `drivers/mtd/ubi/build.c`, `drivers/mtd/parsers/ofpart_core.c`; `repo/drivers/sunxi-nand-v12/lib/src/{boot0/nfc_for_boot0.c,nfc/nfc_w.c,scan/nand_id.c,format/nand_format.c}`; `repo/dts/nand-node.dtsi`; `scratch/felboot-mtd.sh`; `u-boot-2023.01/.config`; `uboot-mainline/`; `armbian/x-268-image/boot/config-6.18.38-current-sunxi`; project log §0, §3, §A.7, §B.0–§B.13.
- Debian: `linux-image-6.12.117+deb13-armmp_6.12.117-1_armhf.deb` (config, DTB, module list) from deb.debian.org; kernel config fragments and `initramfs-tools` (`init`, `scripts/local`, `hook-functions`) from salsa.debian.org, branch `debian/trixie`.
- Boris Brezillon, "[RFC PATCH 2/2] mtd: nand: add hynix specific initializer", 2014-02-24, https://lists.openwall.net/linux-kernel/2014/02/24/621
- Scratch work for this design (volatile): `<scratch>/newdriver/` (`shim/`, `dt/`, `debimg/`, `debcfg/`, `ift/`).
