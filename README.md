<p align="center">
  <img src="assets/crispawn/ui/logo-hero.png" alt="CRISPAWN" width="860">
</p>

# CRISPAWN Builder

CRISPAWN Builder creates bootable CRISPAWN LiveOS USB drives on Windows. It can also embed your settings in a base ISO to create a new ISO. The community edition saves backups to the USB drive.

[日本語で読む](README.ja.md)

![CRISPAWN Builder Copy destination screen](assets/crispawn/screenshots/gui-destination-en.png)

*Copy destination screen in English.*

## What you need

- A Windows PC with internet access. The Builder obtains the ISO from CRISPAWN's published GitHub releases.
- A USB flash drive, hard drive, or SSD of at least 512 MiB that Windows recognizes as a USB disk.

The Builder stores downloaded ISOs on the PC. It reuses the current release and downloads again only when a newer release appears. This source repository does not include an installer or LiveOS ISO.

## Create a bootable USB drive

1. Open CRISPAWN Builder. Choose **This PC** to see its internal disks, or **Another PC** to target every internal disk on the PC where LiveOS boots. With the currently supported ISO, you cannot copy only some disks.
2. Review the **USB hard drive** backup destination.
3. On **Review**, choose the delay before backup starts, the LiveOS language, and what happens after completion. **Backup verification** controls readback after copying; **Advanced settings** contains logging, error behavior, processing options, and timeouts. Choose **Bootable USB** and select a USB disk by its name, size, disk number, and drive letter. An unprepared disk is marked as needing initialization.
4. Click **Write USB** and review the selected disk and action. Initialization erases every partition and all data on that disk. Approve the Windows prompt and keep the USB connected until readback verification finishes.
5. When **Complete** appears, press **Safely remove**, wait until it says the USB can be removed, and then unplug it. Boot it on the target PC and check the backup result.

On an already prepared CRISPAWN USB disk, the Builder retains the NTFS data partition. On an unprepared disk, it creates a GPT layout with a 256 MiB EFI System Partition and an NTFS data partition using the remaining space. On a fixed USB disk (HDD or SSD), Windows also adds a small Microsoft Reserved partition before them; the Builder accepts it and finds the EFI and data partitions by type. It rechecks the selected USB's identity and layout before changing it.

