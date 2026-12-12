# 02b — NAND storage stack for the Cubietruck, full MLC mode

Status: design only. Nothing here was run on hardware. No device node, FEL tool or rig script was touched.
Date: 2026-12-10. Supersedes the SLC-mode choice of `02-new-driver-design.md`; that file is unchanged and still holds the source analysis this document builds on (§2 failure analysis of the earlier mainline attempt, §3 Debian config and DTB facts, appendix A overlay).

Project decisions this design follows:

1. Debian 13, Debian's own `linux-image-armmp` 6.12, kernel not modified or rebuilt.
2. Out-of-tree code only as a DKMS `.deb`, with a small and stable kernel API surface.
3. Preferred boot path: U-Boot reads `/boot` from the root filesystem through extlinux, so the rootfs should be UBI/UBIFS.
4. A/B only on the kernel side; one rootfs.
5. **Full MLC capacity is a hard requirement. No SLC mode.**

Evidence labels: **[verified]** read from source or from the real Debian package; **[inferred]** follows from source, not observed on the board; **[assumed]** needs a bench test or datasheet.

---

## 1. Recommendation

**UBI + UBIFS on full MLC, attached through a small stacked MTD module (`mlcguard`) that protects lower pages with a backup log, plus a separate tiny module for read-retry.** Debian's kernel, `ubi.ko` and `ubifs.ko` stay untouched. U-Boot reads `/boot` from the UBIFS root through extlinux; two raw kernel slots remain as a fallback.

Plain UBI/UBIFS on MLC without lower-page protection (option A alone) is **not** recommended. One badly timed power cut can leave the filesystem unmountable (section 4). The battery (b2) reduces how often that happens but does not remove it, and a fleet cannot depend on every battery being present and healthy.

| Layer | Component | Origin | Kernel API used |
|---|---|---|---|
| Controller, BCH 40 bit/1 KiB, scrambler | `sunxi_nand.ko` | Debian, unmodified | — |
| Read-retry for this chip | `ctnand_rr.ko`, ~200 lines | new, DKMS | `rawnand.h` |
| Lower-page protection, presents a non-MLC device to UBI | `mlcguard.ko`, ~1800 lines | new, DKMS | `mtd.h` only |
| Wear levelling, bad blocks, scrubbing | `ubi.ko` | Debian, unmodified | — |
| Filesystem | `ubifs.ko` | Debian, unmodified | — |
| Boot menu | `u-boot-menu` (extlinux.conf) | Debian, unmodified | — |

Usable root volume: **7.40 GiB** before compression (section 6).

Honest scope statement: this is no longer "almost only mainline". `mlcguard` is new code in the write path of every page, and it must be proven with power-cut testing before the fleet moves. It is far smaller than an FTL, it keeps UBI and UBIFS as the components that own mapping, wear and recovery, and it touches none of the fast-moving block-layer API.

---

## 2. Facts checked for the MLC questions

### 2.1 How UBI refuses MLC, and how to get past it without kernel changes [verified]

`ubi_attach_mtd_dev()` (`drivers/mtd/ubi/build.c`) rejects a device when `mtd->type == MTD_MLCNANDFLASH` and the SLC-emulation flag is absent. A partition copies its type from its parent (`child->type = parent->type` in `mtdpart.c`). The NAND core itself does not use `mtd->type` for its own decisions (`nand_is_slc()` looks at bits per cell).

Two ways for a module to present a non-MLC device:

- **Flip `master->type` to `MTD_NANDFLASH`** from a partition-parser hook before partitions are created. One line. It makes the whole chip claim to be SLC to every consumer and it depends on module load order. Not chosen.
- **Register a stacked MTD device** on top of the raw partition, with `type = MTD_NANDFLASH`, that forwards read, write, erase and bad-block calls. This is what `mtdconcat` and partitions already do with the same public interface. Chosen, because the protection layer of section 5 needs exactly this device anyway.

The raw partition stays `MTD_MLCNANDFLASH`. If `mlcguard` is not loaded, stock UBI refuses the raw partition. That is the fail-safe: the rootfs cannot be attached unprotected by accident.

The check in UBI exists for a real reason. Getting past it is only acceptable together with the protection in section 5.

