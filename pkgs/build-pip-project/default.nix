# SPDX-License-Identifier: MIT
#
# buildPipProject: builds a pip project in the Nix sandbox from
# pip-purifier.lock.json, which `pip-purifier lock` writes. The lockfile
# names every download and every output, so Nix knows the outputs when it
# evaluates, with no generated Nix files and no import from derivation.
#
# The file is a package for callPackage: the first argument set is what it
# takes from the package set, and the result is the builder. The
# pip-purifier overlay (`overlays.default`) adds it to the scope
# `pkgs.pip-purifier` as `buildPipProject`, so a package written for
# callPackage takes `pip-purifier` and calls `pip-purifier.buildPipProject`.
# `buildPipProject.override` replaces what it takes from the set. The
# builder returns
#
#   (buildPipProject { src = ./.; }).packages.<name>
#     the sdist and the wheel of each local project, with the file names
#     as `.sdist` and `.wheel` and every file under `.files`;
#   .tests
#     `checkPhase` run in a copy of the source with the environment's
#     programs on PATH; without `checkPhase`, pytest when the environment
#     has it;
#   .release
#     every sdist and wheel of `packages`, which `pip-purifier publish`
#     uploads;
#   .fetches
#     the download entries of the lock (readLock), for every system;
#   .environment
#     a virtual environment with everything `pip install <recorded args>`
#     installs, built offline;
#   .programs.<name>
#     each program that environment installs, for `nix run`;
#   .inputs
#     the locked downloads for this system, which `pip-purifier prefetch`
#     and `pip-purifier pip` read.
{
  lib,
  stdenv,
  git,
  mitm-cache,
  openssl,
  runCommand,
  writeText,
  symlinkJoin,
  python3,
  patchelf,
  zlib,
  # The fetchers of the locked downloads, and the tools that unpack
  # archives and rebuild .git, for the purifier library's fetchEntry.
  fetchurl,
  fetchgit,
  fetchhg,
  fetchsvn,
  fetchbzr,
  unzip,
  zstd,
  # The library the nix-purifiers share (github:nix-purifiers/purifier),
  # which the overlay passes.
  purifier,
  # lib.pip-purifier.readLock (read-lock.nix), which the overlay passes.
  readLock,
}:
{
  # The directory pip runs in.
  src,
  # Replacements for nixpkgs' fetchers, such as a fetchurl that sends
  # credentials or goes through a mirror, for the purifier library's
  # fetchEntry and tree.
  fetchers ? { },
  # The lockfile, which may lie outside `src`.
  lockFile ? src + "/pip-purifier.lock.json",
  # pip's own lockfile (PEP 751), for a project that installs from
  # `pylock.toml`. A copy outside `src` takes the place of the one in `src`.
  pylock ? src + "/pylock.toml",
  # The lockfile's contents, parsed, in place of reading `lockFile`; the
  # conformance checks give a changed lockfile this way.
  lockData ? null,
  # The Python to install for. Its version must be the one the lock run
  # used.
  python ? python3,
  # Local projects outside `src` that the requirements name by a relative
  # path such as "../shared", each with its source.
  pathSources ? { },
  # The directory that the paths of the lockfile's inputs are read
  # from, to check that the lockfile is current; `src` by default.
  # Give the unfiltered directory when `src` is a filtered copy made
  # during evaluation, such as a result of lib.fileset.toSource: a
  # read-only evaluation, as `nix flake check --no-build` does, can
  # compute the path of that copy but not read files from it.
  inputsSrc ? src,
  # Native dependencies of sdists that pip builds, such as pkg-config and
  # a C library.
  nativeBuildInputs ? [ ],
  buildInputs ? [ ],
  # Shared libraries required by binary wheels on Linux. Include the C++
  # runtime and zlib by default; additional libraries remain explicit inputs.
  runtimeLibraries ? lib.optionals stdenv.hostPlatform.isLinux [
    stdenv.cc.cc.lib
    zlib
  ],
  # Native commands required only by the project's tests.
  nativeCheckInputs ? [ ],
  # A command that tests the project, run in a copy of the source with the
  # environment's programs on PATH.
  checkPhase ? null,
  projectDependencies ? null,
}:
let
  inherit (builtins)
    attrNames
    filter
    toJSON
    ;
  inherit (lib)
    concatMapStrings
    escapeShellArg
    hasSuffix
    ;

  system = stdenv.hostPlatform.system;
  arch = stdenv.hostPlatform.parsed.cpu.name;

  # The lock in memory, checked by the purifier library, and then for this
  # build's system and Python.
  read = readLock {
    inherit
      src
      lockFile
      lockData
      pathSources
      pylock
      inputsSrc
      ;
  };
  # A pylock.toml given from outside `src`, which the builds put in place
  # of the copy in `src`.
  outsidePylock = toString pylock != toString (src + "/pylock.toml");
  lock = purifier.checkLock read;
  file = toString lockFile;
  checked = builtins.seq lock (
    if !(lib.elem system (attrNames read.lockfile.pins)) then
      throw "pip-purifier: ${file} has no lock for ${system}; it covers ${toString (attrNames read.lockfile.pins)}. Run `pip-purifier lock`."
    else if python.pythonVersion != read.lockfile.python then
      throw "pip-purifier: ${file} was made for Python ${read.lockfile.python}, and this build uses Python ${python.pythonVersion}. Pass a `python` of version ${read.lockfile.python}, or run `pip-purifier lock --python` with this one."
    else if
      python ? pythonABITags
      && !(lib.elem (read.lockfile.pythonAbi
        or ("cp" + builtins.replaceStrings [ "." ] [ "" ] read.lockfile.python)
      ) (python.pythonABITags or [ ]))
    then
      throw "pip-purifier: ${file} has a Python ABI mismatch with this SDK. Pass a matching `python`, or run `pip-purifier lock --python` with this one."
    else
      read.lockfile
  );

  materialized =
    (import ./locked-artifacts.nix {
      inherit
        lib
        stdenv
        runCommand
        writeText
        fetchurl
        fetchgit
        fetchhg
        fetchsvn
        fetchbzr
        unzip
        zstd
        python3
        patchelf
        purifier
        ;
    })
      {
        inherit
          checked
          read
          lock
          fetchers
          projectDependencies
          python
          runtimeLibraries
          ;
      };
  inherit (materialized) inputs dependencies;

  # The offline installer, with the module that rewrites pip's inputs.
  scripts = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./offline.py
      ./native_runtime.py
      ./python_identity.py
      ./pip_runner.py
      ./isolated_native.py
      ./build_sdist.py
      ./legacy_build_constraints.py
      ./pip_inputs.py
      ./vcs_shim.py
    ];
  };

  pip = python.withPackages (ps: [
    ps.pip
    ps.build
    ps.packaging
  ]);

  # The project, with its `pathSources` beside it where its relative paths
  # lead. It is placed four directories deep so that "../" paths stay
  # inside the build directory.
  unpack = ''
    work=$TMPDIR/work/a/b/c/d/project
    mkdir -p $work
    cp -r ${src}/. $work
    ${concatMapStrings (key: ''
      mkdir -p "$(dirname $work/${key})"
      rm -rf $work/${key}
      cp -r ${pathSources.${key}} $work/${key}
    '') (attrNames pathSources)}
    chmod -R u+w $TMPDIR/work
    ${lib.optionalString outsidePylock "cp ${pylock} $work/pylock.toml"}
    cd $work
    export HOME=$TMPDIR
    # nixpkgs' Python setup hook puts the site-packages of each Python
    # package among the build inputs on PYTHONPATH, which would come ahead
    # of the locked packages in pip and in `python -m build`.
    unset PYTHONPATH
  '';

  offlineEnv = {
    PIP_PURIFIER_NATIVE_REPAIR = builtins.toJSON [
      "${python3.interpreter}"
      "-I"
      "${scripts}/native_runtime.py"
      "--repair"
      "${inputs}"
    ];
    PIP_NO_INDEX = "1";
    PIP_FIND_LINKS = "${inputs}/wheelhouse";
    PIP_CONFIG_FILE = "/dev/null";
    PIP_DISABLE_PIP_VERSION_CHECK = "1";
    PIP_NO_INPUT = "1";
  };

  name = lib.head (attrNames checked.outputs.packages ++ [ "pip-project" ]);

  environment = stdenv.mkDerivation (
    offlineEnv
    # Recorded URL sources use a local replay proxy during installation.
    // lib.optionalAttrs (stdenv.hostPlatform.isDarwin && (checked.replays or [ ]) != [ ]) {
      __darwinAllowLocalNetworking = true;
    }
    // {
      name = "${name}-environment";
      dontUnpack = true;
      nativeBuildInputs = [
        pip
        git
        mitm-cache
        openssl
      ]
      ++ nativeBuildInputs;
      inherit buildInputs;
      buildPhase = ''
        runHook preBuild
        ${unpack}
        # A Python installation rather than a virtual environment, so that
        # a virtual environment made from it can include its packages.
        bash ${./make-prefix.sh} ${python} ${python.libPrefix} $out
        export PIP_PURIFIER_EXPORT_WHEELS=$out/nix-support/wheels
        ${pip.interpreter} ${scripts}/offline.py --project $work --inputs ${inputs} --venv $out --no-editable
        runHook postBuild
      '';
      dontInstall = true;
      # Wheels may bundle optimized executables whose layout generic stripping
      # invalidates. Preserve their upstream sections after runtime repair.
      dontStrip = true;
      # Manpage compression renames wheel-owned files and invalidates RECORD.
      dontGzipMan = true;
      preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
        # Nix's standard RPATH shrinking must preserve the executable layout
        # established by native_runtime.repair, including overlapping segments.
        patchelf() {
          ${python.interpreter} -I ${scripts}/native_runtime.py --patchelf \
            ${patchelf}/bin/patchelf ${stdenv.cc.bintools.dynamicLinker} -- "$@"
        }
      '';
      postFixup = ''
        ${python.interpreter} -I ${scripts}/native_runtime.py "$out"
      '';
      passthru = {
        inherit inputs;
      };
    }
  );

  programs = lib.genAttrs checked.outputs.programs (
    program:
    runCommand program { meta.mainProgram = program; } ''
      mkdir -p $out/bin
      ln -s ${environment}/bin/${program} $out/bin/${program}
    ''
  );

  packages = lib.mapAttrs (
    name: package:
    let
      wheel = package.wheels.${system};
      # A bare directory name is a package requirement to pip. Mark relative
      # project paths explicitly while preserving absolute source paths.
      wheelSource = if lib.hasPrefix "/" package.path then package.path else "./${package.path}";
      drv = stdenv.mkDerivation (
        offlineEnv
        // {
          name = "${name}-${package.version}-dist";
          dontUnpack = true;
          nativeBuildInputs = [
            pip
            git
          ]
          ++ nativeBuildInputs;
          inherit buildInputs;
          buildPhase = ''
            runHook preBuild
            ${unpack}
            ${pip.interpreter} ${scripts}/offline.py tag ${escapeShellArg package.path} ${escapeShellArg package.version}
            ${pip.interpreter} ${scripts}/pip_runner.py wheel --no-deps --wheel-dir $out ${escapeShellArg wheelSource}
            ${pip.interpreter} ${scripts}/build_sdist.py ${pip.interpreter} ${escapeShellArg package.path} $out
            ${pip.interpreter} ${scripts}/offline.py normalize-sdist $out/${escapeShellArg package.sdist}
            for f in ${escapeShellArg wheel} ${escapeShellArg package.sdist}; do
              if [ ! -e "$out/$f" ]; then
                echo "pip-purifier: the build made $(ls $out), not $f. Run \`pip-purifier lock\`." >&2
                exit 1
              fi
            done
            runHook postBuild
          '';
          dontInstall = true;
          dontFixup = true;
          passthru = {
            inherit wheel;
            projections = projectionFor [ name ] name;
            inherit (package) sdist version;
            files = {
              ${wheel} = "${drv}/${wheel}";
              ${package.sdist} = "${drv}/${package.sdist}";
            };
          };
        }
      );
    in
    drv
  ) checked.outputs.packages;

  projectionFor =
    roots: label:
    let
      scope =
        runCommand "${label}-publication-scope"
          {
            nativeBuildInputs = [ (python.withPackages (ps: [ ps.packaging ])) ];
            outputs = [
              "out"
              "runtime"
            ];
            repositories = toJSON (map toString (lib.attrValues packages));
            roots = toJSON roots;
            passAsFile = [
              "repositories"
              "roots"
            ];
          }
          ''
            python ${./wheel_scope.py} --environment ${environment} \
              --repositories "$repositoriesPath" --roots "$rootsPath" \
              --destination "$out" --runtime "$runtime"
            mkdir -p "$runtime/nix-support"
            printf '%s\n' ${environment} > "$runtime/nix-support/inputs"
          '';
    in
    purifier.pythonProjections {
      repository = scope.out;
      runtimeRepository = scope.runtime;
      inherit dependencies runCommand;
      python3 = python;
    };
  projections = projectionFor null name;

  release =
    if packages == { } then
      throw "pip-purifier: the project has no local package to release; `release` holds the sdists and wheels of the local projects that pip installs."
    else
      symlinkJoin {
        name = "${name}-release";
        paths = lib.attrValues packages;
      };

  testCommand =
    if checkPhase != null then
      checkPhase
    else if lib.elem "pytest" checked.outputs.programs then
      "pytest"
    else
      throw "pip-purifier: the environment has no pytest, so `tests` needs a `checkPhase`.";

  tests = stdenv.mkDerivation {
    name = "${name}-tests";
    dontUnpack = true;
    nativeBuildInputs = [ environment ] ++ nativeCheckInputs;
    buildPhase = ''
      ${unpack}
      export PATH=${environment}/bin:$PATH
      ${testCommand}
      touch $out
    '';
    dontInstall = true;
  };
in
{
  inherit
    packages
    projections
    tests
    release
    environment
    programs
    inputs
    ;
  fetches = lock.entries;
}
