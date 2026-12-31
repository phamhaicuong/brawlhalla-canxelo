#!/usr/bin/env python3
r"""
inject_brawlhalla.py — Repack Brawlhalla_v11.02.2_Decrypted.ipa with canxele_loader.dylib
- Strips old SC_Info/ and _CodeSignature/
- Enables UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace in Info.plist
- Injects LC_RPATH (@executable_path/Frameworks) if missing
- Injects LC_LOAD_DYLIB (@rpath/canxele_loader.dylib) into Payload/Brawlhalla.app/Brawlhalla
- Copies canxele_loader.dylib into Payload/Brawlhalla.app/Frameworks/canxele_loader.dylib
- Optionally pushes the resulting IPA over USB to 3105 or LCSign via pymobiledevice3

Usage:
  python inject_brawlhalla.py --dylib path\to\canxele_loader.dylib
  python inject_brawlhalla.py --dylib path\to\canxele_loader.dylib --push-3105
  python inject_brawlhalla.py --dylib path\to\canxele_loader.dylib --push-lcsign
"""

import argparse
import asyncio
import plistlib
import struct
import time
import zipfile
from pathlib import Path

DEFAULT_IPA = Path(r"C:\Users\xin chao\Downloads\Brawlhalla_v11.02.2_Decrypted.ipa")
DEFAULT_OUT = Path(r"C:\Users\xin chao\Desktop\Brawlhalla_canxelo.ipa")

MH_MAGIC_64   = 0xFEEDFACF
LC_LOAD_DYLIB = 0x0000000C
LC_RPATH      = 0x8000001C
LC_SEGMENT_64 = 0x00000019


def align8(n: int) -> int:
    return (n + 7) & ~7


def build_lc_rpath(path: str) -> bytes:
    raw = path.encode("utf-8") + b"\x00"
    cmdsize = align8(12 + len(raw))
    return struct.pack("<III", LC_RPATH, cmdsize, 12) + raw + b"\x00" * (cmdsize - 12 - len(raw))


def build_lc_load_dylib(path: str) -> bytes:
    raw = path.encode("utf-8") + b"\x00"
    cmdsize = align8(24 + len(raw))
    # cmd, cmdsize, name_offset=24, timestamp=2, current_version=0x10000, compat_version=0x10000
    hdr = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x00010000, 0x00010000)
    return hdr + raw + b"\x00" * (cmdsize - 24 - len(raw))


def patch_macho_64(data: bytes, dylib_install_name: str, ensure_rpath: str) -> bytes:
    buf = bytearray(data)
    magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<IIIIIIII", buf, 0)
    if magic != MH_MAGIC_64:
        raise RuntimeError(f"Expected 64-bit Mach-O (0xfeedfacf), got {hex(magic)}")

    off = 32
    has_rpath = False
    has_dylib = False
    first_sect_off = 1 << 30

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmd == LC_RPATH:
            noff = struct.unpack_from("<I", buf, off + 8)[0]
            s = bytes(buf[off + noff:off + cmdsize]).split(b"\x00", 1)[0].decode("utf-8", errors="replace")
            if s == ensure_rpath:
                has_rpath = True
        elif cmd == LC_LOAD_DYLIB:
            noff = struct.unpack_from("<I", buf, off + 8)[0]
            s = bytes(buf[off + noff:off + cmdsize]).split(b"\x00", 1)[0].decode("utf-8", errors="replace")
            if s == dylib_install_name:
                has_dylib = True
        elif cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", buf, off + 64)[0]
            soff = off + 72
            for _s in range(nsects):
                sec_off = struct.unpack_from("<I", buf, soff + 48)[0]
                if 0 < sec_off < first_sect_off:
                    first_sect_off = sec_off
                soff += 80
        off += cmdsize

    to_add = bytearray()
    add_count = 0
    if not has_rpath:
        to_add += build_lc_rpath(ensure_rpath)
        add_count += 1
        print(f"[+] Adding LC_RPATH: {ensure_rpath}")
    if not has_dylib:
        to_add += build_lc_load_dylib(dylib_install_name)
        add_count += 1
        print(f"[+] Adding LC_LOAD_DYLIB: {dylib_install_name}")

    if add_count == 0:
        print("[=] Load commands already present.")
        return bytes(buf)

    header_end = 32 + sizeofcmds
    free_pad = first_sect_off - header_end
    if len(to_add) > free_pad:
        raise RuntimeError(f"Not enough header padding: need {len(to_add)}, have {free_pad}")

    buf[header_end:header_end + len(to_add)] = to_add
    struct.pack_into("<II", buf, 16, ncmds + add_count, sizeofcmds + len(to_add))
    print(f"[+] Mach-O patched cleanly (used {len(to_add)} / {free_pad} pad bytes)")
    return bytes(buf)