### 2.2 Scrambling [verified]

The premise that mainline sets `NAND_NEED_SCRAMBLING` only for the ETR sibling does not hold for 6.12. `nand_ids.c` lists `H27UCG8T2ATR-BC` (`ad de 94 da 74 c4`) with `NAND_NEED_SCRAMBLING`, 640 bytes OOB and 40 bit/1 KiB. `hynix_nand_extract_scrambling_requirements()` would also set it (non-JEDEC path, technology code 4).

`sunxi_nand.c` tests `nand->options & NAND_NEED_SCRAMBLING` on every operation (`sunxi_nfc_randomizer_config/enable/disable`), and `sunxi_nand_attach_chip()` derives `NAND_NO_SUBPAGE_WRITE` from it during `nand_scan()`. Setting the flag after `nand_scan()` would take effect for later I/O but would leave the sub-page setting and the already-built bad-block table inconsistent. Nothing needs to be set here. `ctnand_rr` only checks that the flag is present and refuses to continue if it is not.

### 2.3 Read-retry [verified in source]

Unchanged from 02 §3.3: mainline has none for this chip; the vendor "mode 2" sequence and Boris Brezillon's 2014 RFC for this exact ID agree. Without the parser hook of 02, the module installs it after probe: it takes `chip->lock` and `chip->controller->lock` (public fields in `rawnand.h`, same order as the core's `nand_get_device()`), reads the OTP table, sets `chip->ops.setup_read_retry` and `chip->read_retries`, and releases. No dependency on load order; partitions come from the standard `fixed-partitions` parser.

### 2.4 Pairing [measured on the chip, 2026-12-12]

**The distance-3 assumption over single pages was wrong.** Measured on board #1 (program time of every page of a block; the damage a half-written word line does; evidence in `scratch/mlc-integrity-2026-12-12/` of the bench PC, tools included):

- The pages come in couples (2j, 2j+1), the two halves of one word line. Lower couples: pages 0-1, 2-3 and 4k+2, 4k+3. Upper couples: 4k, 4k+1 (k ≥ 1) and 254, 255. Partners: (4, 5) → (0, 1); (4k, 4k+1) → (4k−6, 4k−5); (254, 255) → (250, 251). Program times, bus included: lower 2.6 ms, first upper page 4.4 ms, second upper page 3.75 ms.
- **The first page of an upper couple cannot be read at the default read level until the second one is programmed** (uncorrectable with BCH 40/1024 in about half the cases, 20-40 bitflips per 1024 bytes otherwise), and its lower partner then reads with 15-40 bitflips per 1024 bytes. Programming the second page repairs both. No power cut is involved: UBI and UBIFS leave blocks open after any page, so the first installation (2026-12-12, mlcguard with single pages) ended with five such pages in 201 written blocks, both UBIFS master blocks among them, and failed on the first read of one.
- The newest upper couple of an open block stays weak until more pages follow: its first page had up to 40 bitflips per 1024 bytes (median 8, 256 samples) while it was the newest couple, up to 22 after the next lower couple, at most 8 after the next upper couple. Read-retry is therefore part of normal operation on open blocks, not only of ageing.
- Read-retry (`ctnand_rr`) recovers the half-written pages, but only just: at the first level that succeeds (retry 4) they have 23-39 bitflips per 1024 bytes. Level 7 reads them with 0-2, but fails on complete word lines.

Consequences, implemented the same day:

