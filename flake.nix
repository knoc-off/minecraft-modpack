# Inkwell -- Minecraft modpack, NeoForge 1.21.1.
#
# QUICK START:
#   nix run .#installPrism     -- install/update Prism Launcher instance (client)
#   nix build .#clientMods     -- flat dir of all mod JARs (client/singleplayer)
#   nix build .#packSite       -- self-hosted packwiz remote (served by hetzner)
#   nix develop                -- dev shell with packwiz + tools
#
# Server is deployed via nixosModules.default (nix-minecraft).
{
  description = "Inkwell -- Minecraft modpack";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-minecraft.url = "github:Infinidoge/nix-minecraft";
    # Test tooling only (portablemc 5.x, the Rust rewrite, for
    # scripts/test.sh --players). Kept apart from `nixpkgs` so bumping it never
    # rebuilds the server or the pack.
    nixpkgs-tools.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs, nix-minecraft, nixpkgs-tools, ... }:
  let
    system = "x86_64-linux";
    pkgs = import nixpkgs {
      inherit system;
      overlays = [ nix-minecraft.overlay ];
      config.allowUnfree = true;
    };
    lib = pkgs.lib;

    # pack/pack.toml is the single source of truth for name/versions -- both
    # packwiz (which reads pack.toml directly) and this flake need to agree,
    # and duplicating them here invited exactly the drift that broke JEI
    # (pack.toml said 21.1.233, nix-minecraft's cached server was even
    # further behind at 21.1.228).
    packToml = builtins.fromTOML (builtins.readFile ./pack/pack.toml);

    packMeta = {
      name = packToml.name;
      mcVersion = packToml.versions.minecraft;
      loader = "neoforge";
      loaderVersion = packToml.versions.neoforge;
    };

    mcVersionUnderscore = builtins.replaceStrings ["."] ["_"] packMeta.mcVersion;
    loaderVersionUnderscore = builtins.replaceStrings ["."] ["_"] packMeta.loaderVersion;

    packIcon = ./assets/inkwell.png;

    # Minecraft's server list ping requires exactly 64x64.
    serverIcon = pkgs.runCommand "server-icon.png" {
      nativeBuildInputs = [ pkgs.imagemagick ];
    } ''
      magick ${packIcon} -resize 64x64! $out
    '';

    # Pinned to the exact build, not the unversioned "neoforge-1_21_1" alias
    # -- that alias tracks whatever nix-minecraft considers latest for the
    # MC version, which silently drifted behind packMeta.loaderVersion
    # before (server ran 21.1.228 while the client pack claimed 21.1.233).
    serverPackage = pkgs.neoforgeServers."neoforge-${mcVersionUnderscore}-${loaderVersionUnderscore}";

    # Each mod entry: { side = "both"|"client"|"server"; dest = "mods"|
    # "shaderpacks"|...; jar = <drv>; }. Modrinth-hosted only -- local mods
    # are handled separately below.
    # Regenerate after packwiz changes: gen-nix-from-packwiz (in `nix develop`)
    mods = import ./nix/mods.nix { inherit pkgs; };

    # Must match RESOURCE_DIRS in scripts/gen_nix_from_packwiz.py.
    resourceDirs = [ "mods" "shaderpacks" "resourcepacks" ];

    # Local mods (asset-shelf, paint-craft, structure-stash): committed jars
    # under ./local-mods are the source of truth, not packwiz-managed, and
    # not in nix/mods.nix -- gen_nix_from_packwiz.py skips anything under
    # packages/*/. Their pack metadata is synthesised in mkPackSite instead.
    #
    # They're committed rather than fetched because the served pack rewrites
    # every download URL to point at itself, which would make building the
    # pack depend on the artifact it's building.
    #
    # To update one: scripts/build-mods.sh <mod>, commit the new jar, and
    # delete the old one in the same commit -- two versions of one mod id is
    # a hard NeoForge load failure.
    localModsPath = ./local-mods;
    localModJarFiles = if builtins.pathExists localModsPath
      then lib.naturalSort (builtins.filter (f: lib.hasSuffix ".jar" f)
             (builtins.attrNames (builtins.readDir localModsPath)))
      else [];

    jarsFor = sides: dest:
      lib.mapAttrsToList (_: m: m.jar)
        (lib.filterAttrs (_: m: m.dest == dest && builtins.elem m.side sides) mods);

    serverModJars = jarsFor [ "both" "server" ] "mods";

    localModJars =
      map (f: pkgs.runCommand f {} ''
        cp ${localModsPath + "/${f}"} $out
      '')
      localModJarFiles;

    # Shaped like .minecraft/ (mods/, shaderpacks/, ...), not flat --
    # shaderpacks only load from shaderpacks/.
    clientResourcesDir = pkgs.linkFarm "client-resources" (
      lib.concatMap (dest:
        map (jar: { name = "${dest}/${jar.name}"; path = jar; })
          (jarsFor [ "both" "client" "server" ] dest
            ++ lib.optionals (dest == "mods") localModJars)
      ) resourceDirs
    );

    # Flat: nix-minecraft symlinks this straight in as the server's mods/.
    serverModsDir = pkgs.linkFarmFromDrvs "server-mods" (serverModJars ++ localModJars);

    # No turtles: anything that moves should be built with Create. CC:Tweaked
    # has no config switch for them, so every recipe it ships under
    # recipe/turtle* is overridden with an always-false NeoForge load
    # condition. Generated from the jar so a new turtle recipe in a CC update
    # is covered without anyone noticing.
    noTurtlesDatapack = pkgs.runCommand "no-turtles" {
      nativeBuildInputs = [ pkgs.unzip ];
    } ''
      mkdir -p $out
      echo '{"pack":{"pack_format":48,"description":"Disables CC:Tweaked turtles; fixes duplicate and clashing recipes"}}' > $out/pack.mcmeta
      for r in $(unzip -Z1 ${mods."cc-tweaked".jar} 'data/computercraft/recipe/turtle*.json'); do
        mkdir -p "$out/$(dirname "$r")"
        echo '{"neoforge:conditions":[{"type":"neoforge:false"}]}' > "$out/$r"
      done
      n=$(find $out/data -name '*.json' | wc -l)
      [ "$n" -gt 0 ] || { echo "no turtle recipes found in cc-tweaked jar" >&2; exit 1; }

      # One input, several mods' versions of the same thing: they share a c:
      # tag so consumers take any, but they don't stack or mix in a tank.
      # Keep one each (scripts/recipe_conflicts.py finds these):
      #   seeds -> Diesel Generators plant_oil, not createaddition seed_oil
      #   zinc ingot -> createdeco zinc_sheet, not createaddition/fishery's
      override() {
        unzip -Z1 "$1" "$2" >/dev/null || { echo "$2 gone from $1" >&2; exit 1; }
        mkdir -p "$out/$(dirname "$2")"
        echo "$3" > "$out/$2"
      }
      disable() { override "$1" "$2" '{"neoforge:conditions":[{"type":"neoforge:false"}]}'; }
      disable ${mods.createaddition.jar} data/createaddition/recipe/compacting/seed_oil.json
      disable ${mods.createaddition.jar} data/createaddition/recipe/pressing/zinc_ingot.json
      disable ${mods."create-fishery-industry".jar} data/createfisheryindustry/recipe/pressing/zinc_plate.json

      # Brass nugget pressed into both a createdeco coin and a pipeorgans
      # reed. Chain them instead: nugget -> coin -> reed.
      override ${mods."create-sound-of-steam".jar} data/pipeorgans/recipe/pressing/brass_reed.json \
        '{"type":"create:pressing","ingredients":[{"item":"createdeco:brass_coin"}],"results":[{"id":"pipeorgans:brass_reed"}]}'

      # Identical crafting grids: the table only ever gives one of each pair.
      # Beetroot -> red dye over shredded beetroot (still pressed, milled
      # or cut from beetroot).
      disable ${mods."create-food".jar} data/createfood/recipe/minecraft/crafting/shredded_beetroot_from_crafting.json
      # Oil barrel keeps sheet-barrel-sheet; the item silo still converts
      # from an item vault (item_silo_from_conversion).
      disable ${mods."create-connected".jar} data/create_connected/recipe/crafting/kinetics/item_silo.json
      # TFMG brass pipe keeps sheet/ingot/sheet; brass chute moves to
      # ingot/sheet/ingot.
      override ${mods."create-connected".jar} data/create_connected/recipe/crafting/kinetics/brass_chute.json \
        '{"neoforge:conditions":[{"type":"create_connected:feature_enabled","tag":"create_connected:brass_chute"}],"type":"minecraft:crafting_shaped","category":"misc","key":{"I":{"item":"create:brass_ingot"},"S":{"item":"create:brass_sheet"}},"pattern":["I","S","I"],"result":{"count":4,"id":"create_connected:brass_chute"}}'
      # Supplementaries item shelf keeps 3 slabs in a row; wood plate moves
      # to 2 slabs in a row (2 slabs over 1 is the wood cup).
      override ${mods.handcrafted.jar} data/handcrafted/recipe/wood_plate.json \
        '{"type":"minecraft:crafting_shaped","category":"misc","key":{"#":{"tag":"minecraft:wooden_slabs"}},"pattern":["##"],"result":{"count":2,"id":"handcrafted:wood_plate"}}'

      # CBC and TFMG both add steel and cast iron, all c:-tagged. CBC's
      # block/ingot/nugget grids take only its own items, TFMG's take the
      # tag, so the same grid had two results. Keep TFMG's: CBC consumes
      # these by tag, and they turn CBC metal into TFMG metal.
      for r in cast_iron_block cast_iron_ingot_from_block cast_iron_ingot_from_nuggets cast_iron_nugget \
               steel_block steel_ingot_from_block steel_ingot_from_nuggets steel_scrap; do
        disable ${mods."create-big-cannons".jar} data/createbigcannons/recipe/$r.json
      done
      # 2x2 brass/copper sheets stay createdeco sheet metal; CBC's big
      # cartridge sheet moves to the four corners of the grid.
      override ${mods."create-big-cannons".jar} data/createbigcannons/recipe/big_cartridge_sheet.json \
        '{"type":"minecraft:crafting_shaped","category":"misc","key":{"S":{"tag":"c:plates/brass"}},"pattern":["S S","   ","S S"],"result":{"count":4,"id":"createbigcannons:big_cartridge_sheet"}}'
      override ${mods."create-big-cannons".jar} data/minecraft/recipe/big_cannon_sheet_inexpensive.json \
        '{"type":"minecraft:crafting_shaped","category":"misc","key":{"S":{"tag":"createbigcannons:inexpensive_big_cartridge_sheet"}},"pattern":["S S","   ","S S"],"result":{"count":1,"id":"createbigcannons:big_cartridge_sheet"}}'

      # Pulp -> paper, so bamboo and saplings are paper stock too. The press
      # already turns pulp into cardboard, so this goes on the rolling mill.
      # 3 per pulp: 4 cane pressed directly still gives 4, so cane keeps its
      # edge and only the bulk fermenter's bonus pulp comes out ahead.
      mkdir -p $out/data/inkwell/recipe/rolling
      echo '{"type":"createaddition:rolling","ingredients":[{"item":"create:pulp"}],"results":[{"count":3,"id":"minecraft:paper"}]}' \
        > $out/data/inkwell/recipe/rolling/paper_from_pulp.json
    '';

    # config/ defaults and the multiplayer server list, indexed by packwiz
    # out of pack/. Mostly marked `preserve` in pack/index.toml so
    # packwiz-installer writes them only when absent, never overwriting a
    # player's edits. config/inventory_tabs.toml is the exception: it is
    # pack-owned tuning, not player state, so it is left unpreserved and gets
    # pushed over the client's copy whenever its hash changes.
    # options.txt is legacy: resource packs are now enabled by Resource Pack
    # Overrides (config/resourcepackoverrides.json, `required` reaches
    # existing players too) and keybinds by Default Options
    # (config/defaultoptions/keybindings.txt, new defaults only). It stays
    # indexed but `preserve`d, because it is the player's whole settings file:
    # unpreserved, any edit would overwrite it, and dropping it from the index
    # would have packwiz-installer delete it. The json lists each pack under
    # both its packwiz filename and its sanitized Nix store name. They are
    # fixed at TOP because vanilla inserts required packs in id order, so
    # file/* went in first and mod_resources landed above them.
    # Overlays land on fresh instances only -- installPrism's update branch
    # deliberately skips them -- so an existing instance keeps its own options.
    packOverlayPaths = [ "config" "servers.dat" "options.txt" ];

    prodServerProperties = {
      enable-rcon = true;
      "rcon.port" = 25575;
      "rcon.password" = "testpass";
      server-port = 25565;
      online-mode = true;
      white-list = true;
      max-players = 20;
      difficulty = "normal";
      gamemode = "survival";
      motd = "${packMeta.name} server";
    };

    # -UseBASE64Intrinsics: stopgap for CVE-2026-114938 (heap OOB write in the
    # AVX-512 VBMI Base64 decode intrinsic). Drop once the JDK is >= 25.0.5.1.
    jvmOpts = "-Xms3G -Xmx6G -XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200 -XX:-UseBASE64Intrinsics";

    # Served alongside the pack so clients never need github.com either.
    packwizInstallerBootstrap = pkgs.fetchurl {
      url = "https://github.com/packwiz/packwiz-installer-bootstrap/releases/download/v0.0.3/packwiz-installer-bootstrap.jar";
      hash = "sha256-qPuyTcYEJ46X9GiOgtPZGjGLmO/AjV2/y8vKtkQ9EWw=";
    };

    # Builds a complete, standalone packwiz remote with every download URL
    # rewritten to `baseUrl`, so clients only ever talk to one host and get
    # incremental updates instead of the whole pack on every mod bump.
    #
    # pack/ itself keeps its upstream Modrinth URLs -- those feed
    # nix/mods.nix, so the rewrite happens here, at build time, into $out
    # only. Local mods have no committed .pw.toml (see above); their
    # metadata is synthesised here from the jars.
    mkPackSite = { baseUrl }:
      let
        base = lib.removeSuffix "/" baseUrl;

        localMetafile = f:
          let
            jar = localModsPath + "/${f}";
            modId = lib.head (builtins.match "(.+)-[0-9][0-9.]*\\.jar" f);
          in pkgs.writeText "${modId}.pw.toml" ''
            name = "${modId}"
            filename = "${f}"
            side = "both"

            [download]
            url = "${base}/jars/${f}"
            hash-format = "sha256"
            hash = "${builtins.hashFile "sha256" jar}"
          '';
      in
      pkgs.runCommand "${packMeta.name}-pack-site"
        {
          nativeBuildInputs = [ pkgs.packwiz pkgs.python3 pkgs.zip ];
        }
        ''
          export HOME="$(mktemp -d)"

          # Assembled in a scratch dir with only packwiz files: `packwiz
          # refresh` indexes everything under the pack root, so jars must be
          # added after the index is final or clients would double-fetch.
          work="$(mktemp -d)"
          cp -r ${./pack}/. "$work/"
          chmod -R u+w "$work"

          # install(1) sets the mode on write, so these land writable
          # despite coming straight out of the store.
          ${lib.concatMapStringsSep "\n" (f: ''
            install -m644 ${localMetafile f} "$work/mods/${lib.head (builtins.match "(.+)-[0-9][0-9.]*\\.jar" f)}.pw.toml"
          '') localModJarFiles}

          # Repoint every download URL at this host; hashes stay valid since
          # the bytes don't change.
          #
          # `filename` is rewritten alongside it. The jars below are copied
          # out of the store, so they carry store-path basenames, and Nix
          # replaces every character outside [a-zA-Z0-9+._?=-] with a dash
          # when it builds those -- Create Goggles ships as
          # `creategoggles-...-[NEOFORGE].jar` and lands as
          # `...--NEOFORGE-.jar`. Leaving the metafile on the upstream name
          # would point clients at a file this host does not serve. The
          # saved name is arbitrary to NeoForge, so matching the store's
          # spelling is the cheap direction to reconcile.
          python3 - "$work" ${lib.escapeShellArgs resourceDirs} <<'PYEOF'
          import os, re, sys
          out = sys.argv[1]
          base = "${base}"

          def store_name(fn):
              """lib.strings.sanitizeDerivationName, for jar filenames."""
              return re.sub(r'[^a-zA-Z0-9+._?=-]+', '-', fn)

          for dest in sys.argv[2:]:
              destdir = os.path.join(out, dest)
              if not os.path.isdir(destdir):
                  continue
              for name in sorted(os.listdir(destdir)):
                  if not name.endswith(".pw.toml"):
                      continue
                  path = os.path.join(destdir, name)
                  src = open(path).read()
                  fn = re.search(r'^filename\s*=\s*"([^"]+)"', src, re.M)
                  if not fn:
                      raise SystemExit(f"{dest}/{name}: no filename field")
                  jar = store_name(fn.group(1))
                  new, n = re.subn(
                      r'^(\s*)filename\s*=\s*"[^"]*"',
                      lambda m: f'{m.group(1)}filename = "{jar}"',
                      src, count=1, flags=re.M)
                  if n != 1:
                      raise SystemExit(f"{dest}/{name}: no filename field to rewrite")
                  new, n = re.subn(
                      r'^(\s*)url\s*=\s*"[^"]*"',
                      lambda m: f'{m.group(1)}url = "{base}/jars/{jar}"',
                      new, count=1, flags=re.M)
                  if n != 1:
                      raise SystemExit(f"{dest}/{name}: no url field to rewrite")
                  open(path, "w").write(new)
          PYEOF

          # index.toml + pack.toml's index hash must be rebuilt: the
          # metafiles above changed and packwiz verifies both on the client.
          ( cd "$work" && packwiz --yes refresh )

          mkdir -p $out/jars
          cp -r "$work"/. $out/

          # Flat: filenames already carry versions, so nothing can collide.
          for f in ${clientResourcesDir}/*/*; do
            cp -L "$f" "$out/jars/"
          done

          # Fail loudly here rather than serve a pack whose metafiles point
          # at files that aren't here -- a client would find out mid-install.
          python3 - "$out" ${lib.escapeShellArgs resourceDirs} <<'PYEOF'
          import os, re, sys
          out = sys.argv[1]
          missing = []
          for dest in sys.argv[2:]:
              destdir = os.path.join(out, dest)
              if not os.path.isdir(destdir):
                  continue
              for name in sorted(os.listdir(destdir)):
                  if not name.endswith(".pw.toml"):
                      continue
                  src = open(os.path.join(destdir, name)).read()
                  jar = re.search(r'^filename\s*=\s*"([^"]+)"', src, re.M).group(1)
                  if not os.path.exists(os.path.join(out, "jars", jar)):
                      missing.append(f"{dest}/{jar}")
          if missing:
              raise SystemExit("files referenced but not served: " + ", ".join(missing))
          PYEOF

          cp ${packwizInstallerBootstrap} $out/packwiz-installer-bootstrap.jar

          # Ships no jars -- the pre-launch hook pulls them from this same
          # host on first launch and keeps them current after that.
          instdir=$(mktemp -d)
          cp -r ${prismInstanceThin}/. "$instdir/"
          chmod -R u+w "$instdir"
          ( cd "$instdir" && zip -qr $out/${packMeta.name}.zip . )
        '';

    # No mods, just the loader definition plus the packwiz-installer
    # pre-launch hook that populates and updates them.
    mkPrismInstanceThin = { baseUrl }:
      pkgs.runCommand "${packMeta.name}-prism-thin" {} ''
        INST="$out/${packMeta.name}"
        mkdir -p "$INST/.minecraft"

        cat > "$INST/instance.cfg" <<'EOF'
        InstanceType=OneSix
        name=${packMeta.name}
        iconKey=${packMeta.name}
        OverrideCommands=true
        PreLaunchCommand="$INST_JAVA" -jar packwiz-installer-bootstrap.jar ${lib.removeSuffix "/" baseUrl}/pack.toml
        EOF

        cp ${packIcon} "$INST/${packMeta.name}.png"

        cat > "$INST/mmc-pack.json" <<'MMCEOF'
        ${builtins.toJSON {
          formatVersion = 1;
          components = [
            { cachedName = "Minecraft"; uid = "net.minecraft"; version = packMeta.mcVersion; }
            {
              cachedName = "NeoForge";
              uid = "net.neoforged";
              version = packMeta.loaderVersion;
            }
          ];
        }}
        MMCEOF

        cp ${packwizInstallerBootstrap} "$INST/.minecraft/packwiz-installer-bootstrap.jar"
      '';

    # Bump both hosts together when this changes.
    packBaseUrl = "https://mc.niko.ink/pack";
    prismInstanceThin = mkPrismInstanceThin { baseUrl = packBaseUrl; };
    packSite = mkPackSite { baseUrl = packBaseUrl; };

    # Full Prism instance with mods already in place (vs. prismInstanceThin,
    # which fetches them on first launch).
    prismInstance = pkgs.runCommand "${packMeta.name}-prism" {} ''
      INST="$out/${packMeta.name}"
      mkdir -p "$INST/.minecraft/mods" "$INST/.minecraft/config"

      cat > "$INST/instance.cfg" <<EOF
      InstanceType=OneSix
      name=${packMeta.name}
      iconKey=${packMeta.name}
      EOF

      cp ${packIcon} "$INST/${packMeta.name}.png"

      cat > "$INST/mmc-pack.json" <<'MMCEOF'
      ${builtins.toJSON {
        formatVersion = 1;
        components = [
          { cachedName = "Minecraft"; uid = "net.minecraft"; version = packMeta.mcVersion; }
          {
            cachedName = "NeoForge";
            uid = "net.neoforged";
            version = packMeta.loaderVersion;
          }
        ];
      }}
      MMCEOF

      for jar in ${clientResourcesDir}/mods/*; do
        ln -s "$jar" "$INST/.minecraft/mods/"
      done

      ${lib.concatMapStringsSep "\n" (dest: ''
        if [ -d ${clientResourcesDir}/${dest} ]; then
          mkdir -p "$INST/.minecraft/${dest}"
          ln -s ${clientResourcesDir}/${dest}/* "$INST/.minecraft/${dest}/"
        fi
      '') (lib.remove "mods" resourceDirs)}

      ${lib.concatMapStringsSep "\n" (p: ''
        cp -r ${./pack}/${p} "$INST/.minecraft/"
      '') packOverlayPaths}
    '';

    clientResources = pkgs.runCommand "client-resources" {} ''
      mkdir -p $out
      cp -rL ${clientResourcesDir}/. $out/
    '';

    installPrism = pkgs.writeShellScriptBin "${packMeta.name}-install-prism" ''
      set -euo pipefail
      PRISM_DIR="''${1:-''${XDG_DATA_HOME:-$HOME/.local/share}/PrismLauncher/instances}"
      DEST="$PRISM_DIR/${packMeta.name}"

      # Icon has to be registered in Prism's global icon list -- a file in
      # the instance folder alone isn't picked up outside the GUI's zip
      # import flow, which this script doesn't go through.
      ICONS_DIR="$(dirname "$PRISM_DIR")/icons"
      mkdir -p "$ICONS_DIR"
      cp ${packIcon} "$ICONS_DIR/${packMeta.name}.png"

      if [ -d "$DEST" ]; then
        echo "Instance exists at $DEST -- updating mods..."

        # Replaced wholesale, same as mods/ below: this file is generated
        # (loader + MC version only), so there's no user state to preserve
        # -- Prism's own additions to it (LWJGL, cachedRequires, ...) are
        # resolved data it regenerates on next launch. Without this, a
        # loader bump never reaches an existing instance and surfaces later
        # as an opaque mod-load crash: JEI 19.44.0.401 wants
        # neoforge>=21.1.238 against an instance still pinned to 21.1.233.
        # instance.cfg is deliberately left alone -- that one does hold user
        # settings (window size, java args, pre-launch hook).
        cp -L ${prismInstance}/${packMeta.name}/mmc-pack.json "$DEST/mmc-pack.json"
        chmod u+w "$DEST/mmc-pack.json"

        # Replaced wholesale: a leftover jar from a previous revision is a
        # hard NeoForge load failure.
        rm -rf "$DEST/.minecraft/mods"
        mkdir -p "$DEST/.minecraft/mods"
        cp -L ${clientResourcesDir}/mods/* "$DEST/.minecraft/mods/"
        chmod -R u+w "$DEST/.minecraft/mods"

        # Merged instead of replaced: players keep their own shaderpacks
        # and resourcepacks across updates.
        ${lib.concatMapStringsSep "\n" (dest: ''
          if [ -d ${clientResourcesDir}/${dest} ]; then
            mkdir -p "$DEST/.minecraft/${dest}"
            cp -L ${clientResourcesDir}/${dest}/* "$DEST/.minecraft/${dest}/"
            chmod -R u+w "$DEST/.minecraft/${dest}"
          fi
        '') (lib.remove "mods" resourceDirs)}
      else
        echo "Creating new instance at $DEST"
        cp -rL --no-preserve=mode,ownership ${prismInstance}/${packMeta.name} "$DEST"
        chmod -R u+w "$DEST"
      fi
      echo "Done -- $(ls "$DEST/.minecraft/mods/" | wc -l) mods installed."
    '';

    export = pkgs.runCommand "${packMeta.name}-export" {
      nativeBuildInputs = [ pkgs.gnutar pkgs.gzip ];
    } ''
      ROOT="$out/${packMeta.name}"
      mkdir -p "$ROOT"

      cp -rL ${clientResourcesDir}/. "$ROOT/"

      ${lib.concatMapStringsSep "\n" (p: ''
        cp -r ${./pack}/${p} "$ROOT/"
      '') packOverlayPaths}
      chmod -R u+w "$ROOT"

      cd "$out" && tar czf "${packMeta.name}.tar.gz" "${packMeta.name}/"
    '';

  in {
    packages.${system} = {
      inherit prismInstance prismInstanceThin clientResources installPrism export packSite;
      default = clientResources;

      # For scripts/test.sh: the exact mods dir and server launcher
      # the nixosModule deploys, so a test run exercises what prod would.
      serverMods = serverModsDir;
      noTurtles = noTurtlesDatapack;
      server = serverPackage;
    };

    # Build a pack site for a different host:
    #   inputs.minecraft-modpack.lib.mkPackSite { baseUrl = "https://..."; }
    lib = { inherit mkPackSite mkPrismInstanceThin; };

    nixosModules.default = { ... }: {
      imports = [ nix-minecraft.nixosModules.minecraft-servers ];

      services.minecraft-servers = {
        enable = true;
        eula = true;

        servers.${packMeta.name} = {
          enable = true;
          package = serverPackage;
          jvmOpts = jvmOpts;

          symlinks = {
            "mods" = serverModsDir;
            "server-icon.png" = serverIcon;
          };

          # `files`, not `symlinks`: these mods rewrite their own config at
          # startup, which a read-only store symlink can't absorb.
          #
          # `builtins.path` is required: a bare ./path here is already
          # inside the flake's own store source, so it interpolates without
          # store-path context and Nix never records it as a dependency --
          # the file then silently never reaches the target machine.
          files = {
            "config/DistantHorizons.toml" = builtins.path {
              path = ./server-config/DistantHorizons.toml;
              name = "DistantHorizons.toml";
            };

            # sus_recipes = false. Needed server-side, not just in the client
            # pack: this is a COMMON_SYNCED config and the `supplementaries:flag`
            # condition on sus_sand.json is evaluated where the datapack loads,
            # so a server left at the default would keep serving the recipe that
            # shadows create:sand_paper. Same file as pack/config/.
            "config/supplementaries-common.toml" = builtins.path {
              path = ./server-config/supplementaries-common.toml;
              name = "supplementaries-common.toml";
            };

            # sub_level_splitting = false, see the file for why. Splitting runs
            # in ServerSubLevel.tick, so the server's copy is the one that
            # counts in multiplayer.
            "config/sable-common.toml" = builtins.path {
              path = ./server-config/sable-common.toml;
              name = "sable-common.toml";
            };

            "world/datapacks/no-turtles" = noTurtlesDatapack;
          };

          serverProperties = prodServerProperties;
        };
      };
    };

    devShells.${system}.default = pkgs.mkShell {
      packages = [
        pkgs.packwiz
        pkgs.python3
        pkgs.jdk21
        pkgs.gradle
        pkgs.jq
        pkgs.curl
        pkgs.rcon-cli
        # scripts/test.sh --players: real modded client, software GL, no display
        nixpkgs-tools.legacyPackages.${system}.portablemc
        pkgs.xvfb-run
        (pkgs.writeShellScriptBin "gen-nix-from-packwiz" ''
          exec ${pkgs.python3}/bin/python3 ${./scripts/gen_nix_from_packwiz.py} "$@"
        '')
      ];

      shellHook = ''
        # LWJGL dlopens these at runtime; NixOS has no global lib dir for it
        # to find them in. Mesa provides software GL for test.sh --players.
        export LD_LIBRARY_PATH="${lib.makeLibraryPath [
          pkgs.libGL pkgs.mesa pkgs.glfw pkgs.openal pkgs.libpulseaudio pkgs.flite
          pkgs.xorg.libX11 pkgs.xorg.libXcursor pkgs.xorg.libXrandr pkgs.xorg.libXxf86vm pkgs.xorg.libXext pkgs.xorg.libXi
          pkgs.udev
        ]}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export __EGL_VENDOR_LIBRARY_DIRS=${pkgs.mesa}/share/glvnd/egl_vendor.d
        export LIBGL_DRIVERS_PATH=${pkgs.mesa}/lib/dri
        echo ""
        echo "  ${packMeta.name} -- MC ${packMeta.mcVersion} + NeoForge"
        echo ""
        echo "  Workflow:"
        echo "    cd pack && packwiz mr add <slug>   add a mod"
        echo "    cd pack && packwiz github add <owner/repo> --regex <name>   add a GitHub-released mod"
        echo "    packwiz update --all               update all mods"
        echo "    gen-nix-from-packwiz               regenerate nix/mods.nix"
        echo ""
        echo "  Local mods (asset-shelf, paint-craft, structure-stash):"
        echo "    scripts/build-mods.sh <mod>         build + install locally"
        echo "    git add local-mods/<new>.jar && git rm local-mods/<old>.jar"
        echo "                                        the committed jar IS the release"
        echo ""
        echo "  Build/Run:"
        echo "    nix run .#installPrism             install to Prism Launcher"
        echo "    nix build .#clientMods             flat dir of mod JARs"
        echo "    nix build .#packSite               self-hosted packwiz remote"
        echo "    nix build .#export                 distributable tarball"
        echo "    server: import nixosModules.default on a NixOS host"
        echo ""
        echo "  Testing against a copy of the real world (never touches <dir>):"
        echo "    scripts/test.sh <server dir> --predeploy   REQUIRED before every deploy (~10 min)"
        echo "    scripts/test.sh <server dir> [--spots] [--profile] [--sprint TICKS] [--players active|all|A,B] [--crash]"
        echo "    scripts/test-diff.sh test/baseline/summary.txt <run dir>"
        echo "    python3 scripts/spots.py <dir>/world > test/spots.txt   re-pick busy areas"
        echo "    python3 scripts/spark_top.py <run>/spark/*.sparkprofile per-mod tick cost"
        echo ""
        echo "  Publishing (served at https://mc.niko.ink/pack):"
        echo "    scripts/test.sh <fresh snapshot> --predeploy must PASS, then"
        echo "    commit + push, then in the nixos repo:"
        echo "      nix flake update minecraft-modpack"
        echo "      deploy optiplex AND hetzner from the same lock"
        echo ""
      '';
    };
  };
}
