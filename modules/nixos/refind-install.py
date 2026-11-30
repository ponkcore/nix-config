#!@python3@/bin/python3 -B

# Vendored from nixpkgs 26.05 (pinned flake input):
#   nixos/modules/system/boot/loader/refind/refind-install.py
# and patched. Upstream changes to that file are NOT picked up automatically —
# re-diff against the store copy on every nixpkgs bump:
#   diff /nix/store/k93ll8bazn3n7jlg9n5wv4hyk64k4apa-*/nixos/modules/system/boot/loader/refind/refind-install.py \
#        /etc/nixos/modules/nixos/refind-install.py
#
# Local patches (why each one exists — verified against rEFInd 0.14.2 source):
#
# 1. Every stanza (parent and submenuentry) gets an explicit
#    `icon /efi/refind/themes/rEFInd-minimal/icons/os_nixos.png` line.
#    Without it rEFInd guesses from loader-path hints (kernels dir →
#    os_kernels.png/os_linux.png), so generations showed a generic penguin
#    while the theme ships a proper os_nixos.png.
#
# 2. Emission restructured to ONE bootable tile per profile ("NixOS"),
#    booting the newest generation's default variant directly; TAB opens
#    a submenu holding the newest generation's specialisations AND the
#    older generations (default variants) as a boot-level rollback net.
#    Stock emitted one tile PER GENERATION, and generations with
#    specialisations as loader-less parent menuentries — rEFInd's stanza
#    parser then invents a bogus `loader \EFI\BOOT\nemo.efi` (config.c
#    AddStanzaEntries), so Enter/timeout could never boot the default
#    variant. (Older generations' specialisation variants are not
#    emitted — submenu stays lean; `nixos-rebuild --rollback` + the TAB
#    submenu cover recovery.)
#
# 3. `default_selection NixOS` instead of stock 2/3. rEFInd digits are
#    1-based menu positions (menu.c FindMenuShortcutEntry + ShortcutDigit
#    = '1'+i), but the row-0 order mixes auto-detected entries and
#    stanzas — any positional digit is fragile. Title matching
#    ("NixOS") is position-independent. Stock 2/3 booted the
#    second/third-newest generation on timeout.
#
# 4. `import sys` added — stock references sys.stderr in the error path of
#    main() without importing sys (NameError if the ESP sync ever failed).
#
# 5. Titles: main tile is plain "NixOS"; submenu rollback entries are
#    "NixOS Generation <N>" (stock prefixed "default profile" everywhere).

from dataclasses import dataclass
from typing import Any, Callable, Dict, List, Optional, Tuple

import datetime
import json
import sys
from ctypes import CDLL
import os
import psutil
import re
import shutil
import subprocess
import textwrap


refind_dir = None
libc = CDLL("libc.so.6")
install_config = json.load(open('@configPath@', 'r'))

# PATCH 1: explicit stanza icon, resolved on the ESP volume root
# (theme.conf sets icons_dir for hint-based icons; stanza `icon` lines
# do NOT consult icons_dir — they are volume-root-relative paths).
NIXOS_ICON = '/efi/refind/themes/rEFInd-minimal/icons/os_nixos.png'


def config(*path: str) -> Optional[Any]:
    result = install_config
    for component in path:
        result = result[component]
    return result


def get_system_path(profile: str = 'system', gen: Optional[str] = None, spec: Optional[str] = None) -> str:
    basename = f'{profile}-{gen}-link' if gen is not None else profile
    profiles_dir = '/nix/var/nix/profiles'
    if profile == 'system':
        result = os.path.join(profiles_dir, basename)
    else:
        result = os.path.join(profiles_dir, 'system-profiles', basename)

    if spec is not None:
        result = os.path.join(result, 'specialisation', spec)

    return result


def get_profiles() -> List[str]:
    profiles_dir = '/nix/var/nix/profiles/system-profiles/'
    dirs = os.listdir(profiles_dir) if os.path.isdir(profiles_dir) else []

    return [path for path in dirs if not path.endswith('-link')]


def get_gens(profile: str = 'system') -> List[Tuple[int, List[str]]]:
    nix_env = os.path.join(config('nixPath'), 'bin', 'nix-env')
    output = subprocess.check_output([
        nix_env, '--list-generations',
        '-p', get_system_path(profile),
        '--option', 'build-users-group', '',
    ], universal_newlines=True)

    gen_lines = output.splitlines()
    gen_nums = [int(line.split()[0]) for line in gen_lines]

    return [gen for gen in gen_nums][-config('maxGenerations'):]


def is_encrypted(device: str) -> bool:
    for name, _ in config('luksDevices'):
        if os.readlink(os.path.join('/dev/mapper', name)) == os.readlink(device):
            return True

    return False


def is_fs_type_supported(fs_type: str) -> bool:
    return fs_type.startswith('vfat')


paths = {}

def get_copied_path_uri(path: str, target: str) -> str:
    package_id = os.path.basename(os.path.dirname(path))
    suffix = os.path.basename(path)
    dest_file = f'{package_id}-{suffix}'
    dest_path = os.path.join(refind_dir, target, dest_file)

    if not os.path.exists(dest_path):
        copy_file(path, dest_path)
    else:
        paths[dest_path] = True

    return os.path.join('/efi/refind', target, dest_file)

