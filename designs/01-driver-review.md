# 01 — Stability review of the out-of-tree `sunxi_nand` BSP FTL driver

Reviewed: 2026-12-10. Reviewed tree: `armbian/sunxi-nand-6188/` (the build deployed for
`6.18.38-current-sunxi`). All `file:line` references are relative to that tree.

Method: source reading of the whole I/O path, diff against the vendor tree and the other
variants, inspection of the shipped `sunxi_nand.ko` symbol table, a warning-enabled compile
of a scratch copy (driver and headers copied to a scratch directory, nothing built in place),
and the one serial log available (`scratch/flashlogs/serial.log`). No hardware was touched.
Nothing below was confirmed on a board; where a conclusion rests on inference it says so.

---

## 0. Short answer

Yes: corrupt data can reach the filesystem with no I/O error, and the code guarantees it.
An uncorrectable page is turned into "success" at four separate layers, and the buffer
handed up at that point holds raw, still-scrambled NAND bytes. That matches the reported
symptom (a config file becoming binary garbage, an inode with bad `extra_isize`).

The driver has no working read-retry for this chip: the functions are empty stubs in the
compiled code. Read-reclaim and wear-levelling are also inactive.

The `too much ecc err` lines are uncorrectable reads, not successful corrections as
the project log (§B.13) states.

Near term the driver can be made much safer with targeted fixes (section 4). Long term it
is not a sound base for a "stable NAND driver for generic ARM Debian" (section 5).

---

## 1. What the deployed driver actually is (claims checked against code)

| Claim in project notes | Finding |
|---|---|
| 6188 tree differs from canonical v12 | **False.** `diff -r` of sources between `repo/drivers/sunxi-nand-v12`, `armbian/sunxi-nand-618` and `armbian/sunxi-nand-6188` is empty. Only build products differ. |
| "FTL format forced to 0x12/0x20130627 to match the on-flash format" | **Cosmetic only.** `NAND_VERSION_1` / `NAND_DRV_DATE` are used in one printk (`lib/src/nfc/nfc_r.c:762-763`) and one getter (`lib/src/scan/nand_scan.c:111-112`). They never reach flash and gate nothing. `lib/` differs from the unmodified vendor 0x13 tree in exactly two files: the two defines, and the `0xff` memset in `lib/src/logic/mapping.c:674-678`. The deployed FTL is the 2014 vendor 0x13 logic. Whatever made the "0x12" build work, it was not the version number. |
| "The 0x13 driver cannot read this chip" | Not supported by the code, for the reason above. `sunxi-nand-v13-bsp` differs from the deployed tree only in those two files plus the port layer (`nfd/nand_blk.c`, `nfd/nand_osal_for_linux.c`, `Kbuild`, `compat-6x/`). |
| §B.13: ECC lines are "HW ECC corrections that succeeded" | **False.** `PHY_PageRead : too much ecc err` is printed only when the result is `-ERR_ECC` after all retries (`lib/src/physic/nand_phy.c:1084-1104`). A page near the correction limit would print `ECC limit` instead (`:1106`), and that path is unreachable for this chip (D3). |
| §B.9: "wfilen readback lies on freshly written pages" | Probably wrong. The readback reports the controller's real ECC status. See D5: the same page pattern shows up in FTL reads in the serial log. |
| "Read-retry supported" (`CFG_SUPPORT_READ_RETRY 1`) | **Stubbed.** See D2. |
| "Read reclaim on" (`CFG_SUPPORT_READ_RECLAIM 1`) | **Dead code.** See D3. |
| `dma_map_single` uses a real device | True (`nfd/nand_osal_for_linux.c:134,140`). |
| Open bug in `repo/drivers/README.md`: map tables not memset | Stale. The memset is present in all three trees. |

---

## 2. Flash layout the driver assumes

- Geometry from the chip table entry `H27UCG8T2A` (`lib/src/scan/nand_id.c:266`): 16 sectors
  per page, 256 pages per block, 4096 blocks, OpOpt `0x0011c8`, 840 data blocks per zone,
  40 MHz, ECC mode 4 (40 bit / 1 KiB), read-retry type `0x020708`.
  OpOpt decodes to: multi-plane program, randomizer, read-retry, log-block management.
  Not set: multi-plane read, cache program, copy-back, internal interleave.
- Planes are forced to 2 (`nand_scan.c:364`). Super block N = physical blocks {2N, 2N+1}
  (`lib/src/physic/nand_phy.c:32-48`). Logical page = 2 x 8 KiB = 32 sectors.
- 2 zones of 1024 super blocks. Capacity 2 x 840 x 4 MiB = 13,762,560 sectors, which matches
  the probe message in the log.
