# 03 — Bootloader design (SPL + U-Boot proper) for NAND boot on the Cubietruck

Date: 2026-12-10, **revision 4**. Scope: everything between the BROM and the kernel entry point, plus the Linux-side tooling that writes and maintains the bootloader. Companion documents: `01-driver-review.md`, `02-new-driver-design.md` (Linux storage stack).

Constraints as they stand after four changes during the work (the last one decides):

- Target is **Debian 13 with the unmodified armmp 6.12 kernel**. U-Boot may be patched; the kernel may not.
- **Full MLC mode is a hard requirement.** SLC mode is dropped. Linux runs UBI + UBIFS on the full-MLC `rootfs` partition; a small out-of-tree module makes UBI accept the partition and supplies read-retry.
- The **root filesystem is a single UBIFS** (no A/B root). **A/B on the kernel side is allowed.**
- **Preferred boot path:** a patched U-Boot loads Debian's `/boot` (kernel, initrd, DTB) from that UBIFS through `extlinux.conf`. Raw FIT slots are the fallback only.

Revision 3 of this file recommended the raw FIT slots as the primary path and assumed SLC mode. Both are superseded. The SLC translation patch (old P7) is deleted.

No hardware was touched for this document. Every statement is tagged:

- **[verified]** — read in source in this directory, or built in a scratch copy.
- **[project record]** — taken from the project log and bench notes, not re-checked.
- **[reported]** — from external sources, not checked on this board.
- **[assumed]** — needs a bench test; the test is named.

---

## 1. Recommendation