- `mlcguard` has **write units** (`unit_pages=2`): a couple is one page of the guard device (16384 bytes = UBI's minimum I/O unit) and is always programmed as a whole. With couples as pages, the chip's pairing is exactly the distance-3 rule the core already had (128 units per block), so the pool now programs lower pages only and the backups cover the right pages.
- `ctnand_rr` must be enabled (not `probe_only`) below mlcguard.
- U-Boot sees 8192-byte pages and cannot attach a UBI with a 16384-byte minimum I/O unit: its `ctnand_fs` step fails and it boots the FIT slots, until its UBI gets the same unit.
- Raw images (SPL, U-Boot, FIT slots) end on an open block too: an image whose last page is 4k leaves that page unreadable at the default level, and the last upper couple of any image stays weak. The writer should program filler pages up to page 4⌊L/4⌋+5 after the last image page L.

Not measured: the damage of a real power cut during an upper-page program (bench test 2.3). That it hits exactly the partner above follows from the shared cells.

### 2.5 U-Boot [verified in `uboot-mainline/`, 2025.04]

- U-Boot's UBI has no MLC check, so it attaches the raw partition.
- It honours `MTD_WRITEABLE`: a partition without that flag is attached in read-only mode.
- `fs/ubifs/` contains `replay.c` and `recovery.c`; a read-only mount replays the journal in memory.
- U-Boot has no knowledge of `mlcguard`'s backup log.

### 2.6 AXP209 battery support in Debian [verified]

`CONFIG_BATTERY_AXP20X=m`, `CONFIG_CHARGER_AXP20X=m`, `CONFIG_AXP20X_POWER=m`, `CONFIG_AXP20X_ADC=m`. Debian's stock cubietruck DTB has `ac-power`, `battery-power` and `usb-power` nodes with `status = "okay"`. Power-supply events reach user space without any change.

---

## 3. Options compared

| | A. UBI/UBIFS on MLC, masquerade only | **A + b1. With `mlcguard` backup log** | b2. Battery + orderly shutdown | C1. New paired-page-safe FTL block driver | C2. Hardened vendor FTL |
|---|---|---|---|---|---|
| New kernel code | ~400 lines | ~2000 lines | none | 6–10 k lines | ~25 k lines to audit |
| API surface | `mtd.h`, `rawnand.h` | `mtd.h`, `rawnand.h` | — | blk-mq (431 + 225 changed lines 6.12→6.18) | blk-mq, plus BSP internals |
| Root capacity | 7.53 GiB | 7.40 GiB | — | ~6.5–6.9 GiB | ~7 GiB (estimate) |
| Power cut during upper-page program | acknowledged data destroyed; mount can fail | lower page restored from log | cut does not reach the NAND while the battery works | must be designed and proven | unknown protocol |
| U-Boot reads rootfs | yes | yes, except right after a cut that left a patch | — | **no** | **no** |
| Effort | 2–3 weeks | 6–8 weeks | 2–3 days | 4–6 months | open-ended |

- **A alone:** rejected as the final state. Acceptable only on a bench, or as a first milestone combined with a battery.
- **b3 (tuning):** needed in every variant, removes none of the paired-page risk (section 5.6).
- **C1, C2:** both break decision 3 (U-Boot cannot read the rootfs) and decision 2 (block-layer API churn). C2 also keeps the code whose instability started this work. Rejected.

---

## 4. Paired-page power-loss risk without protection

### 4.1 What an interrupted program can destroy

Programming a lower page can only damage itself. Programming an upper page moves cells that already hold the lower page's bit; if power fails in between, **the lower page, written earlier and already acknowledged, can become uncorrectable**. Damage stays inside the same erase block.

About half of all page programs are upper pages, and upper-page programs take most of the programming time. A cut at a random moment during active writing therefore has roughly even odds of landing in one. That ratio is an estimate, not a measurement. A reset or watchdog reboot with power still present does not cause this: the chip finishes a program it has started.

UBI on this chip, per 2 MiB block: EC header in page 0, VID header in page 1 (no sub-pages), LEB data from page 2. LEB data page d is physical page d + 2.

| Interrupted program of | Physical page | Destroys |
|---|---|---|
| LEB data page 0 | 2 | **page 0 = EC header** |
| LEB data page 2 | 4 | **page 1 = VID header** |
| LEB data page d, d even, 4 ≤ d ≤ 252 | d + 2 | LEB data page d − 3 |
| LEB data page 253 (last) | 255 | LEB data page 251 |
| any odd LEB data page | lower page | only itself (normal torn write) |

### 4.2 What UBI does [verified in `attach.c`]

| Damage | UBI at next attach | Result |
|---|---|---|
| EC header bad, VID header good | PEB kept, erase counter replaced by the mean, PEB scheduled for scrubbing | harmless |
| VID header bad, EC good, data area not empty | "unexpected corruption": PEB put on the corrupted list and preserved, never mapped | **the LEB is gone**: it reads as empty. Up to two acknowledged pages (16 KiB) plus the torn one are lost. The PEB is never reused. At 5 % corrupted PEBs UBI refuses to attach. |
| Both headers bad (needs two events) | treated as an interrupted erase, PEB erased | LEB silently gone |
| Atomic LEB change or wear-levelling copy interrupted | the new PEB is the damaged one; the old PEB is still valid | data safe; a preserved corrupted PEB may leak |

### 4.3 What UBIFS does [verified in `recovery.c`, structure of UBIFS]

UBIFS writes every LEB front to back, one 8 KiB unit at a time, so every area is exposed.

| Area | How it is written | Effect of a destroyed earlier page |
|---|---|---|
| Journal heads (base, data, GC) | appended | `ubifs_recover_leb()` accepts corruption only in the **last** written unit. A bad page followed by valid nodes is "corruption": **mount fails**. If the LEB vanished (VID case): synced nodes are missing; replay sees an empty bud, and data that was `fsync`ed is lost without an error. |
| Log | appended reference and commit-start nodes | corruption in the middle of the log: replay fails, **mount fails** |
| Master (LEB 1 and 2) | one node per commit, appended to each copy in turn | one copy can be lost or damaged; `ubifs_recover_master_node()` uses the other. Survives a single event. |
| LPT, `ltab`, `lsave` | LPT nodes appended at commit; tables by atomic LEB change | atomic changes are safe. A destroyed appended LPT node belongs to the commit in progress or an earlier one; if earlier: space accounting breaks, **read-only or mount failure** |
| Index | appended at commit into free LEBs | a destroyed index node from an earlier commit in the same LEB: lookups below it fail, **read-only, part of the tree unreachable** |
| Data LEBs filled by GC | appended | lost or corrupt data nodes: `EIO` on those files (CRC detects it) |
| Superblock (LEB 0) | practically never written | not exposed |

Summary for option A alone: nothing is returned as wrong data, because BCH and node CRCs catch it. But a single cut can cost acknowledged data or the ability to mount read-write, and stock Debian has no proven repair path for that. (`fsck.ubifs` exists in recent mtd-utils; whether trixie ships it and how it copes with this damage is unchecked.)

---

## 5. Mitigations

### 5.1 b1 — `mlcguard`: stacked MTD device with a lower-page backup log

**Idea.** Before an upper page is programmed, a copy of its paired lower page is made durable somewhere else. If the program is interrupted, the copy replaces the damaged lower page until UBI has moved the block's content away.

**Structure.**

- Binds to the raw MTD partition `rootfs-raw` (found through `register_mtd_user()`; the device is created from a work item).
- The first 128 blocks of the partition are the **backup pool**. The pool is written in lower pages only, 128 records per block, so writing the pool can never damage the pool.
- The remaining blocks are exposed as a new MTD device named `rootfs`: `type = MTD_NANDFLASH`, same page and block size, bad-block calls forwarded with an offset. UBI attaches to this (`ubi.mtd=rootfs`).

**Write path**, for each page of a write request:

1. Lower page: forward.
2. Upper page n: take the content of the paired lower page (from a small cache of recently written pages, otherwise read it back), write it as one record to the next free lower page of the pool, with a header in the ECC-protected free OOB bytes (target block and page, sequence number, CRC32). Then forward the program of page n.

Writes through the device are serialised, so at most one upper-page program is in flight. Only the **newest** record can belong to an interrupted program.

**Attach.**

1. Find the head of the log by sequence number.
2. Promote the newest record to a **patch** unconditionally (a lower page that still passes ECC after an interrupted partner program may be weakened). Write a patch record so the fact survives later log traffic.
3. A patch record is live while its target page is unreadable or the block has not been erased since; it is dropped when the block is erased.

**Read path.** Pages in the patch table are served from the pool, and the read returns `-EUCLEAN`. UBI then scrubs that PEB: copies it elsewhere through the same patched reads and erases the original. Patches therefore live for minutes after a boot.

**Erase path.** Forward; drop patches of that block. When the pool head moves to the next pool block, live patches in it are copied forward first, then it is erased.

**What UBI and UBIFS see:** an SLC-like device. A torn write damages only the page being written, which both handle.

**Cost.**

| | Without guard | With guard |
|---|---|---|
| Page programs per page written | 1.0 | **1.5** (one extra lower-page program per upper page) |
| Extra reads | 0 | up to 0.5 per page, mostly served from cache |
| Erases per data block written | 1 | **2** (one pool block per data block) |
| Write throughput | baseline | about 20–30 % lower (estimate) |
| Capacity | — | 128 blocks = 256 MiB, 3 % |

**Pool wear is the weak point of this scheme.** The pool takes one block erase for every data block written, concentrated on 128 blocks: about 30 times the average erase rate of the data area. Blocks programmed in lower pages only endure more cycles than in MLC use, but how many on this chip is unknown [assumed ≥ 10×]. Consequences:

- The pool size is a format-time parameter; 128 is the proposed default, 256 the conservative one (costs another 256 MiB).
- The module counts pool erases, retires pool blocks that fail or show high bit-flip counts, and reports remaining pool life through sysfs for `ctnand-health`.
- If the pool runs out, the module switches the device to read-only.

**Kernel API.** `struct mtd_info` and its `_read`, `_write`, `_erase`, `_block_isbad`, `_block_markbad`, `_sync` hooks; `mtd_read`, `mtd_write`, `mtd_write_oob`, `mtd_read_oob`, `mtd_erase`, `mtd_block_isbad`, `mtd_block_markbad`; `mtd_device_register`, `mtd_device_unregister`; `register_mtd_user`, `get_mtd_device`, `put_mtd_device`. All exported in 6.12 [verified]. Per the earlier analysis, `mtd.h` did not change between 6.12 and 6.18. No block layer, no UBI internals, no NAND internals.

**Effort.** About 1800 lines. 4–5 weeks to write and unit-test on `nandsim`, plus the power-cut campaign of section 11. Not compiled yet.

**Alternative considered: write ordering.** NAND requires pages to be programmed in ascending order inside a block, and UBIFS acknowledges page by page. No reordering inside the layer keeps a lower page and its upper partner in one unacknowledged unit. Enlarging the exposed write unit does not help either, because pairs overlap (distance 3). A backup is the only scheme that works below an unmodified UBI.

### 5.2 b2 — battery and orderly shutdown

- A LiPo cell on the Cubietruck's battery connector; the AXP209 switches over without interruption.
- Debian already exposes the supplies (2.6). A small package `ctnand-power` adds a udev rule and a service: on loss of external power, wait a configurable time (default 60 s), then `systemctl poweroff`; power off immediately below a capacity threshold.
- What it covers: mains failures and pulled plugs.
- What it does not cover: missing, aged or disconnected battery; forced power-off by long button press; hardware faults. A hang with power present is not a paired-page hazard.
- Without a battery the board's capacitors hold for milliseconds; a power-fail interrupt alone cannot save an upper-page program.

Recommendation: fit batteries where available as a second line of defence. Do not make correctness depend on them.

### 5.3 b3 — UBI/UBIFS tuning

Needed for MLC wear and retention. None of it removes the paired-page risk.

- `bitflip_threshold`: default is 30 of 40 (`nand_scan_tail`). Set 20 through a udev rule so UBI scrubs earlier.
- Monthly patrol read of the whole volume so that cold data is scrubbed.
- Mount with `noatime`; keep the default data CRC check on.
- Do **not** mount with `-o sync`: it multiplies page programs and so the exposure. Rely on `fsync` from applications and dpkg.
- Bound journald, put `/tmp` on tmpfs.
- `CONFIG_MTD_UBI_WL_THRESHOLD=4096` is compile-time in Debian and exceeds the MLC endurance of about 3000 cycles, so UBI will effectively never move static data. Wear spreads over the free PEBs only. With a few GiB free this still allows many terabytes of writes; `ctnand-health` reports the maximum erase counter.

---

## 6. Architecture and on-flash layout

```
  U-Boot: ubi (read-only) -> ubifs -> /boot/extlinux/extlinux.conf     fallback: raw FIT slot A/B
                         |
  UBIFS  ubi0:rootfs  (/ including /boot)          zstd, CRC32, journal
  UBI                                              wear, bad PEBs, scrub
  MTD "rootfs"        mlcguard: backup log, patches, type = NANDFLASH
  MTD "rootfs-raw"    partition, type = MLCNANDFLASH (UBI refuses it directly)
  raw NAND core + ctnand_rr (read-retry) + on-flash BBT
  sunxi_nand          BCH 40 bit/1 KiB, scrambler
```

Physical 2 MiB blocks, inclusive:

| Blocks | Offset | Name | Content |
|---|---|---|---|
| 0–3 | 0x0000_0000 | `spl` | SPL, BROM format, last page of each block left erased |
| 4–7 | 0x0080_0000 | `uboot` | U-Boot proper, copies at blocks 4 and 6 |
| 8–11 | 0x0100_0000 | `bootenv` | reserved for the bootloader |
| 12–35 | 0x0180_0000 | `boot-a` | fallback FIT (kernel + initrd + DTB), 48 MiB |
| 36–59 | 0x0480_0000 | `boot-b` | fallback FIT, 48 MiB |
| 60–4091 | 0x0780_0000 | `rootfs-raw` | 60–187: `mlcguard` pool (128 blocks). 188–4091: 3904 PEBs exposed as `rootfs` |
| 4092–4095 | 0x1_FF80_0000 | — | on-flash bad-block table |

Everything from block 4 up: BCH 40 bit/1 KiB, mainline scrambler seeds, mainline OOB layout.

Capacity: 3904 PEBs − 80 reserved for bad blocks (20 per 1024 of 4096) − 4 internal = 3820 LEBs of 2,080,768 bytes = **7.40 GiB** (7.95 GB). With the 256-block pool: 7.15 GiB. zstd compression comes on top.

The DT overlay of 02 appendix A applies with three changes: `compatible = "fixed-partitions"`, the last partition is labelled `rootfs-raw` and has no `slc-mode`, and the kernel command line keeps `ubi.mtd=rootfs` (the guard device's name).

---

## 7. How errors surface

Unchanged from 02 §7 in the upper layers: uncorrectable page → `EIO` from UBIFS; metadata damage → read-only; write or erase failure → PEB marked bad; never wrong data. Added by this design:

| Event | Reaction | Visible in |
|---|---|---|
| Patch created at attach | read served from pool, UBI scrubs the PEB | kernel log line per patch, sysfs counter |
| Pool block worn or failing | retired | sysfs, `ctnand-health` warning |
| Pool exhausted | device read-only | kernel log, health check fails |
| `mlcguard` missing | UBI refuses the raw MLC partition, boot stops in the initramfs | console |
| Scrambling flag absent or wrong chip ID | modules refuse to bind | kernel log |

---

## 8. Residual power-loss risk with the recommendation

Stated plainly, with `mlcguard` in place:

1. **If the pairing table is wrong, the protection is void.** It is assumed, not confirmed. Blocking until bench test 2.3 passes.
2. **Damage outside the paired page is not covered.** The design assumes an interrupted upper-page program harms only its partner lower page. If this chip also disturbs neighbouring pages on power loss, those are unprotected. The power-cut campaign is the only evidence that can be had.
3. **The boot directly after a bad cut may not go through extlinux.** U-Boot does not apply patches. If the damaged lower page is one U-Boot needs (typically in the journal it replays), its UBIFS mount fails and it must boot a fallback slot. Linux then repairs within minutes and the next boot uses extlinux again. If both fallback slots were also unusable, the board needs FEL. Teaching U-Boot to read the patch log (about 300 lines, read-only) would close this.
4. **A cut during a kernel update** can hit the rootfs and one fallback slot at once. The other slot is never written in the same update, so one bootable kernel always exists.
5. **Unsynced data** from the last seconds is lost, as on any filesystem.
6. **New code in the write path.** A bug in `mlcguard` can itself lose data. Mitigation: small scope, `nandsim` tests, the campaign in section 11.
7. **Pool wear** bounds the device's write lifetime and is based on an assumed endurance figure.
8. **Not power-loss, but MLC:** retention and read disturb are worse than in SLC mode, endurance is about 3000 cycles, and UBI's static wear levelling is effectively off (5.3).

Without `mlcguard` (option A alone, with or without battery), item 1–3 are replaced by the failure modes of section 4: a single cut can make the root filesystem unmountable.

---

## 9. Requirements on the bootloader

1. **SPL** in blocks 0–3 (BROM format), loads U-Boot from block 4, falls back to block 6; last page of these blocks stays erased.
2. **U-Boot proper** in blocks 4–7, two copies, standard ECC format.
3. **Primary boot path:** attach UBI on the MTD partition `rootfs-raw` **at offset 188 blocks into it** — i.e. U-Boot must define its own partition `rootfs` = blocks 188–4091 (offset `0x1780_0000`, size `0x1_E800_0000`) and attach that. Mount UBIFS volume `rootfs`, run extlinux on `/boot/extlinux/extlinux.conf`, load kernel, initrd, DTB and the overlay listed there.
4. **UBI must be attached read-only.** Clear `MTD_WRITEABLE` on that partition in U-Boot. U-Boot must never erase, scrub or write inside blocks 60–4091; it has no lower-page protection.
5. **Fallback:** if UBI attach, UBIFS mount or any file load fails, boot the FIT in slot A (`0x01800000`, 48 MiB), then slot B (`0x04800000`), each verified by sha256, read with bad-block skipping.
6. **DT overlays:** `CONFIG_OF_LIBFDT_OVERLAY`, applied from the `fdtoverlays` line. Debian's DTB has no `__symbols__`; the overlay uses `target-path` only.
7. **Bad blocks:** same on-flash table as Linux (last 4 blocks, no OOB markers); never recreate it.
8. **Command line:** from the `append` line of extlinux.conf on the primary path; from the DTB's `/chosen` in the FIT on the fallback path (leave `bootargs` unset there).
9. **Optional:** read-retry (table of 02 §3.3); reader for the `mlcguard` patch log; `nand scrub` in the installer build.

Expected cost: a full UBI scan of 3904 PEBs in U-Boot on every boot. To be measured; several seconds.

---

## 10. Debian packaging and kernel-upgrade path

| Package | Contents |
|---|---|
| `ctnand-dkms` | DKMS sources of `ctnand_rr` and `mlcguard`; `softdep ubi pre: mlcguard ctnand_rr` |
| `ctnand-boot` | initramfs hook (forces `sunxi_nand`, `ofpart`, both modules, `ubi`, `ubifs`, `zstd`) and a `local-top` script that waits for the `rootfs` guard device; `/boot/dtbo/ctnand.dtbo`; `/etc/default/u-boot` snippet for `u-boot-menu` (parameters, FDT directory, overlay); `ctnand-fallback-update` + hooks; verify timer |
| `ctnand-health` | udev rule for `bitflip_threshold`, patrol timer, report incl. pool life and patches |
| `ctnand-power` | optional: battery policy (5.2) |
| `ctnand-installer` | not on the target: bad-block harvest, wipe, format, restore |
| `ctnand-debian` | metapackage: the above + `linux-image-armmp`, `linux-headers-armmp`, `u-boot-menu`, `mtd-utils`, `u-boot-tools` |

Kernel upgrade:

1. dpkg installs the kernel into `/boot` on UBIFS.
2. DKMS builds both modules; `initramfs-tools` builds the initrd.
3. `u-boot-menu` rewrites `/boot/extlinux/extlinux.conf`. This is stock Debian behaviour. **No raw write is needed for the new kernel to boot.**
4. `sync`.
5. After the first successful boot on the new kernel, `ctnand-fallback-update` writes it as a FIT to the older of the two fallback slots and verifies by read-back. If a module is missing for a kernel, that kernel is not written to a slot.

Kernel version jumps (6.12 → 6.18): both modules are rebuilt by DKMS on the board. Debian's headers packages are complete, so the Armbian header traps of project log §B.7/§B.9 do not apply.

Migration from current boards: as 02 §11 (backup, harvest bad blocks, wipe from U-Boot, create BBT, write boot chain, `ubiformat`, restore), with these differences: the pool is initialised by a format tool before `ubiformat`; UBI images use `-p 2MiB -m 8192` and `mkfs.ubifs -e 2080768 -c 3820`; `ubiformat` runs on the guard device, never on `rootfs-raw`.

---

## 11. Bench test plan

Stage 0 needs no board. Stage 1 writes nothing.

**Stage 0 — PC only**

- 0.1 DKMS build of both modules against Debian headers in an armhf chroot.
- 0.2 `nandsim` as an MLC device in QEMU: guard device, UBI attach refusal on the raw partition, UBIFS on the guard device.
- 0.3 Fault injection in the layer under `fsstress`: abort at every step of the write path, corrupt the paired page as the model predicts, remount, compare with expected content.

**Stage 1 — read-only probe on the board (FEL-booted, no `nand-on-flash-bbt`, read-only partition)**

- As 02 §12 stage 1: probe, bad-block scan result, ECC read of BSP-written blocks against a known hash, stale BBT check, OTP read-retry table read through `ctnand_rr`, bad-block harvest.

**Stage 2 — confined writes on the test board (after backup)**

- 2.1 Erase/program/read on 16 blocks with ECC and scrambling; raw SPL write and BROM boot.
- 2.2 Read-retry: step through all modes on good pages.
- 2.3 **Pairing, blocking:** time every page program in a block (lower pages are much faster); then cut power during upper-page programs at many page positions with the rig and record exactly which earlier pages become uncorrectable or weak. Also record any damage outside the predicted partner.
- 2.4 Endurance sample: cycle a few blocks in lower-page-only mode to get a first number for pool life.

**Stage 3 — full format, restore, boot**

- Measure UBI attach time in U-Boot and Linux, throughput with and without the guard, compression.

**Stage 4 — power-cut campaign**

- 4.1 At least 1000 cuts at random times under write load. After each: note whether U-Boot used extlinux or a fallback slot; Linux mounts read-write; every file synced before the cut has the right checksum; count patches created.
- 4.2 The same with `mlcguard` in pass-through mode for 100 cuts, to measure the unprotected failure rate and confirm section 4.
- 4.3 Kernel upgrade with cuts during the rootfs write and during the slot write.
- 4.4 Battery: unplug external power under load; shutdown must complete.
- 4.5 Two-week soak with patrol read; watch scrub counts, bit-flip trend, pool counters.

Exit criteria: zero lost synced files, zero unmountable states, zero boards needing FEL.

---

## 12. Effort estimate

| Work item | Weeks |
|---|---|
| `ctnand_rr`, stage 0–1, bad-block harvest | 1 |
| `mlcguard` implementation and `nandsim` fault tests | 4–5 |
| Packaging, initramfs integration, `u-boot-menu` setup, fallback slots, health, battery policy | 1–1.5 |
| Installer and migration scripts | 0.5–1 |
| Stages 2–4 execution and fixes | 1.5 of work, about 3 elapsed |

Total about **8–9 weeks of work, 10–11 elapsed**, assuming the patched U-Boot is available for stage 3. A first milestone without the backup log (masquerade only, battery fitted, bench use) is reachable in 2–3 weeks.

---

## 13. Risks and unknowns

1. Pairing scheme unconfirmed (blocking).
2. Power-loss damage outside the paired page is unknown for this chip.
3. Pool endurance in lower-page-only use is assumed; it bounds the device's write life.
4. `mlcguard` is new and unbuilt; nothing in section 5.1 has been compiled.
5. Mainline program/erase has never run on these boards (02 §14).
6. Read-retry installed after probe relies on `chip->lock` and `controller->lock` being the complete locking; public fields, but an internal convention.
7. U-Boot extlinux on UBIFS after an unclean shutdown depends on its in-memory replay; fallback slots cover failure.
8. UBI static wear levelling is effectively disabled at 3000-cycle endurance.
9. Whether trixie ships `fsck.ubifs` and `ubihealthd` is unchecked.
10. The §A.7 hang remains unexplained (02 §2.3).

## Sources

As 02 appendix C, plus: `kernel/linux-6.12/drivers/mtd/ubi/attach.c` (`scan_peb`, corrupted-PEB limit), `fs/ubifs/recovery.c` (`ubifs_recover_leb`), `drivers/mtd/mtdpart.c`, `drivers/mtd/mtdcore.c` (exports), `include/linux/mtd/rawnand.h`, `drivers/mtd/nand/raw/nand_base.c` (`nand_get_device`); `uboot-mainline/drivers/mtd/ubi/build.c`, `uboot-mainline/fs/ubifs/`; Debian config and DTB from `linux-image-6.12.117+deb13-armmp`.