- FTL start: `blks_array` has no entry for this block size, so the default `{4, 3}` applies
  (`lib/src/format/nand_format.c:30-37`, `:3468-3477`). `DIE0_FIRST_BLK_NUM` = 7 super
  blocks = physical block 14. Raw boot region = physical 0-13. Confirmed.
- Randomizer seed = `random_seed[page % 128]` for both read and write
  (`lib/src/physic/nand_simple_r.c:21-36`, `:375-382`). The 1K boot0 path uses its own seed.
- Per-page spare, 8 bytes per plane: bad flag, LogicInfo (zone and logical block),
  LogicPageNum, PageStatus (`0x55` data, `0xaa` page-map table, log age on page 0), LogType.
- The page-map table of a log block is appended to that same log block as its next page on
  every write-back (`lib/src/logic/mapping.c:263-380`). So after each persist the last
  programmed page of a touched log block is a table page.
- The zone table block takes 3 pages per write-back plus 1 dirty-flag page on the next write
  (`mapping.c:812-929`, `:1213-1237`), and is erased in place when full.

### 2.1 Geometry mismatch with the provisioning tool (D8)

The vendor driver overrides the 840 with `[nand_para] good_block_ratio` from script.bin
(`repo/drivers/upstream-nand_sun7i-3.4/nfd/nand_blk.c:1143-1157`). The port dropped this.
The board's boot1 and BSP U-Boot print `good_block_ratio=912` (serial.log lines 153, 181,
289, 317). FED, which provisions the boards (project log §B.16), therefore formats with 912
data blocks per zone (14,942,208 sectors, the number in FTL-PORT-NOTES). The Linux driver
then interprets the same tables with 840.

Why it works today: the zone table checksum covers data plus free entries (1023 either
way), so the table is accepted. Logical blocks below 840 map identically in both
geometries. The 72 entries 840-911 become "free blocks" in the Linux view.

It holds only while (a) nothing FED wrote lies above logical block 840 (about 3.28 GiB into
`/dev/nand`), and (b) the BSP chain never mounts the FTL again after Linux has rewritten
the tables. The serial log shows BSP U-Boot issuing ~30 `PHY_BlockErase : beyond block of
per chip count` at its own FTL init (lines 185-252), which is the kind of damage a mixed
state produces. I did not prove which side caused those lines.

### 2.2 Hidden dependency on the softw311 MBR (D17)

`NAND_PartInit` reads the MBR at logical sector 0 at every mount and copies each
partition's `user_type` into `NandPartInfo[].PartType` (`lib/src/logic/mbr.c:148-197`,
`lib/src/logic/logic_ctl.c:1558-1597`). A partition with type 1 switches its log blocks to
`LSB_TYPE` (two physical log blocks, LSB pages only, `lib/src/logic/mapping_base.c:438-467`).
The chip-side LSB functions are stubs (`lib/src/nfc/nfc_w.c:896-927`). Sector 0 is writable
by anyone with write access to `/dev/nand`, so FTL behaviour can change at the next mount.

---

## 3. Defects, ranked by likely contribution to the runtime NAND errors

Severity: **data-loss**, **instability**, **perf**, **cosmetic**.

### D1 — Uncorrectable ECC is converted to success at four layers (data-loss, certain)

Files:
- `lib/src/logic/logic_ctl.c:513-515`
- `lib/src/physic/nand_phy.c:1921-1923`
- `lib/src/logic/logic_cache.c:176-216`, `:218-266`, `:359-437`
- `nfd/nand_blk.c:123-134`

Mechanism:
1. `LML_VirtualPageRead` ends with `if (result == -ERR_ECC) result = 0;`. The comment reads
   "the logic layer needn't care the ecc error". Every data read, merge read and table read
   goes through it.
2. `PHY_PageCopyback` does the same before `PHY_PageWrite`. All merges and bad-block
   restores use it, because the chip has no copy-back. An unreadable source page is
   therefore re-programmed into the new block with fresh, valid ECC. The corruption
   becomes permanent and invisible to any later read.
3. `_get_one_page` is `void` and drops the `LML_PageRead` result. `NAND_CacheRead` and
   `NAND_CacheWrite` end in an unconditional `return 0`. `_flush_w_cache` and
   `_fill_nand_cache` ignore both the fill read and `LML_PageWrite`.
4. `nand_do_rw` does `return ret ? -EIO : 0` on a value that is always 0. The
   `BLK_STS_IOERR` branch in `nand_queue_rq` is unreachable. No read or write error of any
   kind can reach blk-mq. `nand_persist_all` is `void`, so FLUSH always succeeds too.

What the filesystem receives: after the first `-ERR_ECC`, the read is repeated with the
randomizer off (`lib/src/physic/nand_simple_r.c:468-471`, `nand_phy.c:741-744`). The buffer
is left holding raw scrambled bytes. That is "binary garbage" by construction.