1. **Boot order in U-Boot proper:**
   1. `rootfs` UBI partition attached **read-only**, UBIFS volume `rootfs` mounted, `/boot/extlinux/extlinux.conf` (written by Debian's `u-boot-menu`) booted with `sysboot`. The newest kernel is the default label; the previous kernel is the next label and is tried automatically when the default cannot be loaded.
   2. Raw FIT slots `boot-a`, then `boot-b` (sha256-verified, independent of UBI and UBIFS). They hold the last two kernels that completed a boot.
   3. SD, SATA, USB, PXE, DHCP through `distro_bootcmd`; then a reset after 120 s.
2. **Keep the FIT slots.** They are not optional in full MLC. A power cut can damage pages that were already written and synced (paired pages). UBIFS recovery is not designed for that, in U-Boot or in Linux. The kernel that boots the board must not exist only inside the filesystem that the power cut can damage (section 7.4).
3. **U-Boot never writes to the NAND.** Every partition is `ro` in `mtdparts`, the bad-block table is read-only (P4), and there is no stored environment.
4. **U-Boot base: 2023.01** (Debian bookworm source, proven on four boards) with eight small patches, among them a backport of UBIFS zstd (built for this document). Move to trixie's 2025.01 only after tests T3 and T4. Do not use v2026.04 or later for now (section 3.2).
5. **Hynix read-retry in U-Boot proper (P6) is now part of the baseline**, because U-Boot reads about 40 MiB of live MLC data per boot from blocks that nobody refreshes on a schedule.
6. **The `nand_block_checkbad()` hack goes away** (section 5.3).
7. **Bootloader updates are never automatic.** `apt upgrade` installs new bootloader files; writing them to flash is an explicit command. Kernel upgrades do not touch SPL or U-Boot.

Answers to the four verification questions of the last change are in section 2.1.

---

## 2. What was checked for this design

### 2.1 The four verification questions

**(1) Does U-Boot's UBI attach a full-MLC partition without complaint? Yes** [verified in source; on hardware: T8].

- There is no MLC check in `drivers/mtd/ubi/` of U-Boot 2023.01 or 2025.04. The refusal exists only in Linux (`ubi/build.c:898`, "refuse attaching mtd%d - MLC NAND is not supported", unless `MTD_SLC_ON_MLC_EMULATION`).
- With the partition marked `ro` in `mtdparts`, the MTD device lacks `MTD_WRITEABLE` and UBI prints "MTD device N is write-protected, attach in read-only mode" and sets `ro_mode` (`build.c:791`).
- In `ro_mode`, `ubi_do_worker()` returns at once (`wl.c:533`). Pending erases, scrubbing and wear-levelling are queued in RAM and never run. All four write functions in `io.c` return `-EROFS`.
- One case where a read-only attach fails: one of the two volume-table copies is corrupt. UBI then tries to rewrite it (`vtbl.c:449`), gets `-EROFS`, and the attach fails. The volume table is written only when a volume is created, resized or renamed, so this cannot result from normal operation.

**(2) Does U-Boot's `sunxi_nand` read with the same ECC, OOB layout and scrambling as Linux's? Yes** [verified by comparing U-Boot 2023.01 and Linux 6.12 source].

| Item | U-Boot 2023.01 / 2025.04 | Linux 6.12 |
|---|---|---|
| ID table entry for `ad de 94 da 74 c4` | `SZ_8K, SZ_8K, SZ_2M, NAND_NEED_SCRAMBLING, 6, 640, NAND_ECC_INFO(40, SZ_1K)` | identical |
| Supported strengths | `{16, 24, 28, 32, 40, 48, 56, 60, 64}` | identical |
| ECC bytes per 1 KiB step | `ALIGN(DIV_ROUND_UP(40 * 14, 8), 2)` = 70 | identical |
| OOB layout | per step 4 user bytes + 70 ECC bytes, 8 steps = 592 of 640 bytes; bytes 0–1 are the bad-block marker | identical |
| Scrambler seed tables (page, ECC 512, ECC 1024) | — | byte-identical (md5 of the three arrays) |
| Seed selection (`sunxi_nfc_randomizer_state`) | page number modulo table size, ECC variant by step size | identical logic |
| Bad-block marker bytes | kept unscrambled (`sunxi_nfc_randomize_bbm`) | identical |
| Subpage writes | off for MLC; `NAND_NO_SUBPAGE_WRITE` set when scrambling | identical |
| Resulting UBI geometry | min I/O 16384 (2 pages of 8192: mlcguard `unit_pages=2` in Linux, `CONFIG_MTD_UBI_MIN_IO_PAGES=2` in U-Boot, patch P15), VID header at 16384, data at 32768, LEB 2 064 384 B | identical |

- **Correction to the problem statement:** mainline Linux does not set `NAND_NEED_SCRAMBLING` only for the H27UCG8T2**E**TR. The H27UCG8T2**A**TR entry carries the flag as well, in Linux 6.12 (`nand_ids.c:53`) and in both U-Boot versions. What Linux has only for the ETR is the pairing scheme for SLC mode, which is no longer needed.
- So the Linux module and the U-Boot patch need **no** scrambling code. Both sides must only pin the same ECC in their device trees: `nand-ecc-strength = <40>`, `nand-ecc-step-size = <1024>`, no `nand-ecc-maximize`.
- If the Linux module ever changes the scrambler or the OOB layout, U-Boot can no longer read the root. The module must not do that.

**(3) Does U-Boot need read-retry, and what happens on an uncorrectable page?**

- Neither mainline has read-retry for this chip. U-Boot's NAND core has the retry loop, but only Micron supplies the chip hook. Linux implements Hynix read-retry only for 1x nm chips (`id[5] >> 4 == 4`; this chip has `0xc4`) [verified].
- **Needed: yes, in U-Boot proper (P6).** U-Boot reads the kernel and a 20–35 MiB initrd from MLC blocks whose age is unknown. Linux scrubs a block only when it happens to read it and sees bit flips; `/boot` files of the previous kernel may not be read for months. With 40 bit/1 KiB ECC and no retry, an aged page that Linux can still read (with retry) is a load failure in U-Boot.
- The SPL cannot have it (24 KiB limit). SPL and U-Boot copies rely on redundancy and scheduled refresh (section 5.4).
- Without P6, or when retry does not help, an uncorrectable page ends as follows [verified in source]:

| Where the page is | What U-Boot does | Result |
|---|---|---|
| EC or VID header of a PEB, during attach | UBI retries the read 3 times, then counts the PEB as corrupted and preserves it | Attach continues. It fails only at ≥ 201 corrupted PEBs (`max(8, PEBs / 20)`). A LEB whose only copy sat in that PEB is unmapped and reads as 0xFF. |
| Data of a file being loaded | `ubi_eba_read_leb` returns `-EBADMSG`; the UBIFS node read fails (every data node also has its own CRC32, checked by default) | "Error reading file"; `sysboot` prints "Skipping l0 for failure retrieving kernel" (or initrd, or FDT) and tries the next label. |
| UBIFS index, master node, superblock, or a journal LEB during replay | mount fails | `ubifs_boot` ends; U-Boot goes to the FIT slots. |
| Inside a FIT slot | `nand read` fails, or `bootm` reports a hash mismatch | the other slot |

- No case leads to booting corrupt data: UBIFS data nodes carry a CRC32, FIT images carry sha256.

**(4) Power cut: unclean UBIFS, paired-page damage, fallback** — section 7.3 and 7.4. In short:

- An unclean UBIFS is normal and is handled: U-Boot's UBIFS (a read-only port of Linux 4.2) recovers the master node and replays the journal **in RAM**, prints "recovery deferred", and writes nothing [verified that the code is present and reachable for a read-only mount; behaviour on hardware: T11].
- Paired-page damage is not handled by UBIFS recovery anywhere. Depending on what was hit, U-Boot loads the other kernel label, or fails the mount and boots a FIT slot.
- Fallback to the previous kernel is automatic when a file cannot be loaded or the filesystem cannot be mounted. A kernel that loads but hangs needs the optional boot counter (section 7.5).

### 2.2 Other findings

| # | Finding | Status |
|---|---|---|
| F1 | The NAND logic of U-Boot's `sunxi_nand.c` is the same in 2023.01 and 2025.04; the diff is the conversion to driver model. `sunxi_nand_spl.c` differs by 13 lines. | verified (diff) |
| F2 | SPL memory layout is identical in both versions (`SPL_TEXT_BASE 0x60`, `SPL_STACK 0x8000`, `SPL_MAX_SIZE 0x5fa0`). FEL stash and `return_to_fel` differ only by one redundant SCTLR save. | verified |
| F3 | U-Boot's `nand_block_bad()` reads OOB byte 0 of the **last page** of a block raw. The BSP driver scrambles the marker bytes, mainline does not. This explains the ct3 "every block is bad" problem. | verified |
| F4 | In the SPL, an erased page is returned as 0xFF data with success, and the data CRC of a legacy image is checked in `spl.c` only after the NAND loader has returned. A copy with a valid header and bad data never reaches the redundant copy with stock code. | verified |
| F5 | `nand_bbt.c`: a flash BBT descriptor without `NAND_BBT_CREATE` / `NAND_BBT_WRITE` makes U-Boot a read-only consumer. If no table is found, the RAM table stays empty and nothing is written. | verified |
| F6 | U-Boot's UBIFS is format 4; Linux 6.12 writes format 5 with `ro_compat_version 0`, which U-Boot's check accepts for a read-only mount. | verified in source; T8 |
| F7 | UBIFS zstd exists in U-Boot 2025.04, not in 2023.01. The 2023.01 tree has `lib/zstd` with the same `zstd_decompress(struct abuf *, struct abuf *)`. A backport (P8, 70-line diff) compiles and links. | verified (build) |
| F8 | `sysboot` boots the default label; if `label_boot` returns an error it calls `boot_unattempted_labels()`, which tries every other label in file order. A missing kernel, initrd or FDT makes `label_boot` return an error. A failed overlay load only prints a message. | verified (`boot/pxe_utils.c`) |
| F9 | The distro boot scripts have a UBIFS target (`ubifs_boot`: `ubi part`, `ubifsmount`, `scan_dev_for_boot`). `scan_dev_for_boot` looks for `extlinux/extlinux.conf` under `/` and `/boot/`. The file name comes from the variable `boot_syslinux_conf`. | verified |
| F10 | The BSP writes boot0 pages with ECC mode 8 (64 bit/1 KiB), 1 KiB page setting, seed 0x4a80. `sunxi-spl-image-builder -c 64/1024 -u 1024 -b -s` models the same format. | verified (source); T2 |
| F11 | Today's ct4 binary has `CMD_UBI`/`CMD_UBIFS` with a writable partition, and `ENV_IS_IN_FAT`. `ubi part` on it would attach read-write; with an SD card inserted it would load `uboot.env` from the card. | verified (`.config`) |
| F12 | Debian's `linux-image-6.12.117+deb13-armmp`: `MTD_UBI_FASTMAP` not set, `MTD_CMDLINE_PARTS` not set, `OF_OVERLAY` not set, kernel image 6.07 MiB. | from `02` section 3.1 |
| F13 | U-Boot's `sunxi_nand` sets `NAND_SUBPAGE_READ`; a UBI header read fetches one 1 KiB ECC step, not a whole page. | verified |
| F14 | U-Boot's malloc pool on this board is 64 MiB (`SYS_MALLOC_LEN 0x4020000`). | verified (`.config`) |

Scratch artifacts (a reboot may clear them; the patches are reproduced in Appendix A):

- `<scratch>/uboot/ctnand-mlc-ubifs.config.fragment`
- `<scratch>/uboot/P1-sun7i-a20-cubietruck-u-boot.dtsi`
- `<scratch>/uboot/P2-spl-nand-crc-fallback.patch`
- `<scratch>/uboot/P3-sunxi-ubifs-boot-target.patch`
- `<scratch>/uboot/P8-ubifs-zstd-backport-2023.01.patch`

---

## 3. U-Boot version and configuration

### 3.1 The "2024/2025 crashes on the FEL path" record

The record is one sentence in project log §A.0 and in the split README. No log, no version number and no statement of which stage crashed was kept. The `uboot-mainline/` tree (v2025.04) was configured but never built, so the crashing binaries were prebuilt ones.

What the sources say [verified]:

- SPL code that only runs on the FEL path is unchanged in substance (F2).
- The SPL NAND reader is unchanged (F1), and the SPL NAND load path has no FEL-specific code.
- U-Boot proper is the same binary on both paths. Its NAND probe changed to driver model, and that code runs on both paths.

Conclusion: **nothing in the NAND boot path is known to be broken in 2024/2025, and nothing is proven to work.** If the crash is in the SPL's return to the BROM or in how `sunxi-fel` starts U-Boot proper, the NAND path is not affected. If it is in DRAM init, the PMIC, driver-model init or relocation, it is. The records cannot tell these apart. Tests T3 and T4 settle it without a write.

### 3.2 Choice

| Candidate | For | Against |
|---|---|---|
| **2023.01** (bookworm source) | Proven on four boards over FEL and NAND. Has SPL NAND, legacy CRC check, UBI, UBIFS, `sysboot` with `fdtoverlays`, FIT with sha256, text environment file. | Old. UBIFS zstd missing; closed by P8. |
| 2025.01 (trixie source) | Same NAND logic (F1). UBIFS zstd included. Longer Debian support. | Unresolved FEL crash record. |
| ≥ 2026.04 | — | The H6/H616 series reworked `sunxi_nand.c`, `sunxi_nand_spl.c` and the image builder, with user-data-length fixes still being posted in 2026 [reported]. Not known to be tested on A20 MLC. |

Decision: ship **2023.01-ct5**. Apart from P8, the patch stack has no version-specific code; on 2025.x P8 is dropped.

### 3.3 Defconfig

New file `configs/Cubietruck_nand_defconfig` = `Cubietruck_defconfig` plus the following. Built on 2023.01 [verified], except the three symbols that patches P4, P6 and P9 introduce.

```
# NAND, SPL NAND
CONFIG_MTD=y
CONFIG_MTD_RAW_NAND=y
CONFIG_NAND_SUNXI=y                       # selects SPL_NAND_SUPPORT, SYS_NAND_U_BOOT_LOCATIONS
CONFIG_SYS_NAND_BLOCK_SIZE=0x200000
CONFIG_SYS_NAND_PAGE_SIZE=0x2000
CONFIG_SYS_NAND_OOBSIZE=0x280
CONFIG_NAND_SUNXI_SPL_ECC_STRENGTH=64     # default; used by the boot0 image builder
CONFIG_NAND_SUNXI_SPL_ECC_SIZE=1024       # default
CONFIG_NAND_SUNXI_SPL_USABLE_PAGE_SIZE=1024  # default
CONFIG_SYS_NAND_U_BOOT_OFFS=0x800000      # block 4
CONFIG_SYS_NAND_U_BOOT_OFFS_REDUND=0xC00000  # block 6
CONFIG_SPL_LEGACY_IMAGE_CRC_CHECK=y
CONFIG_NAND_BBT_READONLY=y                # new symbol, patch P4
CONFIG_NAND_HYNIX_20NM_READ_RETRY=y       # new symbol, patch P6

# commands and partitions; every partition is read-only in U-Boot
CONFIG_CMD_NAND=y
CONFIG_CMD_NAND_TRIMFFS=y
CONFIG_CMD_NAND_TORTURE=y
CONFIG_CMD_MTDPARTS=y
CONFIG_MTDIDS_DEFAULT="nand0=sunxi-nand.0"
CONFIG_MTDPARTS_DEFAULT="mtdparts=sunxi-nand.0:8m(spl)ro,8m(uboot)ro,8m(bootenv)ro,48m(boot-a)ro,48m(boot-b)ro,8064m(rootfs)ro,8m(bbt)ro"

# UBI and UBIFS, read-only
CONFIG_MTD_UBI=y
CONFIG_MTD_UBI_WL_THRESHOLD=4096          # default; unused in read-only mode
CONFIG_MTD_UBI_BEB_LIMIT=20               # default; unused in read-only mode
# CONFIG_MTD_UBI_FASTMAP is not set       # see section 7.2
CONFIG_CMD_UBI=y
CONFIG_CMD_UBIFS=y
CONFIG_LZO=y                              # selected by CMD_UBIFS
CONFIG_GZIP=y                             # zlib nodes
CONFIG_ZSTD=y                             # zstd nodes, with patch P8 on 2023.01

# boot
CONFIG_CMD_SYSBOOT=y                      # already on
CONFIG_OF_LIBFDT_OVERLAY=y                # fdtoverlays in extlinux.conf
CONFIG_FIT=y                              # fallback slots
CONFIG_FIT_VERBOSE=y
CONFIG_SYS_BOOTM_LEN=0x4000000
# CONFIG_USE_BOOTARGS is not set          # extlinux "append" and the FIT's DTB supply bootargs
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="run ctnand_bootcmd"
CONFIG_ENV_SOURCE_FILE="ctnand"           # board/sunxi/ctnand.env, patch P3

# environment: none
CONFIG_ENV_IS_NOWHERE=y
# CONFIG_ENV_IS_IN_FAT is not set
# CONFIG_ENV_IS_IN_EXT4 is not set

# headless robustness
CONFIG_BOOTDELAY=1
CONFIG_AUTOBOOT_KEYED=y
CONFIG_AUTOBOOT_STOP_STR="ctnand"
CONFIG_AUTOBOOT_PROMPT="Autoboot in %d s (type 'ctnand' to stop)\n"
CONFIG_BOOT_RETRY=y
CONFIG_BOOT_RETRY_TIME=120
CONFIG_RESET_TO_RETRY=y

# optional, section 7.5
# CONFIG_BOOTCOUNT_LIMIT is not set
# CONFIG_BOOTCOUNT_AXP209 is not set      # new symbol, patch P9
```

Notes:

- `mtdparts` sizes add up to 8192 MiB = 4096 blocks and mirror section 4 and the Linux partition table. A build-time script compares the two.
- The `ro` flag on `rootfs` is what puts UBI into read-only mode. It is the single most important word in this configuration. A U-Boot without it would start erasing and moving blocks of the live root with a write path that failed on this chip (`-5`, undiagnosed [project record]).
- Keyed autoboot: boards #3 and #4 have no UART attached and the bench serial line is noisy [project record]. With an "any key" prompt one stray character leaves a headless board at the prompt for ever. `BOOT_RETRY` resets the board if it sits at the prompt for 120 s.
- Bootstd is not used. sunxi boots through the `distro_bootcmd` scripts in both versions.

### 3.4 Build results (scratch copies, gcc 15.2)

| Tree | Configuration | SPL (limit 24 480 B) | U-Boot proper |
|---|---|---|---|
| 2023.01 pristine | **this design without P4/P6/P9**: UBI + UBIFS + zstd (P8) + UBIFS boot target + FIT, `rootfs` read-only | 22 876 B | **802 180 B** (98 pages) |
| 2023.01 pristine | FIT only, no UBI (revision 3) | 22 876 B | 666 376 B |
| 2025.04 | UBI + UBIFS + zstd, P1 | 23 016 B | 823 960 B |
| 2025.04 | same + P2 prototype | 23 080 B | — |

- Every image fits one 2 MiB block with the last page erased. P4, P6 and P9 add a few KiB.
- The default environment of the first build contains `boot_targets=fel ubifs0 mmc0 scsi0 usb0 pxe dhcp` and `bootcmd_ubifs0=bootubipart=rootfs; bootubivol=rootfs; bootubioff=; run ubifs_boot` [verified with `strings`].
- `spl/sunxi-spl-with-ecc.bin` (211 968 B = 24 pages × 8832 B) comes out of the normal build with `-c 64/1024 -p 0x2000 -o 0x280 -u 1024 -e 0x200000 -s -b` [verified]. The package build must run on a host with swig so that binman also produces `u-boot-sunxi-with-spl.bin`.

---

## 4. Flash layout

Boundaries as in `02-new-driver-design.md` section 6; `rootfs` is now full MLC. Physical blocks of 2 MiB.

| Blocks | Offset | Size | MTD name | Format | Content | Written by |
|---|---|---|---|---|---|---|
| 0–3 | 0x0000_0000 | 8 MiB | `spl` | raw BROM format: 1 KiB of data per page, BCH 64 bit/1 KiB, seed 0x4a80 | SPL, **4 copies per block** at pages 0, 64, 128, 192 (24 pages each) | `ctnand-bootchain`, raw |
| 4–7 | 0x0080_0000 | 8 MiB | `uboot` | normal | U-Boot proper, legacy uImage with CRC: copy 1 at block 4, copy 2 at block 6. Optional copies 3 and 4 at blocks 5 and 7. | `ctnand-bootchain`, `nandwrite -p` |
| 8–11 | 0x0100_0000 | 8 MiB | `bootenv` | — | reserved, erased, unused | nobody |
| 12–35 | 0x0180_0000 | 48 MiB | `boot-a` | normal | fallback FIT: kernel + initrd + DTB, sha256 | Linux `ctnand-slot-sync` |
| 36–59 | 0x0480_0000 | 48 MiB | `boot-b` | normal | fallback FIT, the known-good kernel before that | Linux `ctnand-slot-sync` |
| 60–4091 | 0x0780_0000 | 8064 MiB | `rootfs` | normal, **full MLC**: 4032 PEBs of 2 MiB, LEB 2 064 384 B | UBI, volume `rootfs`, UBIFS (zstd), contains `/boot` | Linux only |
| 4092–4095 | 0x1_FF80_0000 | 8 MiB | (`bbt` in U-Boot only) | normal | on-flash bad-block table, main + mirror | Linux NAND core only |

"Normal" = the one mainline format of section 2.1 (2): BCH 40 bit/1 KiB, scrambler, mainline OOB layout, marker bytes unscrambled.

Details:

- **SPL copies inside a block.** The BROM is reported to probe page 0 and then every 64 pages up to page 0x1C0 [reported]. On this chip that is blocks 0 and 1 only; whether it also probes blocks 2 and 3 is not established. Copies at all probe points cost nothing. The last used page of a block is 215, so page 255 (where the bad-block marker is read) stays erased.
- **U-Boot copies.** Two copies at blocks 4 and 6 work with the stock `OFFS`/`REDUND` symbols plus P2. Filling blocks 5 and 7 as well (P2 with a loop over four copies) lets an update always leave three valid copies. Decide at implementation.
- **FIT slots.** A FIT starts at the first good block of its slot and is written with bad-block skipping; U-Boot reads it the same way, with the same bad-block table. A FIT is at most 40 MiB.
- **A smaller separate `/boot` UBI partition** was considered and not chosen: it would make the attach fast, but it is a second UBI device and a non-standard Debian layout, and it has the same paired-page exposure whenever it is written.

---

## 5. SPL

### 5.1 Role

Unchanged: the BROM loads it from the first readable copy; it sets up clocks, PMIC and DRAM and loads U-Boot proper from NAND. `sunxi_nand_spl.c` detects page size, ECC and scrambling from the first page of the image.

### 5.2 Patch P2: per-copy CRC check

Because of F4, the stock fallback does not cover the most likely failure after an interrupted or wrong write. With P2 the SPL loads a copy, verifies the legacy image data CRC of that copy, and on any failure prints one line and tries the next copy. A two-copy prototype was built: +64 bytes of SPL (Appendix A).

The SPL has no read-retry and has no room for it in 24 KiB (about 1.4 KiB are free). For the SPL's reads of the U-Boot copies the answer is redundancy plus refresh.

### 5.3 The `nand_block_checkbad()` hack

It can go.

- All blocks U-Boot reads are written by mainline Linux code, whose marker bytes are 0xFF on a good block (F3). With `nand-on-flash-bbt` in U-Boot's DT, U-Boot uses the table Linux created. Patch P4 makes U-Boot a read-only consumer of it (F5).
- On a board that is still BSP-formatted (all four today), the same build behaves like the hacked one: there is no table, so with P4 the RAM table stays empty, no block is skipped, and nothing is written. This is what makes test T1 possible without a write.

Trap: a U-Boot with `nand-on-flash-bbt` and **without** P4 writes a new table into the last blocks of the chip at its first NAND access. On a BSP-formatted board those blocks belong to the FTL. No build without P4 may be started on any board, including from RAM over FEL.

### 5.4 Retention and read disturb of blocks 0–3

The BROM cannot retry and cannot be changed, so the margin has to be in the stored data.

- Each SPL page carries 1 KiB of data under a 64-bit BCH code. A codeword is about 9100 bits and survives a raw bit error rate of roughly 7 × 10⁻³, far above what lightly cycled MLC shows. The rest of each page is scrambled padding from the image builder.
- The blocks see almost no program/erase cycles, the best case for retention.
- Read disturb: one boot reads 24 pages of block 0 once. Typical MLC budgets are tens of thousands of reads per block between refreshes [reported]; the refresh below resets the count.
- Redundancy: 16 copies in 4 separately erasable blocks.

Refresh (`ctnand-bootscrub.timer`, monthly, and 15 min after boot if the last run is older than 45 days):

1. Raw-read every SPL copy (data + OOB, no ECC).
2. XOR against the golden raw image that was flashed (kept in `/var/lib/ctnand/flashed/`). This gives the exact number of flipped bits per codeword with no ECC decoding in Linux.
3. Rewrite a block (erase, write 4 copies, raw read-back, compare) if any codeword in it has ≥ 24 flipped bits of 64, if a copy is unreadable, or if the block was last written more than 12 months ago. Warn in the journal at ≥ 12.
4. Never rewrite a block unless at least one of blocks 0/1 and at least two blocks in total are healthy. At most one block per run.
5. Log the worst codeword per block on every run, so a trend is visible.

The same service checks the U-Boot copies: read with ECC, compare sha256 with the golden file, read the corrected-bit counters, and rewrite a copy at ≥ 20 corrected bits of 40 in a codeword, on a hash mismatch, or after 12 months.

---

## 6. U-Boot proper

### 6.1 Boot flow

`board/sunxi/ctnand.env` (patch P3, a text file):

```
fit_addr=0x50000000
ctnand_try=nand read ${fit_addr} ${slot} 0x2000 && fdt addr ${fit_addr} && fdt header get fitsize totalsize && nand read ${fit_addr} ${slot} ${fitsize} && bootm ${fit_addr}
ctnand_slots=env delete bootargs; for slot in boot-a boot-b; do echo "ctnand: trying ${slot}"; run ctnand_try; done; echo "ctnand: no bootable slot"
ctnand_bootcmd=setenv boot_targets fel ubifs0; run distro_bootcmd; run ctnand_slots; setenv boot_targets mmc0 scsi0 usb0 pxe dhcp; run distro_bootcmd
altbootcmd=echo "ctnand: boot limit reached, previous kernel"; setenv boot_syslinux_conf extlinux/extlinux-prev.conf; run ctnand_bootcmd
```

P3 also adds the UBIFS target to `include/configs/sunxi-common.h`: `func(UBIFS, ubifs, 0, rootfs, rootfs)` (MTD partition `rootfs`, volume `rootfs`).

Step by step:

1. `fel`: if U-Boot was started over FEL with a script, run it (recovery and bench use).
2. `ubifs0`: `ubi part rootfs` (read-only attach), `ubifsmount ubi0:rootfs`, look for `/extlinux/extlinux.conf`, then `/boot/extlinux/extlinux.conf`, run `sysboot`.
   - `sysboot` loads `initrd`, `linux` and the DTB of the default label, applies `fdtoverlays`, sets `bootargs` from `append`, and starts the kernel.
   - If a file of the default label cannot be loaded, it tries the other labels in file order (F8).
3. If the attach, the mount, or every label failed: the FIT slots, A then B. `bootm` verifies sha256 of kernel, initrd and DTB before it jumps. `bootargs` is deleted first, so `/chosen/bootargs` of the FIT's DTB is used.
4. Then SD, SATA, USB, PXE, DHCP. Then `BOOT_RETRY` resets the board after 120 s at the prompt.

The order of steps 2 and 3 is one line of environment. If T8 shows that attach and mount take too long, or T11 shows that they fail too often after power cuts, the slots can become the first choice without any other change.

### 6.2 Environment

**No stored environment** (`ENV_IS_NOWHERE`).

- Nothing in the boot flow needs persistent state in flash. Kernel choice is in `extlinux.conf`, which Linux writes as a normal file.
- A writable environment in MLC NAND would need its own redundancy and refresh, and U-Boot's write path failed on this chip.
- It removes the `ENV_IS_IN_FAT` trap of ct4 (F11).

`bootenv` (blocks 8–11) stays reserved.

### 6.3 Read-retry (P6)

- Status and need: section 2.1 (3).
- Source of the algorithm: the BSP has it for this chip ("mode 2") in `lib/src/boot0/nfc_for_boot0.c`: read the OTP area with commands 0x36 / 0x16 / 0x17 / 0x04 / 0x19, eight register sets. The Linux module implements the same table.
- In U-Boot: a `setup_read_retry` hook and `read_retries = 8` in `nand_hynix.c`, about 150 lines. The core loop in `nand_do_read_ops()` then retries a failed page with the next register set and returns to set 0 afterwards [verified that the loop exists].
- The OTP read happens once at probe. If the OTP data fails a consistency check, the hook is not installed and U-Boot behaves as without P6. (Linux's 1x nm code checks each OTP copy against an inverted copy [verified]; whether the mode-2 OTP area has such copies must be taken from the BSP source during implementation.)
- P6 writes chip registers, not flash cells. It must leave the default set active before the kernel starts and before a reset, because the BROM and the SPL read with whatever is set [assumed that the registers survive a warm reset; T17 checks].

### 6.4 Patch list

| ID | Patch | Size | State | Upstreamable |
|---|---|---|---|---|
| P1 | `arch/arm/dts/sun7i-a20-cubietruck-u-boot.dtsi`: enable `&nfc`, `nand@0` with `nand-ecc-mode = "hw"`, `nand-ecc-strength = <40>`, `nand-ecc-step-size = <1024>`, `allwinner,rb = <0>`, `nand-on-flash-bbt` | new file, 15 lines | built | no |
| P2 | SPL: per-copy data CRC check with fallback (optionally a loop over four copies) | ~40 lines | two-copy form built | yes |
| P3 | `configs/Cubietruck_nand_defconfig`, `board/sunxi/ctnand.env`, UBIFS boot target in `sunxi-common.h` | new files + 8 lines | built | no |
| P4 | `CONFIG_NAND_BBT_READONLY`: clear `NAND_BBT_CREATE` and `NAND_BBT_WRITE` on the flash BBT descriptors | ~15 lines | designed | possibly |
| P5 | test only, never shipped: SPL with the boot device forced to NAND | 3 lines | designed | no |
| P6 | Hynix 20 nm read-retry hook | ~150 lines | designed | yes |
| P8 | UBIFS zstd backport for 2023.01 (not needed on 2025.x) | 70-line diff | built, links | is upstream |
| P9 | optional: boot counter stored in an AXP209 data-buffer register | ~50 lines | designed | no |

- Deleted: P7 (SLC translation in `mtdpart.c`).
- Dropped from the ct4 tree: the `nand_block_checkbad()` patch, the edit of the shared board DTS, the hard-coded offsets in `CONFIG_BOOTCOMMAND`, the pylibfdt stub.
- "Built" means compiled and linked in a scratch copy. Nothing was run on hardware.

---

## 7. Booting from the full-MLC UBIFS root

### 7.1 `extlinux.conf` and `u-boot-menu`

- Debian's `u-boot-menu` package installs kernel hooks that regenerate `/boot/extlinux/extlinux.conf` on every kernel install and removal. Labels are `l0` (newest kernel), `l0r` (same kernel, rescue arguments), `l1` (previous), and so on; `default l0` [reported; the package is not installed on this host].
- Settings in `/etc/default/u-boot` (shipped by our package as a conffile snippet) [reported names]:

```
U_BOOT_PARAMETERS="ro panic=10"
U_BOOT_ROOT="root=ubi0:rootfs rootfstype=ubifs"
U_BOOT_PROMPT="0"
U_BOOT_TIMEOUT="10"
U_BOOT_FDT_DIR="/usr/lib/linux-image-"
U_BOOT_FDT_OVERLAYS="ctnand.dtbo"
U_BOOT_FDT_OVERLAYS_DIR="/boot/dtbo/"
```

- `/boot` is a directory of the root volume, so the paths in the file start with `/boot/`. U-Boot finds the file through the `/boot/` prefix (F9).
- DTB: `fdtdir` plus U-Boot's `fdtfile` (`sun7i-a20-cubietruck.dtb`) selects Debian's DTB of the same kernel version [verified in `pxe_utils.c`].
- Overlay: the stock DTB has the NAND controller disabled, and Debian's kernel has `OF_OVERLAY` off. U-Boot applies `ctnand.dtbo` through the `fdtoverlays` line (`fdtoverlay_addr_r` is defined for sunxi [verified]). A failed overlay does not stop the boot (F8); the kernel then starts without NAND and ends in the initramfs shell. The hook in section 9 tests the overlay with `fdtoverlay` on the PC side of the problem: at install time, against the new kernel's DTB.
- `prompt 0` matters on the noisy serial line: with a prompt, a stray character would stop at the menu. A stopped menu ends `sysboot` without booting; U-Boot then continues with the slots.

### 7.2 Attach and mount time; fastmap

- A UBI attach without fastmap reads the EC header and the VID header of every PEB: 4032 × 2 = 8064 reads. Each is one 1 KiB ECC step (F13), but each still costs a page load from the array and U-Boot's polled I/O.
- No measurement exists for this board. Expect several seconds to a few tens of seconds per boot [assumed; T5 measures the per-read cost before any write, T8 measures the real attach]. Linux pays the same scan again in the initramfs.
- The UBIFS mount then reads superblock, master, log and index root, and replays the journal if the filesystem is unclean. Loading 6 MiB of kernel and 20–35 MiB of initrd goes through UBIFS in 4 KiB blocks; speed is unmeasured (T8).
- **Fastmap is not usable.** U-Boot has `CONFIG_MTD_UBI_FASTMAP` and `CONFIG_MTD_UBI_FASTMAP_AUTOCONVERT`. But a fastmap must be on the flash and must be maintained by every writer. Debian's kernel is built without fastmap (F12) and must stay unmodified; U-Boot attaches read-only and cannot write one. A fastmap from any other source would be stale after the first Linux session. `CONFIG_MTD_UBI_FASTMAP` therefore stays off in U-Boot.
- If the measured time is not acceptable: make the slots the first boot choice (section 6.1). The filesystem path stays as the second choice and for manual use.

### 7.3 Unclean UBIFS after a power cut

A root filesystem is unclean after every power cut. What U-Boot does:

- **UBI level.** With a read-only attach U-Boot cannot finish what UBI normally finishes at attach: erase PEBs that were pending, and remove the losing copy of an interrupted LEB move. It does not need to. The attach code selects the newer valid copy by sequence number and CRC without writing [verified]. PEBs with unreadable headers are counted as corrupted and preserved (section 2.1 (3)). Linux does the cleanup when it attaches read-write later.
- **UBIFS level.** U-Boot's UBIFS always mounts read-only. In `mount_ubifs()` [verified, `fs/ubifs/super.c`]:
  - a dirty master node sets `need_recovery`;
  - the master node is recovered (`ubifs_recover_master_node`), the log is scanned, and the journal is replayed (`ubifs_replay_journal`) **into the in-memory index**; torn nodes at the end of a journal LEB are dropped, as in Linux;
  - orphans are only scanned;
  - the on-flash fix-ups that Linux does for a read-write mount (`ubifs_recover_inl_heads`, rewriting the master node, cleaning LEBs) are skipped or compiled out; U-Boot prints "recovery deferred".
  - So: **yes, the read-only UBIFS in U-Boot replays the journal in memory**, files written and synced before the cut are visible, and nothing is written to flash.
- What is uncertain:
  - This code is the Linux 4.2 state. It runs against a filesystem written by 6.12. The on-flash format is compatible (F6), but the recovery paths have had fixes since 4.2 that U-Boot does not have.
  - Mount failures of unclean UBIFS volumes in U-Boot have been reported over the years [reported, not researched in detail].
  - Requirements on the filesystem: no fscrypt, no authentication (U-Boot cannot read either); compressors lzo, zlib or zstd only.
- If the mount fails, the slots boot the board (section 6.1, step 3).

### 7.4 Paired-page damage in full MLC

- In MLC NAND two pages share the same cells. Programming the second page of a pair moves cells that already hold the first page. A power cut during that program can corrupt the **first** page, which was written and verified earlier. Which pages are paired is a chip property; pairs lie inside one erase block.
- UBI and UBIFS assume that a power cut damages only the page being written. This is the reason mainline UBI refuses MLC. The Linux module removes the refusal, not the problem.
- What can be hit: only blocks that are being written at the moment of the cut. In UBIFS these are the journal heads (new data), the log, the LEBs written by a commit (index, LPT, master) and the garbage-collection head.
- Consequences for U-Boot:

| Damage | U-Boot | Next step |
|---|---|---|
| An older page in a journal-head LEB; the nodes in it belong to other files | mount succeeds, or replay stops with an error, depending on the position | boot `l0`, or slots |
| A page with nodes of the kernel or initrd being installed (they sit in the journal head until garbage collection moves them) | node CRC error while loading | `l1`, the previous kernel |
| VID header of a PEB (pages 2–3, the second 2-page unit) damaged while its data pages are written | UBI drops the PEB as corrupted; that LEB is gone | as above, by content of the LEB |
| A page of the log, of the index, or of the master LEBs during a commit | mount fails if the redundancy of that structure does not cover it | slots |

- The files of the **previous** kernel were written weeks earlier and normally sit in closed LEBs that are not written during the cut. They can be hit only if garbage collection is moving them at that moment.
- Whatever makes the mount fail in U-Boot is likely to make it fail in Linux too. The slots then bring up a kernel and an initramfs, which is the only place from which a repair or a restore can be started. Making the root filesystem survive is the Linux design's task (for example pair-aware write ordering in the module); the bootloader cannot contribute.
- The FIT slots themselves are written rarely (section 9), one at a time, each verified by read-back. A cut during a slot write damages that slot only.

### 7.5 Fallback to the previous kernel

Three failure classes:

| Class | Example | Mechanism | Automatic |
|---|---|---|---|
| A. A file of the default kernel cannot be loaded | truncated or damaged `vmlinuz`/`initrd.img`, missing DTB | `sysboot` tries the next labels: `l0r` (same files, fails the same way), then `l1` = previous kernel kept by apt (F8) | yes |
| B. The filesystem cannot be used | attach or mount fails, `extlinux.conf` missing or damaged | FIT slot A, then B: the last two kernels that completed a boot | yes |
| C. The kernel loads and then fails | initrd without the NAND module, panic, hang | boot counter (below) | only with P9, and only if the failure ends in a reset |

Class C, **optional boot counter (P9)**:

- U-Boot: `CONFIG_BOOTCOUNT_LIMIT=y`, `bootlimit=3` in the default environment. U-Boot increments the counter on every start. Above the limit it runs `altbootcmd` instead of `bootcmd`: it sets `boot_syslinux_conf=extlinux/extlinux-prev.conf` and runs the normal flow. That file is a copy of `extlinux.conf` with `default l1`, written by our kernel hook (section 9). If it does not exist, the flow falls through to the slots.
- Linux: `ctnand-bootok.service` (after `multi-user.target`) sets the counter to 0.
- `panic=10` on the kernel command line turns a panic into a reset.
- **Counter storage must not be the NAND.** Proposal: one of the AXP209 data-buffer registers (0x04–0x0F), through the PMIC bus that the SPL already uses. A small driver (P9, about 50 lines) implements `bootcount_store()` / `bootcount_load()` with a magic value in a second register. Whether these registers keep their content across a warm reset, and what they hold after a power cycle, is [assumed]; test T7 checks it from a FEL-started U-Boot without touching the NAND. Linux clears the register with `i2cset -f` on bus 0, address 0x34 [assumed, T7].
- Limits:
  - If the registers are cleared by a power cycle, pulling the plug restarts the count. That is acceptable: the counter only has to see reset loops.
  - A kernel that hangs without a reset is not covered. The A20 watchdog has a maximum period of 16 s, which is shorter than kernel start plus initramfs on this board [assumed], so it is not armed by U-Boot. Such a board needs a serial console (`ctnand` at the prompt, then `setenv boot_syslinux_conf extlinux/extlinux-prev.conf; boot`) or rescue media.
- Without P9 the baseline still covers classes A and B. A kernel upgrade whose pre-checks pass (module built, module inside the initrd, overlay applies) is unlikely to produce class C; P9 is the second step, after T7.

No part of this uses A/B on the root filesystem. Both kernels run on the same root; apt keeps the modules of the previous kernel installed.

---

## 8. Writing SPL and U-Boot from Linux

### 8.1 Tools

No debugfs and no BSP code. Everything goes through the MTD partitions `spl` and `uboot` with `mtd-utils`:

- SPL: `sunxi-spl-with-ecc.bin` is a finished raw image with ECC and scrambling applied. It is written with `nandwrite --noecc --oob` at the four page offsets of a block after `flash_erase`. Linux's raw page write applies no ECC and no scrambling [verified: `nand_write_page_raw`].
- U-Boot proper: `nandwrite -p` through the normal ECC path. This is the format the SPL reader detects.
- Partitions are found by name in `/sys/class/mtd/*/name`, never by number.

A U-Boot-side self-update is rejected: U-Boot's write path returned `-5` on this chip and was never diagnosed [project record], and the design is stronger if U-Boot cannot write.

### 8.2 `ctnand-bootchain`

Subcommands: `status`, `verify`, `install [--yes]`, `scrub`.

`install`:

1. **Pre-flight, no writes.** Partitions `spl` and `uboot` exist with the expected size and erase size; chip ID is `ad de 94 da 74`; package manifest hashes match; the SPL image is 24 pages; the U-Boot image fits a block minus one page and its header and data CRC are valid.
2. **Health of what is on flash**, using the golden files of the last install. If fewer than two SPL blocks are healthy, or no U-Boot copy other than the one about to be rewritten is healthy, repair with the **old** images first.
3. **U-Boot copies**, last copy first, block 4 last. For each: erase, write, read back with ECC, compare sha256 over the image length, check corrected bits. On failure retry once, then leave the copy erased and record it. Stop before block 4 unless another new copy verified.
4. **SPL blocks** in the order 3, 2, 1, 0. For each: erase, write four copies, raw read-back, bit-compare. Stop before block 0 unless block 1 verified.
5. Copy the images to `/var/lib/ctnand/flashed/`, write the state file, log.

Properties:

- At every moment at least one U-Boot copy (three with four copies) and three SPL blocks hold a complete image, old or new, and at least one of blocks 0/1 is valid.
- Paired-page damage from a power cut is confined to the block being written; the others are not touched.
- Any SPL can load any U-Boot copy (legacy uImage at fixed offsets), so a mix of old and new after a power cut boots.
- The command is idempotent; after a power cut, running it again finishes the job.
- An erased or half-written copy is skipped by the SPL (P2).

What redundancy cannot cover: a new U-Boot build that is itself broken passes its CRC and is started. Therefore:

- The package postinst does not flash. A debconf switch can enable it for fleets; the default is off.
- A release is made only after the exact binaries passed T1 and T3 on a bench board.
- The package ships the FEL-bootable images of the same build.

### 8.3 Recovery ladder

| Failure | Recovery | Manual? |
|---|---|---|
| SPL copy unreadable | BROM reads the next copy | automatic |
| U-Boot copy bad | SPL tries the next copy | automatic (P2) |
| Default kernel files unreadable | next `extlinux.conf` label | automatic |
| UBI or UBIFS unusable, or no label boots | FIT slot A, then B | automatic |
| Reset loop with the new kernel | previous kernel through `altbootcmd` | automatic with P9 |
| Both slots bad | SD, SATA, USB, PXE, DHCP via `distro_bootcmd` | automatic if a medium is present |
| U-Boot stuck at the prompt | reset after 120 s | automatic |
| Whole NAND boot chain dead | SD card with any sunxi boot image; the A20 BROM tries the SD slot before the NAND [reported] | insert a card |
| No SD card | FEL button, then `sunxi-fel uboot u-boot-sunxi-with-spl.bin` (or `sunxi-fel spl sunxi-spl.bin; write 0x4a000000 u-boot-dtb.bin; exe 0x4a000000`) from the package. The FEL-started U-Boot runs the same boot flow from the NAND, or a FEL-provided script. Then `ctnand-bootchain install`. | yes |

---

## 9. Kernel upgrades end to end

All packages in steps 1–3 are Debian's, unmodified.

1. `apt upgrade` installs `linux-image-6.12.N-armmp` and, through `linux-headers-armmp`, the headers.
2. `/etc/kernel/postinst.d/dkms` builds the NAND module for N. `initramfs-tools` writes `/boot/initrd.img-N` with the module inside.
3. `/etc/kernel/postinst.d/zz-u-boot-menu` rewrites `/boot/extlinux/extlinux.conf`: `l0` = N, `l1` = the previous kernel.
4. `/etc/kernel/postinst.d/zzz-ctnand-boot` (our package):
   - checks: module built for N; module inside `initrd.img-N` (`lsinitramfs`); `vmlinuz-N` and Debian's DTB for N present; `fdtoverlay` applies `ctnand.dtbo` to that DTB; `extlinux.conf` names N in `l0`;
   - if a check fails: rewrites the `default` line to the label of the running kernel and reports the error through the hook's exit status;
   - writes `/boot/extlinux/extlinux-prev.conf` (same content, `default` = label of the running kernel) through a temporary file and `rename`;
   - `sync`.
   - It writes **nothing** outside the filesystem. The slots are not touched at this point.
5. Reboot. SPL → U-Boot → attach, mount (journal replay in RAM if the last shutdown was unclean) → `l0` = N.
   - N cannot be loaded → `l1` boots.
   - Filesystem cannot be used → slot A boots (the kernel that ran before the upgrade).
   - N resets in a loop → with P9, the previous kernel after three attempts.
6. After a completed boot (`multi-user.target` reached, root mounted read-write):
   - `ctnand-bootok.service` clears the boot counter (P9);
   - `ctnand-slot-sync.service`: if slot A does not hold the running kernel, it builds the FIT (running kernel, its initrd, Debian's DTB merged with the overlay and with `/chosen/bootargs`), copies the current slot A to slot B and verifies it, then erases and writes slot A, reads back and compares sha256. On a mismatch it retries once, then restores the previous content.
7. Kernel removal (`apt autoremove`): `u-boot-menu` and our `postrm.d` hook regenerate both files. If slot B holds the removed version, the next `ctnand-slot-sync` run replaces it with a copy of slot A.

Properties:

- The slots only ever receive a kernel that has booted this board to multi-user. They are "last known good" by construction.
- A power cut at any point of step 6 leaves at least one slot complete and verified.
- A slot is written once per kernel version, about 20–40 MiB. Wear is negligible.
- `ctnand-slot-verify.timer` (monthly) reads both slots, checks the FIT hashes and the corrected-bit counters, and rewrites a slot that is degrading.
- FIT format: kernel `type = "kernel"`, `compression = "none"`, load and entry `0x42000000`; initrd `type = "ramdisk"`; one default configuration; `hash-1 { algo = "sha256"; }` in each image; total ≤ 40 MiB. `mkimage` from Debian's `u-boot-tools` is sufficient.

Standard Debian packages used: `linux-image-armmp`, `linux-headers-armmp`, `initramfs-tools`, `dkms`, `u-boot-menu`, `mtd-utils`, `u-boot-tools`, `device-tree-compiler`.

---

## 10. Requirements on the Linux NAND design

1. **Page format.** Use the stock `sunxi_nand` settings for this chip and change none of them: BCH 40 bit/1 KiB, 8 steps, 4 user bytes + 70 ECC bytes per step, scrambler through the stock `NAND_NEED_SCRAMBLING` flag with the mainline seed tables, marker bytes unscrambled. State `nand-ecc-strength = <40>` and `nand-ecc-step-size = <1024>` in the device tree; do not use `nand-ecc-maximize`. The module must not add its own scrambling (section 2.1 (2)).
2. **Bad blocks.** `nand-on-flash-bbt`, table in the last four blocks (the sunxi driver sets `NAND_BBT_NO_OOB`). Linux is the only writer. A block that Linux marks bad at run time must reach the table.
3. **Partitions.** Names and sizes exactly as in section 4. `spl`, `uboot`, `boot-a`, `boot-b` writable from Linux; `spl` must allow raw page writes with OOB.
4. **UBI.** One UBI device on `rootfs`, default VID header offset (16384, one minimum I/O unit of 2 pages), volume name `rootfs`, no fastmap. The module only lifts the MLC refusal; it must not change the erase-block geometry that UBI sees (2 MiB PEBs).
5. **UBIFS.** Default format; compressor zstd, lzo or zlib; no fscrypt, no authentication. `/boot` is a plain directory in the root volume. File names in `extlinux.conf` are real files or symlinks inside the volume.
6. **Read-retry.** The module and P6 use the same OTP table. The module returns the chip to the default register set on reboot, halt, kexec and panic paths, because the BROM and the SPL read without retry.
7. **Device tree.** `ctnand.dtbo` must apply with U-Boot's libfdt to Debian's unmodified `sun7i-a20-cubietruck.dtb`. If that DTB has no `__symbols__` node, the overlay must use path-based targets and no references to base labels. The hook tests this with `fdtoverlay` for every new kernel.
8. **Command line.** Delivered through `append` in `extlinux.conf` and through `/chosen/bootargs` in the FIT's DTB; both come from the same settings file. It must contain `panic=10` if P9 is used.
9. **Initramfs.** Must contain the NAND module, UBI and UBIFS for every installed kernel. When the root cannot be mounted (slot boot after filesystem damage), it should end in a state that is reachable for repair, not in a silent hang.
10. **Power-cut safety of the root** (paired pages) is the Linux design's responsibility. The bootloader's contribution is that a damaged root never prevents a kernel from starting.
11. **Scrubbing.** The bootloader package refreshes `spl` and `uboot`; the Linux side refreshes the slots. Blocks of the root are scrubbed by UBI only when they are read. A periodic read of the whole UBI device (for example monthly) makes UBI find and move ageing blocks, which also covers the `/boot` files that U-Boot reads.
12. **Locking.** All raw writers take `/run/lock/ctnand-mtd`.
13. **Migration order.** Chip erase with the old chain still loadable over FEL; Linux creates the BBT, UBI and the root; `ctnand-bootchain install` writes U-Boot copies and SPL; `ctnand-slot-sync` writes both slots; first cold boot.

---

## 11. Packaging

Source package `u-boot-cubietruck-nand`: Debian's `u-boot` source (bookworm 2023.01+dfsg) with `debian/patches/ctnand/` (P1–P4, P6, P8, later P9) and the new defconfig added to the build targets. Built on a Debian build host; nothing is built on the board.

| Binary package | Arch | Contents |
|---|---|---|
| `u-boot-cubietruck-nand` | armhf | `/usr/lib/u-boot/cubietruck-nand/`: `sunxi-spl.bin`, `sunxi-spl-with-ecc.bin`, `u-boot.img` (legacy uImage with CRC), `u-boot-dtb.bin`, `u-boot-sunxi-with-spl.bin` (FEL), `MANIFEST` (sha256, version, layout id `ct5-mlc-ubifs`), the `.config`. Maintainer scripts do not write to flash unless the debconf switch is on. |
| `ctnand-boot-tools` | all | `/usr/sbin/ctnand-bootchain`, `ctnand-bootscrub.service` + `.timer`, `RECOVERY.md`. Depends: `mtd-utils`, `u-boot-cubietruck-nand`. State in `/var/lib/ctnand/`. |
| `ctnand-boot` (shared with the Linux design) | all | `/etc/default/u-boot` settings, `zzz-ctnand-boot` kernel hooks, `ctnand-slot-sync`, `ctnand-slot-verify.timer`, `ctnand-bootok.service`, `ctnand.dtbo`. Depends: `u-boot-menu`, `u-boot-tools`, `device-tree-compiler`, `mtd-utils`. |

`ctnand-bootchain` refuses to install when the layout id in `MANIFEST` is not one it knows, or when the partition table of the running system does not match it.

Retired: `ct-install-bootchain`, the dependency on `ctnand-rawboot`, and every use of `ct_bootpoke`.

---

## 12. Bench test plan

Rules: only builds with P4 and with `rootfs` marked `ro` are started on a board. Serial log captured for every run. Stages 0 and 1 never erase or program flash.

### Stage 0 — on the PC

| ID | Test | Pass |
|---|---|---|
| T0a | Package build with swig; SPL size; `mkimage -l u-boot.img` | SPL ≤ 24 480 B; U-Boot ≤ 2 MiB − 8 KiB |
| T0b | Build a FIT from Debian's armmp kernel, an initrd and the merged DTB; `mkimage -l` | hashes listed, size ≤ 40 MiB |
| T0c | Compare `mtdparts` with the Linux partition table | identical offsets and sizes |
| T0d | `fdtoverlay` of `ctnand.dtbo` onto Debian's DTB; install `u-boot-menu` in a chroot with our settings and read the generated `extlinux.conf` | overlay applies; file has `default l0`, `prompt 0`, `fdtdir`, `fdtoverlays`, `append` as expected |
| T0e | Unit-test the P6 register table against the BSP source table | identical |

### Stage 1 — FEL, from RAM, read-only, on a board as it is today

| ID | Test | Answers | Pass |
|---|---|---|---|
| T1 | FEL-start the ct5 build. `nand info`, `mtdparts`; read the existing ct4 chain by hand (`nand read` at today's offsets, `bootz`) | P1 + P4; checkbad hack unnecessary even on a BSP-format board | ECC 40/1024, OOB 640; no table found, no "Skipping bad block"; kernel boots |
| T2 | Preload the `sunxi-spl-with-ecc.bin` of the SPL that is on flash into RAM with `sunxi-fel write`; in U-Boot `nand read.raw` 24 pages of block 0 and `cmp.b` the first 1140 bytes of each page | Is the image builder's format what the BROM accepts today? | only isolated bit flips differ |
| T3 | FEL-start the test SPL (P5, forced to NAND). It loads the U-Boot that is on flash at block 4 and the chain continues | the real SPL NAND path of the new build, including P2 | "Trying to boot from NAND", CRC accepted, kernel boots |
| T4 | FEL-start an unpatched 2025.01/2025.04 build with full serial capture; repeat T3 with a 2025.x SPL | where the 2024/2025 crash happens and whether it touches the NAND path | stage identified, decision recorded |
| T5 | Time a 16 MiB and a 40 MiB `nand read`; time 8064 single-step reads (a loop of 64-byte `nand read`s over pages 0 and 1 of blocks 60–4091) | load time; attach-time estimate before any UBI exists | numbers recorded |
| T6 | `sunxi-fel write` a good FIT (Debian armmp kernel) to RAM and `bootm`; then a FIT with one flipped byte in the initrd | FIT settings, `SYS_BOOTM_LEN`, bootargs from the DTB, hash failure returns to the script | good one boots; bad one returns an error |
| T7 | AXP209 data buffer: write a value to register 0x04 from U-Boot, `reset`, read; power-cycle, read | storage for the optional boot counter (touches a PMIC register, not the NAND) | value survives a reset; behaviour after power cycle recorded |
| T7b | With P6: print the read-retry OTP table at probe and compare with the table the BSP driver logs on the same board | OTP read sequence is right | identical values |

### Stage 2 — writes, designated test board only, after the Linux side has created UBI and the root

| ID | Test | Pass |
|---|---|---|
| T8 | FEL-start ct5. `ubi part rootfs`, `ubifsmount ubi0:rootfs`, `ubifsls /boot`, load a 30 MiB file and compare its CRC with Linux's; time attach, mount and load. Then the full boot flow through `extlinux.conf`. | "attach in read-only mode"; geometry as in section 2.1; CRC equal; Debian boots; times recorded and accepted |
| T9 | `ctnand-bootchain install` step by step. U-Boot copies first, each checked from a FEL-started U-Boot (`nand read` + `crc32`); SPL block 3 only, raw read-back; T3 again; then blocks 2, 1, 0 | all read-backs clean; first cold boot from NAND reaches Debian |
| T10 | Fault injection: erase U-Boot block 4 → SPL uses 6; truncated image in block 4 → CRC fallback; truncate `vmlinuz` of `l0` → `l1` boots; delete `extlinux.conf` → slot A boots; corrupt slot A → slot B; erase SPL block 0 → BROM uses block 1; both slots erased and no label → rescue media tried | each fallback seen on serial, board boots |
| T11 | **Power cuts during root writes:** 100 cuts at random times while Linux writes heavily (package installs, `fio` with fsync). After each cut record: U-Boot attach result, mount result ("recovery deferred"), which label or slot booted, Linux mount result | the board reaches a running kernel 100 times; number of slot fallbacks and of Linux mount failures recorded (this is also the acceptance test of full MLC for the Linux design) |
| T12 | Power cut at 20 random points during `ctnand-bootchain install`, and at 20 during `ctnand-slot-sync` | board boots every time; the rerun completes |
| T13 | Real `apt upgrade` with a kernel bump, twice; one `apt autoremove` | new kernel boots from `l0`; slots follow after the completed boot; no manual step |
| T14 | Bad-kernel cases: initrd rebuilt without the NAND module (hook check disabled for the test), kernel with `panic` forced | without P9: documented manual recovery works; with P9: previous kernel after three resets |
| T15 | Optional: block 0 with an invalid copy at page 0 and valid copies at pages 64/128/192, blocks 1–3 erased | tells whether the BROM probes every 64 pages; FEL recovers either way |
| T16 | Diagnose U-Boot's write path in one unused block of `bootenv`: `nand erase`, `nand write`, `nand write.raw`, read back (special build with that partition writable) | cause of the `-5` known; informative |
| T17 | Read-retry: read the whole `rootfs` partition with ECC in U-Boot with and without P6 and count uncorrectable pages; warm reset after a retry and check that the SPL still loads | P6 never worse; defaults restored |
| T18 | Soak: 200 cold boots with the `ctnand-bootscrub` census before and after | no copy needs a rewrite; flip counts flat |

---

## 13. Risks and unknowns

| # | Risk | Effect | Handling |
|---|---|---|---|
| R1 | **Full MLC under UBI/UBIFS: paired-page damage on power loss** | root filesystem may not mount, in U-Boot or in Linux | Bootloader side: slots keep a kernel bootable. Root survival is the Linux design's problem. T11 measures it. |
| R2 | Mainline Linux has never written this chip successfully in this project; reports from 2017 show BBT erase errors on A20 MLC [reported] | whole approach | Gate tests of the Linux design. Stage 1 here needs no Linux-side success. |
| R3 | U-Boot's old UBIFS recovery code fails on an unclean 6.12 filesystem | more slot boots than expected | Slots; T11 counts. If frequent, make the slots the first choice. |
| R4 | Attach + mount + load time unmeasured | slow boot, possibly tens of seconds added | T5, T8. Same switch as R3. |
| R5 | No read-retry in the SPL; P6 not yet written | aged `/boot` blocks fail to load; aged U-Boot copy falls back | P6; periodic full read in Linux; refresh timers for `spl`, `uboot`, slots. |
| R6 | Image-builder boot0 format not yet compared with what the BROM accepts | SPL written from Linux might not boot | T2 before any write; T9 writes block 3 first. |
| R7 | BROM probe points are reported, not measured | fewer effective SPL copies than counted | Layout is safe either way; T15 measures it. |
| R8 | U-Boot's NAND write path fails with `-5`, cause unknown | no U-Boot-side writes | The design needs none. T16 for information. |
| R9 | The 2024/2025 crash is unexplained | cannot move to a newer base yet | Stay on 2023.01 with P8; T3/T4. |
| R10 | A broken new U-Boot build is not caught by redundancy | board needs SD or FEL; boards #3/#4 have no UART | No automatic flashing; release only after T1 + T3 + T8 with the exact binaries. |
| R11 | A U-Boot build without `ro` on `rootfs` or without P4 is started | U-Boot writes into the live root or creates a BBT | Build-time check of the default environment and `.config` in the package rules; the rule heading section 12. |
| R12 | Kernel that loads but hangs without reset | no automatic rollback | P9 covers reset loops only; manual otherwise (section 7.5). |
| R13 | AXP209 data-buffer behaviour unknown | P9 may need another storage | T7 before P9 is written. |
| R14 | Debian's DTB may lack `__symbols__`; `u-boot-menu` option names are from memory | overlay or generated file differs from the plan | T0d on the PC. |
| R15 | `mtdparts` in U-Boot and the Linux partition table drift apart | U-Boot reads the wrong region | T0c at build time; layout id in `MANIFEST`. |
| R16 | Kernel + initrd outgrow 40 MiB | slot sync refuses; filesystem path unaffected | `MODULES=dep` initrd; limit check. |
| R17 | The scrub service damages the boot blocks it protects | self-inflicted failure | Thresholds, one block per run, never without healthy peers. |

---

## 14. Effort estimate (bootloader side)

| Work | Days |
|---|---|
| Patch stack P1–P5 and P8 on 2023.01, defconfig, `ctnand.env`, package build | 3 |
| P6 read-retry in U-Boot, with T0e, T7b, T17 | 3 |
| Stage 1 bench tests T1–T7 | 2 |
| `ctnand-bootchain`, `ctnand-bootscrub`, packaging | 3 |
| Kernel hooks, `u-boot-menu` settings, `extlinux-prev.conf`, `ctnand-slot-sync`, `ctnand-slot-verify` (shared with the Linux design) | 2–3 |
| Stage 2 tests T8–T10, T12, T13, T18, together with the Linux migration | 3 |
| Power-cut campaign T11 (mostly rig time) | 2–3 |
| **Baseline total** | **18–20** |
| P9 boot counter + `ctnand-bootok` + T14 | 2 |
| Forward port to 2025.01 and retest | 1–2 |

The outcome of T11 is open. It decides whether the filesystem path or the slots are the first boot choice, not whether the board can boot.

---

## Appendix A — Patch prototypes (built in scratch, never run)

### P2 (two-copy form, against 2025.04)

```diff
--- a/common/spl/spl_nand.c
+++ b/common/spl/spl_nand.c
+#include <u-boot/crc.h>
+#include <linux/errno.h>
+
+/*
+ * Verify the legacy image data CRC here, per copy, so that a corrupt or
+ * partially written copy falls back to the next one (the generic check in
+ * spl.c runs only after this loader has returned).
+ */
+static int spl_nand_load_checked(struct spl_image_info *spl_image,
+				 struct spl_boot_device *bootdev, int offset)
+{
+	int err = spl_nand_load_element(spl_image, bootdev, offset);
+
+#ifdef CONFIG_SPL_LEGACY_IMAGE_CRC_CHECK
+	if (!err && spl_image->dcrc_length) {
+		if (crc32_wd(0, (unsigned char *)spl_image->dcrc_data,
+			     spl_image->dcrc_length, CHUNKSZ_CRC32) !=
+		    spl_image->dcrc)
+			err = -EBADMSG;
+		else
+			spl_image->dcrc_length = 0; /* verified, skip 2nd pass */
+	}
+#endif
+	return err;
+}
 	/* Load u-boot */
-	err = spl_nand_load_element(spl_image, bootdev, spl_nand_get_uboot_raw_page());
+	err = spl_nand_load_checked(spl_image, bootdev, spl_nand_get_uboot_raw_page());
 #ifdef CONFIG_SYS_NAND_U_BOOT_OFFS_REDUND
 #if CONFIG_SYS_NAND_U_BOOT_OFFS != CONFIG_SYS_NAND_U_BOOT_OFFS_REDUND
-	if (err)
-		err = spl_nand_load_element(spl_image, bootdev,
+	if (err) {
+		puts("SPL: NAND copy A bad, trying copy B\n");
+		err = spl_nand_load_checked(spl_image, bootdev,
 					    CONFIG_SYS_NAND_U_BOOT_OFFS_REDUND);
+	}
 #endif
 #endif
```

### P1

```dts
#include "sunxi-u-boot.dtsi"

&nfc {
	status = "okay";

	nand@0 {
		reg = <0>;
		allwinner,rb = <0>;
		nand-ecc-mode = "hw";
		nand-ecc-strength = <40>;
		nand-ecc-step-size = <1024>;
		nand-on-flash-bbt;
	};
};
```

Pin muxing and the NAND clock are set by `board_nand_init()` in `board/sunxi/board.c` in SPL and in U-Boot proper [verified], so no pinctrl properties are needed.

### P3, boot target part (`include/configs/sunxi-common.h`)

```diff
+/* ctnand: Debian's /boot lives in UBIFS volume "rootfs" on MTD partition "rootfs" */
+#ifdef CONFIG_CMD_UBIFS
+#define BOOT_TARGET_DEVICES_UBIFS(func) func(UBIFS, ubifs, 0, rootfs, rootfs)
+#else
+#define BOOT_TARGET_DEVICES_UBIFS(func)
+#endif
+
 #define BOOT_TARGET_DEVICES(func) \
 	func(FEL, fel, na) \
+	BOOT_TARGET_DEVICES_UBIFS(func) \
 	BOOT_TARGET_DEVICES_MMC(func) \
```

### P8, UBIFS zstd for 2023.01

```diff
--- a/fs/ubifs/ubifs.c
+++ b/fs/ubifs/ubifs.c
@@ -27,6 +27,11 @@
 #include <linux/err.h>
 #include <linux/lzo.h>
 
+#if IS_ENABLED(CONFIG_ZSTD)
+#include <linux/zstd.h>
+#include <abuf.h>
+#endif
+
 DECLARE_GLOBAL_DATA_PTR;
 
 /* compress.c */
@@ -50,6 +55,32 @@
 	.decompress = NULL,
 };
 
+#if IS_ENABLED(CONFIG_ZSTD)
+static int zstd_decompress_wrapper(const unsigned char *in, size_t in_len,
+				   unsigned char *out, size_t *out_len)
+{
+	struct abuf abuf_in, abuf_out;
+	int ret;
+
+	abuf_init_set(&abuf_in, (void *)in, in_len);
+	abuf_init_set(&abuf_out, (void *)out, *out_len);
+
+	ret = zstd_decompress(&abuf_in, &abuf_out);
+	if (ret < 0)
+		return ret;
+
+	*out_len = ret;
+	return 0;
+}
+
+static struct ubifs_compressor zstd_compr = {
+	.compr_type = UBIFS_COMPR_ZSTD,
+	.name = "zstd",
+	.capi_name = "zstd",
+	.decompress = zstd_decompress_wrapper,
+};
+#endif
+
 static struct ubifs_compressor lzo_compr = {
 	.compr_type = UBIFS_COMPR_LZO,
 #ifndef __UBOOT__
@@ -238,6 +269,12 @@
 	if (err)
 		return err;
 
+#if IS_ENABLED(CONFIG_ZSTD)
+	err = compr_init(&zstd_compr);
+	if (err)
+		return err;
+#endif
+
 	err = compr_init(&none_compr);
 	if (err)
 		return err;
--- a/fs/ubifs/ubifs-media.h
+++ b/fs/ubifs/ubifs-media.h
@@ -326,6 +326,7 @@
 	UBIFS_COMPR_NONE,
 	UBIFS_COMPR_LZO,
 	UBIFS_COMPR_ZLIB,
+	UBIFS_COMPR_ZSTD,
 	UBIFS_COMPR_TYPES_CNT,
 };
 
```

## Appendix B — Sources

Local: project log §A.6, A.7, A.10, A.14, A.15, B.3, B.7–B.16; `scratch/uboot-split/README.md`; `scratch/nand-debian-research-report.md`; `designs/02-new-driver-design.md`; `u-boot-2023.01/` and `uboot-mainline/` (`drivers/mtd/nand/raw/{sunxi_nand,sunxi_nand_spl,nand_base,nand_bbt,nand_hynix}.c`, `drivers/mtd/mtdpart.c`, `common/spl/{spl,spl_nand,spl_legacy}.c`, `arch/arm/mach-sunxi/board.c`, `include/configs/sunxi-common.h`, `include/config_distro_bootcmd.h`, `drivers/mtd/ubi/{build.c,Kconfig}`, `cmd/ubi.c`, `drivers/mtd/ubi/{wl.c,io.c,vtbl.c,attach.c,eba.c}`, `fs/ubifs/{sb.c,super.c,replay.c,io.c,ubifs.c}`, `boot/pxe_utils.c`, `cmd/fdt.c`, `boot/fdt_support.c`); `kernel/linux-6.12/drivers/mtd/` (`nand/raw/nand_hynix.c`, `nand_ids.c`, `nand_base.c`, `mtdcore.c`, `ubi/build.c`); `repo/drivers/sunxi-nand-v12/` (`nfd/nand_blk.c`, `lib/src/nfc/nfc_w.c`, `lib/src/boot0/nfc_for_boot0.c`).

External (search results only; the list archives could not be fetched from this host, so details beyond the titles are [reported]):

The first three entries concern SLC mode, which is dropped; they are kept as the record of why full MLC under UBI is outside what mainline supports.

- U-Boot `slc-mode` series for the NTC CHIP, v4: https://lists.denx.de/pipermail/u-boot/2021-December/469726.html and https://lore.kernel.org/u-boot/20211216184448.27193-1-macroalpha82@gmail.com/T/
- Linux pairing scheme for H27UCG8T2ETR: https://lore.kernel.org/all/20210930162402.344-1-macroalpha82@gmail.com/T/
- Linux "MLC in SLC mode" series: https://lore.kernel.org/linux-mtd/20200109191612.77d987d3@xps13/T/
- U-Boot H6/H616 NAND series, v3: https://lists.denx.de/pipermail/u-boot/2026-January/608422.html ; NAND pull request: https://lists.denx.de/pipermail/u-boot/2026-February/609292.html ; user-data-length fixes: https://lists.denx.de/pipermail/u-boot/2026-March/613403.html ; sunxi pull for v2026.07: https://lists.denx.de/pipermail/u-boot/2026-May/616933.html
- sunxi NAND and MLC experience thread (2015): https://lore.kernel.org/all/20150817093411.4ff853c4@bbrezillon/T/
- linux-sunxi NAND page (BROM boot0 format), referenced by the image builder's help text: http://linux-sunxi.org/NAND
