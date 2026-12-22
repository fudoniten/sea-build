{
  description = "Deployment using deploy-rs";

  inputs = {
    nixpkgs.url = "nixpkgs/nixos-26.05";

    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    utils.url = "github:numtide/flake-utils";

    fudo-nixos = {
      url =
        "git+ssh://git@github.com/fudoniten/nixos-config.git?ref=26.05-aegis";
      inputs = {
        fudo-entities.follows = "fudo-entities";
        nixpkgs.follows = "nixpkgs";
      };
    };

    fudo-entities = {
      url = "git+ssh://git@github.com/fudoniten/fudo-entities";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Deployed on its own as a standalone deploy-rs profile, so the static
    # site can ship without a full system rebuild. Kept out of fudo-nixos
    # so bumping it here doesn't invalidate any host's system closure.
    game-site = {
      url = "github:fudoniten/game-site";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, utils, deploy-rs, fudo-nixos, fudo-entities
    , game-site, ... }@inputs:
    with nixpkgs.lib;
    let
      defaultSshOpts = [ "-oControlMaster=no" "-oControlPath=none" ];

      # Every node is x86_64-linux (see deploy-rs.lib.x86_64-linux below), and
      # the node set is built outside eachDefaultSystem, so the Aegis
      # ciphertext derivations need a pkgs of their own here.
      hostPkgs = import nixpkgs { system = "x86_64-linux"; };

      # Hosts that serve the game-site static bundle via its own profile.
      gameSiteHosts = [ "arx" ];
      gameSitePackage = game-site.packages.x86_64-linux.default;

      # Hosts that take their secrets from their own profile rather than from
      # the system closure.
      #
      # Read off the host's own configuration rather than listed here: the
      # decrypt units read `aegis.secrets.runtimePath`, so taking the same
      # value as this profile's `profilePath` is what makes the units and the
      # profile point at the same directory by construction. A list here could
      # disagree with the host, and the failure would be secrets that decrypt
      # into a path nothing reads.
      aegisRuntimePath = hostname:
        let
          cfg = fudo-nixos.nixosConfigurations.${hostname}.config.aegis.secrets;
        in if cfg.enable then cfg.runtimePath else null;

      # Hosts that run Minecraft from a standalone profile, read off the host's
      # own configuration like aegisRuntimePath: the units read through
      # `profile.path`, so taking this profile's `profilePath` from the same
      # option keeps the two pointing at the same place. `or` because hosts
      # built against an older fudo-lib have no `profile` option.
      minecraftProfile = hostname:
        let
          mc =
            fudo-nixos.nixosConfigurations.${hostname}.config.fudo.services.minecraft.server;
        in if (mc.enable or false) && (mc.profile.enable or false) then
          mc.profile
        else
          null;

      # Hosts whose nsd serves its zones from a standalone profile, read off
      # the host's own configuration like minecraftProfile: nsd.service reads
      # through `profile.path`, so taking this profile's `profilePath` from the
      # same option keeps the two pointing at the same place. `or` because
      # hosts built against an older authoritative-dns-module have no
      # `profile` option.
      dnsProfile = hostname:
        let
          nsd =
            fudo-nixos.nixosConfigurations.${hostname}.config.services.fudo-nsd or { };
        in if (nsd.enable or false) && (nsd.profile.enable or false) then
          nsd.profile
        else
          null;

      allNodes = let
        nodeEntities = filterAttrs (_: hostOpts: hostOpts.deploy.enable)
          fudo-entities.entities.hosts;
      in mapAttrs (hostname: hostOpts:
        let
          aegisPath = aegisRuntimePath hostname;
          aegisCiphertext = if aegisPath == null then
            null
          else
            fudo-nixos.lib.aegisProfile.forHost hostPkgs hostname;
          # From the incoming generation, deliberately -- see the activation
          # script below.
          aegisVerifier =
            fudo-nixos.nixosConfigurations.${hostname}.config.aegis.secrets.verifyProfilePackage;
          minecraft = minecraftProfile hostname;
          dns = dnsProfile hostname;
        in {
          hostname = fudo-entities.lib.getHostIpv4 hostname;
          sshOpts = defaultSshOpts ++ hostOpts.deploy.ssh-options;
          sshUser = "root";

          inherit (hostOpts) site domain;

          # Batch targets. deploy-rs merges `groups` from deploy -> node ->
          # profile and filters on `--groups`, so tagging the node here is all
          # that `deploy .# --groups kerberos` needs.
          #
          # Membership is derived, not listed: fudo-nixos reads each host's
          # Aegis roles (accurate because that host's secrets depend on them
          # being accurate) and its profile (which is what says "desktop" --
          # Aegis has no opinion, since a desktop needs no special secrets).
          # A host that gains a role gains the group, with nothing to update
          # here.
          #
          # `site-*` and `domain-*` are deliberately absent: the deploy outputs
          # below already cover those, and a group of the same name would just
          # be a second spelling of `.#site-burg`.
          groups = fudo-nixos.lib.deployGroups.forHost {
            # Policy rather than a property of the host, so it cannot be
            # derived from anything: the canary is whichever host you would
            # rather find out about a bad release on first.
            extra = { };
          } hostname hostOpts;

          # Deploy the system profile first so nginx exists before the
          # game-site profile reloads it (attr order alone would run the
          # alphabetically-earlier "game-site" first).
          #
          # "aegis" goes *before* "system", and that ordering is load-bearing.
          #
          # The decrypt units name their sources under runtimePath, so enabling
          # it -- or moving any secret -- changes them, and
          # switch-to-configuration restarts them. If the ciphertext is not
          # linked yet they fail, and sshd `Requires=` its host-key units, so
          # the deploy takes sshd down with it. Deploying the ciphertext first
          # makes that interleaving impossible rather than merely detectable:
          # the .age files are always at least as new as the units reading them.
          #
          # (This was system-first, on the theory that the manifest fingerprint
          # had to land before the ciphertext could be checked against it. That
          # got it backwards -- the check now travels with the verifier instead
          # of being read off the running machine.)
          #
          # "minecraft" also goes before "system". The first system generation
          # in profile mode has units that refuse to start without the
          # profile, so the profile has to exist when they arrive. After that
          # a system deploy doesn't touch the servers, and the minecraft
          # profile re-applies its live settings without a restart.
          #
          # "dns" goes before "system" for the same reason: in profile mode
          # nsd refuses to start until the profile exists. Its activation
          # leaves a system that is not in profile mode yet alone, so on the
          # first rollout the system profile is what restarts nsd into it.
          profilesOrder = (optional (aegisPath != null) "aegis")
            ++ (optional (minecraft != null) "minecraft")
            ++ (optional (dns != null) "dns") ++ [ "system" ]
            ++ (optional (elem hostname gameSiteHosts) "game-site");

          profiles = {
            system = {
              user = "root";
              path = deploy-rs.lib.x86_64-linux.activate.nixos
                fudo-nixos.nixosConfigurations."${hostname}";
            };
          } // (optionalAttrs (aegisPath != null) {
            # The host's .age files and manifest, and nothing else -- about 29 KB
            # against the 13 MB of aegis-secrets that otherwise rides in every
            # system closure.
            #
            # The point is not the size. It is that the ciphertext's store path
            # is baked into every decrypt script, so rotating one secret changes
            # the closure of every host that shares the repo, and a rotation --
            # the cheapest thing Aegis does -- costs a full system deploy of the
            # fleet. Split out, `aegis reencrypt` is followed by a deploy of this
            # profile alone. The system generation only has to move when the
            # manifest does, which is when a secret is added, moved or re-owned,
            # and that almost always arrives with the service that consumes it.
            #
            # Target it alone with `.#deploy.<host>.aegis`, which is what a
            # rotation is.
            aegis = {
              user = "root";

              # Profile-level groups are merged with the node's and filtered
              # per (node, profile) pair, so this makes
              #   deploy .# --groups aegis
              # a fleet-wide secrets deploy that touches no system profile.
              # With `--groups kerberos` it intersects the node's groups the
              # usual way, so `--groups aegis --groups kerberos` is "the KDCs'
              # secrets" -- which is the shape a role-secret rotation wants.
              groups = [ "aegis" ];

              # The same path the decrypt units read from: both sides take it
              # from the host's `aegis.secrets.runtimePath`, so they cannot be
              # pointed at different directories.
              profilePath = aegisPath;

              # The store path is interpolated rather than reached through
              # $PROFILE, as game-site does above: it keeps the ciphertext in
              # the profile's closure (so it is copied to the host and pinned as
              # a GC root) and it lets the verifier run against exactly the
              # content that is about to be linked.
              #
              # The units read through the profile link, not this path. That is
              # the whole point -- the link is what stays constant across
              # rotations, so the system generation does not have to move.
              # `hosts/<h>/../../roles/<r>` resolves correctly either way: the
              # profile's hosts/ and roles/ both come from this one derivation.
              path =
                deploy-rs.lib.x86_64-linux.activate.custom aegisCiphertext ''
                  set -euo pipefail

                  # The verifier from the generation we are about to install, not
                  # the one already running. Deploying ciphertext first means the
                  # running generation is a step behind by design: its verifier
                  # knows the outgoing set of secrets and the outgoing manifest,
                  # and would reject a correct deploy. This one was built from the
                  # same evaluation as the ciphertext it is checking.
                  #
                  # It decrypts every secret to /dev/null with the identity its
                  # unit would use, writing nothing and touching no unit, so a
                  # profile that cannot be decrypted is refused while the host is
                  # still running entirely on the old one.
                  ${aegisVerifier}/bin/aegis-verify-profile ${aegisCiphertext}

                  # Whether to restart anything depends on what else is being
                  # deployed, and the manifest fingerprint is how to tell.
                  #
                  # Equal: the running system already agrees with this manifest,
                  # so its units are the right ones and this is a rotation --
                  # restart them and the new plaintext lands.
                  #
                  # Different: the units are changing, and the system profile
                  # activating right after us will install and start the new ones
                  # against ciphertext that is, by this ordering, already in
                  # place. Restarting the outgoing units here would at best be
                  # redundant and at worst fail on a secret this manifest no
                  # longer carries.
                  incoming=$(${hostPkgs.coreutils}/bin/sha256sum \
                    ${aegisCiphertext}/hosts/${hostname}/secrets.toml \
                    | ${hostPkgs.coreutils}/bin/cut -d' ' -f1)

                  if [ -r /etc/aegis/manifest.sha256 ] \
                     && [ -r /etc/aegis/profile-units ] \
                     && [ "$(${hostPkgs.coreutils}/bin/cat /etc/aegis/manifest.sha256)" = "$incoming" ]; then
                    while read -r unit; do
                      [ -n "$unit" ] || continue
                      echo "aegis: restarting $unit"
                      /run/current-system/sw/bin/systemctl restart "$unit"
                    done < /etc/aegis/profile-units
                  else
                    echo "aegis: manifest differs from the running system;" \
                         "leaving unit restarts to the system profile"
                  fi
                '';
            };
          }) // (optionalAttrs (minecraft != null) {
            # The Minecraft servers' jar, JVM flags, server.properties and
            # live settings (gamerules, ops, whitelist), built by fudo-lib's
            # minecraft module from the host's own config. A version bump or a
            # settings change is a deploy of this profile alone:
            #   .#deploy.<host>.minecraft
            #
            # The activation applies live settings without a restart when the
            # runtime is unchanged; otherwise it restarts the server and waits
            # for RCON. A server that doesn't come back fails the activation,
            # and autoRollback re-links and re-activates the previous profile.
            # Magic rollback alone wouldn't catch that -- it only proves SSH
            # still works.
            minecraft = {
              user = "root";
              groups = [ "minecraft" ];
              profilePath = minecraft.path;
              # A restart, a world load and the RCON wait take longer than
              # deploy-rs's default 240 s.
              activationTimeout = 900;
              path = deploy-rs.lib.x86_64-linux.activate.custom
                minecraft.package
                "${minecraft.package}/bin/minecraft-profile-activate";
            };
          }) // (optionalAttrs (dns != null) {
            # nsd.conf and the zones, built by authoritative-dns-module from
            # the host's own config. A record change is a deploy of this
            # profile alone:
            #   .#deploy.<host>.dns
            # and `deploy .# --groups dns` is every primary's zones, touching
            # no system profile. (The node group `dns-authoritative` is the
            # same hosts, but selects all of their profiles.)
            #
            # The activation reloads nsd when only zone contents changed and
            # restarts it when nsd.conf did (a zone added or removed), then
            # waits up to 60 s for every zone the host is primary for to answer
            # with its new serial. A miss fails the activation, and
            # autoRollback re-links and re-activates the previous profile --
            # magic rollback alone only proves SSH still works. Secondaries
            # pick the change up by NOTIFY/AXFR and need no deploy.
            dns = {
              user = "root";
              groups = [ "dns" ];
              profilePath = dns.path;
              # Re-signing every DNSSEC zone, a restart and the serial check.
              activationTimeout = 600;
              path = deploy-rs.lib.x86_64-linux.activate.custom dns.package
                "${dns.package}/bin/nsd-profile-activate";
            };
          }) // (optionalAttrs (elem hostname gameSiteHosts) {
            # Standalone static-site profile. Activation links the current
            # bundle into the path nginx serves (/srv/www/games) and reloads
            # nginx -- it never restarts sshd, so magic-rollback health checks
            # pass on a live deploy (no --boot needed). The interpolated store
            # path keeps the bundle in the profile closure, so it is copied to
            # the host and pinned as a GC root. Target it alone with
            # `.#deploy.<host>.game-site`.
            game-site = {
              user = "root";
              profilePath = "/nix/var/nix/profiles/game-site";
              path =
                deploy-rs.lib.x86_64-linux.activate.custom gameSitePackage ''
                  mkdir -p /srv/www
                  ln -sfn ${gameSitePackage} /srv/www/games
                  systemctl reload nginx
                '';
            };
          });
        }) nodeEntities;

      # Each deployable host's address on the `fudo` Nebula overlay, for the
      # deploy app's opt-in `--nebula` flag. Taken from the network
      # description Aegis publishes (what the certificates actually carry)
      # rather than from DNS, so using it needs no name resolution. Never the
      # default: deploying has to work before the mesh does.
      nebulaAddresses = let
        file =
          "${fudo-nixos.inputs.aegis-secrets}/deploy/nebula/fudo/network.json";
        hosts = if builtins.pathExists file then
          (builtins.fromJSON (builtins.readFile file)).hosts
        else
          { };
      in intersectAttrs allNodes (mapAttrs (_: host: host.address) hosts);

      domains = fudo-entities.entities.domains;
      sites = fudo-entities.entities.sites;

    in utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        deploy-rs-bin =
          "${deploy-rs.packages."${system}".deploy-rs}/bin/deploy";
      in {
        apps = {
          deploy = {
            type = "app";
            program = toString (pkgs.writeShellScript "deploy" ''
              target="''${1:?usage: nix run .#deploy -- <hostname> [deploy-rs flags...]}"
              shift
              # Accept `.#host` as well as `host`. Without this, `.#system7`
              # became `.#.#system7`; deploy-rs reads the `#system7` part of
              # that fragment as a Nix comment, so the target parses as "no
              # node" and it evaluates (and would deploy) every host.
              host="''${target#.#}"
              case "$host" in
                "" | .* | *"#"*)
                  echo "deploy: expected a node name like 'system7' or 'system7.system', got '$target'" >&2
                  echo "        (to deploy everything, run deploy-rs directly)" >&2
                  exit 2
                  ;;
              esac

              # `--nebula`: reach the host on its Nebula address instead of
              # its real one, for a host whose address moved or one behind a
              # NAT from here. It becomes deploy-rs's `--hostname`, which
              # overrides every node in the run, so it is refused for anything
              # but a single host. Only flags before a `--` are ours; what
              # follows goes to nix.
              nebula=0
              hostname_given=0
              args=()
              while [ $# -gt 0 ]; do
                case "$1" in
                  --) args+=("$@"); break ;;
                  --nebula) nebula=1 ;;
                  --hostname|--hostname=*) hostname_given=1; args+=("$1") ;;
                  *) args+=("$1") ;;
                esac
                shift
              done
              set -- "''${args[@]}"

              if [ "$nebula" -eq 1 ]; then
                if [ "$hostname_given" -eq 1 ]; then
                  echo "deploy: --nebula and --hostname both set the address; pick one" >&2
                  exit 2
                fi
                node="''${host%%.*}"
                case "$node" in
                  ${
                    concatStringsSep "\n    "
                    (mapAttrsToList (name: address: "${name}) address=${address} ;;")
                      nebulaAddresses)
                  }
                  *)
                    echo "deploy: --nebula needs a single host on the fudo Nebula network; '$node' is not one" >&2
                    exit 2
                    ;;
                esac
                echo "deploy: reaching $node on its Nebula address $address" >&2
                set -- --hostname "$address" "$@"
              fi

              exec ${deploy-rs-bin} ".#$host" "$@"
            '');
            meta = {
              description = "Deploy to a host via deploy-rs";
              longDescription = ''
                Invokes deploy-rs against `.#<hostname>`, forwarding any remaining
                arguments. Useful flags include `-s`/`--skip-checks` and `--boot`
                (defer activation until the next reboot). `--nebula` connects to
                the host's address on the fudo Nebula network instead of its real
                one (single hosts only), for a host whose address moved or one
                behind a NAT from where you are deploying.
              '';
            };
          };
        };

        devShells = rec {
          default = deploy;
          deploy = pkgs.mkShell {
            buildInputs = [ deploy-rs.packages."${system}".deploy-rs ];
          };
        };
      }) // (mapAttrs' (domainName: _:
        nameValuePair "domain-${domainName}" {
          type = "deploy";

          autoRollback = true;
          magicRollback = true;

          nodes =
            filterAttrs (_: hostOpts: hostOpts.domain == domainName) allNodes;
        }) domains) // (mapAttrs' (siteName: _:
          nameValuePair "site-${siteName}" {
            type = "deploy";

            autoRollback = true;
            magicRollback = true;

            nodes =
              filterAttrs (_: hostOpts: hostOpts.site == siteName) allNodes;
          }) sites) // {
            deploy = with nixpkgs.lib; {
              type = "deploy";

              autoRollback = true;
              magicRollback = true;
              fastConnection = true;

              nodes = allNodes;
            };

            checks = builtins.mapAttrs
              (system: deployLib: deployLib.deployChecks self.deploy)
              deploy-rs.lib;
          };
}