Evidence: code. Symptom match. In the log, `PHY_PageRead : too much ecc err` is followed by
no I/O error and no ext4 message (serial.log lines 771-772, 1042-1046).

Fix:
- Remove both `-ERR_ECC -> 0` conversions.
- Make `_get_one_page` return a status, and propagate it through `NAND_CacheRead`,
  `NAND_CacheWrite`, `_flush_w_cache`, `_fill_nand_cache` and `nand_persist_all`.
- Return `BLK_STS_MEDIUM` for reads and `BLK_STS_IOERR` for writes and flushes.
- In merges, do not re-program an unreadable page as valid data. Abort the merge and keep
  the source block, or record the logical page as bad.
- Never leave the non-randomized buffer in place on failure.
- Add counters (corrected, uncorrectable, retries) in debugfs.

Do this together with D2 and D5. Without them the errors that are silent today become
visible `EIO`, and a no-journal ext4 root will go read-only.

### D2 — Read-retry is compiled out; the retry loop re-reads at the same threshold (data-loss)

Files: `lib/src/nfc/nfc_r.c:840-910`, `lib/src/physic/nand_simple_r.c:686-694`.

Mechanism: `_vender_get_param`, `_vender_set_param`, `_vender_get_param_otp_hynix`,
`NFC_ReadRetry`, `NFC_ReadRetryInit`, `NFC_GetDefaultParam`, `NFC_SetDefaultParam`,
`NFC_ReadRetryExit`, `PHY_GetDefaultParam` and `PHY_SetDefaultParam` all `return 0` with
empty bodies. The chip's Vt registers are never touched and the OTP table is never read.
The loop in `_read_single_page` (`nand_simple_r.c:449-533`) and `_read_sectors`
(`nand_phy.c:721-807`) just re-reads the page 8 times, twice each.

Evidence: `nm -S sunxi_nand.ko` shows each of these symbols at size `0x0a`, a bare return.
The unmodified vendor 3.4 source has the same stubs, so this is inherited, not a porting error.

A complete implementation for this exact chip exists in the tree but is not built:
`lib/src/boot0/nfc_for_boot0.c:788-1332`. Mode 2 is labelled `H27UCG8T2ATR`, with registers
`CC BF AA AB CD AD AE AF` and an OTP read with inverse-copy validation. Mainline has no
read-retry for this part: `nand_hynix.c:371-399` only handles 1x-nm chips with a valid
JEDEC ID, and uses a different OTP unlock sequence.

Fix: port that block into `nfc_r.c` (about 550 lines, register-level only). Implement
`PHY_GetDefaultParam` and `PHY_SetDefaultParam` as in
`lib/src/boot0/nand_simple_for_boot0.c:307-390`. Log the OTP table once at probe and refuse
to enable retry if validation fails. Restore the default level before every program; the
hook is already at `nand_phy.c:1728-1737`.

### D3 — No early warning: ECC-limit is discarded and read-reclaim is unreachable (data-loss)

Files: `lib/src/physic/nand_simple_r.c:608-609`, `lib/src/physic/nand_phy.c:883-884`,
`lib/src/logic/logic_ctl.c:1259-1264`, `lib/src/logic/logic_cache.c:197,201`.

Mechanism: for read-retry chips the PHY ends with `if (ret == ECC_LIMIT) ret = 0;`. The
vendor design expected retry to cope. The only caller of `LML_ReadReclaim` is `LML_Read`,
and the block path calls `LML_PageRead` directly; `LML_Read` is used only for the MBR. So a
page that drifts toward the 40-bit limit is never rewritten. It is read until it fails, and
then D1 hides the failure.

Fix: return `ECC_LIMIT` upward. After a retry that succeeds at a non-default level, treat
the page as needing refresh. Call `LML_ReadReclaim` from `_get_one_page`. Add a slow
background scrub that reads data and log blocks and reclaims on limit.

### D4 — Wear-levelling is off; no scrub; metadata block worn in place (data-loss over time)

Files: `lib/src/include/nand_drv_cfg.h:87`, `lib/src/logic/mapping.c:829-844`,
`nfd/nand_blk.c:107,174-176`.

Mechanism: `CFG_SUPPORT_WEAR_LEVELLING` is 0. Only free-block selection by lowest erase
count remains (`lib/src/logic/mapping_base.c:169-222`). Cold data blocks are never moved
and never re-read, so retention loss goes unnoticed (D3). The zone table block holds 64
write-back cycles and is then erased and reused in place. The 2 s persist timer triggers a
write-back after every write burst.

