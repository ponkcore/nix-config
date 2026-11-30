# Aggregated overlay list — consumed by lib/mkHost.nix.
#
# Universal overlays only — pulled by every host. Host-specific
# packages (e.g. the Lecoo EC daemon) live next to their host
# composition under hosts/<name>/pkgs/ and are wired in by the
# host's default.nix via a nixpkgs.overlays entry.
#
# Adding a new universal package: drop pkgs/<name>/default.nix, add a
# line to the local-packages overlay below.
{inputs}: [
  # Cross-channel pulls — packages whose nixpkgs 26.05 version
  # is regressed or behind upstream. Each entry is a single-package
  # overlay; the rest of the system stays on the 26.05 channel.
  #
  # thunderbird 150 on Linux drops an empty `~/thunderbird/` directory
  # at every cold start. This is upstream Bug 2007074 (REOPENED at
  # time of writing): a regression from XDG basedir support landing
  # (Bug 259356) where nsXREDirProvider::GetLegacyOrXDGHomePath calls
  # EnsureDirectoryExists($HOME/thunderbird, 0700) in the XDG branch.
  # Firefox is unaffected because it builds with gAppData->profile=NULL;
  # Thunderbird sets MOZ_APP_PROFILE="thunderbird" on Linux and so
  # hits the offending branch every cold start.
  #
  # The full upstream patch by mkmelin is in r=review on Phabricator
  # (Bug 2007074 attachment 9588863, 2026-05-22) but has not landed
  # in 150.0.x. The runtime opt-out MOZ_LEGACY_HOME=1 is also read by
  # IsForceLegacyHome() and short-circuits the offending branch
  # before EnsureDirectoryExists runs — profile resolution stays at
  # ~/.thunderbird/<profile>/ exactly as today, and DBus IPC / mailto
  # handlers / OAuth / extension installs are unaffected because they
  # are not HOME-derived.
  #
  # Drop this overlay once Thunderbird 151 (with mkmelin's patch
  # landed) reaches nixpkgs 26.05.
  (_final: prev: {
    thunderbird = prev.thunderbird.overrideAttrs (old: {
      buildCommand =
        (old.buildCommand or "")
        + ''
          wrapProgram "$out/bin/thunderbird" \
            --set-default MOZ_LEGACY_HOME 1
        '';
    });
  })

  # 26.05 migration: the Qt ABI overlay chain and gruvbox-kvantum
  # packaging hacks were removed — 26.05 ships qtbase 6.11.1 and
  # gruvbox-kvantum natively. No more ABI mismatch between Qt apps
  # and system Qt packages.

  # AyuGram Desktop 7.x (rich messages, WebAuthn/passkey, thanos
  # collapse gaps) is not in nixpkgs 26.05 yet (still 6.7.8 there;
  # unstable ships 7.2.9 as of the 2026-11-21 pin). Pull only this
  # package from unstable so the rest of the system stays on the
  # stable channel.
  # Drop this overlay once ayugram-desktop >= 7 reaches nixpkgs 26.05.
  (_final: prev: {
    ayugram-desktop = let
      unstable = import inputs.nixpkgs-unstable {
        system = prev.stdenv.system;
        config = prev.config;
      };
      ayugram = unstable.ayugram-desktop;
    in
      unstable.telegram-desktop.override {
        pname = "ayugram-desktop";
        # AyuGram embeds a minimal static ICU. Hide its symbols so the
        # dynamically loaded WebKit uses its own complete ICU data instead.
        unwrapped = ayugram.unwrapped.overrideAttrs (old: {
          postPatch =
            (old.postPatch or "")
            + ''
              substituteInPlace Telegram/lib_icu/CMakeLists.txt \
                --replace-fail 'add_library(icu_regex_minimal STATIC)' \
                  'add_library(icu_regex_minimal STATIC)
              set_target_properties(icu_regex_minimal PROPERTIES C_VISIBILITY_PRESET hidden CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)'
            '';
        });
      };
  })

  # bun2nix overlay — required by pkgs/letta-code for fetchBunDeps
  # and the bun2nix build hook. Sourced from the letta-code flake's
  # transitive bun2nix input so the version stays in sync.
  inputs.letta-code.inputs.bun2nix.overlays.default

  # Local package derivations.
  (final: _prev: {
    cloakbrowser = final.callPackage ./cloakbrowser {};
    antigravity-cli = final.callPackage ./antigravity-cli {};
    oh-my-pi = final.callPackage ./oh-my-pi {};
    oh-my-openagent = final.callPackage ./oh-my-openagent {};

    letta-code = final.callPackage ./letta-code {inherit inputs;};
    mcp-bridge = final.callPackage ./mcp-bridge {};
    context7-mcp = final.callPackage ./context7-mcp {};
    fetch-py = final.callPackage ./fetch-py {};
  })

  # NUR — Nix User Repository (community packages, e.g. Firefox extensions).
  (_final: prev: {
    nur = import inputs.nur {
      nurpkgs = prev;
      pkgs = prev;
    };
  })
]