def get_path_uri(path: str) -> str:
    return get_copied_path_uri(path, "")


def get_file_uri(profile: str, gen: Optional[str], spec: Optional[str], name: str) -> str:
    gen_path = get_system_path(profile, gen, spec)
    path_in_store = os.path.realpath(os.path.join(gen_path, name))
    return get_path_uri(path_in_store)


def get_kernel_uri(kernel_path: str) -> str:
    return get_copied_path_uri(kernel_path, "kernels")


@dataclass
class BootSpec:
    system: str
    init: str
    kernel: str
    kernelParams: List[str]
    label: str
    toplevel: str
    specialisations: Dict[str, "BootSpec"]
    initrd: str | None = None
    initrdSecrets: str | None = None


def bootjson_to_bootspec(bootjson: dict) -> BootSpec:
    specialisations = bootjson['org.nixos.specialisation.v1']
    specialisations = {k: bootjson_to_bootspec(v) for k, v in specialisations.items()}
    return BootSpec(
        **bootjson['org.nixos.bootspec.v1'],
        specialisations=specialisations,
    )


def config_entry(is_sub: bool, bootspec: BootSpec, label: str, open_only: bool = False) -> str:
    entry = ""
    if is_sub:
        entry += 'sub'
    entry += f'menuentry "{label}" {{\n'
    entry += '  icon ' + NIXOS_ICON + '\n'
    entry += '  loader ' + get_kernel_uri(bootspec.kernel) + '\n'

    if bootspec.initrd:
        entry += '  initrd ' + get_kernel_uri(bootspec.initrd) + '\n'

    entry += '  options "' + ' '.join(['init=' + bootspec.init] + bootspec.kernelParams).strip() + '"\n'

    if not open_only:
        entry += '}\n'
    return entry


def load_bootspec(profile: str, gen) -> BootSpec:
    boot_json = json.load(open(os.path.join(get_system_path(profile, gen), 'boot.json'), 'r'))
    return bootjson_to_bootspec(boot_json)


def generate_profile_entry(profile: str, gens: list) -> str:
    # PATCH 2: one bootable tile per profile. The tile boots the newest
    # generation's default variant; TAB opens a submenu with the newest
    # generation's specialisations and the older generations (default
    # variants only) as a boot-level rollback net.
    gens = sorted(gens, key=lambda x: x, reverse=True)
    newest_spec = load_bootspec(profile, gens[0])
    title = 'NixOS' if profile == 'system' else f'NixOS profile \'{profile}\''

    entry = config_entry(False, newest_spec, title, open_only=True)

    for spec, spec_boot_spec in newest_spec.specialisations.items():
        entry += config_entry(True, spec_boot_spec, f'{spec}')

    for gen in gens[1:]:
        entry += config_entry(True, load_bootspec(profile, gen), f'NixOS Generation {gen}')

    entry += '}\n'
    return entry


def find_disk_device(part: str) -> str:
    part = os.path.realpath(part)
    part = part.removeprefix('/dev/')
    disk = os.path.realpath(os.path.join('/sys', 'class', 'block', part))
    disk = os.path.dirname(disk)

    return os.path.join('/dev', os.path.basename(disk))


def find_mounted_device(path: str) -> str:
    path = os.path.abspath(path)

    while not os.path.ismount(path):
        path = os.path.dirname(path)

    devices = [x for x in psutil.disk_partitions() if x.mountpoint == path]

    assert len(devices) == 1
    return devices[0].device


def copy_file(from_path: str, to_path: str):
    dirname = os.path.dirname(to_path)

    if not os.path.exists(dirname):
        os.makedirs(dirname)

    shutil.copyfile(from_path, to_path + ".tmp")
    os.rename(to_path + ".tmp", to_path)

    paths[to_path] = True