Estimate, not measured: a Debian root that writes every 5 to 30 s would erase each active
zone's table block roughly 45 to 270 times per day. MLC endurance is on the order of a few
thousand cycles. Failure of that block is handled by bad-block replacement, so this
degrades rather than fails at once, but it is the most heavily cycled block on the device.

Fix:
- Rate-limit timer-driven persist. Keep FLUSH and shutdown immediate.
- Rotate the table block to a fresh free block instead of erase-in-place.
- Enable and test `CFG_SUPPORT_WEAR_LEVELLING` on a sacrificial board first; it adds
  merges and therefore more exposure to D1.
- Export erase counts.

### D5 — Last-programmed pages of open blocks read as uncorrectable (data-loss, hypothesis)

Files: effect seen through `lib/src/physic/nand_simple_r.c:384-644`; consequences in
`lib/src/logic/mapping.c:391-456` and `:458-536`.

Evidence:
- Every failing page in the serial log is a multiple of 4 below 128: `0x10`, `0x18`,
  `0x1c`, `0x2c`, `0x3c`, `0x40` (serial.log lines 674-742). Each is also the final probe
  of the last-used-page binary search (`lib/src/format/nand_format.c:1213-1253`), meaning
  the boundary between programmed and erased pages of an open log block.
- The same pages fail again later, twice each (lines 771-772, 1042-1046). That is
  `_read_page_map_tbl` failing on the tail table page, then `_rebuild_page_map_tbl`
  scanning the block. The failure is deterministic, not a transient.
- The project log (§B.8) independently reports ERR_ECC on about 85 % of pages that are 0 mod 4 in the
  first half of every block, when each page is read back right after being written, before
  its successor is programmed.
- Complete blocks read fine: the 1 GiB sha256 soak passed, and the mainline U-Boot reads
  the same raw blocks after they were filled.

Inference: on this chip, a page in those positions is not readable at the default read
level while it is the last programmed page of the block. I cannot prove the physical cause
from code, and I cannot tell whether one following page or several make it readable.
Marginal bus timing is the competing explanation and is cheap to test (section 6).

Why it matters:
- After a clean persist the tail page is a page-map table. It is checksum-protected and the
  driver falls back to a rebuild. This is why bulk soak tests pass and why the errors look
  harmless.
- In the rebuild, the unreadable page's spare is raw bytes. If its `LogicPageNum` happens
  to be below 256, that logical page is mapped onto the garbage page (`mapping.c:420-426`;
  the `PageStatus` check on line 422 is commented out). Roughly 1 in 256 per rebuild.
- After any stop without a persist, the tail page is user data. Reads of it return garbage
  through D1. A later merge makes it permanent.
- If one following page is not enough, the last data page of an idle log block stays
  unreadable for as long as the block is idle. Small files written once are exactly that
  case.

Fix, in order: D2 first, then measure. If tail pages still fail with retry, add a tail
guard: after persist, program pad pages so that no data or table page is the last
programmed page in a vulnerable position. Make the rebuild skip pages that returned
`-ERR_ECC` and require `PageStatus == 0x55`.

### D6 — "Clear page" heuristics accept unreadable pages as blank (data-loss)

Files: `lib/src/physic/nand_simple_r.c:478-482`, `lib/src/physic/nand_phy.c:751-755`,
`:1095-1099`, `:1608-1612`.

Mechanism: after `-ERR_ECC`, if the spare read without the randomizer is all `0xff`, the
result is forced to 0. A page torn by power loss can satisfy this while its main area is
garbage. Mainline uses the controller's pattern-found bit plus a bounded bit-flip count
(`sunxi_nand.c:771-792`, `nand_check_erased_ecc_chunk`).

Fix: accept "erased" only if the main and spare areas, read raw, have fewer zero bits than
the ECC strength; then return an all-`0xff` buffer.

### D7 — NFC write path discards DMA and command timeouts (data-loss, low frequency)

Files: `lib/src/nfc/nfc_w.c:179-183` (and the Seq and 1K variants),
`nfd/nand_osal_for_linux.c:112-175`.

Mechanism: `NFC_Write` ignores the results of `NAND_WaitDmaFinish`, `_wait_cmdfifo_free`
and `_wait_cmd_finish` and returns 0. `NAND_WaitDmaFinish` returns 0 even after its 20 s
timeout. `NAND_DMAConfigStart` returns nothing: on `slave_config` or `prep` failure nothing
is submitted, the mapping is left in place, and the caller waits 20 s and continues. There
is no `dma_mapping_error` check. The buffer is mapped before `_wait_cmdfifo_free`, whose
early return (`nfc_r.c:281-283`, `nfc_w.c:138-142`) leaves a live descriptor and mapping.

