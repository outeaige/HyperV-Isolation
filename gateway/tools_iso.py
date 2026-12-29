"""Build a read-only guest DVD. No passwords, network configuration or node data."""
import argparse
import hashlib
import io
import json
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


def create(cache, path, index):
    if path.resolve().is_relative_to(ROOT) or not 0 <= index <= 999:
        raise ValueError("Invalid output or index")
    (wheel,) = [x for x in json.loads((ROOT / "dependencies.lock.json").read_text("utf-8-sig")) if x["role"] == "iso"]
    archive = cache / wheel["name"]
    if archive.is_symlink() or hashlib.sha256(archive.read_bytes()).hexdigest() != wheel["sha256"]:
        raise ValueError("Invalid ISO dependency")
    sys.path.insert(0, str(archive))
    import pycdlib
    dvd = pycdlib.PyCdlib()
    dvd.new(interchange_level=3, joliet=3, vol_ident="HVI_TOOLS")
    script = (ROOT / "guest" / "Verify-Network.ps1").read_bytes()
    dvd.add_fp(io.BytesIO(script), len(script), iso_path="/VERIFY.PS1;1", joliet_path="/Verify-Network.ps1")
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
    args = p.parse_args()
    try:
        create(args.cache, args.out, args.index)
    except Exception as err:
        sys.exit("Tools DVD build failed (" + type(err).__name__ + ")")
