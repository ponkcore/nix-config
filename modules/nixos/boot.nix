# boot.nix — bootloader, kernel boot output, Plymouth splash, initrd policy.
#
# Universal: any x86_64 system with EFI runs this as-is. Hardware-specific
# kernel parameters (amd_pstate, iommu, NVMe quirks, the 8250 disable, etc.)
# live in modules/hardware/ and are opted in per host.
{
  config,
  lib,
  pkgs,
  ...
}: let
  # rEFInd-minimal theme (evanpurkhiser/rEFInd-minimal), pinned rev.
  refind-minimal-theme = pkgs.fetchFromGitHub {
    owner = "evanpurkhiser";
    repo = "rEFInd-minimal";
    rev = "56a06a4bd9ed76c05523a22017056dbecca4145d";
    hash = "sha256-ALDa8bhgiHyIRmyGh8/1P56TvEG/gqC0qOqAWbtURyg=";
  };

  # Flatten a directory tree into boot.loader.refind.additionalFiles
  # entries: { "<prefix><relpath>" = <store file>; }
  # README/LICENSE are skipped (documentation, not ESP payload).
  flatten-esp-files = prefix: dir: let
    walk = dir: rel:
      lib.concatLists (
        lib.mapAttrsToList (
          name: type:
            if type == "directory"
            then walk (dir + "/${name}") "${rel}${name}/"
            else
              lib.optional (name != "README.md" && name != "LICENSE") {
                name = "${prefix}${rel}${name}";
                value = dir + "/${name}";
              }
        ) (builtins.readDir dir)
      );
  in
    builtins.listToAttrs (walk dir "");

  # Theme tree → <ESP>/efi/refind/themes/rEFInd-minimal/ — the location
  # both theme.conf and the `include` line resolve against.
  refind-theme-files = flatten-esp-files "themes/rEFInd-minimal/" refind-minimal-theme;

  # rEFInd's own stock icon set → <ESP>/efi/refind/icons/ (DEFAULT_ICONS_DIR).
  # The NixOS module copies ONLY the binary to the ESP; egFindIcon's fallback
  # dir then does not exist, so every icon the theme lacks (scroll arrows,
  # mouse, vol badges, ...) rendered as a DummyImage placeholder. Kept even
  # though the tools row is now limited explicitly: arrows/badges still
  # come from here.
  refind-fallback-icons = flatten-esp-files "icons/" "${config.boot.loader.refind.package}/share/refind/icons";