Fix: give `NAND_DMAConfigStart` and `NAND_WaitDmaFinish` real return values. Check
`dma_mapping_error`. Terminate and unmap on every error path. Propagate `-ERR_TIMEOUT` out
of `NFC_Write`. Reduce the timeout to about 1 s, as mainline does.

### D8 — Logical geometry differs from the tool that formats the flash (data-loss, latent)

File: `nfd/nand_blk.c:216-250` (no `NAND_SetValidBlkRatio` call). Details in section 2.1.

Fix: make the ratio an explicit device-tree property or module parameter, print it at
probe, and settle provisioning on one of two models:
- preferred: the image is written through this driver, never through FED's FTL;
- or: set 912 to match FED.

Changing the value on a populated board destroys the mapping, so it must be fixed at
provisioning time. Never chain-boot the BSP FTL after Linux has written.

### D9 — Any NFC timeout dereferences hard-coded 3.4 virtual addresses (instability)

Files: `lib/src/nfc/nfc_r.c:45-56` (called from `:100`, `:113`, `:134`),
`lib/src/physic/nand_simple_r.c:52-63` (called from `:313`).

Mechanism: `dumpreg()` reads `0xf1c03000`, `0xf1c20848`, `0xf1c02300` and `0xf1c00080`,
the 3.4 static I/O map. On 6.x these addresses fall in the vmalloc area. The read either
faults or hits an unrelated mapping. A fault happens with `nd->lock` held, so all later
NAND I/O blocks forever and the root filesystem hangs.

`_wait_rb_ready` allows only 65,535 polls, a few milliseconds, before calling it
(`nand_simple_r.c:300-317`).

Fix: delete the three foreign dumps and dump NFC registers through `nand_io_base`. Replace
iteration-count timeouts with `readl_poll_timeout`.

### D10 — Unbounded loops under the FTL mutex (instability)

Files: `lib/src/physic/nand_simple_r.c:336-339`, `lib/src/physic/nand_simple_w.c:237-244`,
`:326-330`, `nfd/nand_osal_for_linux.c:202-219`.

Mechanism: `while (NFC_CheckRbReady(rb)) PRINT("rb int error!\n");` has no exit. The
status loops in `PHY_SimpleWrite` and `PHY_SimpleErase` are unbounded while the chip
reports not-ready. `NAND_WaitRbReady` returns 0 after its 1 s timeout, so a stuck R/B line
ends in an endless printk loop with the lock held.

Fix: bound each loop and return `-ERR_TIMEOUT`, which D1 then turns into an I/O error.

### D11 — Raw debugfs writers share the lock but not the FTL's pending-operation state (instability / data-loss)

File: `nfd/nand_blk.c:85-90`, `:265-388`, `:475-476`, `:494-518`.

- Serialization is correct: `ct_bootpoke_write` and `ct_wfile` hold `g_nand->lock`, as do
  `queue_rq`, the persist work and shutdown. No data race there.
- The FTL programs asynchronously and checks the status at its next operation
  (`CFG_SUPPORT_CHECK_WRITE_SYNCH 0`, `lib/src/logic/logic_ctl.c:1055-1088`). The mutex is
  released while that program may still be running. `PHY_SimpleErase` and `PHY_SimpleWrite`
  issue their command without waiting for ready
  (`lib/src/physic/nand_simple_w.c:196-222`, `:223-251`). A command sent to a busy chip is
  ignored. The FTL's deferred status check then reads the status of the raw operation, so
  an FTL program failure can be missed, or a raw failure can get a good FTL block marked
  bad.
- `ct_maxblk` is a writable module parameter with no upper bound. A value of 14 or more
  lets the helpers erase FTL blocks.
- The debugfs directory is never removed, and `g_nand` is set to NULL in `remove`. A write
  after unbind dereferences NULL or runs freed module text.
- The code comment and default (`ct_maxblk = 6`, "FTL owns block 7+") mix super-block and
  physical-block units. The real limit is physical 13.

Fix: start each helper with `LML_FlushPageCache()` and `PHY_SynchBank(0, SYNC_CHIP_MODE)`,
and end it with a ready-wait. Hard-cap at `DIE0_FIRST_BLK_NUM * PLANE_CNT_OF_DIE - 1`.
Call `debugfs_remove_recursive` in `remove`. Longer term, replace the path-taking debugfs
file with a small ioctl or a read-only-by-default boot device.

### D12 — Probe, remove and resource handling in the port layer (instability, mostly at load and unload)

Files: `nfd/nand_blk.c:394-518`, `lib/src/nfc/nfc_r.c:769-796`,
`nfd/nand_osal_for_linux.c:40-107`.

