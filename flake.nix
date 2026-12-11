{
  description = "forge: a self-hosted platform for supervised autonomous coding";

  inputs = {
    # Pinned to a revision so evaluation never needs the GitHub API.
    nixpkgs.url = "github:NixOS/nixpkgs/e713fda5ec9fad59317d86214b1ee646a11896ea";
  };

  outputs = { self, nixpkgs }:
    let
      perSystem = pkgs:
        let
          lib = pkgs.lib;
          # Erlang/OTP 28 package set with Elixir 1.18 as its default Elixir, so
          # mixRelease, fetchMixDeps and the devshell all agree on one toolchain.
          beam = pkgs.beam28Packages.overrideScope (final: prev: {
            elixir = prev.elixir_1_18;
          });
          elixir = beam.elixir;

          # One version for the whole repository: the three `mix.exs` read the same file, and so
          # does `nix/worker-image.nix` through the flake. A release is one edit rather than five
          # — the state it was in, with four of the five reachable only by remembering them — and
          # the image tag this produces names one build, since `bin/release` refuses a version the
          # registry already holds.
          version = lib.fileContents ./VERSION;

          esbuildPath = "${pkgs.esbuild}/bin/esbuild";
          tailwindPath = "${pkgs.tailwindcss_4}/bin/tailwindcss";

          # Source for one Mix project plus what it depends on by path: core, for all
          # three. The platform stopped embedding the worker in milestone 3; they meet
          # over a channel now.
          pathDeps = _subdir: [ ./core ];

          # `ForgeCore.Workflow` reads this at compile time: the grammar an agent is handed to
          # write `.forge/workflow.yml` is the design note itself rather than a copy, so the
          # note is a source file of core and of everything that depends on it. Outside the
          # fileset the sandbox has no `docs/` at all and the compile fails on `File.read!` —
          # which `bin/check` cannot catch, because it never builds a release.
          #
          # Listed one by one and not as `./docs`: a whole directory here would put every note
          # in the store and rebuild the release whenever any of them changed, and only the
          # ones actually embedded are inputs.
          embeddedDocs = [ ./docs/design/workflow-grammar-v1.md ];

          # Each `mix.exs` reads `../VERSION`, so it is a build input of every project for the
          # same reason `embeddedDocs` are: outside the fileset the sandbox has no `VERSION` at
          # all and `mix` fails on `File.read!` before it compiles a line. It is in `depsSrc`
          # too, which evaluates `mix.exs` without any of the sources.
          versionFile = ./VERSION;

          projectSrc = subdir: lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions
              ([ (./. + "/${subdir}") versionFile ] ++ pathDeps subdir ++ embeddedDocs);
          };

          # Only the files `mix deps.get` needs, so dependency fetching is not
          # invalidated by every source edit. After any mix.lock change, set the
          # matching hash below to lib.fakeHash and rebuild to learn the new one: a
          # fixed-output derivation with an unchanged hash is reused, never refetched.
          depsSrc = subdir: lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions ([
              (./. + "/${subdir}/mix.exs")
              (./. + "/${subdir}/mix.lock")
              versionFile
            ] ++ map (dep: dep + "/mix.exs") (pathDeps subdir));
          };

          mixDeps = { name, subdir, hash }: beam.fetchMixDeps {
            pname = "${name}-mix-deps";
            inherit version hash;
            src = depsSrc subdir;
            sourceRoot = "source/${subdir}";
          };

          workerDeps = mixDeps {
            name = "forge-worker";
            subdir = "worker";
            hash = "sha256-UeHXs/nE5tz548KmCF0TEXUoPxe9EsSiRsapqIXTfKU=";
          };

          platformDeps = mixDeps {
            name = "forge";
            subdir = "platform";
            hash = "sha256-y6GKKQyJrhQ5UuPnhzaJ7yzGz0i8+EbOLrSQYieqOVY=";
          };

          # Lumis's NIF (`ForgeWeb.Highlight`), which `rustler_precompiled` downloads while Mix
          # compiles the `lumis` dependency — inside `mixRelease`'s sandbox, which has no network.
          # Fetched here instead and handed to it as its cache (`forge`'s `preConfigure`): Lumis's
          # own `guides/deployment.md` § Build with Nix describes the same mechanism inside
          # `fetchMixDeps`, kept apart here so that `platformDeps` stays the same on every system.
          #
          # **The legacy-CPU build**, for x86_64: Lumis chooses at compile time between it and
          # one that needs AVX and FMA, and the machine that compiles says nothing about the one
          # the image runs on. The hash is the one in the package's own
          # `checksum-Elixir.Lumis.Native.exs`, which `rustler_precompiled` checks again before
          # it extracts the archive. One attribute per system a platform is built for; a system
          # with none fails to build `forge` at `lumis`, saying it could not download the NIF.
          lumisNifs = {
            x86_64-linux = pkgs.fetchurl {
              url = "https://github.com/leandrocp/lumis/releases/download/hex-lumis/v0.10.8/liblumis_nif-v0.10.8-nif-2.15-x86_64-unknown-linux-gnu--legacy_cpu.so.tar.gz";
              sha256 = "2d47b287cbe736190c38ee50aa53b42ffcfd01eeb4073ade2b87f09e0bdb8773";
            };
          };
          lumisNif = lumisNifs.${pkgs.stdenv.hostPlatform.system} or null;

          forge-worker = beam.mixRelease {
            pname = "forge-worker";
            inherit version;
            src = projectSrc "worker";
            sourceRoot = "source/worker";
            mixFodDeps = workerDeps;
          };

          # ---- The Windows worker (docs/design/worker-windows.md) -------------------------------
          #
          # **Cross-built on Linux; nothing in this build runs Windows.** The worker's BEAM files are
          # the same on both systems, so the release is `mix release` with the Windows OTP's own ERTS
          # and applications (`worker/mix.exs`, `forge_worker_windows`), plus one native helper, plus
          # the launchers. The Windows OTP is fetched by its hash, and the two version strings below
          # must be those of `beam.erlang`: a nixpkgs bump that moves OTP stops here, saying so,
          # rather than shipping BEAM files built by one OTP on another's runtime.
          windowsOtpVersion = "28.5.0.9";
          windowsErtsVersion = "16.4.0.8";
          otpWindows =
            assert lib.assertMsg (beam.erlang.version == windowsOtpVersion)
              "flake.nix: beam.erlang is ${beam.erlang.version}; set windowsOtpVersion, windowsErtsVersion and the hash of otp_win64_<version>.zip to match (nix store prefetch-file --unpack <url>)";
            pkgs.fetchzip {
              url = "https://github.com/erlang/otp/releases/download/OTP-${windowsOtpVersion}/otp_win64_${windowsOtpVersion}.zip";
              hash = "sha256-wt9FpAoTdi6G+Iv3ztk75IYHZPq148fbrkz9KXaQHlA=";
              # The zip has no top directory: `bin`, `erts-X`, `lib` and `releases` are its top level.
              stripRoot = false;
            };

          # `forge-job.exe`: the helper that closes a job's process tree (`worker/native/forge_job.c`).
          # `bin/check` compiles the same file with the same flags, so a helper that does not build
          # fails the gate and not this.
          forge-job-exe = pkgs.runCommand "forge-job-exe" { nativeBuildInputs = [ pkgs.zig ]; } ''
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
            mkdir -p $out
            zig cc -target x86_64-windows-gnu -O2 -Wall -Wextra -Werror \
              ${./worker/native}/forge_job.c -o $out/forge-job.exe -lshell32
          '';

          # **Elixir with the two batch files nixpkgs leaves out.** `mix release` for Windows copies
          # `elixir.bat` and `iex.bat` from the Elixir it runs in (`lib/elixir/bin` here) into
          # `releases/<version>/`, and says "skipping" when they are not there: nixpkgs builds Elixir
          # with `make install`, which installs the Unix scripts only. The release script
          # (`forge_worker_windows.bat`) calls them for `eval`, `start`, `rpc`, `start_iex` and
          # `remote`, so a folder without them cannot start or self-test (found by the first real run
          # on Windows, 0.32.0). They are Elixir's own, from the source this Elixir was built from,
          # and only the Windows release is built with this one.
          elixirWithBat = elixir.overrideAttrs (old: {
            postInstall = (old.postInstall or "") + ''
              cp bin/elixir.bat bin/iex.bat $out/lib/elixir/bin/
            '';
          });

          # The worker as a Mix release for Windows, before the folder is made. Not fixed up
          # (`dontFixup`): the fixup deletes `bin/*.bat`, which is the whole release here, and wraps
          # and rewrites for a Linux erlang this release does not have.
          forge-worker-windows-release = (beam.mixRelease.override { elixir = elixirWithBat; }) {
            pname = "forge-worker-windows-release";
            inherit version;
            src = projectSrc "worker";
            sourceRoot = "source/worker";
            mixFodDeps = workerDeps;
            mixReleaseName = "forge_worker_windows";
            dontFixup = true;
            env.FORGE_WINDOWS_ERTS = "${otpWindows}/erts-${windowsErtsVersion}";
          };

          # What a release publishes of the Windows worker: `forge-worker-windows-X.Y.Z.zip` (one
          # folder, `forge-worker\`), its `SHA256SUMS` and `release.env`, which the platform is built
          # reading, as it reads the image's (`FORGE_WORKER_WINDOWS_RELEASE`, `Forge.WorkerWindows`).
          # **The same build as that release's Linux worker**, by the Linux worker's own build id
          # (`workerBuild`): one number says which source a machine runs on either system.
          #
          # **Built to be reproducible, because the platform states its sha256** (never checked by building
          # twice): every file's time is fixed, the
          # names go into the zip sorted and with no extra attributes.
          forge-worker-windows =
            let
              build = workerBuild self.packages.x86_64-linux.forge-worker;
              zipName = "forge-worker-windows-${version}.zip";
            in
            pkgs.runCommand "forge-worker-windows-${version}"
              {
                nativeBuildInputs = [ pkgs.zip pkgs.gawk pkgs.gnused pkgs.findutils pkgs.coreutils ];
                passthru = { inherit build zipName; };
              }
              ''
                mkdir -p stage
                cp -r ${forge-worker-windows-release} stage/forge-worker
                chmod -R u+w stage
                cd stage/forge-worker

                # **What this folder must be, or the build fails.** A release that Mix made from the
                # Windows OTP and did not stop at a mistake it cannot see: the ERTS the release
                # script starts is the bundled one, no Linux library came with it, and the pieces a
                # start needs are there.
                read -r erts _ < releases/start_erl.data || true
                [ "$erts" = "${windowsErtsVersion}" ] \
                  || { echo "release holds ERTS $erts, not ${windowsErtsVersion}" >&2; exit 1; }
                [ -f erts-${windowsErtsVersion}/bin/erl.exe ] || { echo "no erl.exe in the release" >&2; exit 1; }
                [ -f bin/forge_worker_windows.bat ] || { echo "no bin/forge_worker_windows.bat" >&2; exit 1; }
                # **The two files `mix release` skips when its Elixir has no `.bat`** (`elixirWithBat`):
                # the script calls them, so a folder without them does not start.
                for bat in elixir.bat iex.bat; do
                  [ -f releases/${version}/$bat ] \
                    || { echo "no releases/${version}/$bat: mix release skipped it (elixirWithBat)" >&2; exit 1; }
                done
                ls lib/crypto-*/priv/lib/crypto.dll > /dev/null \
                  || { echo "the release holds no crypto.dll" >&2; exit 1; }
                shared=$(find . -name '*.so' -o -name '*.so.*')
                [ -z "$shared" ] || { echo "Linux libraries in the Windows release:" >&2; echo "$shared" >&2; exit 1; }

                # Debug symbols and the debug emulator are most of the OTP zip and no use here.
                find . -name '*.pdb' -delete
                rm -f erts-${windowsErtsVersion}/bin/beam.debug.smp.dll
                # A cookie made at build time would differ from build to build, and nothing reads it
                # (the worker starts without distribution).
                rm -f releases/COOKIE

                # **Windows 11 24H2 has no `wmic`**, which the release script runs to name its runtime
                # configuration file, and a script that cannot makes a name no file can have. The name
                # only has to be unique.
                grep -q 'wmic os get localdatetime' bin/forge_worker_windows.bat \
                  || { echo "the release script no longer calls wmic: look at this patch" >&2; exit 1; }
                awk '/wmic os get localdatetime/ { print "  set TIMESTAMP=%RANDOM%%RANDOM%%RANDOM%"; next } { print }' \
                  bin/forge_worker_windows.bat > bin/forge_worker_windows.bat.new
                mv bin/forge_worker_windows.bat.new bin/forge_worker_windows.bat
                if grep -rIl wmic bin releases; then echo "wmic is still called" >&2; exit 1; fi

                cp ${forge-job-exe}/forge-job.exe forge-job.exe
                cp ${./worker/windows/forge-worker.cmd} forge-worker.cmd
                cp ${./worker/windows/selftest.cmd} selftest.cmd
                cp ${./worker/windows/README.txt} README.txt
                printf '%s' '${build}' > BUILD
                chmod -R u+w .

                # Batch files are read by cmd.exe, which mishandles labels in a file with Unix line ends.
                find . \( -name '*.bat' -o -name '*.cmd' -o -name README.txt \) -type f \
                  -exec sed -i 's/\r$//; s/$/\r/' {} +

                cd ..
                find forge-worker -exec touch -h -d '2000-01-01 00:00:00 UTC' {} +
                mkdir -p $out
                find forge-worker -type f | LC_ALL=C sort | TZ=UTC zip -X -9 -q $out/${zipName} -@
                (cd $out && sha256sum ${zipName} > SHA256SUMS)
                {
                  echo "VERSION=${version}"
                  echo "BUILD=${build}"
                  echo "SHA256=$(cut -d' ' -f1 $out/SHA256SUMS)"
                  echo "SIZE=$(stat -c %s $out/${zipName})"
                  echo "FILE=${zipName}"
                } > $out/release.env
              '';

          forge = beam.mixRelease {
            pname = "forge";
            inherit version;
            src = projectSrc "platform";
            sourceRoot = "source/platform";
            mixFodDeps = platformDeps;
            env = {
              MIX_ESBUILD_PATH = esbuildPath;
              MIX_TAILWIND_PATH = tailwindPath;
              # The build of the worker release this platform ships with, which `config.exs`
              # reads at build time so the workers and templates pages can say which machines
              # and snapshots run it (docs/design/worker-tier.md § Updating a worker).
              #
              # **The x86_64-linux worker, whatever this platform is built for**, because that is
              # the only worker there is: the image and every machine are x86_64
              # (`workerConfiguration`). An aarch64 platform taking its own system's worker would
              # have called every machine and snapshot "other build". Evaluated, not built.
              FORGE_WORKER_BUILD = workerBuild self.packages.x86_64-linux.forge-worker;
              # The worker image this release publishes: where it is and its exact checksum,
              # read by `config.exs` at build time and baked in, so the platform never believes
              # a checksum fetched from where the image is published (docs/design/provisioning.md
              # § Putting the release's image into an account). Naming the output here is also
              # what makes building the platform build the image first.
              FORGE_WORKER_IMAGE_RELEASE =
                "${self.packages.x86_64-linux.worker-image-release}/release.env";
              # The Windows build of the worker this release carries, read the same way
              # (`Forge.WorkerWindows`): the platform serves the zip itself, from `postBuild` below.
              FORGE_WORKER_WINDOWS_RELEASE =
                "${self.packages.x86_64-linux.worker-windows}/release.env";
              # Which of Lumis's NIFs `rustler_precompiled` asks its cache for: `lumisNif` above.
              LUMIS_USE_LEGACY_ARTIFACTS = "true";
            };
            # `preConfigure` and not `preBuild`: `mixRelease` compiles the dependencies in its
            # configure phase. A writable copy, under the archive's own name, because
            # `rustler_precompiled` writes a `metadata-*.exs` beside it.
            preConfigure = lib.optionalString (lumisNif != null) ''
              export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$TMPDIR/rustler-cache"
              mkdir -p "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"
              cp ${lumisNif} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/${lumisNif.name}"
            '';
            # Assets are built after `mix compile` (colocated CSS is emitted by the
            # compiler) and before `mix release` (which copies priv/static).
            # `--no-deps-check` is needed because the fetched deps have no .git
            # directories, so Mix cannot verify git-sourced deps against the lock.
            # See https://github.com/phoenixframework/phoenix/issues/2690
            postBuild = ''
              mix do deps.loadpaths --no-deps-check, assets.deploy
              # The Windows worker, beside the platform's own assets and **after** the digest step,
              # so it keeps the name the Machines page links to (`/assets/forge-worker-windows-X.Y.Z.zip`)
              # and `phx.digest` never rewrites it. It is public like everything under `assets/`: a
              # build of the worker is not a secret, and what a machine may do is its owner's token's.
              cp ${self.packages.x86_64-linux.worker-windows}/${self.packages.x86_64-linux.worker-windows.zipName} \
                priv/static/assets/
            '';
          };
        in
        {
          packages = {
            inherit forge forge-worker;
            default = forge;
          } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            # The platform as an OCI image. Linux only, because an image's contents are Linux
            # binaries: on darwin the release itself would not run inside it.
            platform-image = import ./nix/platform-image.nix { inherit pkgs forge version; };
          } // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
            inherit forge-job-exe forge-worker-windows-release;
            worker-windows = forge-worker-windows;
            worker-image = workerImage pkgs.stdenv.hostPlatform.system;
            worker-image-release = workerImageRelease pkgs.stdenv.hostPlatform.system;
          };

          devShells = {
            default = pkgs.mkShell {
              packages = [
                elixir
                beam.erlang
                pkgs.postgresql_16
                pkgs.esbuild
                pkgs.tailwindcss_4
                pkgs.git
                # The suites run `git lfs` (the hooks, the mirror, the worker's checkout) and the
                # hooks take a `flock`; they fail rather than skip without them.
                pkgs.git-lfs
                pkgs.util-linux
                # `bin/check` lints the measurement harness; the harness itself needs the
                # measure shell below.
                pkgs.shellcheck
                pkgs.shfmt
                # `bin/hetzner-image` shells out to it. Hetzner Cloud has no image upload, so
                # putting the worker image in a project means driving a rescue server through
                # the CLI — see `docs/design/worker-tier.md` § Updating a worker.
                pkgs.hcloud
                # `bin/release` copies the image tarball straight to the registry with it. No
                # Docker daemon is involved, which is the whole reason it is this and not
                # `docker load`.
                pkgs.skopeo
                # `bin/release` pushes the worker image as a lone file, which skopeo (container
                # images only) cannot, and reads the result back with jq.
                pkgs.oras
                pkgs.jq
                # `bin/check` compiles the Windows worker's native helper (`worker/native/forge_job.c`)
                # for Windows with it, as `.#forge-job-exe` does; nothing in the gate runs the result.
                pkgs.zig
              ] ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
                pkgs.inotify-tools
                # What `Forge.Provider.LocalVm` shells out to: QEMU boots the machine and
                # overlays the image, genisoimage builds the config disk.
                pkgs.qemu
                pkgs.cdrkit
                # What `bin/look` drives (docs/design/look.md): Chromium and the chromedriver
                # built for it, so the major versions agree, and bubblewrap, which gives the
                # look a network namespace of its own. Linux only: nixpkgs ships no Chromium
                # for darwin. Together they are roughly a gigabyte of closure on a cold
                # machine, which is the price of a browser the project does not install by hand.
                pkgs.chromium
                pkgs.chromedriver
                pkgs.bubblewrap
              ];

              # `bin/hetzner-image` talks to the rescue server over ssh, with the key a cloud
              # session is given as HETZNER_PRIVATE_KEY; `ssh-keygen` picks the project's matching
              # key. A cloud session's container has no ssh of its own, so openssh is here — but
              # appended to PATH, not in `packages`, which would put it first. A host's own ssh
              # reads the host's /etc/ssh/ssh_config, and Fedora's includes options only its own
              # build knows (GSSAPIKexAlgorithms, mlkem1024nistp384-sha384): Nix's ssh refuses
              # them as fatal, and with it every `git fetch` in the shell.
              shellHook = ''
                export PATH="$PATH:${pkgs.openssh}/bin"
              '';

              env = {
                MIX_ESBUILD_PATH = esbuildPath;
                MIX_TAILWIND_PATH = tailwindPath;
                LANG = "C.UTF-8";
                ERL_AFLAGS = "-kernel shell_history enabled";
              } // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
                # The worker image boots through systemd-boot from an ESP, so the machine needs
                # UEFI firmware. Two paths nothing can guess, which is why they are exported
                # here and read by platform/config/runtime.exs.
                FORGE_OVMF_CODE = "${pkgs.OVMF.fd}/FV/OVMF_CODE.fd";
                FORGE_OVMF_VARS = "${pkgs.OVMF.fd}/FV/OVMF_VARS.fd";
              } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
                # The browser and its driver, by path, so `bin/look` never guesses.
                FORGE_CHROMIUM = "${pkgs.chromium}/bin/chromium";
                FORGE_CHROMEDRIVER = "${pkgs.chromedriver}/bin/chromedriver";
              };
            };
          }
          # `bin/measure` (docs/design/measurement-harness.md). Linux only: btrfs-progs does
          # not exist on darwin, and the measurements are a Linux host's anyway. Deliberately
          # without pkgs.systemd, whose client must be the host manager's own, and without any
          # toolchain tool: those come from the workload's own flake via `nix develop .#<env>`.
          // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            measure = pkgs.mkShell {
              packages = [
                pkgs.bashInteractive
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.gawk
                pkgs.util-linux
                pkgs.e2fsprogs
                pkgs.btrfs-progs
                pkgs.rsync
                pkgs.jq
                pkgs.git
              ];

              env.LANG = "C.UTF-8";
            };
          };

        };

      # The worker channel protocol this build speaks: one number, in one file, which
      # `ForgeCore.WorkerProtocol` reads at compile time and this reads here. `bin/hetzner-image`
      # labels a snapshot with it through the worker image's passthru, so no script writes it
      # down either (docs/design/worker-channel.md § Versions).
      workerProtocol = nixpkgs.lib.toInt
        (nixpkgs.lib.removeSuffix "\n" (builtins.readFile ./core/priv/worker_protocol));

      # The first twelve characters of a worker release's store hash: what the worker logs and
      # sends as `build`, what a snapshot is labelled with, and what the platform is built
      # knowing.
      #
      # **Twelve, and never the whole hash.** A full store path in the platform's output is a
      # runtime reference: Nix scans outputs for the thirty-two-character hashes of their
      # inputs, and one it finds pulls that path — the whole worker release — into the
      # platform's closure. Twelve characters are not a hash Nix looks for. The context is
      # discarded for the same reason from the other side: the platform needs the worker's
      # *name*, not the worker built, so evaluating its path is enough and building it is not a
      # prerequisite.
      workerBuild = worker: builtins.substring
        (builtins.stringLength builtins.storeDir + 1) 12
        (builtins.unsafeDiscardStringContext worker.outPath);

      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # The machine a job runs on: a NixOS appliance that boots, learns who it is from a config
      # disk or a metadata service and runs the forge_worker release. docs/design/worker-tier.md § The worker
      # image. x86_64 only, because that is what `Forge.Provider.LocalVm` boots.
      workerConfiguration = system:
        workerConfigurationOf system self.packages.${system}.forge-worker
          (nixpkgs.lib.fileContents ./VERSION);

      # The same machine around a worker release and a version given, which is how
      # `nix/worker-update-boots.nix` makes the second release a machine updates to.
      workerConfigurationOf = system: workerPackage: version: nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          # No `allowUnfreePredicate` here any more: the image allowed exactly `claude-code`
          # and contained nothing else unfree, and it no longer contains that either — the
          # machine installs Claude Code for itself at first boot (nix/worker-image.nix).
          (import ./nix/worker-image.nix {
            inherit workerPackage version;
            # The one repository a permanent machine updates itself from
            # (docs/design/worker-tier.md § Updating a permanent machine).
            updateRepository = workerImageRepository;
          })
        ];
      };

      # systemd-repart writes a raw image. The driver boots a qcow2 and overlays it, so the
      # conversion happens once here rather than on every machine.
      #
      # Before it, Limine's BIOS boot code goes into the MBR and its second stage into the BIOS
      # boot partition, which repart made and cannot fill: a Hetzner x86 server boots SeaBIOS,
      # and without this the image hangs at the firmware (nix/worker-image.nix). The partition
      # is found by its type, so the order repart writes partitions in is not load-bearing.
      workerImage = system:
        workerImageOf system self.packages.${system}.forge-worker (nixpkgs.lib.fileContents ./VERSION);

      workerImageOf = system: workerPackage: version:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          nixos = workerConfigurationOf system workerPackage version;
        in
        pkgs.runCommand "forge-worker-image"
          {
            nativeBuildInputs = [ pkgs.qemu-utils pkgs.limine pkgs.util-linux pkgs.jq ];
            passthru = {
              inherit nixos;
              # What `bin/hetzner-image` labels a snapshot of this image with, read from the
              # same evaluation that built it rather than typed: the worker release inside it,
              # and the protocol that release speaks.
              build = workerBuild workerPackage;
              protocol = workerProtocol;
            };
          }
          ''
            cp ${nixos.config.system.build.image}/${nixos.config.image.filePath} raw.img
            chmod u+w raw.img

            index=$(sfdisk --json raw.img | jq -r '
              .partitiontable.partitions
              | to_entries[]
              | select(.value.type == "21686148-6449-6E6F-744E-656564454649")
              | .key + 1')
            [ -n "$index" ] || { echo "the image has no BIOS boot partition" >&2; exit 1; }

            limine bios-install raw.img "$index"

            mkdir -p $out
            qemu-img convert -f raw -O qcow2 raw.img $out/forge-worker.qcow2
          '';

      # Where a release publishes the worker image, written once. `bin/release` reads it back from
      # `release.env` rather than taking a flag, because the platform has it baked in and the two
      # must not differ.
      workerImageRepository = "ghcr.io/manuel2258/forge-worker-image";

      # What a release publishes of the worker image (docs/design/provisioning.md § Putting the
      # release's image into an account): the raw disk, gzipped, and `release.env` with where it
      # goes and its checksums. A builder server in any Hetzner account downloads the `.gz`, checks
      # it against DIGEST, writes it to its disk and reads RAW_SIZE bytes back against RAW_SHA256.
      #
      # **Reproducible, because DIGEST is the platform's idea of the image**: `gzip -n` keeps the
      # clock out of the header, and `bin/release` refuses a tag that already holds a different
      # digest. Every value comes from this one evaluation, so the build, the protocol and the
      # checksum cannot name different images.
      workerImageRelease = system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          image = self.packages.${system}.worker-image;
        in
        pkgs.runCommand "forge-worker-image-release"
          { nativeBuildInputs = [ pkgs.qemu-utils pkgs.gzip pkgs.coreutils ]; }
          ''
            mkdir -p $out
            qemu-img convert -f qcow2 -O raw ${image}/forge-worker.qcow2 raw.img
            gzip -9n < raw.img > $out/forge-worker.raw.gz
            {
              echo "REPOSITORY=${workerImageRepository}"
              echo "DIGEST=sha256:$(sha256sum $out/forge-worker.raw.gz | cut -d' ' -f1)"
              echo "RAW_SHA256=$(sha256sum raw.img | cut -d' ' -f1)"
              echo "RAW_SIZE=$(stat -c %s raw.img)"
              echo "BUILD=${image.build}"
              echo "PROTOCOL=${toString image.protocol}"
              echo "VERSION=${nixpkgs.lib.fileContents ./VERSION}"
            } > $out/release.env
          '';
    in
    {
      packages = forAllSystems (pkgs: let out = perSystem pkgs; in out.packages);
      devShells = forAllSystems (pkgs: let out = perSystem pkgs; in out.devShells);
      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);

      # Needs KVM, which `bin/check` cannot assume; see nix/worker-image-boots.nix.
      checks.x86_64-linux.worker-image-boots = import ./nix/worker-image-boots.nix {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        image = self.packages.x86_64-linux.worker-image;
      };

      # A machine updating itself from one release to another, on the real image, under both
      # firmwares. Needs KVM too; see nix/worker-update-boots.nix. **Builds a second worker
      # release** (the same source under another version), which is the release it updates to.
      checks.x86_64-linux.worker-update-boots =
        let
          system = "x86_64-linux";
          pkgs = nixpkgs.legacyPackages.${system};
          version = nixpkgs.lib.fileContents ./VERSION;
          newVersion = "${version}-update-check";
          newWorker = self.packages.${system}.forge-worker.overrideAttrs (_old: { version = newVersion; __intentionallyOverridingVersion = true; });
          newImage = workerImageOf system newWorker newVersion;
        in
        import ./nix/worker-update-boots.nix {
          inherit pkgs;
          image = self.packages.${system}.worker-image;
          newImage = newImage;
          newBuild = newImage.build;
        };

      # The worker at its memory ceiling and with its PID 1 wedged, on the real image. Needs KVM
      # too; see nix/worker-health.nix.
      checks.x86_64-linux.worker-health = import ./nix/worker-health.nix {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        image = self.packages.x86_64-linux.worker-image;
      };

      # `services.forge` for a NixOS host; the package defaults to this flake's release.
      nixosModules.forge = { pkgs, ... }: {
        imports = [ (import ./nix/module.nix { forgePackage = self.packages.${pkgs.stdenv.hostPlatform.system}.forge; }) ];
      };

      # The worker image's own NixOS configuration, so it can be inspected and evaluated
      # without building the disk.
      nixosConfigurations.worker = workerConfiguration "x86_64-linux";

      # A minimal host using the module, so `nix eval` and `nix build` can check it.
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.forge
          ({ lib, ... }: {
            # Claude Code is unfree; the host allows exactly that package.
            nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "claude-code" ];

            services.forge = {
              enable = true;
              host = "forge.example.org";
              environmentFile = "/run/secrets/forge.env";
            };
            boot.loader.grub.enable = false;
            fileSystems."/" = { device = "/dev/null"; fsType = "ext4"; };
            system.stateVersion = "26.05";
          })
        ];
      };
    };
}