in {
  # Bootloader — rEFInd with the rEFInd-minimal theme (replaced systemd-boot
  # 2026-11-30): a menu at every boot, newest NixOS generation as the timeout
  # default, Windows Boot Manager auto-detected from the Windows ESP.
  # NOTE: /dev/nvmeXnY order is NOT stable across boots on this machine
  # (it flipped after the first dual-boot reboot) — refer to ESPs by
  # partuuid. maxGenerations caps the menu so old generations don't pile
  # up; nix.gc.options separately deletes the underlying store paths.
  boot.loader = {
    # nixpkgs 26.05 defaults grub.enable to true (!boot.isContainer), and the
    # refind module — unlike systemd-boot/limine — does not mkDefault it off.
    # Without this the grub devices assertion fails at eval.
    grub.enable = false;
    efi.canTouchEfiVariables = true;
    # Menu countdown in seconds; the highlighted entry boots afterwards.
    timeout = 10;
    refind = {
      enable = true;
      maxGenerations = 7;
      extraConfig = ''
        # Manual stanzas + internal-disk scanning. "internal" is what finds
        # \EFI\Microsoft\Boot\bootmgfw.efi on the Windows ESP; "manual"
        # keeps the generated NixOS stanzas. No "firmware"/"external"
        # tokens → no NVRAM "Reboot to ..." duplicates, no removable-media scan.
        scanfor internal,manual
        # rEFInd walks every first-level \EFI\* subdir for *.efi/*.EFI
        # (ScanLoaderDir), which resurrects the old systemd-boot files
        # kept on this ESP as the F12 fallback: EFI/nixos/*-bzImage.EFI
        # (a NixOS-iconed kernel tile) and EFI/systemd/systemd-bootx64.efi
        # (an unknown-icon tile). Hide both dirs; the fallback stays
        # bootable via the firmware "UEFI OS"/"Linux Boot Manager" entries.
        # (The Windows ESP contributes only bootmgfw: its aux .efi files
        # sit at EFI\Microsoft\Boot depth, below the one-level walk.)
        dont_scan_dirs EFI/nixos,EFI/systemd
        # Both ESPs carry a fallback EFI\BOOT\bootx64.efi (systemd-boot's and
        # Windows'); without this rEFInd shows a "Fallback boot loader" tile
        # per disk. The real boot paths (efi/refind/*, bootmgfw) are unaffected.
        dont_scan_files bootx64.efi
        # rEFInd auto-DOUBLES every icon size on screens >=1921px wide
        # (screen.c "Doubling icon sizes for HiDPI display") unless an
        # explicit size was already set (HaveResized). This theme is a
        # 48/128px-era set, so the doubling rendered every glyph at x2
        # upscale — soft, style-broken icons across the whole menu.
        # Pin the theme's native sizes; scaling disappears entirely.
        big_icon_size 128
        small_icon_size 48
        # The upstream showtools handler is buggy (0.14.2): it fails to
        # zero the 12-slot default set, so the listed tokens only
        # OVERWRITE the head and the default tail survives — refind.log
        # showed duplicate "Shut Down Computer"/"Reboot Computer" adds
        # plus About and Reboot-into-firmware. Workaround: enumerate all
        # 12 slots. memtest maps to a tool whose files are absent on this
        # ESP, so those cases scan and add nothing. Net effect: exactly
        # [shutdown, reboot] in the tools row.
        showtools shutdown,reboot,memtest,memtest,memtest,memtest,memtest,memtest,memtest,memtest,memtest,memtest
        # Silent launches: rEFInd's StartLoader/StartEFIImage print
        # "Starting <kernel>\nUsing load options '<cmdline>'" in TEXT mode
        # (launch_efi.c: Verbose = !UseGraphicsMode). use_graphics_for makes
        # Linux entries launch in graphics mode — the screen stays on the
        # themed background, no text dump between menu pick and Plymouth.
        # Default is osx-only, which is why NixOS boots were noisy.
        # Windows is deliberately NOT in the list: with a graphics handoff
        # bootmgfw inherits rEFInd's framebuffer and falls back to its
        # basic-display spinner (tiny black box on a white background —
        # user-rejected look). In text mode Windows Boot Manager brings up
        # its own native video mode and full splash; the two "Starting"
        # lines flash for a fraction of a second before that.
        use_graphics_for osx,linux
        include themes/rEFInd-minimal/theme.conf
      '';
      additionalFiles =
        refind-theme-files
        // refind-fallback-icons
        // {
          # The theme lacks os_win8.png — rEFInd's icon hint for bootmgfw.efi
          # is "win8" (scan.c SetLoaderDefaults), so the auto-detected Windows
          # tile would fall back to os_unknown. Alias os_win.png under it.
          "themes/rEFInd-minimal/icons/os_win8.png" = "${refind-minimal-theme}/icons/os_win.png";
        };
    };
  };

  # Vendored+patched rEFInd installer (refind-install.py in this directory).
  # The stock nixpkgs script mis-handles specialisations (loader-less parent
  # stanzas → a bogus nemo.efi loader, off-by-N default_selection) and emits
  # no icons; the full patch list is documented in the vendored file header.
  # boot.loader.refind.* options are consumed exactly as the upstream module
  # consumes them — only the script differs.
  system.build.installBootLoader = let
    cfg = config.boot.loader.refind;
    efi = config.boot.loader.efi;
    refindInstallConfig = pkgs.writeText "refind-install.json" (
      builtins.toJSON {
        nixPath = config.nix.package;
        efiBootMgrPath = pkgs.efibootmgr;
        refindPath = cfg.package;
        efiMountPoint = efi.efiSysMountPoint;
        fileSystems = config.fileSystems;
        luksDevices = config.boot.initrd.luks.devices;
        canTouchEfiVariables = efi.canTouchEfiVariables;
        efiRemovable = cfg.efiInstallAsRemovable;
        maxGenerations =
          if cfg.maxGenerations == null
          then 0
          else cfg.maxGenerations;
        hostArchitecture = pkgs.stdenv.hostPlatform.parsed.cpu;
        timeout =
          if config.boot.loader.timeout != null
          then config.boot.loader.timeout
          else 10;
        extraConfig = cfg.extraConfig;
        additionalFiles = cfg.additionalFiles;
      }
    );
  in
    lib.mkForce (pkgs.replaceVarsWith {
      src = ./refind-install.py;
      isExecutable = true;
      replacements = {
        python3 = pkgs.python3.withPackages (python-packages: [python-packages.psutil]);
        configPath = refindInstallConfig;
      };
    });

  # Quiet boot — shave every visible message between firmware and Plymouth.
  # consoleLogLevel = 3 allows KERN_ERR on the console (hardware errors,
  # NVMe failures, GPU hangs) while keeping boot visually silent with
  # Plymouth + quiet. loglevel=0 suppressed all diagnostics — loglevel=3
  # is the community-standard compromise for production laptops.
  # Source: research 2026-06-29-nixos-laptop-comparative-audit §W-10
  boot.consoleLogLevel = 3;
  boot.initrd.verbose = false;
  boot.initrd.systemd.enable = true;

  # Universal quiet-boot kernel parameters — apply on any hardware.
  # Hardware-specific params (amd_pstate, NVMe ACPI quirks, etc.) live in
  # modules/hardware/ profiles. Pinned at the front of /proc/cmdline so
  # the universal "shape the boot output" intent is read first when
  # debugging cmdline regressions.
  boot.kernelParams = lib.mkBefore [
    "quiet"
    "udev.log_level=3"
    "rd.systemd.show_status=false"
    "rd.udev.log_level=3"
    "systemd.show_status=false"
    "plymouth.ignore-serial-consoles"
    "vt.global_cursor_default=0"
    # fbcon=defer is intentionally NOT set — the kernel already has
    # CONFIG_FRAMEBUFFER_CONSOLE_DEFERRED_TAKEOVER=y, which prevents
    # fbcon from binding until the first console write. With quiet +
    # loglevel=0 no writes occur during boot, so fbcon stays dormant
    # the entire time. Previously `fbcon=nodefer` was set here, which
    # DISABLED deferred takeover and caused fbcon to bind immediately
    # on every framebuffer registration (UEFI GOP at ~0.9s, amdgpudrmfb
    # at ~3.6s) — visible as console text flashing before/around
    # Plymouth and during the greeter→Hyprland handoff.
    "logo.nologo"
    # Notably absent: `plymouth.use-simpledrm` (was set previously
    # to anchor the splash to the firmware framebuffer; root-cause
    # research showed simpledrm is the *cause* of the upper-left
    # corner sub-native render, not the cure — UEFI GOP exposes a
    # ~1024x768 cloned framebuffer to both panels). Removing it
    # makes Plymouth wait up to DeviceTimeout=8s for amdgpu, which
    # by then has done EDID negotiation and produced a clean
    # native-resolution head per connector.
    #
    # No `video=HDMI-A-1:d` connector gating: this host is used as a
    # single-panel laptop (eDP-1 only). With no external connector
    # live at boot, Plymouth enumerates a single head on eDP-1
    # naturally. The HDMI connector is left fully hot-pluggable — if
    # an external monitor is ever plugged in, it works through the
    # generic `, preferred, auto, 1` fallback in session.nix with no
    # rearm dance. The only cosmetic cost of dropping the gate is
    # that booting *with* a monitor already attached would mirror the
    # splash across both panels; acceptable since boot-time docking
    # is not a workflow here.
  ];

  # Plymouth splash — abstract_ring theme from the adi1090x collection,
  # patched for multi-head: the stock script centers the spinner on
  # display[0] (Window.GetWidth(0)), which is whatever head the DRM
  # scan happened to list first — with an external monitor attached the
  # animation drifted to the corner. Plymouth's script renderer keeps
  # ONE virtual canvas sized max(all displays) with every display
  # centered on it, so the index-less Window.GetWidth()/GetHeight()/
  # GetX()/GetY() (the upstream themes' own pattern) centers a sprite
  # in EVERY display simultaneously. The override patches exactly that.
  boot.plymouth = {
    enable = true;
    theme = "abstract_ring";
    themePackages = [
      # Multi-head centering patch on top of the single-theme override.
      # (let-bound to keep the list element a plain package — a chained
      # .override/.overrideAttrs expression in list position parses as a
      # lambda and fails the package type check.)
      #
      # Patch goes through installPhase, NOT postInstall: the package
      # overrides installPhase itself, and a custom installPhase never
      # runs the postInstall hook — an overrideAttrs postInstall on this
      # package is silently dead code (verified on an isolated build).
      (let
        base = pkgs.adi1090x-plymouth-themes.override {selected_themes = ["abstract_ring"];};
      in
        base.overrideAttrs (previousAttrs: {
          installPhase =
            previousAttrs.installPhase
            + ''
                        # The stock script centers on display[0] (Window.GetWidth(0)):
                        # whatever head the DRM scan listed first — with an external
                        # monitor attached the spinner drifted into a corner. The
                        # script renderer keeps ONE virtual canvas (max of all
                        # displays) with every display centered on it, so the
                        # index-less Window.GetWidth()/GetHeight() centers the
                        # spinner in EVERY display simultaneously (upstream themes'
                        # own pattern).
                        script="$out/share/plymouth/themes/abstract_ring/abstract_ring.script"
                        substituteInPlace "$script" \
                          --replace-fail 'Window.GetWidth(0) / 2' 'Window.GetWidth() / 2' \
                          --replace-fail 'Window.GetHeight(0) / 2' 'Window.GetHeight() / 2'
                        # Displays are hot-added during early boot (DRM brings heads
                        # up one by one, order varies). The stock script positions the
                        # sprite ONCE at startup, so a display added later resizes the
                        # virtual canvas and leaves the sprite stuck off-center (the
                        # corner-drift at boot, while shutdown — all heads already
                        # known — looked fine). Re-anchor the sprite in the refresh
                        # callback, which runs every frame against CURRENT canvas
                        # coordinates.
                        substituteInPlace "$script" \
                          --replace-fail 'flyingman_sprite.SetImage(flyingman_image[Math.Int(progress / 2) % 41]);' 'flyingman_sprite.SetImage(flyingman_image[Math.Int(progress / 2) % 41]);
              flyingman_sprite.SetX(Window.GetX() + (Window.GetWidth() / 2 - flyingman_image[0].GetWidth() / 2));
              flyingman_sprite.SetY(Window.GetY() + (Window.GetHeight() / 2 - flyingman_image[0].GetHeight() / 2));'
            '';
        }))
    ];
  };

  # ── Silent VT (removed on kernel 6.18) ──────────────────────────────
  # The silent-vt and silent-vt-keep services that unbound vtcon1
  # (the framebuffer console) were removed after the kernel 6.18
  # upgrade. With CONFIG_FRAMEBUFFER_CONSOLE_DEFERRED_TAKEOVER=y +
  # quiet + loglevel=0, the kernel never creates vtcon1 at all —
  # fbcon stays dormant for the entire boot. Both services were
  # skipped every boot (ConditionPathExists unmet) and were dead
  # code. Research: 2026-06-26-silent-boot-greeter-alternatives.

  # Suppress console output during shutdown. systemd-shutdown's internal
  # bump_sysctl_printk_log_level overrides boot.consoleLogLevel, so we
  # zero printk one-shot right before shutdown.target activates. Covers
  # the panic-grade path too, since panics ignore console_loglevel via
  # emergency_write.
  systemd.services.shutdown-silence = {
    description = "Silence Console Before Shutdown";
    before = ["shutdown.target"];
    requiredBy = ["shutdown.target"];
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = "/proc/sys/kernel/printk";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.bash}/bin/bash -c 'echo 0 0 0 0 > /proc/sys/kernel/printk'";
      StandardOutput = "null";
      StandardError = "null";
    };
  };

  # Disable services that polled or waited unnecessarily on shutdown.
  systemd.services.systemd-udev-settle.enable = false;
  systemd.services.NetworkManager-wait-online.enable = false;
}