- `NAND_ClkRequest`, `NAND_RequestDMA` and `NAND_PIORequest` each run twice: once in probe
  (`nand_blk.c:419-423`) and again in `NFC_Init` (`nfc_r.c:772-787`). The second DMA
  request overwrites the first channel pointer, which leaks, and triggers the kernel
  warning `sysfs: cannot create duplicate filename '.../dma:rxtx'` on every load
  (serial.log lines 628-659). Clock enable counts are unbalanced on remove.
- `INIT_DELAYED_WORK` runs after `add_disk` (`:474` against `:470`). A write that arrives in
  that window calls `mod_delayed_work` on an uninitialized work item.
- Probe error paths after `NAND_RequestDMA` return without releasing the channel, clocks,
  cache or FTL state. The interrupt is requested before the FTL is up and stays live during
  `PHY_Exit`, which gates the clock.
- `remove` persists and then calls `del_gendisk`, so I/O that arrives in between is never
  persisted. `shutdown` does not quiesce the queue.
- `NAND_ClkRequest` ignores `clk_prepare_enable` results. `NAND_SetClk` ignores
  `clk_set_rate` and never checks the resulting rate.
- The interrupt handler does not check the status bit and always returns `IRQ_HANDLED`.
  Process context modifies `NFC_REG_INT` without `nand_rb_lock`
  (`nand_osal_for_linux.c:181-193`). Benign while only the R/B interrupt is enabled.

Fix: make the OSAL request functions idempotent or remove the probe-side calls. Initialize
the work before `add_disk`. Use one unwind ladder. On remove and shutdown: `del_gendisk`
(or quiesce), cancel the work, persist, then tear down.

### D13 — Pinmux and clocks bypass the kernel frameworks (instability, latent)

File: `nfd/nand_osal_for_linux.c:226-239`.

Mechanism: a raw `ioremap` of the PIO block writes `0x22222222` to `PC_CFG0` and `PC_CFG1`.
That muxes PC0-PC15 to NAND, including PC3 (CE1) and PC7 (RB1), which this board does not
use for NAND. It is invisible to pinctrl, so there is no conflict detection. Pull and drive
strength are left at whatever the bootloader set. PC16 (NAND write-protect on the A20, from memory, not checked) is not muxed.

On timing: `PHY_ChangeMode(1)` selects EDO, `TIMING_CFG` is `0xff`, and the requested
module clock is 80 MHz, which gives a 25 to 27 ns cycle. That matches what mainline would
compute for a mode-4 part (`sunxi_nand.c:1456-1548`). I found no mode mismatch in the code.
The chip's real limits were not checked against a datasheet, and the achieved clock rate is
never read back.

Fix: put `pinctrl-0` in the overlay and drop the raw poke. Print `clk_get_rate` at probe.
Add a frequency parameter for bench work.

### D14 — DMA buffers are safe by accident (latent data-loss)

Files: `lib/src/logic/logic_cache.c:195-198`, `:415`, `nfd/nand_blk.c:164-172`.

Mechanism: a request for a whole 32-sector logical page is passed straight down to
`dma_map_single`. The caller's buffer is a `kmap_local_page` address. For a highmem page
(this board has 2 GB) that is not a linear-map address, and the DMA would go to the wrong
physical memory. It does not happen today because `rq_for_each_segment` yields segments of
at most one 4 KiB page, so the bounce-through-cache branch is always taken.

I found no vmalloc or stack buffer on a DMA path. `ct_wfile` bounces correctly. Spare data
goes through registers.

Fix: always bounce through a driver-owned DMA-safe buffer, or assert
`virt_addr_valid(buf)` in `NAND_DMAConfigStart`.

### D15 — Persist policy and power-loss behaviour (data-loss on power cut, by design)

Files: `nfd/nand_blk.c:103-107`, `:136-144`, `:174-182`, `:520-530`.

- FLUSH is honoured (`BLK_FEAT_WRITE_CACHE` is set and `REQ_OP_FLUSH` persists
  synchronously). Its result is always success (D1).
- The timer is re-armed by every successful write. A stream with gaps under 2 s never
  persists. What stays in RAM is at most the 12-entry partial-page cache (192 KiB) and the
  map tables. Completed data pages are on flash and recoverable by rebuild.
- Because segments are 4 KiB, every write goes through the partial-page cache. Nothing is
  programmed until eviction or flush.
- Shutdown persists once and does not stop the queue.
- The FTL has no atomic commit. An unclean stop means a spare-area rebuild, which is where
  D5 and D6 bite. Programming an MLC upper page can also corrupt the paired lower page that
  was acknowledged earlier. The vendor's mitigation (LSB-only log blocks) is not active.
- ext4 without a journal cannot detect any of this.

Fix: add a maximum-age persist. Quiesce in shutdown. Enable ext4 `metadata_csum` and a
journal so damage is detected. Treat hard power removal as unsupported until D2, D5 and D6
are done.

