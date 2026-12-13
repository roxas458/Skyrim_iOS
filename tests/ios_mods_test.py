"""Builds and runs ios_mods_test.m for Mac Catalyst:
tests mod_vfs.c + shims_files.c (priority overrides, vanilla fallback, virtual dirs,
synthetic plugin mtimes, FindFirstFileA), FNVModArchive (libarchive extraction + path
traversal rejection + smart root detection), FNVFomodParser (ModuleConfig.xml steps,
conditionFlags, conditionalFileInstalls), FNVModManager (TES4 master header parsing,
conflict detection, SE/SKSE warnings, topological plugin auto-sort, plugins.txt + INI sync),
FNVNexusAPI (nxm:// parsing), and FNVModOrganizerViewController UI layout."""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / 'tools'))
import build_skse_plugin_pack


def build_tes4_plugin(is_master=False, form_version=43, masters=()):
    sub = bytearray()
    # HEDR subrecord (12 bytes): float version 1.7, numRecords 0, nextObjId 0x800
    hedr = struct.pack('<fII', 1.7, 0, 0x800)
    sub += b'HEDR' + struct.pack('<H', len(hedr)) + hedr
    for m in masters:
        mb = m.encode('utf-8') + b'\0'
        sub += b'MAST' + struct.pack('<H', len(mb)) + mb
        sub += b'DATA' + struct.pack('<H', 8) + (b'\0' * 8)
    flags = 0x01 if is_master else 0x00
    header = struct.pack('<4sIIIIHH', b'TES4', len(sub), flags, 0, 0, form_version, 0)
    return header + bytes(sub)


