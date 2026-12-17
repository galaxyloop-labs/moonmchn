# Moon MCHN's default machine image
{
  pkgs,
  guest,
  pin,
  image,
  # Packages stacked on top of the default set, for an image built from this one.
  extraPackages ? [ ],
}:
let
  # The image's copy of the CA bundle `cacert` ships, pointed at by the SSL_CERT_FILE family
  # so Nix, openssl and git all verify TLS over HTTPS.
  caBundle = "/etc/ssl/certs/ca-bundle.crt";

  # `nix profile add` links its packages here, so they reach `PATH`.
  profileBin = "${guest.home}/.nix-profile/bin";

  # Nix's default profile, where the image links the packages it ships in the store.
  defaultProfile = "/nix/var/nix/profiles/default";

  # `PATH` is set in two places. The image's config gives every process one value, root's
  # included, and it is all `mchn exec` gets, since it starts no shell: `/bin` comes first
  # there, so a name `/bin` holds resolves to root's file whoever asks, and the session user's
  # two directories follow. `/etc/profile` is read by a login shell, which `mchn shell` opens:
  # for any user but root it puts those two directories first, so a package that user installs
  # wins by name where a person types.
  loginProfile = pkgs.writeText "profile" ''
    if [ "$(/bin/id -u)" -ne 0 ]; then
      PATH=${profileBin}:${defaultProfile}/bin:/bin
      export PATH
    fi
  '';

  # The binary cache one-off installs substitute from, and its public key.
  cache = "https://cache.nixos.org";
  cacheKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";

  # Root's programs are linked statically, so each is one file that loads nothing from the
  # store, and as a static PIE (position-independent executable), so the kernel loads it at a
  # different address in each process. The musl toolchain compiles position-independent code
  # already, so `-static-pie` at the link is all it takes.
  staticPie =
    package:
    package.overrideAttrs (old: {
      env = (old.env or { }) // {
        NIX_CFLAGS_LINK = "-static-pie";
      };
    });

  # GNU coreutils as one program, `/bin/coreutils`, with a link per command. Left out:
  # - ACL and extended-attribute support: libattr names its configuration file in the store,
  #   where the session user could create it;
  # - GMP, which this package set builds as a shared library alone; coreutils then uses its
  #   own big-number code;
  # - `stdbuf`, which works by preloading a shared library.
  coreutils = staticPie (
    (pkgs.pkgsMusl.coreutils.override {
      aclSupport = false;
      attrSupport = false;
      gmpSupport = false;
    }).overrideAttrs
      (old: {
        configureFlags = old.configureFlags ++ [ "--enable-no-install-program=stdbuf" ];
        # The build runs coreutils' own test suite. One test of its library fails in any
        # statically linked build: the library tells a multithreaded program by the dynamic
        # linker's tables, which such a program lacks. 77 is the suite's exit status for a
        # skipped test.
        postPatch = old.postPatch + ''
          echo "int main() { return 77; }" > gnulib-tests/test-thread-optim2.c
        '';
      })
  );

  # bash as `/bin/sh`. The daemon ends a machine's sessions with `kill -s HUP -1`, which bash's
  # builtin takes and dash's refuses. This is the build without line editing: readline reads
  # the terminal database from a store path, which the session user could create. For the
  # same reason the two store paths nixpkgs compiles into bash go back to bash's own
  # defaults, outside the store: its debugger's start file, and the directories it searches
  # for loadable builtins, which a static program cannot load.
  bash = staticPie (
    pkgs.pkgsMusl.bashNonInteractive.overrideAttrs (old: {
      configureFlags = old.configureFlags ++ [
        "DEBUGGER_START_FILE=/usr/local/share/bashdb/bashdb-main.inc"
      ];
      env = old.env // {
        NIX_CFLAGS_COMPILE = old.env.NIX_CFLAGS_COMPILE + " -UDEFAULT_LOADABLE_BUILTINS_PATH";
      };
    })
  );

  nixConf = pkgs.writeText "nix.conf" ''
    experimental-features = nix-command flakes
    # Single-user Nix: the store belongs to ${guest.user}, and no build users exist.
    build-users-group =
    substituters = ${cache}
    trusted-public-keys = ${cacheKey}
    # /etc/nix/registry.json pins nixpkgs; the global registry would need a download.
    flake-registry =
  '';

  # `nixpkgs#<package>` resolves to this image's own revision, so a one-off install reuses what
  # the image holds, and two machines from the same image get the same package.
  registry = pkgs.writeText "registry.json" (
    builtins.toJSON {
      version = 2;
      flakes = [
        {
          from = {
            type = "indirect";
            id = "nixpkgs";
          };
          to = {
            type = "github";
            owner = "NixOS";
            repo = "nixpkgs";
            inherit (pin) rev narHash;
          };
        }
      ];
    }
  );

  # The packages the session user runs from the store it owns: Nix, openssl, and whatever an
  # image built from this one stacks on top.
  profile = pkgs.buildEnv {
    name = "moonmchn-default-profile";
    paths = [
      pkgs.nix
      pkgs.openssl
      pkgs.openssl.dev
    ]
    ++ extraPackages;
    # `/include` and `/lib` bring the openssl.dev headers and its pkg-config files
    # (found through PKG_CONFIG_PATH below) into the profile, so a guest can build
    # against openssl.
    pathsToLink = [
      "/bin"
      "/include"
      "/lib"
    ];
    # `contents` links this environment from the image's root, so it is rooted at the
    # profile's own path, under the session user's `/nix`.
    extraPrefix = defaultProfile;
  };

  # The store paths the image holds: everything `profile` refers to, `profile` included.
  closure = pkgs.closureInfo { rootPaths = [ profile ]; };