### D16 — Bad-block management reacts only to program and erase status (instability over time)

Files: `lib/src/logic/bad_manage.c:28-171`, `lib/src/physic/nand_simple_r.c:942-1010`.

Mechanism: a failed status marks the block bad and copies its pages with the
ECC-swallowing copy (D1). Uncorrectable reads never retire a block. A status glitch retires
a good block permanently. The size of the spare pool in the Linux view depends on D8 and
was not measured. When it is exhausted `BMM_GetFreeBlk` fails and the write is
dropped silently.

Fix: export free and bad block counts. Fail writes loudly. Retire a block after repeated
uncorrectable reads once D2 is in.

### D17 — FTL behaviour depends on the softw311 MBR at sector 0 (instability, latent)

File: `lib/src/logic/mbr.c:148-197`. See section 2.2. Also `PartCount == 0` writes
`nand_disk_array[-1]` (`:180`).

Fix: ignore `user_type` and force normal log blocks, or validate strictly and log the
result.

### D18 — 32-bit-only code hidden by the `-Wno-*` flags (cosmetic on armhf, fatal on arm64)

A scratch build with the three flags removed gave 0 errors and 166 warnings. Fourteen are
implicit declarations, all of `NAND_Memset` and `NAND_Memcpy`. Both return `void` and take
integer-promoted arguments, so they are harmless on ARM32. There were no pointer-size
warnings, because `int` and pointers are the same size on armhf.

The code is still not 64-bit clean: `(__u32)mainbuf` (`nfc_r.c:278`, `nfc_w.c:135`),
`unsigned int buff_addr` (`nand_osal_for_linux.c:112`), `__u32 nand_io_base`
(`nfc_r.c:13`, `nand_blk.c:417`), `(__u32)pBuf` (`logic_ctl.c:1204`). An arm64 build would
truncate every DMA address.

Fix: add the two prototypes to `lib/osal/nand_osal.h`, drop
`-Wno-implicit-function-declaration`, add `depends on ARM && !64BIT`.

### D19 — Minor

- `lib/src/logic/logic_cache.c:344` indexes with `i` instead of `pos`. `i` can be 12, one
  past the array. In this build the write lands on `nand_r_cache.dev_num` (checked with
  `nm`), which is harmless.
- `lib/src/physic/nand_simple_r.c:109`: `column && 0xff` should be `&`. Small-page path only.
- `lib/src/nfc/nfc_r.c:170-173`: `ecc_tab[ecc_mode]` is indexed with a 4-bit value into 9
  entries.
- `nfd/nand_blk.c:130`: `LML_FlushPageCache()` before every 4 KiB read segment is a no-op
  plus a status poll. Perf only.
- Plane results are combined with `ret |= ...` (`nand_phy.c:1074-1077`), which mixes
  negative error codes.
- `repo/drivers/README.md` still lists the memset as an open bug.

---

## 4. Stability mechanisms: present and missing

| Mechanism | State |
|---|---|
| Hardware BCH 40 bit / 1 KiB, randomizer | Present, working |
| Read-retry (Hynix OTP levels) | Missing: stubs (D2) |
| ECC-limit to read-reclaim | Compiled in, unreachable (D3) |
| Background scrub | Missing |
| Static wear-levelling | Disabled (D4) |
| Dynamic wear-levelling (lowest erase count) | Present; counts are lost on rebuild |
| Bad-block replacement on program/erase failure | Present; copies with swallowed ECC (D1, D16) |
| Bad-block retirement on read failure | Missing |
| Error propagation to the block layer | Missing entirely (D1) |
| Map-table checksums with rebuild fallback | Present; rebuild trusts garbage spare (D5) |
| Flush / volatile cache semantics | Present; result always success |
| Idle persist | Present; can be starved; wears the table block (D4, D15) |
| Clean shutdown persist | Present; queue not quiesced |
| Power-loss atomicity, paired-page protection | Missing by design |
| Timeouts that fail safely | Missing (D9, D10) |
| Health counters | Missing |

---

## 5. Verdict

### Near term (keep the boards running): fixable with targeted changes

The runtime errors and the silent corruption have concrete causes in a small number of
places. A first patch set should contain, in this order:

1. D9 and D10: remove the crash and hang paths. Risk-free.
2. D2: port the Hynix mode-2 read-retry that is already in the tree.
3. D1, D3, D6, D7: honest error reporting and reclaim. Only after step 2.
4. D5: measure with retry active; add the tail guard and the stricter rebuild if needed.
5. D11 and D12: sync before raw operations, bound `ct_maxblk`, fix probe and remove.
6. Counters in debugfs, so the fleet can be observed.