def install_bootloader() -> None:
    global refind_dir

    refind_dir = os.path.join(str(config('efiMountPoint')), 'efi', 'refind')

    if not os.path.exists(refind_dir):
        os.makedirs(refind_dir)
    else:
        for dir, dirs, files in os.walk(refind_dir, topdown=True):
            for file in files:
                paths[os.path.join(dir, file)] = False

    profiles = [('system', get_gens())]

    for profile in get_profiles():
        profiles += [(profile, get_gens(profile))]

    timeout = config('timeout')

    last_gen = get_gens()[-1]
    last_gen_json = json.load(open(os.path.join(get_system_path('system', last_gen), 'boot.json'), 'r'))
    last_gen_boot_spec = bootjson_to_bootspec(last_gen_json)

    config_file = str(config('extraConfig')) + '\n'
    # PATCH 3: default_selection by TITLE ("NixOS"), not position — the
    # menu row-0 order mixes auto-detected entries and stanzas, so any
    # positional digit is fragile. Title matching is position-independent
    # (menu.c FindMenuShortcutEntry: multi-char selectors match the first
    # entry whose title contains the substring). Stock 2/3 pointed N menu
    # positions back; with stanzas emitted newest-first digit "1" matched
    # the newest generation, but auto-detected tiles can precede it.
    config_file += textwrap.dedent(f'''
        timeout {timeout}
        default_selection NixOS
    ''')

    config_file += textwrap.dedent('''
        # NixOS boot entries start here
    ''')

    for (profile, gens) in profiles:
        config_file += generate_profile_entry(profile, gens)

    config_file_path = os.path.join(refind_dir, 'refind.conf')
    config_file += '\n# NixOS boot entries end here\n\n'

    with open(f"{config_file_path}.tmp", 'w') as file:
        file.truncate()
        file.write(config_file.strip())
        file.flush()
        os.fsync(file.fileno())
    os.rename(f"{config_file_path}.tmp", config_file_path)

    paths[config_file_path] = True

    for dest_path, source_path in config('additionalFiles').items():
        dest_path = os.path.join(refind_dir, dest_path)

        copy_file(source_path, dest_path)

    cpu_family = config('hostArchitecture', 'family')
    if cpu_family == 'x86':
        if config('hostArchitecture', 'bits') == 32:
            boot_file = 'BOOTIA32.EFI'
            efi_file = 'refind_ia32.efi'
        elif config('hostArchitecture', 'bits') == 64:
            boot_file = 'BOOTX64.EFI'
            efi_file = 'refind_x64.efi'
    elif cpu_family == 'arm':
        if config('hostArchitecture', 'arch') == 'armv8-a' and config('hostArchitecture', 'bits') == 64:
            boot_file = 'BOOTAA64.EFI'
            efi_file = 'refind_aa64.efi'
        else:
            raise Exception(f'Unsupported CPU arch: {config("hostArchitecture", "arch")}')
    else:
        raise Exception(f'Unsupported CPU family: {cpu_family}')

    efi_path = os.path.join(config('refindPath'), 'share', 'refind', efi_file)
    dest_path = os.path.join(config('efiMountPoint'), 'efi', 'boot' if config('efiRemovable') else 'refind', boot_file)

    copy_file(efi_path, dest_path)

    if not config('efiRemovable') and not config('canTouchEfiVariables'):
        print('warning: boot.loader.efi.canTouchEfiVariables is set to false while boot.loader.limine.efiInstallAsRemovable.\n  This may render the system unbootable.')

    if config('canTouchEfiVariables'):
        if config('efiRemovable'):
            print('note: boot.loader.limine.efiInstallAsRemovable is true, no need to add EFI entry.')
        else:
            efibootmgr = os.path.join(str(config('efiBootMgrPath')), 'bin', 'efibootmgr')
            efi_partition = find_mounted_device(str(config('efiMountPoint')))
            efi_disk = find_disk_device(efi_partition)

            efibootmgr_output = subprocess.check_output([efibootmgr], stderr=subprocess.STDOUT, universal_newlines=True)

            # Check the output of `efibootmgr` to find if rEFInd is already installed and present in the boot record
            refind_boot_entry = None
            if matches := re.findall(r'Boot([0-9a-fA-F]{4})\*? rEFInd', efibootmgr_output):
                refind_boot_entry = matches[0]

            # If there's already an entry, replace it
            if refind_boot_entry:
                boot_order = re.findall(r'BootOrder: ((?:[0-9a-fA-F]{4},?)*)', efibootmgr_output)[0]

                efibootmgr_output = subprocess.check_output([
                    efibootmgr,
                    '-b', refind_boot_entry,
                    '-B',
                ], stderr=subprocess.STDOUT, universal_newlines=True)

                efibootmgr_output = subprocess.check_output([
                    efibootmgr,
                    '-c',
                    '-b', refind_boot_entry,
                    '-d', efi_disk,
                    '-p', efi_partition.removeprefix(efi_disk).removeprefix('p'),
                    '-l', f'\\efi\\refind\\{boot_file}',
                    '-L', 'rEFInd',
                    '-o', boot_order,
                ], stderr=subprocess.STDOUT, universal_newlines=True)
            else:
                efibootmgr_output = subprocess.check_output([
                    efibootmgr,
                    '-c',
                    '-d', efi_disk,
                    '-p', efi_partition.removeprefix(efi_disk).removeprefix('p'),
                    '-l', f'\\efi\\refind\\{boot_file}',
                    '-L', 'rEFInd',
                ], stderr=subprocess.STDOUT, universal_newlines=True)

    print("removing unused boot files...")
    for path in paths:
        if not paths[path]:
            os.remove(path)


def main() -> None:
    try:
        install_bootloader()
    finally:
        # Since fat32 provides little recovery facilities after a crash,
        # it can leave the system in an unbootable state, when a crash/outage
        # happens shortly after an update. To decrease the likelihood of this
        # event sync the efi filesystem after each update.
        rc = libc.syncfs(os.open(f"{config('efiMountPoint')}", os.O_RDONLY))
        if rc != 0:
            print(f"could not sync {config('efiMountPoint')}: {os.strerror(rc)}", file=sys.stderr)

if __name__ == '__main__':
    main()