**Updating only the boot ISO.** On a prepared disk, writing replaces only the boot ISO and boot files on the EFI System Partition; saved backups stay on the NTFS data partition. The confirmation screen shows the NTFS free space and the number of backups kept. A disk whose NTFS label was renamed is still recognized as prepared by its `crispawn\` or `perfect-backup\` folder, and the label is set back to `CRISPAWN`. The writer records the NTFS partition start and size, the volume serial, and the listing of `crispawn\backups` before and after writing, stops if any of them changed, and stores them in `result.json` as `ntfs_preservation`. A disk whose data partition cannot be read is marked as undetermined and cannot be selected.

**Untrusted backups.** When CRISPAWN reads a backup back after writing it and the data differs, it writes a marker, `crispawn\untrusted\<session_id>-NTFS_VERIFY_FAILED.json`. The Builder reads these markers wherever it lists backups. A backup folder `<session_id>-<NN>` (two or more digits) is untrusted when a marker's `session_id` is that session, or when the marker's `archives` lists `crispawn/backups/<folder>`. An `archives` entry with another prefix still flags the folder of that name, with a warning. Names are compared without regard to ASCII case, so a renamed folder stays flagged. The USB list shows how many untrusted sets a disk has. The confirmation screen shows their count and lists each one as "(readback mismatch, not trustworthy)". `result.json` records every set in `ntfs_preservation.backup_sets`, with `untrusted` and the names of its markers. A marker that cannot be read produces a warning, and the sets of its session, taken from the file name, count as untrusted. An ISO-only update never changes `crispawn\untrusted\`: the writer compares its listing and file contents before and after, the same way as for the backups. A disk with markers is erased only through explicit reinitialization.

**Erasing a disk that holds backups.** A disk with a CRISPAWN data partition is erased only when **Reinitialize this USB** is chosen; the writer refuses otherwise. Every erasing write first shows one confirmation with two choices, **Erase and write** and **Cancel**. It names the disk (model, size, serial number, disk number), states that everything on the disk is erased, and shows what is erased: for CRISPAWN data, the number and total size of backups, the untrusted backups and the NTFS usage. **Cancel** is the default: it has the focus, and Enter and Escape choose it. The writer still checks the disk identity again before it changes anything. The reinitialize choice is cleared when the confirmation closes.

**Safe removal and the dirty flag.** After a successful write, both the full setup and an ISO-only update, the writer flushes the boot partition and the NTFS data volume and dismounts them. A volume that another program holds open is only flushed. The **Complete** screen then offers **Safely remove**, which ejects the disk like Safely Remove Hardware. If Windows refuses, for example because a File Explorer window is open on the USB, the screen says so; close it and press the button again. Unplugging without safe removal can leave the NTFS volume marked as needing repair (the dirty flag), CRISPAWN checks such a volume itself at startup and continues safely. Windows reports this flag only to administrators, so the writer checks it after the Windows approval and before it changes anything. An ISO-only update writes only the boot partition, so it continues on a dirty volume: it keeps the mark as it is, still verifies that the backups are unchanged, and shows a warning. `result.json` then records `ntfs_dirty: true`, `ntfs_dirty_after` (the state read again after the write) and the warning `USB_NTFS_DIRTY_CONTINUED` in `warnings`. When the update would also have to change the data volume (move `perfect-backup\` to `crispawn\`, create `crispawn\`, or restore the label `CRISPAWN`), a dirty volume is not written, and the Builder explains how to repair it with `chkdsk X: /f` in a Command Prompt opened as administrator, or with Properties > Tools > Check in File Explorer. `result.json` records each volume in `volumes_closed` as `dismounted`, `flushed` or `failed: <reason>`.

**Boot fallback.** Some firmware rewrites the USB boot entry, and GRUB then stops at `grub>`. When the ISO's `release-capabilities.json` declares the GRUB fallback, the Builder writes CRISPAWN's fallback `grub.cfg`, on full setup and on ISO-only updates alike. It finds the boot partition by its FAT serial, then by the media marker `crispawn-media-<NTFS serial>.id` in the ESP root, then by GRUB's own root, and otherwise shows a failure menu. The same bytes go to `EFI\BOOT`, `EFI\debian` and `boot\grub`. Both serials are read from the disk at write time, and any other `crispawn-media-*.id` is removed. An ISO without the capability keeps the previous `grub.cfg`. `result.json` records `grub_layout` (`fallback_v1` or `legacy`) and `media_marker`.

**Local ISO.** Under **Advanced settings**, **Use a local ISO file** writes an ISO from this PC instead of the GitHub release. It is checked like `efi-extract`: the kernel, shim, GRUB, and MokManager must match the pins in `data/debian-base-boot.json`, and the ISO must carry the CRISPAWN USB data layout. The version shown is `release_id` from the ISO's `release-capabilities.json`.

**Skip readback verification** applies to LiveOS backup copying. It does not skip the Builder's checks when creating a bootable USB. The option is unavailable when the published ISO does not declare support for it.

## Create an ISO with settings

1. Complete **Copy sources** and **Copy destination**.
2. On **Review**, choose **ISO file** under **Output**.
3. Click **Create ISO** and choose where to save the new ISO. The Builder checks GitHub for the newest release. Wait for **Complete**.

The output includes the ISO and `.sha256` and `.json` verification files. ISO creation runs inside the application; Python, xorriso, and extra helper programs are not needed.

To create an ISO with settings from a runtime v2 base ISO, the base must include `/etc/perfect-backup/release-capabilities.json`, which declares its supported settings. If the Builder reports that this file is missing, obtain a corrected base ISO from its distributor. The settings start from the base ISO's own `/etc/perfect-backup/live.json`: the Builder writes only the fields it offers, and every other key in that file, nested ones included, is kept.

The community edition supports the local USB backup destination. SMB, S3, Wi-Fi settings, and driver installation are unavailable.

For source builds and tests, see [BUILDING.md](BUILDING.md). The code is [Apache-2.0](LICENSE); the logo and screenshots have [separate asset terms](assets/crispawn/LICENSE).
