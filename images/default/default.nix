# Moon MCHN's default machine image
{
  pkgs,
  guest,
  pin,
  image,
  # Packages stacked on top of the default set, for an image built from this one.
  extraPackages ? [ ],
  # The image's `org.opencontainers.image.description` label; an image built from this one
  # names itself.
  description ? "Moon MCHN's default machine",
}:
let
  # The image's copy of the CA bundle `cacert` ships, pointed at by the SSL_CERT_FILE family
  # so Nix, openssl, curl and git all verify TLS over HTTPS.
  caBundle = "/etc/ssl/certs/ca-bundle.crt";

  # `nix profile add` links its packages here: their programs under `bin`, and their pkg-config
  # files under `lib/pkgconfig` or `share/pkgconfig`, whichever the package uses.
  userProfile = "${guest.home}/.nix-profile";

  # Nix's default profile, where the image links the packages it ships in the store.
  defaultProfile = "/nix/var/nix/profiles/default";

  # Where `pip --user`, `uv` and native installers put the programs they install.
  localBin = "${guest.home}/.local/bin";

  # An interactive login shell's prompt, in bash's escapes: the user, the machine, the directory,
  # and `$`, or `#` for root.
  prompt = "\\u@\\h:\\w\\$ ";

  # With no locale named, the tools Nix builds against glibc read text as bytes and cut a UTF-8
  # character in half. This is the one UTF-8 locale the image holds.
  locale = "C.UTF-8";

  # The guest contract's shared temporary directory.
  temporaryDirectory = "/tmp";

  # A time zone every program knows with no zone file, since the image ships none.
  timeZone = "UTC";

  # The image's config gives every process `/bin` alone for `PATH`, root's included, so no root
  # process resolves a name in a directory the session user holds. `/etc/profile`, which a login
  # shell reads, puts the session user's three directories first for any user but root, so a
  # program that user installs wins by name. `mchn exec` and `mchn shell` both start a login shell.
  #
  # The other search paths name directories of the session user's too, so the config leaves them
  # out, and the profile sets them beside `PATH`, the user's own profile ahead of the default one:
  # - `PKG_CONFIG_PATH`, where the default profile holds openssl's files;
  # - `C_INCLUDE_PATH`, `CPLUS_INCLUDE_PATH` and `LIBRARY_PATH`, for a build that never asks
  #   pkg-config. `LIBRARY_PATH` names the user's profile alone, since the default profile's
  #   `lib` holds no library.
  #
  # `USER` and `LOGNAME` differ per user, so the config cannot hold them, and no login program
  # runs before a session to set them: `id` names the user. The prompt stays unexported, so it
  # reaches the login shell alone.
  loginProfile = pkgs.writeText "profile" ''
    USER=$(/bin/id -un)
    LOGNAME=$USER
    export USER LOGNAME
    if [ "$(/bin/id -u)" -ne 0 ]; then
      PATH=${localBin}:${userProfile}/bin:${defaultProfile}/bin:/bin
      PKG_CONFIG_PATH=${userProfile}/lib/pkgconfig:${userProfile}/share/pkgconfig:${defaultProfile}/lib/pkgconfig
      C_INCLUDE_PATH=${userProfile}/include:${defaultProfile}/include
      CPLUS_INCLUDE_PATH=$C_INCLUDE_PATH
      LIBRARY_PATH=${userProfile}/lib
      export PATH PKG_CONFIG_PATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
    fi
    case $- in
      *i*) PS1='${prompt}' ;;
    esac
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

  # Where root's terminfo database lives, the one directory the shell's ncurses reads.
  terminfo = "/usr/share/terminfo";

  # The terminals copied into `terminfo` from nixpkgs' own database: what a terminal emulator,
  # tmux or screen names in TERM, the Linux console's, and dumb for anything else.
  terminals = [
    "d/dumb"
    "l/linux"
    "s/screen"
    "s/screen-256color"
    "t/tmux"
    "t/tmux-256color"
    "v/vt100"
    "v/vt220"
    "x/xterm"
    "x/xterm-256color"
  ];

  # ncurses for the shell's line editing, as a static library whose built-in list of terminal
  # descriptions is `terminfo` alone. Built as nixpkgs builds it, it reads them from its own
  # store path, which the session user could create; built static, from four system
  # directories, three of them absent from the image, where whoever creates one places the
  # descriptions.
  #
  # ncurses also looks in TERMINFO, TERMINFO_DIRS and ~/.terminfo, before that list. For root
  # it does not: `--disable-root-environ` turns those lookups off in a process whose real or
  # effective uid is 0, so a root shell that inherits one pointing at the session user's files
  # still reads root's `terminfo`, and parses no description that user wrote (CVE-2023-29491
  # attacked ncurses with a crafted one). configure honours the flag only on a build machine
  # its "conventional multiuser system" check passes, which reads that machine's
  # `/etc/passwd`; `cf_cv_multiuser=yes` gives the answer, whatever the builder. The session
  # user keeps the three lookups: they read only files of that user's own, for that user's
  # shell, and are how it adds a terminal `terminfo` lacks. Redteam probe I07 holds both.
  ncurses =
    (pkgs.pkgsMusl.ncurses.override {
      enableStatic = true;
      withCxx = false;
    }).overrideAttrs
      (old: {
        configureFlags =
          builtins.filter (flag: !(pkgs.lib.hasPrefix "--with-terminfo-dirs=" flag)) old.configureFlags
          ++ [
            "--with-terminfo-dirs=${terminfo}"
            "--with-default-terminfo-dir=${terminfo}"
            "--disable-root-environ"
            "cf_cv_multiuser=yes"
          ];
        # The default directory is also where `make install` compiles the database to, which the
        # build sandbox has no `/usr` for. The database goes to the package's own output; the
        # library still reads `terminfo`, and the image copies its entries from nixpkgs' ncurses.
        installFlags = (old.installFlags or [ ]) ++ [ "ticdir=${placeholder "out"}/share/terminfo" ];
      });

  # bash as `/bin/sh`. The daemon ends a machine's sessions with `kill -s HUP -1`, which bash's
  # builtin takes and dash's refuses. Its line editing is the readline bash carries in its own
  # source, linked with the ncurses above. The two store paths nixpkgs compiles into bash go
  # back to bash's own defaults, outside the store: its debugger's start file, and the
  # directories it searches for loadable builtins, which a static program cannot load.
  bash = staticPie (
    # Built from the package nixpkgs builds without line editing: it takes the bison of musl's
    # bootstrap, which the binary cache holds, where the interactive package takes one the cache
    # lacks, and whose test suite fails on a loaded builder.
    pkgs.pkgsMusl.bashNonInteractive.overrideAttrs (old: {
      configureFlags = builtins.filter (flag: flag != "--disable-readline") old.configureFlags ++ [
        "--with-curses"
        "DEBUGGER_START_FILE=/usr/local/share/bashdb/bashdb-main.inc"
      ];
      buildInputs = [ ncurses ];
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

  # The packages the session user runs from the store it owns: the tools scripts and installers
  # assume, then Nix, openssl, pkg-config, and whatever an image built from this one stacks on
  # top. Root's `PATH` names none of them.
  profile = pkgs.buildEnv {
    name = "moonmchn-default-profile";
    paths = [
      pkgs.bzip2
      pkgs.curl
      pkgs.diffutils
      pkgs.findutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gnutar
      pkgs.gzip
      pkgs.less
      pkgs.which
      pkgs.xz

      pkgs.nix
      pkgs.openssl
      pkgs.openssl.dev
      pkgs.pkg-config
    ]
    ++ extraPackages;
    # `/include` and `/lib` bring the openssl.dev headers and its pkg-config files into the
    # profile. pkg-config finds those files, and the ones of a library the session user
    # installs, through the `PKG_CONFIG_PATH` of `/etc/profile`, so a guest can build against
    # openssl with nothing to install first.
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

  # The system is root's: coreutils, bash as `sh` and its terminfo, `/usr/bin/env` for
  # `#!/usr/bin/env` scripts, the login profile, Nix's configuration and the CA bundle are
  # copied in as files of its own. A link into the store would hand them to the session user,
  # since whoever owns a directory replaces what it holds.
  #
  # The store and its database belong to the contract user, as a single-user install's do, so
  # its Nix can add packages without root.
  fakeRootCommands = guest.fakeRootCommands + ''
    mkdir -p ./bin ./usr/bin ./etc/nix
    cp -a ${coreutils}/bin/. ./bin
    cp ${bash}/bin/bash ./bin/bash
    mkdir -p .${terminfo}
    for terminal in ${toString terminals}; do
      install -D -m 644 ${pkgs.ncurses}/share/terminfo/$terminal .${terminfo}/$terminal
    done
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
    # Every process gets these, root's and pid 1 included, so each value names a file of root's
    # or none.
    Env = [
      "PATH=/bin"
      "LANG=${locale}"
      "SHELL=${guest.shell}"
      "TMPDIR=${temporaryDirectory}"
      "TZ=${timeZone}"
      "SSL_CERT_FILE=${caBundle}"
      "NIX_SSL_CERT_FILE=${caBundle}"
      "GIT_SSL_CAINFO=${caBundle}"
    ];
    Labels = {
      "org.opencontainers.image.source" = "https://github.com/galaxyloop-labs/moonmchn";
      "org.opencontainers.image.licenses" = "Apache-2.0";
      "org.opencontainers.image.description" = description;
    };
  };
}