Operational measures that need no driver change: no hard power cuts (use the AXP209
battery or a clean `poweroff`), and enable ext4 `metadata_csum` so damage is detected.

After these I would expect the driver to be adequate for an appliance that is shut down
cleanly. Power-loss safety is not achievable with targeted fixes.

### Long term ("stable NAND driver packaged for generic ARM Debian"): structurally unfit as it stands

- The FTL has no atomic metadata commit and no paired-page protection.
- Its error model is "ignore", stated in the vendor's own comments.
- State is global and single-instance. The code is 32-bit only.
- Behaviour depends on a chip table, an on-flash MBR and a geometry constant that must
  match an external flashing tool.
- It supports exactly the A10/A20 controller. "Generic ARM" is not reachable.
- It has no upstream path. Mainline cannot replace it for this board either: UBI refuses
  MLC NAND, and mainline has no read-retry for this chip.

Realistic long-term shape: keep the on-flash format (the boot chain and the fleet depend on
it), keep the PHY and NFC layers, and put the FTL behind a rewritten, error-aware block
front end with read-retry, scrub, wear-levelling, tail guard, statistics and device-tree
resources. Package it as DKMS for sun4i/sun7i only, with a prebuilt module per kernel as
fallback. Alternatively demote NAND to a boot and recovery role. That conflicts with the
project's stated goal, so it is the owner's decision.

---

## 6. Bench tests, non-destructive first

1. Fleet census, read-only. On each board:
   `dmesg | grep -E 'too much ecc|ECC limit|bad block manage|rb int error|timeout|rebuild'`.
   Histogram the page numbers. D5 predicts every one is a multiple of 4 below `0x80`. A page
   outside that set points to genuine retention or wear instead.
2. Read-only timing probe. Reload the module in a FEL-booted initrd with the root not
   mounted, at reduced clock (for example 20 MHz; needs a small parameter). If the same
   pages still fail at scan, timing is ruled out for D5.
3. Raw tail-page read, read-only; needs a `rpage <blk> <pg>` debugfs command that reports
   the ECC status. Read the last programmed page of each boot image in blocks 4, 5, 11 and
   13, and the pages before it. D5 predicts failure only where the last page is a multiple
   of 4 below 128.
4. Filesystem canary, normal writes only. Loop: write a 16 KiB random file, `sync`, wait
   3 s, drop caches, compare; keep all files. Then compare the whole set again after a
   clean reboot. Run a few thousand iterations. This targets the small-write case the 1 GiB
   soak could not hit.
5. Same canary with the D2 build. Compare retry counters and failures.
6. Error-injection build: force `-ERR_ECC` for one chosen page and confirm that `dd`
   returns `EIO` and ext4 reports it (validates D1).
7. Destructive, on one sacrificial board only: reserve one FTL free block, program pages
   0 to N, read page N after each step, to find how many following pages make a tail page
   readable.
8. Destructive: power-cut campaign with the rig during the canary, before and after the
   fixes, with `e2fsck -fn` after every cycle.

---

## 7. Debian packaging and kernel-upgrade implications

- The module must be rebuilt for every kernel ABI. The current flow builds on a PC and
  installs the module package before the kernel package; the raw-boot hook refuses to write
  if the module is missing. That fails safe, but it is manual.
- On-board DKMS is not working (§B.12: needs pahole and the exact kernel config). A module
  built without matching BTF settings is rejected at load, which on this system means no
  root filesystem.
- API drift is already visible: `nand_getgeo` changed signature at 6.16
  (`nfd/nand_blk.c:196-204`) and `queue_limits` is used for the cache feature. Expect a
  break every few releases.
- A driver bug here is a boot failure. Keep the previous kernel and module bootable in the
  raw region, or keep a FEL recovery image current.
- The build hides warnings with `-Wno-error` and three `-Wno-*` flags. Remove them (D18) so
  API changes fail at build time.
- Ship the device-tree overlay (compatible string, pinctrl, `good_block_ratio`) in the same
  package as the module.

---

## 8. Not verified

- The physical cause of D5, and whether read-retry cures it.
- The actual NFC clock rate on 6.18, and the chip's datasheet timing limits.
- Whether the fleet's corruption incidents followed unclean shutdowns. The project log mentions
  `reboot -f` and power cycling, but there is no log of the incidents themselves.
- Which side caused the BSP U-Boot `beyond block` erase attempts.
- The on-flash MBR `user_type` values on the deployed boards (D17).
- `lib/src/format/nand_format.c` (3,693 lines) was read selectively: entry points, logic
  scan, last-used-page search, log repair. The zone-table rebuild was not reviewed line by
  line.
- `repo/drivers/sunxi-nand-6x-fseries` was not reviewed.
