"""Build a read-only guest DVD. No passwords, network configuration or node data."""
import argparse
import hashlib
import io
import json
import re
import unicodedata
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]


def answer(index):
    if type(index) is not int or not 1 <= index <= 999:
        raise ValueError("Invalid image index")
    # Only used with the newly created, blank, single VHDX. Never wipe a disk.
    return f"""<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DynamicUpdate><Enable>false</Enable></DynamicUpdate>
      <DiskConfiguration>
        <Disk wcm:action="add">
          <DiskID>0</DiskID><WillWipeDisk>false</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>260</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label></ModifyPartition>
          </ModifyPartitions>
        </Disk>
        <WillShowUI>OnError</WillShowUI>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom><MetaData wcm:action="add"><Key>/IMAGE/INDEX</Key><Value>{index}</Value></MetaData></InstallFrom>
          <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
          <WillShowUI>OnError</WillShowUI>
        </OSImage>
      </ImageInstall>
    </component>
  </settings>
</unattend>
""".encode("utf-8")


def add_bytes(dvd, data, short, long_name):
    dvd.add_fp(io.BytesIO(data), len(data), iso_path="/" + short + ";1", joliet_path="/" + long_name)


def safe_member(path):
    name = path.name
    if (path.is_symlink() or path.is_junction() or path.lstat().st_file_attributes & 1024 or
            not re.fullmatch(r'[^\\/:*?"<>|\x00-\x1f]{1,64}', name) or
            name.endswith((" ", ".")) or name.startswith(".") or
            any(unicodedata.category(c) in ("Cc", "Cf") for c in name)):
        raise ValueError("Unsafe export member")


def add_display_package(dvd, root, profile):
    # Keep the Windows names in Joliet and use synthetic ASCII identifiers for ISO 9660.
    # Only one exported, self-contained package. No filesystem walk outside the private export.
    safe_member(root)
    todo = [root]
    directories, files, infs = [], [], []
    size = 0
    while todo:
        parent = todo.pop()
        for item in sorted(parent.iterdir(), key=lambda p: p.name.casefold()):
            safe_member(item)
            if len(item.relative_to(root).parts) > 6 or len(files) + len(directories) >= 12000:
                raise ValueError("Package too complex")
            if item.is_dir():
                directories.append(item)
                todo.append(item)
            elif item.is_file() and item.stat().st_nlink == 1:
                size += item.stat().st_size
                if size > 3 * 1024**3:
                    raise ValueError("Package too large")
                files.append(item)
                if item.suffix.lower() == ".inf":
                    infs.append(item)
            else:
                raise ValueError("Unexpected export type")
    if len(infs) != 1 or not re.fullmatch(r"[a-zA-Z0-9_.-]+\.inf", infs[0].name, re.I):
        raise ValueError("One .inf required")
    if infs[0].stat().st_size > 16 * 1024**2:
        raise ValueError("INF too large")
    raw = infs[0].read_bytes()
    text = raw.decode("utf-16" if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else "latin-1")
    text = "\n".join(line.split(";", 1)[0] for line in text.splitlines())
    match = re.search(r"^\s*DriverVer\s*=\s*[^,\n]+,\s*([0-9.]+)\s*$", text, re.M | re.I)
    if not match or tuple(map(int, match[1].split("."))) != tuple(map(int, profile["Driver"].split("."))):
        raise ValueError("Version mismatch")
    hardware = "PCI\\VEN_" + profile["VendorId"] + "&DEV_" + profile["DeviceId"]
    if not re.search(re.escape(hardware) + r"(?:&|\s|,|$)", text, re.I):
        raise ValueError("Device mismatch")
    base = infs[0].parent
    if not all(p.is_relative_to(base) for p in files):
        raise ValueError("Files outside package")
    if not any(p.suffix.lower() == ".cat" and p.parent == base for p in files):
        raise ValueError("Expected signed catalog")
    iso = {base: "/DRV"}
    joliet = {base: "/DRV"}
    dvd.add_directory(iso_path="/DRV", joliet_path="/DRV")
    for i, item in enumerate(directories):
        if item == base or not item.is_relative_to(base):
            continue
        iso[item] = iso[item.parent] + f"/D{i:06d}"
        joliet[item] = joliet[item.parent] + "/" + item.name
        dvd.add_directory(iso_path=iso[item], joliet_path=joliet[item])
    for i, item in enumerate(files):
        j = joliet[item.parent] + "/" + item.name
        if len(j) > 210:
            raise ValueError("Export path too long")
        dvd.add_file(str(item), iso_path=iso[item.parent] + f"/F{i:06d}.BIN;1", joliet_path=j)
    return infs[0].name


def add_gpu(dvd, source):
    safe_member(source)
    profile = source / "profile.json"
    safe_member(profile)
    data = json.loads(profile.read_text("utf-8-sig"))
    if (set(data) != {"Schema", "VendorId", "DeviceId", "Driver", "Model", "Package"} or
            data["Schema"] != 1 or type(data["Package"]) is not bool or
            data["VendorId"] not in {"10DE", "1002", "8086"} or
            not re.fullmatch("[0-9A-F]{4}", data["DeviceId"]) or
            not re.fullmatch(r"[0-9]{1,6}(?:\.[0-9]{1,6}){1,4}", data["Driver"]) or
            not re.fullmatch(r"[^\x00-\x1f]{1,128}", data["Model"])):
        raise ValueError("Invalid GPU profile")
    data["Inf"] = add_display_package(dvd, source / "package", data) if data["Package"] else ""
    add_bytes(dvd, json.dumps(data, ensure_ascii=False).encode("utf-8"), "GPU.JSON", "GPU.json")


def create(cache, path, index, gpu=None):
    if path.resolve().is_relative_to(ROOT) or not 0 <= index <= 999:
        raise ValueError("Invalid output or index")
    (wheel,) = [x for x in json.loads((ROOT / "dependencies.lock.json").read_text("utf-8-sig")) if x["role"] == "iso"]
    archive = cache / wheel["name"]
    if archive.is_symlink() or hashlib.sha256(archive.read_bytes()).hexdigest() != wheel["sha256"]:
        raise ValueError("Invalid ISO dependency")
    sys.path.insert(0, str(archive))
    import pycdlib
    dvd = pycdlib.PyCdlib()
    if gpu and (index or gpu.resolve().is_relative_to(ROOT)):
        raise ValueError("GPU metadata must be private and cannot be used with Setup")
    dvd.new(interchange_level=3, joliet=3, vol_ident="HVI_GPU" if gpu else "HVI_TOOLS")
    if gpu:
        add_gpu(dvd, gpu)
    else:
        for name, short in (("Verify-Network.ps1", "VERIFY.PS1"), ("Verify-Compute.ps1", "COMPUTE.PS1"),
                            ("GpuProbe.cs", "PROBE.CS"), ("Compute.cmd", "COMPUTE.CMD")):
            add_bytes(dvd, (ROOT / "guest" / name).read_bytes(), short, name)
    if index:
        data = answer(index)
        dvd.add_fp(io.BytesIO(data), len(data), iso_path="/AUTOUNATTEND.XML;1", joliet_path="/Autounattend.xml")
    try:
        with path.open("xb") as f:
            dvd.write_fp(f)
    finally:
        dvd.close()


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--cache", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--index", type=int, default=0)
    p.add_argument("--gpu", type=Path)
    args = p.parse_args()
    try:
        create(args.cache, args.out, args.index, args.gpu)
    except Exception as err:
        sys.exit("Tools DVD build failed (" + type(err).__name__ + ")")