in
pkgs.dockerTools.buildLayeredImage {
  name = image.repository;
  inherit (image) tag;

  contents = [ profile ];

  # smolvm unpacks a registry image one layer at a time and skips every entry whose path starts
  # with `/`, which is how `buildLayeredImage` names the files of its store layers. So the image
  # has none: `fakeRootCommands` copies the store into the last layer, whose files are named from
  # `./`. The smoke test's "every layer names its files relatively" holds it.
  includeStorePaths = false;
  includeNixDB = true;

  # The system is root's: coreutils, bash as `sh`, `/usr/bin/env` for `#!/usr/bin/env` scripts,
  # the login profile, Nix's configuration and the CA bundle are copied in as files of its own.
  # A link into the store would hand them to the session user, since whoever owns a directory
  # replaces what it holds.
  #
  # The store and its database belong to the contract user, as a single-user install's do, so
  # its Nix can add packages without root.
  fakeRootCommands = guest.fakeRootCommands + ''
    mkdir -p ./bin ./usr/bin ./etc/nix
    cp -a ${coreutils}/bin/. ./bin
    cp ${bash}/bin/bash ./bin/bash
    ln -s bash ./bin/sh
    ln -s /bin/env ./usr/bin/env
    cp ${loginProfile} ./etc/profile
    cp ${nixConf} ./etc/nix/nix.conf
    cp ${registry} ./etc/nix/registry.json
    cp -r ${pkgs.cacert}/etc/ssl ./etc/ssl

    mkdir -p ./nix/store
    xargs cp -a -t ./nix/store < ${closure}/store-paths
    chown -R -h ${toString guest.uid}:${toString guest.gid} ./nix
  '';

  config = {
    User = guest.user;
    WorkingDir = guest.workingDir;
    Env = [
      "PATH=/bin:${profileBin}:${defaultProfile}/bin"
      "PKG_CONFIG_PATH=${defaultProfile}/lib/pkgconfig"
      "SSL_CERT_FILE=${caBundle}"
      "NIX_SSL_CERT_FILE=${caBundle}"
      "GIT_SSL_CAINFO=${caBundle}"
    ];
    Labels = {
      "org.opencontainers.image.source" = "https://github.com/galaxyloop-labs/moonmchn";
      "org.opencontainers.image.licenses" = "Apache-2.0";
      "org.opencontainers.image.description" = "Moon MCHN's default machine";
    };
  };
}