def repack_ipa(src_ipa: Path, dylib_path: Path, out_ipa: Path) -> None:
    t0 = time.time()
    dylib_bytes = dylib_path.read_bytes()
    dylib_name = dylib_path.name
    install_name = f"@rpath/{dylib_name}"
    rpath_needed = "@executable_path/Frameworks"

    with zipfile.ZipFile(src_ipa, "r") as zin:
        names = zin.namelist()
        info_plists = [n for n in names if n.endswith(".app/Info.plist") and n.count("/") == 2]
        if not info_plists:
            raise RuntimeError("Could not locate Payload/<App>.app/Info.plist")
        info_path = info_plists[0]
        app_prefix = info_path[:-len("Info.plist")]

        plist = plistlib.loads(zin.read(info_path))
        exec_name = plist["CFBundleExecutable"]
        exec_path = app_prefix + exec_name

        # Enable File Sharing so Documents/canxelo/ is accessible via Files / USB / 3105
        plist["UIFileSharingEnabled"] = True
        plist["LSSupportsOpeningDocumentsInPlace"] = True
        patched_plist = plistlib.dumps(plist, fmt=plistlib.FMT_BINARY)

        print(f"[*] Patching executable: {exec_path}")
        patched_exec = patch_macho_64(zin.read(exec_path), install_name, rpath_needed)

        out_ipa.parent.mkdir(parents=True, exist_ok=True)
        skipped = 0
        with zipfile.ZipFile(out_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
            for item in zin.infolist():
                fn = item.filename
                if "/SC_Info/" in fn or "/_CodeSignature/" in fn or fn.endswith("/SC_Info/") or fn.endswith("/_CodeSignature/"):
                    skipped += 1
                    continue
                if fn == info_path:
                    zout.writestr(item, patched_plist)
                elif fn == exec_path:
                    zout.writestr(item, patched_exec)
                else:
                    # Copy raw entry
                    zout.writestr(item, zin.read(fn))

            # Add Frameworks/<dylib_name>
            fw_entry = f"{app_prefix}Frameworks/{dylib_name}"
            zi = zipfile.ZipInfo(fw_entry)
            zi.external_attr = 0o100755 << 16
            zout.writestr(zi, dylib_bytes)

    dt = time.time() - t0
    print(f"[DONE] Wrote {out_ipa} ({out_ipa.stat().st_size:,} bytes, stripped {skipped} sig/SC_Info entries) in {dt:.1f}s")


async def push_to_ios(local_ipa: Path, bundle_id: str, remote_path: str) -> None:
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService

    t0 = time.time()
    lockdown = await create_using_usbmux()
    afc = await HouseArrestService.create(lockdown, bundle_id=bundle_id)
    total = local_ipa.stat().st_size
    print(f"[*] Pushing {local_ipa.name} ({total:,} bytes) -> {bundle_id}:{remote_path}")
    h = await afc.fopen(remote_path, "w")
    chunk = 4 * 1024 * 1024
    sent = 0
    try:
        with local_ipa.open("rb") as f:
            while True:
                data = f.read(chunk)
                if not data:
                    break
                await afc.fwrite(h, data)
                sent += len(data)
    finally:
        await afc.fclose(h)
        await afc.close()
    dt = time.time() - t0
    print(f"[DONE] Pushed {sent:,} bytes in {dt:.1f}s ({sent/1024/1024/max(dt,0.1):.1f} MB/s)")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", type=Path, default=DEFAULT_IPA)
    ap.add_argument("--dylib", type=Path, required=True)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    ap.add_argument("--push-3105", action="store_true", help="Push output IPA to 3105 /Documents/")
    ap.add_argument("--push-lcsign", action="store_true", help="Push output IPA to LCSign /Documents/")
    args = ap.parse_args()

    repack_ipa(args.ipa, args.dylib, args.out)
    if args.push_3105:
        asyncio.run(push_to_ios(args.out, "com.apple.mobile.MobileHouseArrest", f"/Documents/{args.out.name}"))
    if args.push_lcsign:
        asyncio.run(push_to_ios(args.out, "com.huami.LoadController", f"/Documents/{args.out.name}"))


if __name__ == "__main__":
    main()