def main():
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    with tempfile.TemporaryDirectory() as temp:
        tdir = Path(temp)

        # Vanilla plugins
        (tdir / 'Skyrim.esm').write_bytes(build_tes4_plugin(is_master=True))
        (tdir / 'Update.esm').write_bytes(build_tes4_plugin(is_master=True, masters=['Skyrim.esm']))

        # 1. Evil path-traversal archive
        with zipfile.ZipFile(tdir / 'evil_traversal.zip', 'w') as zf:
            zf.writestr('../evil.txt', b'pwned')

        corrupt = tdir / 'corrupt_crc.zip'
        with zipfile.ZipFile(corrupt, 'w', compression=zipfile.ZIP_STORED) as zf:
            zf.writestr('Notes.txt', b'ORIGINAL')
        corrupt.write_bytes(corrupt.read_bytes().replace(b'ORIGINAL', b'MODIFIED'))

        # 2. Smart-root wrapped archive
        with zipfile.ZipFile(tdir / 'mod_wrapped.zip', 'w') as zf:
            zf.writestr('CoolMod v1.0/Data/CoolMod.esp', build_tes4_plugin(masters=['Skyrim.esm']))
            zf.writestr('CoolMod v1.0/Data/Textures/cool.dds', b'DDS ')

        # 3. FOMOD archive
        module_xml = '''<?xml version="1.0" encoding="utf-8"?>
<config xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <moduleName>Nordic UI</moduleName>
  <requiredInstallFiles>
    <folder source="00 Core" destination="" priority="0" />
  </requiredInstallFiles>
  <installSteps order="Explicit">
    <installStep name="Style">
      <optionalFileGroups order="Explicit">
        <group name="Theme" type="SelectExactlyOne">
          <plugins order="Explicit">
            <plugin name="Light">
              <description>Light silver skin</description>
              <files><folder source="01 Light" destination="" priority="1" /></files>
              <conditionFlags><flag name="Theme">Light</flag></conditionFlags>
              <typeDescriptor><type name="Optional" /></typeDescriptor>
            </plugin>
            <plugin name="Dark Gold">
              <description>Dark Nordic gold skin</description>
              <files><folder source="02 Dark" destination="" priority="1" /></files>
              <conditionFlags><flag name="Theme">Dark</flag></conditionFlags>
              <typeDescriptor><type name="Recommended" /></typeDescriptor>
            </plugin>
          </plugins>
        </group>
      </optionalFileGroups>
    </installStep>
    <installStep name="Dark Extras">
      <visible><flagDependency flag="Theme" value="Dark" /></visible>
      <optionalFileGroups order="Explicit">
        <group name="Extras" type="SelectAny">
          <plugins order="Explicit">
            <plugin name="Gold Icons">
              <description>Adds gold compass icons</description>
              <typeDescriptor><type name="Recommended" /></typeDescriptor>
            </plugin>
          </plugins>
        </group>
      </optionalFileGroups>
    </installStep>
  </installSteps>
  <conditionalFileInstalls>
    <patterns>
      <pattern>
        <dependencies operator="And">
          <flagDependency flag="Theme" value="Dark" />
        </dependencies>
        <files>
          <folder source="03 Patch" destination="" priority="5" />
        </files>
      </pattern>
    </patterns>
  </conditionalFileInstalls>
</config>'''
        with zipfile.ZipFile(tdir / 'mod_fomod.zip', 'w') as zf:
            zf.writestr('fomod/ModuleConfig.xml', module_xml.encode('utf-8'))
            zf.writestr('00 Core/Nordic.esp', build_tes4_plugin(masters=['Skyrim.esm']))
            zf.writestr('01 Light/textures/ui.dds', b'LIGHT')
            zf.writestr('02 Dark/textures/ui.dds', b'DARK')
            zf.writestr('03 Patch/textures/bonus.dds', b'BONUS')
            # Lower priority file is deliberately later in the ZIP.
            zf.writestr('00 Core/Textures/UI.dds', b'CORE')

        # 4. Mod A + Mod B (priority override & master dependency)
        with zipfile.ZipFile(tdir / 'mod_a.zip', 'w') as zf:
            zf.writestr('Data/ModA.esp', build_tes4_plugin(masters=['Skyrim.esm']))
            zf.writestr('Data/Textures/shared.dds', b'MOD_A_TEX')
            zf.writestr('Data/mod_a_only.txt', b'ONLY_A')
        with zipfile.ZipFile(tdir / 'mod_b.zip', 'w') as zf:
            zf.writestr('ModB.esp', build_tes4_plugin(masters=['Skyrim.esm', 'ModA.esp']))
            zf.writestr('Textures/shared.dds', b'MOD_B_TEX')

        # 5. SE FormVersion 44 + SKSE DLL mod
        with zipfile.ZipFile(tdir / 'mod_se_skse.zip', 'w') as zf:
            zf.writestr('SSEMod.esp', build_tes4_plugin(form_version=44, masters=['Skyrim.esm']))
            zf.writestr('SKSE/Plugins/ExamplePlugin.dll', b'MZ')

        with zipfile.ZipFile(tdir / 'incomplete.zip', 'w') as archive:
            archive.writestr('Scripts/Helper.pex', b'synthetic')
        # 6. Synthetic official SKSE 1.7.3 package (exe + dll + Data/Scripts/*.pex + .psc)
        with zipfile.ZipFile(tdir / 'skse_1_07_03.zip', 'w') as zf:
            zf.writestr('skse_1_07_03/skse_loader.exe', b'MZ')
            zf.writestr('skse_1_07_03/skse_1_9_32.dll', b'MZ')
            zf.writestr('skse_1_07_03/Data/Scripts/SKSE.pex', b'FAUXPEX1')
            zf.writestr('skse_1_07_03/Data/Scripts/SkyUI.pex', b'FAUXPEX2')
            zf.writestr('skse_1_07_03/Data/Scripts/Source/SKSE.psc', b'Scriptname SKSE')

        # 7. Native-supported SKSE DLL mod vs unsupported SKSE DLL mod + bundled SKSEPluginPack.zip
        with zipfile.ZipFile(tdir / 'mod_native_dll.zip', 'w') as zf:
            zf.writestr('SKSE/Plugins/ConsoleUtil.dll', b'MZ')
            zf.writestr('SKSE/Plugins/FISS.dll', b'MZ')
            zf.writestr('SKSE/Plugins/mfgConsoleFunc.dll', b'MZ')
            zf.writestr('SKSE/Plugins/PapyrusUtil.dll', b'MZ')
            zf.writestr('SKSE/Plugins/StorageUtil.dll', b'MZ')
            zf.writestr('SKSE/Plugins/JContainers.dll', b'MZ')
            zf.writestr('Textures/ok.dds', b'DDS ')
        with zipfile.ZipFile(tdir / 'mod_unknown_dll.zip', 'w') as zf:
            zf.writestr('SKSE/Plugins/UnknownCustom.dll', b'MZ')
        build_skse_plugin_pack.build_pack_zip(tdir / 'SKSEPluginPack.zip')

        binary = tdir / 'ios-mods-test'
        sources = [
            root / 'tests/ios_mods_test.m',
            root / 'ios/mods/FNVModArchive.m',
            root / 'ios/mods/FNVFomodParser.m',
            root / 'ios/mods/FNVModManager.m',
            root / 'ios/mods/FNVNexusAPI.m',
            root / 'ios/mods/FNVFomodWizardViewController.m',
            root / 'ios/mods/FNVModOrganizerViewController.m',
            root / 'ios/FNVGameGraphics.m',
            root / 'upstream/recomp/host/mod_vfs.c',
            root / 'upstream/recomp/host/shims_files.c',
        ]
        subprocess.run([
            'xcrun', 'clang', '-O1', '-fobjc-arc',
            '-target', 'arm64-apple-ios18.0-macabi',
            '-isysroot', sdk,
            '-iframework', sdk + '/System/iOSSupport/System/Library/Frameworks',
            '-isystem', sdk + '/System/iOSSupport/usr/include',
            '-I', str(root / 'ios'),
            '-I', str(root / 'ios/mods'),
            '-I', str(root / 'upstream/recomp/host'),
            *[str(s) for s in sources],
            '-larchive',
            '-framework', 'Foundation',
            '-framework', 'UIKit',
            '-framework', 'WebKit',
            '-framework', 'CoreGraphics',
            '-framework', 'UniformTypeIdentifiers',
            '-framework', 'Security',
            '-o', str(binary),
        ], check=True)
        subprocess.run([str(binary), str(tdir)], check=True, timeout=30)


if __name__ == '__main__':
    main()
